package org.opensource.openscribe.ui

import org.opensource.openscribe.sync.ActionItem
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.DocumentSummary
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.roundToInt

/** How documents turn into the words and rows on screen. Pure. */

/** What a meeting's Notes tab shows: the summary, then what the person typed themselves. */
fun meetingNotes(document: Document): List<Block> {
    val summary = Markdown.parse(document.summary.orEmpty())
        .let { blocks -> if ((blocks.firstOrNull() as? Block.Heading)?.text?.text.equals("Summary", true)) blocks.drop(1) else blocks }
    val typed = Markdown.parse(document.body)
    return when {
        typed.isEmpty() -> summary
        summary.isEmpty() -> typed
        else -> summary + Block.Heading(2, Inline("Your notes")) + typed
    }
}

/** One turn in a transcript. [time] and [speaker] are missing in text that isn't in the Mac's format. */
data class Passage(val time: String?, val speaker: String?, val text: String)

private val STAMP = Regex("^\\[(\\d{1,4}:\\d{2}(?::\\d{2})?)] ?(.*)$")

/** Reads the Mac's `[mm:ss] Speaker` transcript. A long turn becomes several rows, so the list scrolls smoothly. */
fun transcriptPassages(transcript: String): List<Passage> =
    transcript.replace("\r\n", "\n").split(Regex("\n{2,}")).filter { it.isNotBlank() }.flatMap { turn ->
        val stamp = STAMP.matchEntire(turn.substringBefore('\n').trim())
        val text = if (stamp == null) turn.trim() else turn.substringAfter('\n', "").trim()
        Markdown.pieces(text, 1_500).mapIndexed { i, part ->
            if (i > 0 || stamp == null) Passage(null, null, part)
            else Passage(stamp.groupValues[1], stamp.groupValues[2].trim().ifEmpty { null }, part)
        }
    }

/** "42 min" or "1 h 5 min", or null when there's nothing to say. */
fun durationLabel(seconds: Double): String? {
    if (seconds < 1) return null
    val minutes = (seconds / 60).roundToInt().coerceAtLeast(1)
    return if (minutes < 60) "$minutes min" else if (minutes % 60 == 0) "${minutes / 60} h" else "${minutes / 60} h ${minutes % 60} min"
}

/** A row's title and the line under it. A note without a title, such as a dictated one, is named by its first words. */
fun rowText(summary: DocumentSummary): Pair<String, String?> {
    val preview = Markdown.preview(summary.preview)
    val title = summary.title.replace(Regex("\\s+"), " ").trim()
    return when {
        title.isNotEmpty() -> title to preview.takeIf { it.isNotEmpty() && it != title }
        preview.isNotEmpty() -> preview to null
        else -> (if (summary.kind == Document.MEETING) "Untitled meeting" else "Untitled note") to null
    }
}

/** A list with a heading for each day. */
sealed interface LibraryRow {
    val key: String

    data class Day(val label: String, override val key: String) : LibraryRow
    data class Entry(val summary: DocumentSummary) : LibraryRow { override val key get() = "d:" + summary.id }
    data class Todo(val item: ActionItem, override val key: String) : LibraryRow
}

fun documentRows(documents: List<DocumentSummary>, zone: ZoneId, label: (LocalDate) -> String): List<LibraryRow> =
    rows(documents, zone, label, { it.createdAt }) { _, it -> LibraryRow.Entry(it) }

fun todoRows(items: List<ActionItem>, zone: ZoneId, label: (LocalDate) -> String): List<LibraryRow> =
    rows(items, zone, label, { it.meetingAt }) { i, it -> LibraryRow.Todo(it, "t:$i:${it.meetingId}") }

private fun <T> rows(list: List<T>, zone: ZoneId, label: (LocalDate) -> String, at: (T) -> Long, row: (Int, T) -> LibraryRow): List<LibraryRow> {
    var last: LocalDate? = null
    return buildList {
        list.forEachIndexed { i, entry ->
            val day = Instant.ofEpochMilli(at(entry)).atZone(zone).toLocalDate()
            if (day != last) add(LibraryRow.Day(label(day), "day:$day:$i"))
            last = day
            add(row(i, entry))
        }
    }
}

/** "Today", "Yesterday", or [format] for any other day. */
fun dayLabel(day: LocalDate, today: LocalDate, format: (LocalDate) -> String): String = when (day) {
    today -> "Today"
    today.minusDays(1) -> "Yesterday"
    else -> format(day)
}

/** Action items with every word of [query], as search does for documents. Blank matches all. */
fun matching(items: List<ActionItem>, query: String): List<ActionItem> {
    val words = org.opensource.openscribe.sync.LibraryStore.words(query)
    if (words.isEmpty()) return items
    return items.filter { item ->
        val text = " " + item.text + " " + item.meetingTitle
        words.all { word -> Regex("(?iu)[^\\p{L}\\p{N}]" + Regex.escape(word)).containsMatchIn(text) }
    }
}
