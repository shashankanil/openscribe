package org.opensource.openscribe.sync

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Whole syncs against [FakeCloud]. [SqliteSyncEngineTest] runs the same tests on the real database. */
open class SyncEngineTest {
    protected open fun createStore(): LibraryStore = MemoryLibrary()

    private val cloud = FakeCloud()
    private val ann = "ann@example.com"
    private val sessions = FakeSessions(Session(Account(ann, "Ann"), "osk_test"))
    private lateinit var store: LibraryStore
    private lateinit var library: Library
    private var time = 10_000L

    @Before fun setUp() {
        store = createStore()
        store.activate(ann)
        store.setUploads(ann, true)
        library = Library(store, { "Pixel" }, now = { ++time })
    }

    @After fun tearDown() = cloud.server.close()

    private fun engine(on: LibraryStore = store, batchBytes: Int = 4_000_000) =
        SyncEngine(on, cloud.api(), sessions, { "Pixel" }, now = { ++time }, maxBatchBytes = batchBytes)

    private fun sync(engine: SyncEngine = engine()) = runBlocking { engine.sync() }
    private fun local(id: String) = store.get(ann, id)
    private fun notes() = store.recent(ann, null, 100, 0)
    private fun saved(result: WriteResult) = (result as WriteResult.Saved).document
    private fun edit(id: String, body: String) = runBlocking { saved(library.editNote(library.get(id)!!, body = body)) }
    private fun synced(id: String, body: String): Document = note(id, body).also { cloud.write(it); assertDone(sync()) }
    private fun assertDone(result: SyncResult) = assertTrue("$result", result is SyncResult.Done)
    /** Both sides hold the same documents and nothing is waiting. */
    private fun assertSettled() {
        assertEquals(PendingUploads(), store.pending(ann))
        assertEquals(cloud.live().associate { it.getString("id") to it.getString("body") }, notes().associate { it.id to local(it.id)!!.document.body })
        val before = cloud.uploads.size
        assertEquals(SyncResult.Done(), sync())
        assertEquals("nothing more to upload", before, cloud.uploads.size)
    }

    // The table

    @Test fun serverChangedAndLocalAbsentOrUnchanged() {
        synced("a", "one")
        assertEquals("one", local("a")!!.document.body)
        cloud.write(note("a", "two"))
        assertEquals(SyncResult.Done(downloaded = 1), sync())
        assertEquals("two", local("a")!!.document.body)
        assertSettled()
    }

    @Test fun onlyLocalChangedIsUploadedWithItsBaseRev() {
        synced("a", "one")
        edit("a", "mine")
        val created = runBlocking { saved(library.createNote("New", "text", listOf("tag"))) }
        assertEquals(SyncResult.Done(uploaded = 2), sync())
        assertEquals(listOf(1L, 0L), cloud.uploads.map { it.getLong("baseRev") })
        assertEquals("tag", cloud.documents[created.id]!!.getJSONArray("tags").getString(0))
        assertSettled()
    }

    @Test fun bothChangedToTheSameContentOnlyRecordsTheRev() {
        synced("a", "one")
        edit("a", "same")
        val rev = cloud.write(note("a", "same"))
        sync()
        assertEquals(rev, local("a")!!.rev)
        assertTrue(cloud.uploads.isEmpty())
        assertSettled()
    }

    @Test fun bothChangedDifferentlyKeepsBoth() {
        synced("a", "one")
        edit("a", "mine")
        cloud.write(note("a", "theirs"))
        assertEquals(SyncResult.Done(downloaded = 1, uploaded = 1, copies = 1), sync())
        assertEquals("theirs", local("a")!!.document.body)
        val copy = notes().single { it.id != "a" }
        assertEquals("T (copy from Pixel)", copy.title)
        assertEquals("mine", local(copy.id)!!.document.body)
        assertSettled()
    }

    @Test fun serverDeletedAndLocalUnchangedDeletesHere() {
        synced("a", "one")
        cloud.write(note("a", ""), deleted = true)
        sync()
        assertNull(local("a"))
        assertSettled()
    }

    @Test fun serverDeletedAndLocalChangedKeepsTheTextAsANewNote() {
        synced("a", "one")
        edit("a", "mine")
        cloud.write(note("a", ""), deleted = true)
        sync()
        assertNull(local("a"))
        assertEquals("mine", local(notes().single().id)!!.document.body)
        assertEquals("T", notes().single().title)
        assertSettled()
    }

