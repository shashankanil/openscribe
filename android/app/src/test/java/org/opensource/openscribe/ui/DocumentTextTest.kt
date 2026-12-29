package org.opensource.openscribe.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.opensource.openscribe.sync.ActionItem
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.DocumentSummary
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId

class DocumentTextTest {
    private val zone = ZoneId.of("Asia/Kolkata")
    private fun at(text: String) = LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli()
    private fun summary(id: String, title: String, preview: String, at: Long = 0, kind: String = Document.NOTE) = DocumentSummary(id, kind, title, at, at, 0.0, preview)

    @Test fun daysFollowTheClockOnTheWall() {
        val today = LocalDate.parse("2026-12-30")
        val rows = documentRows(
            listOf(
                summary("a", "", "", at("2026-12-30T00:01")), summary("b", "", "", at("2026-12-29T23:59")),
                summary("c", "", "", at("2026-12-29T00:00")), summary("d", "", "", at("2026-12-01T10:00")),
            ), zone,
        ) { dayLabel(it, today) { day -> day.toString() } }
        assertEquals(listOf("Today", "a", "Yesterday", "b", "c", "2026-12-01", "d"), rows.map { if (it is LibraryRow.Day) it.label else (it as LibraryRow.Entry).summary.id })
        assertEquals("keys are unique", rows.size, rows.map { it.key }.toSet().size)
    }

    @Test fun rowsHaveSomethingToReadWithoutATitle() {
        assertEquals("Plan" to "Two words", rowText(summary("a", " Plan\n", "**Two** words")))
        assertEquals("Lead with the numbers" to null, rowText(summary("a", "", "Lead with the numbers")))
        assertEquals("Plan" to null, rowText(summary("a", "Plan", "Plan")))
        assertEquals("Untitled note" to null, rowText(summary("a", " ", "\n")))
        assertEquals("Untitled meeting" to null, rowText(summary("a", "", "", kind = Document.MEETING)))
    }

    @Test fun durations() {
        assertEquals(listOf(null, "1 min", "42 min", "1 h", "1 h 5 min"), listOf(0.0, 20.0, 2_520.0, 3_600.0, 3_900.0).map(::durationLabel))
    }

    @Test fun meetingNotesStartWithTheSummaryItself() {
        fun notes(summary: String?, body: String) = meetingNotes(Document("m", Document.MEETING, "T", 0, 0, body, summary)).map { block ->
            when (block) { is Block.Heading -> "# " + block.text.text; is Block.Paragraph -> block.text.text; is Block.Item -> "- " + block.text.text; else -> "?" }
        }
        assertEquals(listOf("- One", "# Decisions", "- Two"), notes("## Summary\n\n- One\n\n## Decisions\n\n- Two", ""))
        assertEquals(listOf("- One", "# Your notes", "mine"), notes("## Summary\n\n- One", "mine"))
        assertEquals(listOf("mine"), notes(null, "mine"))
        assertTrue(notes(null, "").isEmpty())
    }

    @Test fun transcriptsAreReadTurnByTurn() {
        val passages = transcriptPassages("[00:05] Me\nHello there.\n\n[61:02] Priya: Q3\nHi.\nTwo lines.\n\nNo stamp here")
        assertEquals(
            listOf(Passage("00:05", "Me", "Hello there."), Passage("61:02", "Priya: Q3", "Hi.\nTwo lines."), Passage(null, null, "No stamp here")), passages,
        )
        assertTrue(transcriptPassages("").isEmpty())
        val long = transcriptPassages("[00:00] Me\n" + "Some words here. ".repeat(1_000))
        assertEquals("00:00", long.first().time)
        assertTrue(long.size > 5 && long.drop(1).all { it.time == null } && long.all { it.text.length <= 1_500 })
    }

    @Test fun actionItemsAreSearchedLikeDocuments() {
        val items = listOf(ActionItem("Send the invitations", "a", "Atlas", 0), ActionItem("Finish", "b", "Weekly", 0))
        assertEquals(items, matching(items, " "))
        assertEquals(listOf("a"), matching(items, "atl INV").map { it.meetingId })
        assertTrue(matching(items, "nvitations").isEmpty())
        assertNull(matching(items, "(").firstOrNull { it.meetingId == "x" })
    }
}
