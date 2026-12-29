package org.opensource.openscribe

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.opensource.openscribe.sync.LibraryDocument
import org.opensource.openscribe.sync.Library
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.WriteResult

/**
 * A note being written: saves what the fields say ([read]) over the document as it was opened, and follows it when a
 * save becomes a copy. Saves run one at a time and never need the main thread, so the app can wait for one as it stops.
 */
class NoteDraft(
    private val library: Library,
    /** Null for a note that doesn't exist yet. It is created by the first save that has text. */
    opened: LibraryDocument?,
    /** Where a new note goes: the library that was shown when the person began it. An opened note stays in its own. */
    private val home: String,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** What is in the fields now. Called from any thread. */
    private val read: () -> Text,
) {
    data class Text(val title: String, val body: String) {
        val isBlank: Boolean get() = title.isBlank() && body.isBlank()
    }

    sealed interface Incoming {
        /** Another device changed the note and nothing is unsaved here: show [document], then call [shown]. */
        data class Changed(val document: LibraryDocument) : Incoming
        /** It was deleted on another device, and nothing is unsaved here. */
        data object Gone : Incoming
    }

    sealed interface Left {
        /** [deleted] is set if the note was removed because all its text was, so that can be undone. */
        data class Ok(val deleted: LibraryDocument? = null) : Left
        /** Something typed isn't saved. */
        data class Unsaved(val error: WriteError) : Left
    }

    private val lock = Mutex()
    /** The fields as they were last loaded or saved. Not [base]'s text, in case the fields normalized it. */
    @Volatile private var clean = read()
    @Volatile private var closed = false

    private val _base = MutableStateFlow(opened)
    /** The document the next save edits. Its id changes if a save became a copy. */
    val base: StateFlow<LibraryDocument?> = _base.asStateFlow()

    private val _problem = MutableStateFlow<WriteError?>(null)
    /** Why the last save failed. */
    val problem: StateFlow<WriteError?> = _problem.asStateFlow()

    private val _copied = MutableStateFlow(false)
    /** The note had changed elsewhere, so this is now a copy next to it. */
    val copied: StateFlow<Boolean> = _copied.asStateFlow()

    /** Saves if something changed. Emptied fields aren't saved: see [leave]. */
    suspend fun save(): WriteError? = withContext(io) { lock.withLock { write() } }

    private suspend fun write(): WriteError? {
        val text = read()
        if (closed || text == clean || text.isBlank) {
            _problem.value = null
            return null
        }
        val base = _base.value
        val result = if (base == null) library.createNote(home, text.title, text.body) else library.editNote(base, text.title, text.body)
        return when (result) {
            is WriteResult.Saved -> {
                clean = text
                _base.value = result.saved
                if (result.keptAsCopy) _copied.value = true
                _problem.value = null
                null
            }
            is WriteResult.Failed -> result.error.also { _problem.value = it }
        }
    }

    /** Saves before the screen closes. A note whose text was all removed is deleted. */
    suspend fun leave(): Left {
        val base = _base.value
        if (base != null && read().isBlank && !Text(base.document.title, base.document.body).isBlank) return when (val result = delete()) {
            is Deleted.Ok -> Left.Ok(result.document)
            is Deleted.Failed -> Left.Unsaved(result.error)
        }
        return save()?.let { Left.Unsaved(it) } ?: Left.Ok()
    }

    sealed interface Deleted {
        /** [document] is what [Library.restoreNote] needs, or null if nothing was stored. */
        data class Ok(val document: LibraryDocument?) : Deleted
        data class Failed(val error: WriteError) : Deleted
    }

    /** Deletes the note, saving first so that undoing brings back everything typed. */
    suspend fun delete(): Deleted = withContext(io) {
        lock.withLock {
            write()
            val base = _base.value
            // Closed first: the deletion is about to show up as a change to the note.
            closed = true
            if (base == null) return@withLock Deleted.Ok(null)
            when (val error = library.deleteNote(base)) {
                null, WriteError.NOT_FOUND -> Deleted.Ok(base)
                else -> {
                    closed = false
                    Deleted.Failed(error)
                }
            }
        }
    }

    /** Looks at the stored note after the library changed. Null if there is nothing to do. Typing always wins. */
    suspend fun incoming(): Incoming? {
        val seen = _base.value ?: return null
        val stored = try {
            library.get(seen.id, seen.library)
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            return null // A database that can't be read doesn't mean the note is gone.
        }
        if (closed || _base.value !== seen || read() != clean) return null
        return when {
            stored == null -> Incoming.Gone
            stored.document.contentHash == seen.document.contentHash -> null
            else -> Incoming.Changed(stored)
        }
    }

    /** The fields now show [document]. */
    fun shown(document: LibraryDocument) {
        _base.value = document
        clean = read()
    }
}
