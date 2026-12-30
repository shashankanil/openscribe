package org.opensource.openscribe.sync

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What [Library] and every [LibraryStore] promise. [SqliteLibraryTest] runs the same tests on the real database. */
open class LibraryTest {
    protected open fun createStore(): LibraryStore = MemoryLibrary()

    private val store by lazy { createStore() }
    private var time = 10_000L
    private var edits = 0
    private val library by lazy { Library(store, { "Pixel" }, now = { ++time }, onEdited = { edits++ }) }
    private fun saved(result: WriteResult) = result as WriteResult.Saved
    private fun meeting(id: String, at: Long, vararg items: String) =
        Document(id, Document.MEETING, "Meeting $id", at, at, "", "Decided on Zürich", "[00:01] a long transcript", items.toList(), 60.0)

    @Test fun createEditDeleteWithoutAnAccount() = runBlocking {
        val created = saved(library.createNote("Groceries", "milk")).document
        val edited = saved(library.editNote(created, body = "milk, eggs")).document
        assertEquals(created.id, edited.id)
        assertEquals("milk, eggs", library.document(created.id).first()!!.body)
        assertEquals(listOf("milk, eggs"), library.recent().first().map { it.preview })
        assertEquals(created.createdAt, edited.createdAt)
        assertEquals(PendingUploads(1), library.pending.first())
        assertNull(library.deleteNote(created.id))
        assertNull("never sent, so nothing is left", store.get(LibraryStore.LOCAL, created.id))
        assertEquals(WriteError.NOT_FOUND, library.deleteNote(created.id))
        assertEquals(WriteResult.Failed(WriteError.NOT_FOUND), library.editNote(edited))
        assertEquals(3, edits)
    }

    @Test fun anEditOfAnOutdatedVersionKeepsBothTexts() = runBlocking {
        val opened = saved(library.createNote("Plan", "one")).document
        // A sync brings a newer version while the editor is open.
        val newer = opened.copy(body = "from the Mac")
        store.put(LibraryStore.LOCAL, StoredDocument(newer, 4, newer.contentHash))
        val copy = saved(library.editNote(opened, body = "from the phone"))
        assertTrue(copy.keptAsCopy)
        assertEquals("Plan (copy from Pixel)", copy.document.title)
        assertEquals("from the Mac", library.get(opened.id)!!.body)
        assertEquals("nothing typed, nothing copied", newer, saved(library.editNote(opened)).document)

        store.remove(LibraryStore.LOCAL, opened.id)
        val kept = saved(library.editNote(opened, body = "still typing"))
        assertTrue(kept.keptAsCopy)
        assertFalse(kept.document.id == opened.id)
        assertEquals("Plan", kept.document.title)
    }

    @Test fun aDeletedNoteComesBackAsItWas() = runBlocking {
        val local = saved(library.createNote("Plan", "one", listOf("work"))).document
        assertNull(library.deleteNote(local.id))
        val back = saved(library.restoreNote(local)).document
        assertEquals(local.contentHash, back.contentHash)
        assertEquals(local.createdAt, back.createdAt)
        assertEquals(1, store.recent(LibraryStore.LOCAL, null, 10, 0).size)

        store.put(LibraryStore.LOCAL, StoredDocument(note("s", "synced"), 4, note("s", "synced").contentHash))
        val synced = library.get("s")!!
        assertNull(library.deleteNote("s"))
        assertEquals("s", saved(library.restoreNote(synced)).document.id)
        assertEquals(4L, store.get(LibraryStore.LOCAL, "s")!!.rev)

        // The sync brought another device's version back before the person tapped Undo.
        val newer = note("s", "from the Mac")
        store.put(LibraryStore.LOCAL, StoredDocument(newer, 6, newer.contentHash))
        assertTrue(saved(library.restoreNote(synced)).keptAsCopy)
        assertEquals("from the Mac", library.get("s")!!.body)
    }

    @Test fun aLibraryMovesToItsAccountsId() {
        val old = "ann@example.com"
        store.activate(old)
        store.setUploads(old, true)
        store.saveSyncPoint(old, SyncPoint(7, "lib"))
        store.setLastSyncedAt(old, 5)
        store.put(old, StoredDocument(note("a", "synced"), 7, note("a", "synced").contentHash))
        store.put(old, StoredDocument(note("b", "not uploaded")))
        repeat(2) { store.activate("id:1", formerly = old) }
        assertEquals("id:1", store.active())
        assertEquals(setOf("a", "b"), store.recent("id:1", null, 10, 0).map { it.id }.toSet())
        assertEquals(7L, store.get("id:1", "a")!!.rev)
        assertEquals(listOf("b"), store.toUpload("id:1"))
        assertEquals(SyncPoint(7, "lib"), store.syncPoint("id:1"))
        assertEquals(5L, store.lastSyncedAt("id:1"))
        assertTrue(store.uploads("id:1"))
        assertTrue(store.recent(old, null, 10, 0).isEmpty())
        assertFalse(store.uploads(old))
        assertEquals("search moved too", listOf("b"), store.search("id:1", "uploaded", null, 10).map { it.id })
    }