    @Test fun onlyLocalDeletedUploadsATombstoneWithoutContent() {
        synced("a", "one")
        assertNull(runBlocking { library.deleteNote("a") })
        assertNull(runBlocking { library.get("a") })
        assertNotNull("kept until the server knows", local("a"))
        sync()
        val sent = cloud.uploads.single()
        assertTrue(sent.getBoolean("deleted"))
        assertEquals(1L, sent.getLong("baseRev"))
        assertEquals("", sent.getString("title") + sent.getString("body"))
        assertNull(local("a"))
        assertSettled()
    }

    @Test fun anEditElsewhereBringsADeletedNoteBack() {
        synced("a", "one")
        runBlocking { library.deleteNote("a") }
        cloud.write(note("a", "edited on the Mac"))
        sync()
        assertEquals("edited on the Mac", local("a")!!.document.body)
        assertSettled()
    }

    // Interruptions

    @Test fun pagesAreAppliedOneByOneAndResumeWhereTheyStopped() {
        cloud.pageSize = 2
        (1..5).forEach { cloud.write(note("n$it", "$it")) }
        var pages = 0
        cloud.before = { if (it == "GET /api/v1/documents" && ++pages == 2) cloud.error(500) else null }
        assertEquals(SyncResult.Failed(CloudError.Server(500)), sync())
        assertEquals(2, notes().size)
        assertEquals(SyncPoint(2, "lib-1"), store.syncPoint(ann))
        assertEquals(SyncResult.Done(downloaded = 3), sync())
        assertEquals(5, notes().size)
        assertSettled()
    }

    @Test fun aCrashInsideAPageSavesNoneOfItAndNotTheCursor() {
        (1..3).forEach { cloud.write(note("n$it", "$it")) }
        val crashing = object : LibraryStore by store {
            override fun put(library: String, stored: StoredDocument) {
                if (stored.document.id == "n3") throw IllegalStateException("disk full")
                store.put(library, stored)
            }
        }
        assertEquals(SyncResult.Failed(CloudError.Storage), sync(engine(crashing)))
        assertTrue(notes().isEmpty())
        assertEquals(SyncPoint(), store.syncPoint(ann))
        assertDone(sync())
        assertEquals(3, notes().size)
    }

    @Test fun aLostUploadReplyDoesNotDuplicate() {
        synced("a", "one")
        edit("a", "mine")
        runBlocking { library.createNote("New", "text") }
        cloud.loseReply = { true }
        assertEquals(SyncResult.Failed(CloudError.Network), sync())
        cloud.loseReply = { false }
        assertEquals(2, store.pending(ann).waiting)
        val result = sync() as SyncResult.Done
        assertEquals(0, result.copies)
        assertEquals(2, notes().size)
        assertSettled()
    }

    @Test fun aLostReplyFollowedByAnotherEditOrADeletionIsNotAConflict() {
        synced("a", "one"); synced("b", "one")
        edit("a", "two"); edit("b", "two")
        val created = runBlocking { saved(library.createNote("New", "text")) }
        cloud.loseReply = { true }
        sync()
        cloud.loseReply = { false }
        edit("a", "three")
        runBlocking { library.deleteNote("b"); library.deleteNote(created.id) }
        assertEquals(0, (sync() as SyncResult.Done).copies)
        assertEquals(listOf("three"), cloud.live().map { it.getString("body") })
        assertSettled()
    }

    @Test fun undoingAnEditAfterALostReplyIsKept() {
        synced("a", "one"); synced("b", "one"); synced("c", "one")
        listOf("a", "b", "c").forEach { edit(it, "two") }
        cloud.loseReply = { true }
        assertEquals(SyncResult.Failed(CloudError.Network), sync())
        cloud.loseReply = { false }
        // Back to the text that was last synced, although the server has "two" by now.
        listOf("a", "b", "c").forEach { edit(it, "one") }
        runBlocking {
            library.deleteNote("b")
            library.get("c")!!.let { library.deleteNote("c"); library.restoreNote(it) }
        }
        val result = sync() as SyncResult.Done
        assertEquals("one", local("a")!!.document.body)
        assertEquals("nothing of ours is taken for somebody else's", 0, result.copies)
        assertEquals(mapOf("a" to "one", "c" to "one"), cloud.live().associate { it.getString("id") to it.getString("body") })
        assertSettled()
    }

