package org.opensource.openscribe.sync

import kotlinx.coroutines.flow.first

// Most tests only have one library, the one that is shown.

suspend fun Library.createNote(title: String, body: String, tags: List<String> = emptyList()) = createNote(active.first(), title, body, tags)
suspend fun Library.saveAsNote(text: String, title: String = "", at: Long = 1) = saveAsNote(active.first(), text, title, at)
suspend fun Library.editNote(base: Document, title: String = base.title, body: String = base.body, tags: List<String> = base.tags) =
    editNote(LibraryDocument(active.first(), base), title, body, tags)
suspend fun Library.deleteNote(id: String): WriteError? = deleteNote(LibraryDocument(active.first(), note(id, "")))
suspend fun Library.restoreNote(deleted: Document) = restoreNote(LibraryDocument(active.first(), deleted))

val LibraryDocument.body: String get() = document.body