    @Test fun twoLibrariesOfOneAccountBecomeOneWithoutLosingAnEdit() {
        val old = "ann@example.com"
        store.put("id:1", StoredDocument(note("a", "newer"), 9, note("a", "newer").contentHash))
        store.put("id:1", StoredDocument(note("b", "same"), 3, note("b", "same").contentHash))
        store.put(old, StoredDocument(note("a", "typed here"), 7, "earlier"))
        store.put(old, StoredDocument(note("b", "same"), 3, note("b", "same").contentHash))
        store.put(old, StoredDocument(note("c", "only there")))
        store.saveSyncPoint("id:1", SyncPoint(9, "lib"))
        store.saveSyncPoint(old, SyncPoint(7, "lib"))
        store.activate("id:1", formerly = old)
        assertEquals(listOf("newer", "only there", "same", "typed here"), store.recent("id:1", null, 10, 0).map { it.preview }.sorted())
        assertEquals("newer", store.get("id:1", "a")!!.document.body)
        assertEquals(SyncPoint(9, "lib"), store.syncPoint("id:1"))
        assertTrue(store.recent(old, null, 10, 0).isEmpty())
    }

    @Test fun whatWasBegunStaysWithItsAccount() = runBlocking {
        val early = saved(library.createNote("", "before signing in")).saved
        val home = library.active.first()
        assertEquals(LibraryStore.LOCAL, home)
        // Ann signs in, and her library gets its account's id. Then Bob does, with uploads on.
        store.activate("ann@example.com")
        val ann = library.get(early.id)!!
        store.activate("id:1", formerly = "ann@example.com")
        store.activate("id:2", formerly = "bob@example.com")
        store.setUploads("id:2", true)

        assertTrue(saved(library.createNote(home, "", "a draft from before signing in")).saved.library == "id:1")
        assertTrue(saved(library.saveAsNote("ann@example.com", "a recording")).saved.library == "id:1")
        assertFalse(saved(library.editNote(early, body = "edited")).keptAsCopy)
        assertEquals("edited", library.get(early.id, ann.library)!!.body)
        assertEquals("edited", library.document(early.id, LibraryStore.LOCAL).first()!!.body)
        val deleted = library.get(early.id, ann.library)!!
        assertNull(library.deleteNote(ann))
        assertNull(library.get(early.id, "id:1"))
        assertEquals("id:1", saved(library.restoreNote(deleted)).saved.library)

        assertTrue("nothing reaches Bob", store.recent("id:2", null, 10, 0).isEmpty() && store.toUpload("id:2").isEmpty())
        assertEquals(3, store.recent("id:1", null, 10, 0).size)
    }

    @Test fun textForALibraryThatIsGoneIsRefused() = runBlocking {
        store.activate("ann")
        val gone = LibraryDocument("carl", note("a", "one"))
        val before = edits
        assertEquals(WriteResult.Failed(WriteError.NO_LIBRARY), library.editNote(gone, body = "two"))
        assertEquals(WriteResult.Failed(WriteError.NO_LIBRARY), library.createNote("carl", "", "new"))
        assertEquals(WriteResult.Failed(WriteError.NO_LIBRARY), library.restoreNote(gone))
        assertEquals(WriteError.NO_LIBRARY, library.deleteNote(gone))
        assertNull(library.get("a", "carl"))
        assertEquals(before, edits)
        assertTrue(store.recent("ann", null, 10, 0).isEmpty() && store.recent("carl", null, 10, 0).isEmpty())
    }

    @Test fun refusedNotesAreMarkedInLists() = runBlocking {
        store.put(LibraryStore.LOCAL, StoredDocument(note("a", "milk"), rejected = true))
        store.put(LibraryStore.LOCAL, StoredDocument(note("b", "milk")))
        assertEquals(mapOf("a" to true, "b" to false), library.recent().first().associate { it.id to it.refused })
        assertEquals(mapOf("a" to true, "b" to false), library.search("milk").first().associate { it.id to it.refused })
        library.editNote(library.get("a")!!, body = "less milk")
        assertFalse(library.recent().first().any { it.refused })
    }