    @Test fun aRefusedUploadIsNotRememberedAsSent() {
        synced("a", "one")
        runBlocking { library.editNote(library.get("a")!!, title = "INVALID") }
        sync()
        assertTrue(local("a")!!.rejected)
        assertNull(local("a")!!.sentHash)
    }

    @Test fun aConflictReplyDownloadsAgainAndAppliesTheTable() {
        synced("a", "one")
        edit("a", "mine")
        var raced = false
        // The Mac writes between our download and our upload.
        cloud.before = { if (it.startsWith("POST") && !raced) { raced = true; cloud.write(note("a", "theirs")) }; null }
        assertEquals(1, (sync() as SyncResult.Done).copies)
        assertEquals(setOf("mine", "theirs"), cloud.live().map { it.getString("body") }.toSet())
        assertSettled()
    }

    @Test fun conflictsThatNeverSettleStopAndCanBeRetried() {
        synced("a", "one")
        edit("a", "mine")
        cloud.alwaysConflict = true
        assertEquals(SyncResult.Failed(CloudError.StillConflicting), sync())
        cloud.alwaysConflict = false
        assertDone(sync())
        assertTrue("the text is still there", notes().any { local(it.id)!!.document.body == "mine" })
        assertSettled()
    }

    @Test fun editsAndDeletionsDuringAnUploadAreKept() {
        synced("a", "one"); synced("b", "one")
        edit("a", "two"); edit("b", "two")
        var done = false
        cloud.before = { if (it.startsWith("POST") && !done) { done = true; edit("a", "three"); runBlocking { library.deleteNote("b") } }; null }
        assertDone(sync())
        assertEquals("three", local("a")!!.document.body)
        assertTrue(local("a")!!.dirty)
        assertDone(sync())
        assertEquals(listOf("three"), cloud.live().map { it.getString("body") })
        assertSettled()
    }

    @Test fun syncsRunOneAtATime() {
        var running = 0
        var most = 0
        cloud.before = { null }
        val counting = object : LibraryStore by store {
            override fun syncPoint(library: String): SyncPoint { synchronized(this) { running++; most = maxOf(most, running) }; Thread.sleep(20); return store.syncPoint(library) }
            override fun setLastSyncedAt(library: String, at: Long) { synchronized(this) { running-- }; store.setLastSyncedAt(library, at) }
        }
        val engine = engine(counting)
        runBlocking { List(4) { async { engine.sync() } }.awaitAll() }
        assertEquals(1, most)
    }

    // The cloud library starting over

    @Test fun aNewCloudLibraryStartsAgainAndDeletesNothing() {
        cloud.write(Document("m", Document.MEETING, "Standup", 1, 1, "", transcript = "words"))
        synced("a", "one"); synced("b", "one"); synced("c", "one"); synced("gone", "one")
        edit("b", "mine")
        runBlocking { library.deleteNote("gone") }
        cloud.startOver("lib-2")
        // Another device has uploaded `c` with an edit already; its rev is below our old cursor.
        cloud.write(note("c", "newer"))
        assertDone(sync())

        assertEquals("lib-2", store.syncPoint(ann).cloudLibrary)
        assertEquals("newer", local("c")!!.document.body)
        assertEquals("the meeting stays, and isn't uploaded", 0L, local("m")!!.rev)
        // Which of the two is newer can't be known, since the revisions began again.
        assertEquals(listOf("mine", "newer", "one", "one"), cloud.live().map { it.getString("body") }.sorted())
        assertTrue("uploaded as created here", cloud.uploads.all { it.getLong("baseRev") == 0L })
        assertEquals("mine", cloud.documents["b"]!!.getString("body"))
        assertEquals(5, notes().size)
        assertTrue(notes().map { it.id }.containsAll(listOf("m", "a", "b", "c")))
        assertEquals(PendingUploads(), store.pending(ann))
    }

