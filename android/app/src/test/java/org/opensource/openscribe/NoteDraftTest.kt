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
import org.opensource.openscribe.sync.LibraryDocument
import org.opensource.openscribe.sync.LibraryStore
import org.opensource.openscribe.sync.MemoryLibrary
import org.opensource.openscribe.sync.StoredDocument
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.body
import org.opensource.openscribe.sync.note

class NoteDraftTest {
    private companion object { const val HOME = LibraryStore.LOCAL }

    private val store = MemoryLibrary()
    private var time = 0L
    private val library = Library(store, { "Pixel" }, now = { ++time })
    @Volatile private var fields = NoteDraft.Text("", "")

    private fun draft(opened: LibraryDocument? = null): NoteDraft {
        fields = NoteDraft.Text(opened?.document?.title.orEmpty(), opened?.body.orEmpty())
        return NoteDraft(library, opened, HOME) { fields }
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
        type(incoming.document.document.title, incoming.document.body)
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

    @Test fun typingGoesOnAfterASyncDeletedOrMovedTheNote() = runBlocking {
        val me = "ann@example.com"
        for (unsent in listOf(false, true)) {
            val cloud = org.opensource.openscribe.sync.FakeCloud()
            val store = MemoryLibrary().apply { activate(me); setUploads(me, true) }
            val library = Library(store, { "Pixel" }, now = { ++time })
            val session = org.opensource.openscribe.sync.Session(org.opensource.openscribe.sync.Account(me, "Ann"), "osk_test")
            val engine = org.opensource.openscribe.sync.SyncEngine(store, cloud.api(), org.opensource.openscribe.sync.FakeSessions(session), { "Pixel" })
            fun bodies() = store.recent(me, null, 100, 0).map { it.preview }
            cloud.write(note("n", "one"))
            engine.sync()
            val opened = library.get("n")!!
            type("T", "one")
            val draft = NoteDraft(library, opened, HOME) { fields }
            // With an edit that is saved but not uploaded, the sync moves the text to a new note. Without one, it deletes it.
            if (unsent) { type("T", "one, typed"); draft.save() }
            cloud.write(note("n", "one"), deleted = true)
            type(fields.title, fields.body + " more")
            engine.sync()
            assertNull("typing wins", draft.incoming())
            for (letter in "abcd") { type("T", fields.body + letter); assertNull(draft.save()); engine.sync() }
            assertEquals("one note with everything typed", 1, bodies().count { it == fields.body })
            assertEquals("and no copy for each save", if (unsent) 2 else 1, bodies().size)
            assertEquals(bodies().toSet(), cloud.live().map { it.getString("body") }.toSet())
            cloud.server.close()
        }
    }

    @Test fun aNoteBegunForOneAccountIsNeverSavedToAnother() = runBlocking {
        store.activate("id:1")
        val new = NoteDraft(library, null, "id:1") { fields }
        type("", "Ann's")
        store.activate("id:2")
        store.setUploads("id:2", true)
        assertNull(new.save())
        type("", "Ann's, longer")
        assertNull(new.save())
        assertNull("still there", new.incoming())
        val deleted = (new.delete() as NoteDraft.Deleted.Ok).document!!
        library.restoreNote(deleted)
        assertEquals(listOf("Ann's, longer"), store.recent("id:1", null, 10, 0).map { it.preview })
        assertTrue(store.recent("id:2", null, 10, 0).isEmpty() && store.toUpload("id:2").isEmpty())

        val lost = NoteDraft(library, null, "gone") { fields.copy(title = "x") }.also { type("", "typed") }
        fields = NoteDraft.Text("", "typed more")
        assertEquals(NoteDraft.Left.Unsaved(WriteError.NO_LIBRARY), lost.leave())
        assertEquals(WriteError.NO_LIBRARY, lost.problem.value)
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