    @Test fun badTextIsRefusedWithAReason() = runBlocking {
        assertEquals(WriteResult.Failed(WriteError.EMPTY), library.createNote(" ", "\n"))
        assertEquals(WriteResult.Failed(WriteError.TOO_LONG), library.createNote("x".repeat(2_001), ""))
        assertEquals(WriteResult.Failed(WriteError.TOO_LONG), library.createNote("", "x".repeat(600_001)))
        assertEquals(WriteResult.Failed(WriteError.EMPTY), library.saveAsNote("  "))
        assertEquals(0, edits)
    }

    @Test fun aDictationOrClipBecomesANote() = runBlocking {
        val saved = saved(library.saveAsNote(" call the bank \n", at = 500)).document
        assertEquals(Document.NOTE to "call the bank", saved.kind to saved.body)
        assertEquals("" to 500L, saved.title to saved.createdAt)
    }

    @Test fun searchFindsEveryFieldAndOnlyWhatIsShown() {
        val me = "me"
        store.put(me, StoredDocument(note("n1", "Buy oat-milk and \"bread\"", "Groceries", 1)))
        store.put(me, StoredDocument(note("n2", "हिन्दी नोट", "x", 2).copy(tags = listOf("travel"))))
        store.put(me, StoredDocument(meeting("m", 3, "Email Priya")))
        store.put("other", StoredDocument(note("o", "milk")))
        fun find(query: String, kind: String? = null) = store.search(me, query, kind, 10).map { it.id }
        assertEquals(listOf("n1"), find("milk"))
        assertEquals(listOf("n1"), find("GROC bre"))
        assertEquals(listOf("n1"), find("oat-milk"))
        assertEquals(listOf("n2"), find("हिन्दी"))
        assertEquals(listOf("n2"), find("travel"))
        assertEquals(listOf("m"), find("priya"))
        assertEquals(listOf("m"), find("transcript", Document.MEETING))
        assertEquals(emptyList<String>(), find("transcript", Document.NOTE))
        assertEquals(emptyList<String>(), find("milk priya"))
        // Whatever is typed, it is words and never search syntax.
        listOf("", "  ", "\"", "*", "milk\"", "(milk", "milk OR", "NOT milk", "title:x", "-milk", "a NEAR/2 b", "'; DROP TABLE documents;--").forEach { find(it) }
        assertEquals(listOf("n1"), find("\"milk\"*"))

        store.put(me, StoredDocument(note("n1", "tea", "Groceries", 1)))
        assertEquals("the index follows edits", emptyList<String>(), find("milk"))
        assertEquals(listOf("n1"), find("tea"))
        store.put(me, store.get(me, "n1")!!.copy(deleted = true))
        store.remove(me, "m")
        assertEquals(emptyList<String>(), find("tea") + find("priya"))
    }

    @Test fun oddSearchesNeverThrow() {
        store.put("me", StoredDocument(note("a", "tea OR milk title:x हिन्दी में नोट don't stop 日本語 e\u0301te\u0301")))
        val odd = listOf(
            "\"", "*", "tea*", "tea OR", "NOT tea", "title:x", "NEAR/2 tea", "(tea", "-tea", "a\"b", "don't", "日本語", "é", "😀", "²", "\u0000", "tea\u0000x",
            "\uD83D", "𐐷", "ⅷ", "𞤀", "\uA7D0", "a^b", "^tea", "x".repeat(100_000), "ﷺ", "…", "\u0345", "\u0001\u007f\u0085",
        ) + (0x80..0x1FFFF step 97).filter(Character::isLetterOrDigit).map { String(Character.toChars(it)) }
        assertEquals(emptyList<String>(), odd.mapNotNull { q -> try { store.search("me", q, null, 5); null } catch (e: Exception) { "${q.take(20)}: ${e.javaClass.simpleName}" } })
        listOf("tea\u0000milk", "\u0000tea", "milk\u0007").forEach { assertEquals(it, 1, store.search("me", it, null, 5).size) }
    }