    @Test fun anOlderVersionInARestartedLibraryNeverReplacesOurs() {
        synced("a", "one"); synced("same", "one"); synced("gone", "one")
        listOf("a", "same", "gone").forEach { cloud.write(note(it, "two")) }
        cloud.write(Document("m", Document.MEETING, "Standup", 1, 1, "", transcript = "words"))
        assertDone(sync())
        runBlocking { library.deleteNote("gone") }
        // Cloud data is deleted, and a computer that was offline uploads what it had.
        cloud.startOver("lib-2")
        cloud.write(note("a", "one")); cloud.write(note("same", "two")); cloud.write(note("gone", "two"))
        cloud.write(Document("m", Document.MEETING, "Standup", 1, 1, "", transcript = "older words"))
        assertEquals(1, (sync() as SyncResult.Done).copies)
        assertEquals("one", local("a")!!.document.body)
        assertEquals(listOf("one", "two", "two"), cloud.live().filter { it.getString("kind") == "note" }.map { it.getString("body") }.sorted())
        assertNull("the deletion stands", local("gone"))
        assertEquals("a meeting can't have changed here", 1, store.recent(ann, Document.MEETING, 10, 0).size)
        assertEquals(PendingUploads(), store.pending(ann))
        assertEquals(SyncResult.Done(), sync())
    }

    @Test fun theFirstPageOfANewLibraryIsDiscardedEvenIfItHasDocuments() {
        (1..3).forEach { synced("n$it", "$it") }
        store.setUploads(ann, false)
        cloud.startOver("lib-2")
        // Past our cursor of 3: applying this page would skip everything before it.
        (1..5).forEach { cloud.write(note("x$it", "$it")) }
        assertEquals(SyncResult.Done(downloaded = 5), sync())
        assertEquals(8, notes().size)
        assertEquals(SyncPoint(5, "lib-2"), store.syncPoint(ann))
        assertTrue(cloud.uploads.isEmpty())
    }

    @Test fun aCloudThatKeepsStartingOverFailsInsteadOfLooping() {
        synced("a", "one")
        var n = 0
        cloud.before = { if (it.startsWith("GET")) cloud.library = "lib-${++n + 10}"; null }
        assertEquals(SyncResult.Failed(CloudError.BadReply), sync())
        assertEquals("one", local("a")!!.document.body)
    }

    // Limits and odd documents

    @Test fun meetingsAndUnknownKindsAreStoredButNeverUploaded() {
        cloud.write(Document("m", Document.MEETING, "Standup", 1, 1, "", "## Summary", "[00:01] Hi", listOf("Ship it"), 60.0))
        cloud.write(note("x", "?").copy(kind = "canvas"))
        sync()
        assertEquals(listOf("m"), notes().map { it.id })
        assertEquals("canvas", local("x")!!.document.kind)
        assertEquals(WriteError.READ_ONLY, runBlocking { library.deleteNote("m") })
        assertEquals(WriteResult.Failed(WriteError.READ_ONLY), runBlocking { library.editNote(local("m")!!.document, body = "x") })
        sync()
        assertTrue(cloud.uploads.isEmpty())
    }

    @Test fun nothingIsUploadedUntilItIsTurnedOn() {
        store.setUploads(ann, false)
        val created = runBlocking { saved(library.createNote("New", "text")) }
        cloud.write(note("a", "one"))
        assertEquals(SyncResult.Done(downloaded = 1), sync())
        assertTrue(cloud.uploads.isEmpty())
        assertEquals(1, store.pending(ann).waiting)
        store.setUploads(ann, true)
        sync()
        assertNotNull(cloud.documents[created.id])
    }

    @Test fun anInvalidDocumentIsNotSentAgainUntilItChanges() {
        val bad = runBlocking { saved(library.createNote("INVALID", "x")) }
        runBlocking { library.createNote("Fine", "y") }
        assertEquals(1, (sync() as SyncResult.Done).uploaded)
        assertEquals(PendingUploads(1, 1), store.pending(ann))
        sync()
        assertEquals(2, cloud.uploads.size)
        runBlocking { library.editNote(bad, title = "Better") }
        sync()
        assertSettled()
    }

    @Test fun uploadsAreSplitIntoBatches() {
        runBlocking { repeat(5) { library.createNote("n$it", "x".repeat(400)) } }
        assertEquals(5, (sync(engine(batchBytes = 1_500)) as SyncResult.Done).uploaded)
        assertTrue(cloud.requests.count { it.startsWith("POST") } >= 3)
        assertSettled()
    }

