package org.opensource.openscribe.sync

import android.database.SQLException
import android.util.Log
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import java.util.UUID

enum class WriteError {
    /** There is no text and no title. */
    EMPTY,
    /** Over [NoteLimits]. */
    TOO_LONG,
    /** Meetings can't be changed or deleted on the phone. */
    READ_ONLY,
    NOT_FOUND,
    /** The library the text belongs to isn't on this phone anymore. It is never saved to another one instead. */
    NO_LIBRARY,
    /** The database failed, for example because the phone is full. */
    STORAGE,
}

sealed interface WriteResult {
    /**
     * [saved] is what is stored now: pass it to the next edit. [keptAsCopy] means the note had changed or gone in the
     * meantime, so the text was saved as a new note with its own id.
     */
    data class Saved(val saved: LibraryDocument, val keptAsCopy: Boolean = false) : WriteResult {
        val document: Document get() = saved.document
    }
    data class Failed(val error: WriteError) : WriteResult
}

/**
 * The library on this phone, for the UI. It works signed out and offline. The flows follow both edits and syncs, and
 * switch when another account signs in.
 *
 * Writes don't switch. An edit goes to the library its [LibraryDocument] was read from, and something new to the library
 * that was shown when the person began it ([active]), whoever has signed in since.
 */
class Library(
    private val store: LibraryStore,
    private val deviceName: () -> String,
    private val now: () -> Long = System::currentTimeMillis,
    private val newId: () -> String = { UUID.randomUUID().toString() },
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** Called after something changed that should be uploaded soon. */
    private val onEdited: () -> Unit = {},
) {
    private val version = MutableStateFlow(0L)

    /** The store changed: every flow looks again. */
    internal fun changed() = version.update { it + 1 }

    /** The flows whose last read failed. One that works says nothing about the others. */
    private val failing = mutableSetOf<Any>()
    private val _unreadable = MutableStateFlow(false)
    /** Something on screen could not be read, for example because the phone is full or the database is damaged. */
    val unreadable: StateFlow<Boolean> = _unreadable.asStateFlow()

    /** A read that fails is left out: what is on screen stays until the next one works. */
    private fun <T> watch(read: (String) -> T): Flow<T> = flow {
        val self = Any()
        try {
            version.collect {
                val value = try {
                    read(store.active())
                } catch (e: Exception) {
                    // Without the message, which could quote a document or a search.
                    Log.w("OpenScribe", "Library could not be read (${e.javaClass.simpleName})")
                    failed(self, true)
                    return@collect
                }
                failed(self, false)
                emit(value)
            }
        } finally {
            failed(self, false)
        }
    }.distinctUntilChanged().flowOn(io)

    private fun failed(flow: Any, yes: Boolean) = synchronized(failing) {
        if (yes) failing += flow else failing -= flow
        _unreadable.value = failing.isNotEmpty()
    }

    /** The key of the library shown now. Take it when someone starts something new, and pass it along when that is saved. */
    val active: Flow<String> = watch { it }

    // Reading

    /** Notes and meetings, or only [kind] ([Document.NOTE] or [Document.MEETING]), newest first. */
    fun recent(kind: String? = null, limit: Int = 100, offset: Int = 0): Flow<List<DocumentSummary>> =
        watch { store.recent(it, kind, limit, offset) }

    /** Every word has to match, from its start. Blank text matches nothing. */
    fun search(query: String, kind: String? = null, limit: Int = 50): Flow<List<DocumentSummary>> =
        watch { store.search(it, query, kind, limit) }

    /** The whole document, or null if it isn't there or was deleted. Looks in [library], or in the one shown now. */
    fun document(id: String, library: String? = null): Flow<LibraryDocument?> = watch { shown(library ?: it, id) }

    /** Like [document], once. Unlike it, this throws if the database fails, which must not look like a missing document. */
    suspend fun get(id: String, library: String? = null): LibraryDocument? = withContext(io) { shown(library ?: store.active(), id) }

    /** Action items of every meeting, newest meeting first. Documents don't say which are done, so this is all of them. */
    fun actionItems(limit: Int = 200): Flow<List<ActionItem>> = watch { store.actionItems(it, limit) }

    private fun shown(library: String, id: String): LibraryDocument? {
        val name = store.resolve(library) ?: return null
        return store.get(name, id)?.takeIf { !it.deleted }?.let { LibraryDocument(name, it.document) }
    }

    // Sync settings and state

    /** Whether this phone uploads the shown library. Set by the switch at sign-in, separately for each account. */
    val uploads: Flow<Boolean> = watch(store::uploads)

    suspend fun setUploads(on: Boolean) {
        withContext(io) { store.setUploads(store.active(), on) }
        changed()
        if (on) onEdited()
    }

    val pending: Flow<PendingUploads> = watch(store::pending)

    /** When a sync last finished, or null. */
    val lastSyncedAt: Flow<Long?> = watch(store::lastSyncedAt)

    // Writing

    /** [library] is [active] from when the person began writing. */
    suspend fun createNote(library: String, title: String, body: String, tags: List<String> = emptyList()): WriteResult =
        write(library, title, body, tags) { name, text -> create(name, text) }

    /**
     * Saves an edit of [opened], the document as the person opened it (or as the last [WriteResult.Saved] returned it). If a
     * sync brought another version meanwhile, neither text is lost: the edit becomes a copy, as in a conflict.
     */
    suspend fun editNote(
        opened: LibraryDocument, title: String = opened.document.title, body: String = opened.document.body, tags: List<String> = opened.document.tags,
    ): WriteResult =
        write(opened.library, title, body, tags) { library, text ->
            val base = opened.document
            val stored = store.get(library, base.id)
            val current = stored?.takeIf { !it.deleted }?.document
            val untouched = text == Text(base.title, base.body, base.tags)
            when {
                base.isReadOnly || current?.isReadOnly == true -> WriteResult.Failed(WriteError.READ_ONLY)
                current == null && untouched -> WriteResult.Failed(WriteError.NOT_FOUND)
                current == null -> create(library, text, base, copy = true)
                else -> {
                    val edited = current.copy(title = text.title, body = text.body, tags = text.tags, updatedAt = now())
                    when {
                        edited.contentHash == current.contentHash -> WriteResult.Saved(LibraryDocument(library, current))
                        // Nothing was typed; there's only the newer version to show.
                        untouched -> WriteResult.Saved(LibraryDocument(library, current))
                        current.contentHash != base.contentHash ->
                            create(library, text.copy(title = copyTitle(text.title, deviceName())), base, copy = true)
                        !NoteLimits.fit(edited) -> WriteResult.Failed(WriteError.TOO_LONG)
                        else -> {
                            store.put(library, stored.copy(document = edited, rejected = false))
                            WriteResult.Saved(LibraryDocument(library, edited))
                        }
                    }
                }
            }
        }

    /** Deletes a note here and, if uploads are on, everywhere. Returns null, or why it couldn't. */
    suspend fun deleteNote(opened: LibraryDocument): WriteError? = stored {
        val library = store.resolve(opened.library)
        val id = opened.id
        val stored = library?.let { store.get(it, id) }
        when {
            library == null -> WriteError.NO_LIBRARY
            stored == null || stored.deleted -> WriteError.NOT_FOUND
            stored.document.isReadOnly -> WriteError.READ_ONLY
            else -> {
                // Never sent anywhere: there is nobody to tell. Otherwise only the fact is kept, not the text.
                if (stored.rev == 0L && stored.syncedHash == null && stored.sentHash == null) store.remove(library, id)
                else {
                    val emptied = Document(id, stored.document.kind, "", stored.document.createdAt, now(), "")
                    store.put(library, stored.copy(document = emptied, deleted = true, rejected = false))
                }
                null
            }
        }
    }.let { if (it is Outcome.Ok) it.value else WriteError.STORAGE }

    /**
     * Undoes [deleteNote] with [deleted], the note as it was. The deletion may have reached the server already, or may be on
     * its way there, so the note counts as changed here and is uploaded again.
     */
    suspend fun restoreNote(opened: LibraryDocument): WriteResult = write(
        opened.library, opened.document.title, opened.document.body, opened.document.tags,
    ) { library, text ->
        val deleted = opened.document
        val stored = store.get(library, deleted.id)
        when {
            stored == null -> create(library, text, deleted)
            stored.deleted -> {
                val back = deleted.copy(updatedAt = now())
                // An edit sent before the deletion, with its reply lost, is still recognized as ours by its `sentHash`.
                store.put(library, stored.copy(document = back, deleted = false, syncedHash = null, rejected = false))
                WriteResult.Saved(LibraryDocument(library, back))
            }
            // Another device had changed it, so the sync brought that version back.
            stored.document.contentHash == deleted.contentHash -> WriteResult.Saved(LibraryDocument(library, stored.document))
            else -> create(library, text.copy(title = copyTitle(deleted.title, deviceName())), deleted, copy = true)
        }
    }

    /**
     * Saves something dictated on this phone, or a clip it received, as a note. [title] stays empty unless given.
     * [library] is [active] from when it began.
     */
    suspend fun saveAsNote(library: String, text: String, title: String = "", at: Long = now()): WriteResult =
        text.trim().let { body ->
            if (body.isEmpty()) WriteResult.Failed(WriteError.EMPTY)
            else write(library, title, body, emptyList()) { name, note -> create(name, note, createdAt = at) }
        }

    private data class Text(val title: String, val body: String, val tags: List<String>)

    private fun create(library: String, text: Text, base: Document? = null, createdAt: Long? = null, copy: Boolean = false): WriteResult {
        val time = now()
        // Content this phone can't edit, like a summary, moves along with the text.
        val document = (base ?: Document("", Document.NOTE, "", createdAt ?: time, time, ""))
            .copy(id = newId(), title = text.title, body = text.body, tags = text.tags, updatedAt = time)
        if (!NoteLimits.fit(document)) return WriteResult.Failed(WriteError.TOO_LONG)
        store.put(library, StoredDocument(document))
        return WriteResult.Saved(LibraryDocument(library, document), copy)
    }

    /** Runs [block] with the text as it can be stored and the current name of [library]. */
    private suspend fun write(library: String, title: String, body: String, tags: List<String>, block: (String, Text) -> WriteResult): WriteResult {
        if (title.isBlank() && body.isBlank()) return WriteResult.Failed(WriteError.EMPTY)
        val text = Text(title.wellFormed(), body.wellFormed(), tags.map(String::wellFormed))
        val outcome = stored { store.resolve(library)?.let { block(it, text) } ?: WriteResult.Failed(WriteError.NO_LIBRARY) }
        return when (outcome) {
            is Outcome.Ok -> outcome.value
            Outcome.Failed -> WriteResult.Failed(WriteError.STORAGE)
        }
    }

    private sealed interface Outcome<out T> {
        class Ok<T>(val value: T) : Outcome<T>
        data object Failed : Outcome<Nothing>
    }

    private suspend fun <T> stored(block: () -> T): Outcome<T> {
        val outcome = withContext(io) {
            try {
                Outcome.Ok(store.transaction(block))
            } catch (e: SQLException) {
                Outcome.Failed
            }
        }
        // A refused write changed nothing.
        if (outcome is Outcome.Ok && (outcome.value == null || outcome.value is WriteResult.Saved)) {
            changed()
            onEdited()
        }
        return outcome
    }
}
