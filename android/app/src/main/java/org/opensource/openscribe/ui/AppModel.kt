package org.opensource.openscribe.ui

import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.NoteDraft
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.LibraryDocument
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.WriteResult

enum class Tab { LIBRARY, TALK, CLIPBOARD }

/** What is open over the library list. */
sealed interface OpenDocument {
    data object Loading : OpenDocument
    data class Meeting(val document: Document) : OpenDocument
    class Note(val draft: NoteDraft, val title: TextFieldState, val body: TextFieldState, isNew: Boolean) : OpenDocument {
        /** Where the person is typing. Kept here to survive rotation, which takes the focus and the keyboard away. */
        var typingIn: TextFieldState? = if (isNew) body else null

        /** Leaving failed: the person decides whether to go without saving. */
        var stuck by mutableStateOf<WriteError?>(null)
    }
}

/** A short message at the bottom of the screen. */
class Message(val text: String, val action: String? = null, val onAction: () -> Unit = {})

/**
 * Where the person is in the app, and the note they are writing. Survives rotation. The tab and the open document's id also
 * survive the process, and the note itself is in the library by then ([saveNow]).
 */
class AppModel(private val saved: SavedStateHandle) : ViewModel() {
    private val library get() = LibraryHub.library

    /** Null until the person picks one, so the first tab can depend on how they use the app. */
    var tab by mutableStateOf(saved.get<String>(TAB)?.let(Tab::valueOf))
        private set

    var open by mutableStateOf<OpenDocument?>(null)
        private set

    private val _messages = Channel<Message>(Channel.UNLIMITED)
    val messages = _messages.receiveAsFlow()

    private var following: Job? = null
    private var leaving = false

    init {
        val id = saved.get<String>(OPEN)
        if (id == NEW) newNote(saved.get<String>(HOME)) else if (id != null) openDocument(id, saved.get<String>(HOME))
    }

    fun show(message: Message) { _messages.trySend(message) }

    fun select(tab: Tab) {
        this.tab = tab
        saved[TAB] = tab.name
    }

    fun newNote() = newNote(LibraryHub.home.value)

    /** [home] is null only in the first moments after launch. */
    private fun newNote(home: String?) {
        if (home != null) return write(null, home)
        following?.cancel()
        open = OpenDocument.Loading
        following = viewModelScope.launch { write(null, LibraryHub.home.filterNotNull().first()) }
    }

    /** [home] is the library it was read from, or null for the one shown now. */
    fun openDocument(id: String, home: String? = null) {
        following?.cancel()
        open = OpenDocument.Loading
        saved[OPEN] = id
        saved[HOME] = home
        following = viewModelScope.launch {
            val document = try {
                library.get(id, home)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                close()
                show(Message("This phone couldn't open it. Free up some space, then try again."))
                return@launch
            }
            when {
                document == null -> {
                    close()
                    show(Message("That isn't on this phone anymore"))
                }
                document.document.isReadOnly -> library.document(id, document.library).collect { latest ->
                    if (latest == null) {
                        close()
                        show(Message("This meeting was deleted on another device"))
                    } else open = OpenDocument.Meeting(latest.document)
                }
                else -> write(document, document.library)
            }
        }
    }

    @OptIn(FlowPreview::class, ExperimentalCoroutinesApi::class)
    private fun write(opened: LibraryDocument?, home: String) {
        val document = opened?.document
        val title = TextFieldState(document?.title.orEmpty())
        // At the top: an existing note is opened to be read first.
        val body = TextFieldState(document?.body.orEmpty(), androidx.compose.ui.text.TextRange.Zero)
        val draft = NoteDraft(library, opened, home) { NoteDraft.Text(title.text.toString(), body.text.toString()) }
        val note = OpenDocument.Note(draft, title, body, isNew = document == null)
        following?.cancel()
        open = note
        saved[OPEN] = document?.id ?: NEW
        saved[HOME] = home
        following = viewModelScope.launch {
            launch { snapshotFlow { title.text to body.text }.debounce(SAVE_DELAY_MS).collect { draft.save() } }
            launch { draft.base.collect { base -> if (base != null && open === note) saved[OPEN] = base.id } }
            launch {
                draft.base.distinctUntilChangedBy { it?.id }
                    .flatMapLatest { base -> if (base == null) emptyFlow() else library.document(base.id, base.library) }
                    .collect { follow(note) }
            }
        }
    }

    /** Another device may have changed or deleted the open note. */
    private suspend fun follow(note: OpenDocument.Note) {
        when (val incoming = note.draft.incoming()) {
            null -> {}
            NoteDraft.Incoming.Gone -> if (open === note) {
                close()
                show(Message("This note was deleted on another device"))
            }
            is NoteDraft.Incoming.Changed -> {
                note.title.setTextAndPlaceCursorAtEnd(incoming.document.document.title)
                note.body.setTextAndPlaceCursorAtEnd(incoming.document.document.body)
                note.draft.shown(incoming.document)
            }
        }
    }

    /** Back to the list, once everything typed is saved. */
    fun leaveDocument(withoutSaving: Boolean = false) {
        val note = open as? OpenDocument.Note
        if (note == null || withoutSaving) return close()
        if (leaving) return
        leaving = true
        viewModelScope.launch {
            try {
                when (val left = note.draft.leave()) {
                    is NoteDraft.Left.Ok -> {
                        close()
                        left.deleted?.let(::offerUndo)
                    }
                    is NoteDraft.Left.Unsaved -> note.stuck = left.error
                }
            } finally {
                leaving = false
            }
        }
    }

    fun deleteNote(note: OpenDocument.Note) {
        if (leaving) return
        leaving = true
        viewModelScope.launch {
            try {
                when (val result = note.draft.delete()) {
                    is NoteDraft.Deleted.Ok -> {
                        close()
                        result.document?.let(::offerUndo)
                    }
                    is NoteDraft.Deleted.Failed -> show(Message("The note couldn't be deleted. Try again."))
                }
            } finally {
                leaving = false
            }
        }
    }

    private fun offerUndo(deleted: LibraryDocument) = show(Message("Note deleted", "Undo") {
        LibraryHub.saves.launch {
            if (library.restoreNote(deleted) is WriteResult.Failed) show(Message("The note couldn't be brought back"))
        }
    })

    private fun close() {
        following?.cancel()
        following = null
        open = null
        saved.remove<String>(OPEN)
        saved.remove<String>(HOME)
    }

    /**
     * Saves the open note before the app is stopped, when Android may end the process without another word. Waits, but
     * never for long: the save goes on by itself if a sync is holding the database.
     */
    fun saveNow() {
        val note = open as? OpenDocument.Note ?: return
        val save = LibraryHub.saves.launch { note.draft.save() }
        runBlocking(Dispatchers.Default) { withTimeoutOrNull(MAX_WAIT_MS) { save.join() } }
        note.draft.base.value?.let { saved[OPEN] = it.id }
    }

    override fun onCleared() {
        val note = open as? OpenDocument.Note ?: return
        LibraryHub.saves.launch { note.draft.save() }
    }

    private companion object {
        const val TAB = "tab"
        const val OPEN = "open"
        const val HOME = "home"
        const val NEW = ""
        const val SAVE_DELAY_MS = 500L
        const val MAX_WAIT_MS = 1_500L
    }
}