    @Test fun aDatabaseErrorIsNotACrash() = runBlocking {
        var broken = true
        val failing = object : LibraryStore by store {
            override fun recent(library: String, kind: String?, limit: Int, offset: Int) =
                if (broken) throw android.database.SQLException("disk I/O error") else store.recent(library, kind, limit, offset)
        }
        store.put(LibraryStore.LOCAL, StoredDocument(note("a", "x")))
        val library = Library(failing, { "Pixel" })
        val seen = java.util.concurrent.CopyOnWriteArrayList<Int>()
        val list = launch { library.recent().collect { seen += it.size } }
        withTimeout(5_000) { library.unreadable.first { it } }
        assertEquals("nothing yet, and no exception", emptyList<Int>(), seen)
        library.active.first()
        assertTrue("a read that works says nothing about the list", library.unreadable.value)
        broken = false
        library.changed()
        withTimeout(5_000) { library.unreadable.first { !it } }
        withTimeout(5_000) { while (seen.isEmpty()) kotlinx.coroutines.delay(10) }
        assertEquals(listOf(1), seen)
        // A failure on a screen that was left is no news.
        broken = true
        library.changed()
        withTimeout(5_000) { library.unreadable.first { it } }
        list.cancelAndJoin()
        withTimeout(5_000) { library.unreadable.first { !it } }
        Unit
    }

    @Test fun brokenCharactersAreStoredAsTheyAreReturned() = runBlocking {
        val first = saved(library.createNote("a\uD83D", "x\uD83Dy 😀", listOf("\uDC00t")))
        assertEquals("x\uFFFDy 😀", first.document.body)
        assertEquals(library.get(first.document.id)!!, first.saved)
        val second = saved(library.editNote(first.document, body = "x\uD83Dyz"))
        assertFalse("a copy of a note nobody else changed", second.keptAsCopy)
        assertEquals(library.get(first.document.id)!!, second.saved)
        // The same from the server.
        val sent = DocumentJson.parse(org.json.JSONObject().put("id", "s").put("rev", 1).put("body", "a\uDC00").put("transcript", "\uD83D"))!!.document
        store.put(LibraryStore.LOCAL, StoredDocument(sent, 1, sent.contentHash))
        assertFalse(store.get(LibraryStore.LOCAL, "s")!!.changedLocally)
    }

    @Test fun theWholeNoteHasToFitOnTheServer() = runBlocking {
        val tags = List(200) { "g".repeat(197) + it }
        assertEquals(WriteResult.Failed(WriteError.TOO_LONG), library.createNote("T".repeat(2_000), "x".repeat(600_000), tags))
        val fits = saved(library.createNote("T".repeat(2_000), "x".repeat(600_000))).document
        assertEquals(WriteResult.Failed(WriteError.TOO_LONG), library.editNote(fits, tags = tags))
        // A summary the phone can't edit counts too.
        val summary = note("s", "x").copy(summary = "s".repeat(600_000))
        store.put(LibraryStore.LOCAL, StoredDocument(summary, 1, summary.contentHash))
        assertEquals(WriteResult.Failed(WriteError.TOO_LONG), library.editNote(library.get("s")!!, body = "x".repeat(40_000)))
    }

    @Test fun listsAreNewestFirstAndByKind() {
        val me = "me"
        store.put(me, StoredDocument(note("old", "x", at = 1)))
        store.put(me, StoredDocument(meeting("m1", 2, "First", "Second")))
        store.put(me, StoredDocument(meeting("m2", 3)))
        store.put(me, StoredDocument(meeting("m3", 4, "Third")))
        store.put(me, StoredDocument(note("odd", "x", at = 5).copy(kind = "canvas")))
        assertEquals(listOf("m3", "m2", "m1", "old"), store.recent(me, null, 10, 0).map { it.id })
        assertEquals(listOf("m2"), store.recent(me, Document.MEETING, 1, 1).map { it.id })
        assertEquals("a summary stands in for an empty body", "Decided on Zürich", store.recent(me, null, 1, 0).single().preview)
        assertEquals(listOf("Third" to "m3", "First" to "m1", "Second" to "m1"), store.actionItems(me, 10).map { it.text to it.meetingId })
        assertEquals(2, store.actionItems(me, 2).size)
    }

    @Test fun everythingAboutADocumentIsStored() {
        val full = StoredDocument(
            Document("d", "note", "T😀", 1, 2, "b\u0000\n\"", null, "", listOf("a", "\"b\""), 1.5, listOf("t")),
            rev = 7, syncedHash = "s", sentHash = "h", deleted = false, rejected = true,
        )
        store.put("me", full)
        assertEquals(full, store.get("me", "d"))
        store.put("me", full.copy(deleted = true, rev = 8))
        assertEquals(full.copy(deleted = true, rev = 8), store.get("me", "d"))
        assertNull(store.get("other", "d"))
    }

