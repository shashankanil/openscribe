package org.opensource.openscribe

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.Library
import org.opensource.openscribe.sync.LibraryStore
import org.opensource.openscribe.sync.MemoryLibrary
import org.opensource.openscribe.sync.StoredDocument
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.note

class NoteDraftTest {
    private val store = MemoryLibrary()
    private var time = 0L
    private val library = Library(store, { "Pixel" }, now = { ++time })
    @Volatile private var fields = NoteDraft.Text("", "")

    private fun draft(opened: Document? = null): NoteDraft {
        fields = NoteDraft.Text(opened?.title.orEmpty(), opened?.body.orEmpty())
        return NoteDraft(library, opened) { fields }
    }
    private fun type(title: String, body: String) { fields = NoteDraft.Text(title, body) }
    private fun all() = store.recent(LibraryStore.LOCAL, null, 100, 0).map { store.get(LibraryStore.LOCAL, it.id)!!.document }
    private fun fromMac(document: Document) = store.put(LibraryStore.LOCAL, StoredDocument(document, 9, document.contentHash))

    @Test fun aNewNoteIsCreatedOnceItHasText() = runBlocking {
        val draft = draft()
        assertNull(draft.save())
        assertNull(draft.base.value)
        type("", "a")
        assertNull(draft.save())
        type("Plan", "ab")
        (1..5).map { async { draft.save() } }.awaitAll()
        assertEquals(listOf("Plan" to "ab"), all().map { it.title to it.body })
        assertEquals(all().single().id, draft.base.value!!.id)
        val stored = all().single()
        draft.save()
        assertEquals("nothing typed, nothing written", stored, all().single())
        assertEquals(NoteDraft.Left.Ok(), draft.leave())
    }

    @Test fun leavingAnEmptyNewNoteLeavesNothing() = runBlocking {
        assertEquals(NoteDraft.Left.Ok(), draft().leave())
        assertTrue(all().isEmpty())
    }

    @Test fun typingOverAnotherDevicesVersionBecomesACopyThatIsEditedFurther() = runBlocking {
        fromMac(note("n", "one"))
        val draft = draft(library.get("n"))
        type("T", "one from the phone")
        fromMac(note("n", "one from the Mac"))
        assertNull("typing wins", draft.incoming())
        assertNull(draft.save())
        assertTrue(draft.copied.value)
        type("T", "one from the phone, longer")
        draft.save()
        assertEquals(setOf("one from the Mac", "one from the phone, longer"), all().map { it.body }.toSet())
    }

    @Test fun anotherDevicesVersionIsShownWhenNothingIsUnsaved() = runBlocking {
        fromMac(note("n", "one"))
        val draft = draft(library.get("n"))
        assertNull(draft.incoming())
        fromMac(note("n", "two"))
        val incoming = draft.incoming() as NoteDraft.Incoming.Changed
        type(incoming.document.title, incoming.document.body)
        draft.shown(incoming.document)
        type("T", "two and more")
        draft.save()
        assertFalse(draft.copied.value)
        assertEquals(listOf("two and more"), all().map { it.body })

        store.remove(LibraryStore.LOCAL, "n")
        assertEquals(NoteDraft.Incoming.Gone, draft.incoming())
        type("T", "still typing")
        assertNull(draft.incoming())
        draft.save()
        assertEquals("kept as a new note", listOf("still typing"), all().map { it.body })
    }

    @Test fun deletingKeepsWhatWasTypedForUndo() = runBlocking {
        fromMac(note("n", "one"))
        val draft = draft(library.get("n"))
        type("T", "one, not saved yet")
        val deleted = (draft.delete() as NoteDraft.Deleted.Ok).document!!
        assertTrue(all().isEmpty())
        assertNull("the closed note doesn't come back by itself", draft.save())
        assertNull(draft.incoming())
        assertTrue(all().isEmpty())
        library.restoreNote(deleted)
        assertEquals(listOf("n" to "one, not saved yet"), all().map { it.id to it.body })
    }

    @Test fun anEmptiedNoteIsDeletedOnlyWhenLeaving() = runBlocking {
        fromMac(note("n", "one"))
        val draft = draft(library.get("n"))
        type("", " ")
        assertNull(draft.save())
        assertEquals("one", all().single().body)
        val left = draft.leave() as NoteDraft.Left.Ok
        assertTrue(all().isEmpty())
        library.restoreNote(left.deleted!!)
        assertEquals("one", all().single().body)
    }

    @Test fun textThatCannotBeSavedIsReportedUntilItCan() = runBlocking {
        val draft = draft()
        type("", "x".repeat(600_001))
        assertEquals(WriteError.TOO_LONG, draft.save())
        assertEquals(WriteError.TOO_LONG, draft.problem.value)
        assertEquals(NoteDraft.Left.Unsaved(WriteError.TOO_LONG), draft.leave())
        type("", "x")
        assertEquals(NoteDraft.Left.Ok(), draft.leave())
        assertNull(draft.problem.value)
        assertEquals("x", all().single().body)
    }
}