    @Test fun aBatchTheServerFindsTooLargeIsHalved() {
        runBlocking { repeat(4) { library.createNote("n$it", "x") } }
        var refusals = 0
        cloud.before = { if (it.startsWith("POST") && refusals++ < 2) cloud.error(413) else null }
        assertEquals(4, (sync() as SyncResult.Done).uploaded)
        assertSettled()
    }

    @Test fun aBadPageStopsBeforeTheCursorMoves() {
        val pages = listOf(
            """{"documents":[{"title":"no id"}],"cursor":4,"hasMore":false}""", """{"documents":[],"cursor":0,"hasMore":true}""",
            """{"documents":[]}""", "<html>",
        )
        pages.forEach { body ->
            cloud.before = { MockResponse(body = body) }
            assertEquals(body, SyncResult.Failed(CloudError.BadReply), sync())
            assertEquals(SyncPoint(), store.syncPoint(ann))
        }
        cloud.before = { MockResponse.Builder().code(429).addHeader("Retry-After", "7").build() }
        assertEquals(SyncResult.Failed(CloudError.Busy(7_000)), sync())
    }

    // Accounts

    @Test fun a401SignsOutAndKeepsTheLibrary() {
        synced("a", "one")
        cloud.token = "osk_other"
        val engine = engine()
        assertEquals(SyncResult.Failed(CloudError.Unauthorized), sync(engine))
        assertEquals("osk_test", sessions.refused.single().token)
        assertEquals(1, notes().size)
        assertEquals(SyncResult.Failed(CloudError.SignedOut), sync(engine))
        assertFalse(engine.state.value.running)
        assertEquals(CloudError.SignedOut, engine.state.value.error)
    }

    @Test fun aTokenThatMayNotDownloadAsksForSignInWithoutSigningOut() {
        synced("a", "one")
        cloud.before = { cloud.error(403, "sign_in_again") }
        val engine = engine()
        assertEquals(SyncResult.Failed(CloudError.SignInAgain), sync(engine))
        assertEquals(CloudError.SignInAgain, engine.state.value.error)
        assertFalse(CloudError.SignInAgain.retryable)
        assertTrue(sessions.refused.isEmpty())
        assertNotNull(sessions.session)
        assertEquals(1, notes().size)
        cloud.before = { MockResponse(code = 403, body = "Forbidden") }
        assertEquals(SyncResult.Failed(CloudError.Server(403)), sync(engine))
    }

    @Test fun anotherAccountNeverSeesOrGetsTheFirstOnesNotes() {
        synced("a", "Ann's")
        runBlocking { library.createNote("Ann", "not uploaded yet") }

        val bobs = FakeCloud().apply { token = "osk_bob"; write(note("a", "Bob's note with the same id")) }
        sessions.session = Session(Account("Bob@Example.com", "Bob"), "osk_bob")
        store.activate("bob@example.com")
        assertFalse("the switch is off for a new account", store.uploads("bob@example.com"))
        store.setUploads("bob@example.com", true)
        assertDone(runBlocking { SyncEngine(store, bobs.api(), sessions, { "Pixel" }).sync() })
        assertTrue(bobs.uploads.isEmpty())
        assertEquals(1, store.recent("bob@example.com", null, 10, 0).size)
        bobs.server.close()

        assertEquals("Ann's library is as it was", 2, notes().size)
        assertEquals("Ann's", local("a")!!.document.body)
        sessions.session = Session(Account(ann, "Ann"), "osk_test")
        store.activate(ann)
        assertDone(sync())
        assertSettled()
    }

    @Test fun anEditorLeftOpenAcrossAnAccountSwitchStaysWithItsAccount() = runBlocking {
        synced("a", "Ann's private text"); synced("b", "Ann's other text")
        val open = library.get("a")!!
        val other = library.get("b")!!
        val bobs = FakeCloud().apply { token = "osk_bob" }
        sessions.session = Session(Account("bob@example.com", "Bob"), "osk_bob")
        store.activate("bob@example.com")
        store.setUploads("bob@example.com", true)
        assertTrue(library.editNote(open, body = "Ann's private text, edited") is WriteResult.Saved)
        library.restoreNote(other)
        assertDone(SyncEngine(store, bobs.api(), sessions, { "Pixel" }).sync())
        assertEquals(emptyList<String>(), store.recent("bob@example.com", null, 10, 0).map { it.preview })
        assertTrue("nothing reaches Bob's cloud", bobs.uploads.isEmpty())
        assertEquals("Ann's private text, edited", local("a")!!.document.body)
        bobs.server.close()
    }

