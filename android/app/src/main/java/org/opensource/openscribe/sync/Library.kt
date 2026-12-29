package org.opensource.openscribe.sync

import android.database.SQLException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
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
    /** The database failed, for example because the phone is full. */
    STORAGE,
}

sealed interface WriteResult {
    /**
     * [document] is what is stored now: pass it to the next edit. [keptAsCopy] means the note had changed or gone in the
     * meantime, so the text was saved as a new note with its own id.
     */
    data class Saved(val document: Document, val keptAsCopy: Boolean = false) : WriteResult
    data class Failed(val error: WriteError) : WriteResult
}

/**
 * The library on this phone, for the UI. It works signed out and offline. The flows follow both edits and syncs, and
 * switch when another account signs in.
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

    private fun <T> watch(read: (String) -> T): Flow<T> =
        version.map { read(store.active()) }.distinctUntilChanged().flowOn(io)

    // Reading

    /** Notes and meetings, or only [kind] ([Document.NOTE] or [Document.MEETING]), newest first. */
    fun recent(kind: String? = null, limit: Int = 100, offset: Int = 0): Flow<List<DocumentSummary>> =
        watch { store.recent(it, kind, limit, offset) }

    /** Every word has to match, from its start. Blank text matches nothing. */
    fun search(query: String, kind: String? = null, limit: Int = 50): Flow<List<DocumentSummary>> =
        watch { store.search(it, query, kind, limit) }

    /** The whole document, or null if it isn't there or was deleted. */
    fun document(id: String): Flow<Document?> = watch { shown(it, id) }

    suspend fun get(id: String): Document? = withContext(io) { shown(store.active(), id) }

    /** Action items of every meeting, newest meeting first. Documents don't say which are done, so this is all of them. */
    fun actionItems(limit: Int = 200): Flow<List<ActionItem>> = watch { store.actionItems(it, limit) }

    private fun shown(library: String, id: String) = store.get(library, id)?.takeIf { !it.deleted }?.document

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

    suspend fun createNote(title: String, body: String, tags: List<String> = emptyList()): WriteResult =
        write(title, body, tags) { create(it, title, body, tags) }

    /**
     * Saves an edit of [base], the document as the person opened it (or as the last [WriteResult.Saved] returned it). If a
     * sync brought another version meanwhile, neither text is lost: the edit becomes a copy, as in a conflict.
     */
    suspend fun editNote(base: Document, title: String = base.title, body: String = base.body, tags: List<String> = base.tags): WriteResult =
        write(title, body, tags) { library ->
            val stored = store.get(library, base.id)
            val current = stored?.takeIf { !it.deleted }?.document
            val untouched = title == base.title && body == base.body && tags == base.tags
            when {
                base.isReadOnly || current?.isReadOnly == true -> WriteResult.Failed(WriteError.READ_ONLY)
                current == null && untouched -> WriteResult.Failed(WriteError.NOT_FOUND)
                current == null -> create(library, title, body, tags, base).copy(keptAsCopy = true)
                else -> {
                    val edited = current.copy(title = title, body = body, tags = tags, updatedAt = now())
                    when {
                        edited.contentHash == current.contentHash -> WriteResult.Saved(current)
                        // Nothing was typed; there's only the newer version to show.
                        untouched -> WriteResult.Saved(current)
                        current.contentHash != base.contentHash ->
                            create(library, copyTitle(title, deviceName()), body, tags, base).copy(keptAsCopy = true)
                        else -> {
                            store.put(library, stored.copy(document = edited, rejected = false))
                            WriteResult.Saved(edited)
                        }
                    }
                }
            }
        }

    /** Deletes a note here and, if uploads are on, everywhere. Returns null, or why it couldn't. */
    suspend fun deleteNote(id: String): WriteError? = stored { library ->
        val stored = store.get(library, id)
        when {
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
    suspend fun restoreNote(deleted: Document): WriteResult = write(deleted.title, deleted.body, deleted.tags) { library ->
        val stored = store.get(library, deleted.id)
        when {
            stored == null -> create(library, deleted.title, deleted.body, deleted.tags, deleted)
            stored.deleted -> {
                val back = deleted.copy(updatedAt = now())
                store.put(library, stored.copy(document = back, deleted = false, syncedHash = null, sentHash = null, rejected = false))
                WriteResult.Saved(back)
            }
            // Another device had changed it, so the sync brought that version back.
            stored.document.contentHash == deleted.contentHash -> WriteResult.Saved(stored.document)
            else -> create(library, copyTitle(deleted.title, deviceName()), deleted.body, deleted.tags, deleted).copy(keptAsCopy = true)
        }
    }

    /**
     * Saves something dictated on this phone, or a clip it received, as a note. [title] stays empty unless given.
     */
    suspend fun saveAsNote(text: String, title: String = "", at: Long = now()): WriteResult =
        text.trim().let { body ->
            if (body.isEmpty()) WriteResult.Failed(WriteError.EMPTY)
            else write(title, body, emptyList()) { library -> create(library, title, body, emptyList(), createdAt = at) }
        }

    private fun create(library: String, title: String, body: String, tags: List<String>, base: Document? = null, createdAt: Long? = null): WriteResult.Saved {
        val time = now()
        // Content this phone can't edit, like a summary, moves along with the text.
        val document = (base ?: Document("", Document.NOTE, "", createdAt ?: time, time, ""))
            .copy(id = newId(), title = title, body = body, tags = tags, updatedAt = time)
        store.put(library, StoredDocument(document))
        return WriteResult.Saved(document)
    }

    private suspend fun write(title: String, body: String, tags: List<String>, block: (String) -> WriteResult): WriteResult {
        if (title.isBlank() && body.isBlank()) return WriteResult.Failed(WriteError.EMPTY)
        if (title.length > NoteLimits.TITLE || body.length > NoteLimits.BODY || tags.size > NoteLimits.TAGS || tags.any { it.length > NoteLimits.TAG }) {
            return WriteResult.Failed(WriteError.TOO_LONG)
        }
        return when (val outcome = stored(block)) {
            is Outcome.Ok -> outcome.value
            Outcome.Failed -> WriteResult.Failed(WriteError.STORAGE)
        }
    }

    private sealed interface Outcome<out T> {
        class Ok<T>(val value: T) : Outcome<T>
        data object Failed : Outcome<Nothing>
    }

    private suspend fun <T> stored(block: (String) -> T): Outcome<T> {
        val outcome = withContext(io) {
            try {
                Outcome.Ok(store.transaction { block(store.active()) })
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
