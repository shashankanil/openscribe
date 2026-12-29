package org.opensource.openscribe.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MergeTest {
    private val base = note("n", "one")
    private val edited = note("n", "two")
    private val theirs = note("n", "three")
    private fun synced(now: Document = base) = StoredDocument(now, rev = 5, syncedHash = base.contentHash)
    private val deletedHere = StoredDocument(note("n", "", ""), rev = 5, syncedHash = base.contentHash, deleted = true)
    private fun server(document: Document, rev: Long = 6, deleted: Boolean = false) = ServerDocument(document, deleted, rev)
    private val tombstone = server(note("n", "", ""), deleted = true)

    @Test fun everyServerChangedRowOfTheTable() {
        assertEquals(Merge.TAKE_SERVER, merge(null, server(theirs)))
        assertEquals(Merge.TAKE_SERVER, merge(synced(), server(theirs)))
        assertEquals(Merge.RECORD_REV, merge(synced(edited), server(edited)))
        assertEquals(Merge.KEEP_BOTH, merge(synced(edited), server(theirs)))
        assertEquals(Merge.DELETE_LOCAL, merge(synced(), tombstone))
        assertEquals(Merge.KEEP_AS_NEW, merge(synced(edited), tombstone))
    }

    @Test fun localChangesAreUploadedAndUnchangedOnesAreNot() {
        assertFalse(synced().dirty)
        assertTrue(synced(edited).dirty)
        assertTrue(deletedHere.dirty)
        assertTrue("created here", StoredDocument(base).dirty)
        val meeting = base.copy(kind = Document.MEETING)
        assertFalse("meetings are read-only", StoredDocument(meeting).dirty)
        assertFalse("unknown kinds too", StoredDocument(base.copy(kind = "canvas")).dirty)
        assertFalse("the server never had it", deletedHere.copy(rev = 0).dirty)
    }

    @Test fun whatTheTableLeavesOpen() {
        assertEquals("an edit elsewhere beats a deletion here", Merge.TAKE_SERVER, merge(deletedHere, server(theirs)))
        assertEquals("deleted on both sides", Merge.DELETE_LOCAL, merge(deletedHere, tombstone))
        assertEquals("never had it", Merge.NOTHING, merge(null, tombstone))
        assertEquals("our own upload coming back", Merge.NOTHING, merge(synced(edited), server(theirs, rev = 5)))
        assertEquals("nothing new on the server", Merge.RECORD_REV, merge(synced(edited), server(base)))
        assertEquals("nothing new on the server", Merge.RECORD_REV, merge(deletedHere, server(base)))
        // Sent "two", the reply was lost, and then it was edited again, changed back or deleted.
        assertEquals(Merge.RECORD_REV, merge(synced().copy(sentHash = edited.contentHash), server(edited)))
        assertEquals(Merge.RECORD_REV, merge(synced(note("n", "four")).copy(sentHash = edited.contentHash), server(edited)))
        assertEquals(Merge.RECORD_REV, merge(deletedHere.copy(sentHash = edited.contentHash), server(edited)))
    }

    @Test fun theHashCoversContentAndNotTimes() {
        assertEquals(base.contentHash, base.copy(id = "x", createdAt = 9, updatedAt = 9).contentHash)
        assertEquals("null and empty are the same", base.contentHash, base.copy(summary = "", transcript = "").contentHash)
        val variants = listOf(
            base, base.copy(title = "x"), base.copy(body = "x"), base.copy(summary = "x"), base.copy(transcript = "x"),
            base.copy(actionItems = listOf("x")), base.copy(tags = listOf("x")), base.copy(durationSeconds = 1.0),
            base.copy(kind = "meeting"), base.copy(title = "To", body = "ne"), base.copy(actionItems = listOf("a", "b")), base.copy(actionItems = listOf("ab")),
        )
        assertEquals(variants.size, variants.map { it.contentHash }.toSet().size)
        // Stored on phones: changing the format would make every document look edited.
        assertNotEquals("", base.contentHash)
        assertEquals(64, base.contentHash.length)
    }

    @Test fun copyTitlesFitTheServer() {
        assertEquals("Plan (copy from Pixel)", copyTitle("Plan", "Pixel"))
        assertEquals("(copy from Pixel)", copyTitle("", "Pixel"))
        val long = copyTitle("😀".repeat(1_000), "Pixel")
        assertTrue(long.length <= NoteLimits.TITLE)
        assertTrue(long.endsWith("😀 (copy from Pixel)"))
    }

    @Test fun nothingWrittenShowsInToString() {
        val stored = StoredDocument(note("n", "private words", "secret title"))
        assertFalse(listOf(stored, server(stored.document)).joinToString().let { "private" in it || "secret" in it })
    }
}