    @Test fun aSyncStopsWhenItsAccountSignsOutAndStaysInItsOwnLibrary() {
        cloud.pageSize = 1
        cloud.write(note("a", "one")); cloud.write(note("b", "two"))
        runBlocking { library.createNote("Mine", "x") }
        cloud.before = { sessions.session = null; store.activate("bob@example.com"); null }
        assertEquals(SyncResult.Failed(CloudError.SignedOut), sync())
        assertEquals(listOf("GET /api/v1/documents"), cloud.requests)
        assertTrue(store.recent("bob@example.com", null, 10, 0).isEmpty())
        assertNull("a page that comes after signing out is left for the next sync", local("a"))
        assertEquals(SyncPoint(), store.syncPoint(ann))
    }

    @Test fun aSyncDoesNotWriteToALibraryThatMovedToItsAccountsId() {
        synced("a", "one")
        cloud.write(note("b", "two"))
        cloud.before = {
            // Someone signs in again during the download, and the account's id is now known.
            sessions.session = Session(Account(ann, "Ann", "42"), "osk_test")
            store.activate("id:42", formerly = ann)
            null
        }
        assertEquals(SyncResult.Failed(CloudError.SignedOut), sync())
        assertTrue("no second library", store.recent(ann, null, 10, 0).isEmpty())
        cloud.before = { null }
        assertDone(sync())
        assertEquals(setOf("a", "b"), store.recent("id:42", null, 10, 0).map { it.id }.toSet())
    }

    @Test fun anUndoneDeletionSurvivesEveryPointOfTheUpload() {
        fun undo(document: LibraryDocument) = runBlocking { saved(library.restoreNote(document)) }
        fun delete(id: String) = runBlocking { library.get(id)!!.also { assertNull(library.deleteNote(id)) } }

        synced("a", "before the upload")
        undo(delete("a"))
        assertDone(sync())
        assertSettled()

        val again = delete("a")
        cloud.before = { if (it.startsWith("POST")) undo(again); null }
        assertDone(sync())
        cloud.before = { null }
        assertDone(sync())
        assertSettled()
        assertEquals("during the upload", 1, cloud.live().size)

        val lost = delete("a")
        cloud.loseReply = { true }
        assertEquals(SyncResult.Failed(CloudError.Network), sync())
        cloud.loseReply = { false }
        undo(lost)
        assertDone(sync())
        assertSettled()
        assertEquals("after a lost reply", 1, cloud.live().size)

        val gone = delete(notes().single().id)
        assertDone(sync())
        assertTrue(cloud.live().isEmpty())
        undo(gone)
        assertDone(sync())
        assertSettled()
        assertEquals("after the upload", "before the upload", cloud.live().single().getString("body"))
    }

    @Test fun copiesAreReported() {
        var reported = 0
        val engine = SyncEngine(store, cloud.api(), sessions, { "Pixel" }, now = { ++time }, onCopies = { reported += it })
        synced("a", "one")
        edit("a", "from the phone")
        cloud.write(note("a", "from the Mac"))
        assertEquals(1, (sync(engine) as SyncResult.Done).copies)
        assertDone(sync(engine))
        assertEquals(1, reported)
    }

    @Test fun uploadsCarryTheDocumentShape() {
        runBlocking { library.createNote("New", "text") }
        sync()
        val keys = cloud.uploads.single().keys().asSequence()
        assertEquals(
            setOf("id", "kind", "title", "createdAt", "updatedAt", "deleted", "body", "summary", "transcript", "actionItems", "durationSeconds", "tags", "baseRev"),
            keys.toSet(),
        )
        assertEquals(JSONObject.NULL, cloud.uploads.single().get("summary"))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class SqliteSyncEngineTest : SyncEngineTest() {
    override fun createStore(): LibraryStore = SqliteLibrary(ApplicationProvider.getApplicationContext())
}