    @Test fun aVeryLongMeetingCanBeRead() {
        val long = meeting("m", 1).copy(transcript = "नमस्ते word ".repeat(100_000))
        store.put("me", StoredDocument(long, 1, long.contentHash))
        assertEquals(long, store.get("me", "m")!!.document)
        assertEquals(1, store.recent("me", null, 10, 0).size)
        assertEquals(1, store.search("me", "word", null, 10).size)
    }

    @Test fun transactionsAreAllOrNothing() {
        store.setUploads("me", true)
        try {
            store.transaction {
                store.transaction { store.put("me", StoredDocument(note("a", "x"))) }
                store.saveSyncPoint("me", SyncPoint(9, "lib"))
                throw IllegalStateException()
            }
        } catch (_: IllegalStateException) {}
        assertNull(store.get("me", "a"))
        assertEquals(SyncPoint(), store.syncPoint("me"))
        assertTrue(store.uploads("me"))
    }

    @Test fun startingOverForgetsRevisionsAndNothingElse() {
        val a = note("a", "x")
        store.put("me", StoredDocument(a, 5, a.contentHash))
        store.put("me", StoredDocument(note("d", ""), 6, "h", "sent", deleted = true))
        meeting("m", 1).let { store.put("me", StoredDocument(it, 7, it.contentHash)) }
        store.put("other", StoredDocument(a, 5, a.contentHash))
        store.setUploads("me", true)
        store.saveSyncPoint("me", SyncPoint(7, "one"))
        store.startOver("me", "two")
        assertEquals(SyncPoint(0, "two"), store.syncPoint("me"))
        assertEquals(StoredDocument(a, 0), store.get("me", "a"))
        assertEquals(0L to true, store.get("me", "d")!!.let { it.rev to it.deleted })
        assertEquals(0L, store.get("me", "m")!!.rev)
        assertEquals(listOf("a"), store.toUpload("me"))
        assertTrue(store.uploads("me"))
        assertEquals(5L, store.get("other", "a")!!.rev)
    }

    @Test fun notesFromBeforeTheFirstSignInMoveIntoThatAccountOnly() = runBlocking {
        val id = saved(library.createNote("Early", "note")).document.id
        library.setUploads(true)
        store.activate("ann")
        library.changed()
        assertEquals(listOf(id), library.recent().first().map { it.id })
        assertTrue(library.uploads.first())
        assertEquals(1, library.search("early").first().size)

        // Signed out, the library is still Ann's, and so is a note written now.
        library.createNote("Later", "note")
        store.activate("bob")
        library.changed()
        assertEquals(emptyList<DocumentSummary>(), library.recent().first())
        assertFalse(library.uploads.first())
        store.activate("ann")
        library.changed()
        assertEquals(2, library.recent().first().size)
        assertTrue(library.uploads.first())
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class SqliteLibraryTest : LibraryTest() {
    override fun createStore(): LibraryStore = SqliteLibrary(ApplicationProvider.getApplicationContext())

    @Test fun theLibrarySurvivesARestart() {
        val first = SqliteLibrary(ApplicationProvider.getApplicationContext())
        first.activate("ann")
        first.put("ann", StoredDocument(note("a", "x"), 3, "h"))
        first.saveSyncPoint("ann", SyncPoint(3, "lib"))
        first.setLastSyncedAt("ann", 99)
        first.close()
        val second = createStore()
        assertEquals("ann", second.active())
        assertEquals(3L, second.get("ann", "a")!!.rev)
        assertEquals(SyncPoint(3, "lib"), second.syncPoint("ann"))
        assertEquals(99L, second.lastSyncedAt("ann"))
    }

    @Test fun aLibraryFromTheFirstVersionIsUpgraded() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        val first = SqliteLibrary(context)
        first.activate("ann")
        first.put("ann", StoredDocument(note("a", "x"), 3, "h"))
        first.close()
        // Version 1 is version 2 without this table.
        android.database.sqlite.SQLiteDatabase.openDatabase(context.getDatabasePath("library.db").path, null, 0).use {
            it.execSQL("DROP TABLE moved")
            it.version = 1
        }
        val second = createStore()
        assertEquals(3L, second.get("ann", "a")!!.rev)
        second.activate("id:1", formerly = "ann")
        assertEquals("id:1", second.resolve("ann"))
    }

    @Test fun anUpgradeWithoutAStepStops() {
        android.database.sqlite.SQLiteDatabase.create(null).use { db ->
            try {
                SqliteLibrary.upgrade(db, 1, SqliteLibrary.VERSION + 1)
                org.junit.Assert.fail("skipped a version")
            } catch (_: IllegalStateException) {}
        }
    }
}
