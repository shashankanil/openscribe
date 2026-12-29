package org.opensource.openscribe.ui

/** One line or paragraph of a rendered document. A list shows one block per row, so long documents stay quick. */
sealed interface Block {
    data class Heading(val level: Int, val text: Inline) : Block
    data class Paragraph(val text: Inline) : Block
    /** [marker] is a number like "2.", or null for a bullet. [checked] is set for `- [ ]` items. [detail] is the smaller line below. */
    data class Item(val text: Inline, val depth: Int = 0, val marker: String? = null, val checked: Boolean? = null, val detail: Inline? = null) : Block
    data class Quote(val text: Inline) : Block
    data class Code(val text: String) : Block
    data object Rule : Block
}

/** Text without its markup, and where the styles go. */
data class Inline(val text: String, val spans: List<Span> = emptyList())

data class Span(val start: Int, val end: Int, val style: Style, val url: String? = null) {
    /** [MUTED] is for the transcript times the Mac adds to a summary, like `[12:30]`. */
    enum class Style { BOLD, ITALIC, CODE, STRIKE, LINK, MUTED }
}

/**
 * The Markdown the Mac uploads: headings, lists, links, emphasis, quotes and code. Everything else, HTML included, is
 * shown as the text it is. Only web and mail links can be opened. Pure, and safe to run on any text.
 */
object Markdown {
    /** Longer paragraphs are cut into several blocks, so no single row is slow to lay out. */
    private const val MAX_PARAGRAPH = 3_000
    private const val MAX_URL = 2_048
    private const val MAX_NESTING = 4

    private val HEADING = Regex("^ {0,3}(#{1,6})\\s+(.*?)\\s*#*\\s*$")
    private val ITEM = Regex("^(\\s*)(?:[-*+•]|(\\d{1,9}[.)]))\\s+(.*)$")
    private val CHECKBOX = Regex("^\\[([ xX])]\\s+(.*)$")
    private val TIMES = Regex("\\[\\d{1,4}:\\d{2}(?::\\d{2})?(?:, \\d{1,4}:\\d{2}(?::\\d{2})?)*]")

    fun parse(markdown: String): List<Block> {
        val blocks = mutableListOf<Block>()
        val paragraph = StringBuilder()
        val quote = StringBuilder()
        var code: StringBuilder? = null
        /** The list item that a following line without a marker belongs to. */
        var item: Block.Item? = null

        fun flush() {
            if (paragraph.isNotEmpty()) pieces(paragraph.toString(), MAX_PARAGRAPH).mapTo(blocks) { Block.Paragraph(inline(it)) }
            if (quote.isNotEmpty()) pieces(quote.toString(), MAX_PARAGRAPH).mapTo(blocks) { Block.Quote(inline(it)) }
            paragraph.clear()
            quote.clear()
            item = null
        }

        for (raw in markdown.lineSequence()) {
            val line = raw.trimEnd()
            val open = code
            if (open != null) {
                if (line.trimStart().startsWith("```")) {
                    pieces(open.toString().trimEnd('\n'), MAX_PARAGRAPH).mapTo(blocks) { Block.Code(it) }
                    code = null
                } else open.append(raw).append('\n')
                continue
            }
            if (line.isBlank()) { flush(); continue }
            if (line.trimStart().startsWith("```")) { flush(); code = StringBuilder(); continue }
            if (isRule(line)) { flush(); blocks += Block.Rule; continue }
            val heading = HEADING.matchEntire(line)
            if (heading != null) {
                flush()
                blocks += Block.Heading(heading.groupValues[1].length, inline(heading.groupValues[2].take(MAX_PARAGRAPH)))
                continue
            }
            if (line.trimStart().startsWith(">")) {
                if (paragraph.isNotEmpty() || item != null) flush()
                if (quote.isNotEmpty()) quote.append('\n')
                quote.append(line.trimStart().removePrefix(">").trimStart())
                continue
            }
            val listed = ITEM.matchEntire(line)
            if (listed != null) {
                flush()
                val (indent, number, rest) = listed.destructured
                val box = CHECKBOX.matchEntire(rest)
                val depth = (indent.sumOf { c -> if (c == '\t') 4L else 1L }.toInt() / 2).coerceAtMost(4)
                val parts = pieces(box?.groupValues?.get(2) ?: rest, MAX_PARAGRAPH)
                val added = Block.Item(
                    inline(parts.first()), depth, number.ifEmpty { null },
                    checked = box?.groupValues?.get(1)?.let { it != " " },
                )
                blocks += added
                item = added
                parts.drop(1).mapTo(blocks) { Block.Paragraph(inline(it)) }
                if (parts.size > 1) item = null
                continue
            }
            val current = item
            if (current != null) {
                // Text under an item belongs to it. Indented, it is a detail, such as who does it and by when.
                val detail = (listOfNotNull(current.detail?.text) + line.trim()).joinToString("\n")
                val updated = if (line[0].isWhitespace()) current.copy(detail = inline(detail.take(MAX_PARAGRAPH)))
                else current.copy(text = inline((current.text.text + " " + line).take(MAX_PARAGRAPH)))
                blocks[blocks.lastIndex] = updated
                item = updated
                continue
            }
            if (quote.isNotEmpty()) flush()
            // Line breaks stay: notes are typed by people who meant them.
            if (paragraph.isNotEmpty()) paragraph.append('\n')
            paragraph.append(line.trimStart())
        }
        flush()
        code?.let { rest -> if (rest.isNotBlank()) pieces(rest.toString().trimEnd('\n'), MAX_PARAGRAPH).mapTo(blocks) { Block.Code(it) } }
        return blocks
    }

    private fun isRule(line: String): Boolean {
        val marks = line.filterNot { it.isWhitespace() }
        return marks.length >= 3 && marks[0] in "-*_" && marks.all { it == marks[0] }
    }

    /** One plain line for a list row: the text without headings, markup or times. */
    fun preview(markdown: String): String {
        val blocks = parse(markdown)
        fun plain(text: Inline): String {
            val out = StringBuilder(text.text)
            text.spans.filter { it.style == Span.Style.MUTED }.sortedByDescending { it.start }.forEach { out.delete(it.start, it.end) }
            return out.toString().replace(Regex("\\s+"), " ").trim()
        }
        val lines = blocks.mapNotNull {
            when (it) {
                is Block.Paragraph -> plain(it.text)
                is Block.Item -> plain(it.text)
                is Block.Quote -> plain(it.text)
                is Block.Code -> it.text.replace(Regex("\\s+"), " ").trim()
                is Block.Heading, Block.Rule -> null
            }?.ifEmpty { null }
        }.ifEmpty { blocks.filterIsInstance<Block.Heading>().map { plain(it.text) } }
        return lines.reduceOrNull { all, next -> if (all.last().isLetterOrDigit()) "$all. $next" else "$all $next" }.orEmpty()
    }

    /** Cuts [text] into parts of at most [max], at a line, a sentence or a space if there is one nearby. */
    fun pieces(text: String, max: Int): List<String> {
        if (text.length <= max) return listOf(text)
        val parts = mutableListOf<String>()
        var from = 0
        while (text.length - from > max) {
            val window = text.substring(from, from + max)
            val half = max / 2
            var cut = window.lastIndexOf('\n').takeIf { it >= half }
                ?: window.lastIndexOf(". ").takeIf { it >= half }?.plus(1)
                ?: window.lastIndexOf(' ').takeIf { it >= half }
                ?: max
            if (cut == max && window.last().isHighSurrogate()) cut--
            parts += window.substring(0, cut).trim()
            from += cut
        }
        parts += text.substring(from).trim()
        return parts.filter { it.isNotEmpty() }
    }

    /** What a tap may open. Anything else, such as `javascript:` or another app's scheme, stays text. */
    fun isSafeUrl(url: String): Boolean =
        url.length <= MAX_URL && url.none { it.isWhitespace() || it.isISOControl() } &&
            (url.startsWith("https://", true) || url.startsWith("http://", true) || url.startsWith("mailto:", true)) &&
            url.substringAfter(':').trim('/').isNotEmpty()

    fun inline(source: String): Inline = InlineParser().also { it.read(source, 0) }.result()

    private class InlineParser {
        private val out = StringBuilder()
        private val spans = mutableListOf<Span>()

        fun result() = Inline(out.toString(), spans.sortedWith(compareBy({ it.start }, { -it.end })))

        private inline fun styled(style: Span.Style, url: String? = null, block: () -> Unit) {
            val start = out.length
            block()
            if (out.length > start) spans += Span(start, out.length, style, url)
        }

        fun read(s: String, nesting: Int) {
            /** Markers with no closing partner further on, so each is searched for once. */
            val unmatched = HashSet<String>()
            var i = 0
            while (i < s.length) {
                val next = if (nesting > MAX_NESTING) 0 else markup(s, i, nesting, unmatched)
                if (next > i) i = next else out.append(s[i++])
            }
        }

        /** Handles markup starting at [i] and returns where it ends, or 0 if there is none. */
        private fun markup(s: String, i: Int, nesting: Int, unmatched: MutableSet<String>): Int {
            when (s[i]) {
                '\\' -> if (i + 1 < s.length && s[i + 1] in "\\`*_{}[]()#+-.!~>|<") {
                    out.append(s[i + 1])
                    return i + 2
                }
                '`' -> {
                    val run = s.drop(i).takeWhile { it == '`' }
                    if (run in unmatched) return 0
                    val end = s.indexOf(run, i + run.length)
                    if (end <= i + run.length) { unmatched += run; return 0 }
                    styled(Span.Style.CODE) { out.append(s, i + run.length, end) }
                    return end + run.length
                }
                '*', '_', '~' -> {
                    val c = s[i]
                    val double = i + 1 < s.length && s[i + 1] == c
                    if (c == '~' && !double) return 0
                    val marker = if (double) "$c$c" else "$c"
                    val end = closing(s, i, marker, unmatched)
                    if (end < 0) {
                        // Not half of it either: the second character would be read as a marker of its own.
                        out.append(marker)
                        return i + marker.length
                    }
                    val style = if (c == '~') Span.Style.STRIKE else if (double) Span.Style.BOLD else Span.Style.ITALIC
                    styled(style) { read(s.substring(i + marker.length, end), nesting + 1) }
                    return end + marker.length
                }
                '!' -> if (i + 1 < s.length && s[i + 1] == '[') return link(s, i + 1, nesting) // An image: its description.
                '[' -> {
                    TIMES.matchAt(s, i)?.let { times ->
                        styled(Span.Style.MUTED) { out.append(times.value) }
                        return times.range.last + 1
                    }
                    return link(s, i, nesting)
                }
                '<' -> {
                    val end = s.indexOf('>', i + 1).takeIf { it in i + 2..i + MAX_URL } ?: return 0
                    val url = s.substring(i + 1, end)
                    if (!isSafeUrl(url)) return 0
                    styled(Span.Style.LINK, url) { out.append(url) }
                    return end + 1
                }
                'h', 'H' -> {
                    if (i > 0 && s[i - 1].isLetterOrDigit()) return 0
                    if (!s.startsWith("https://", i, true) && !s.startsWith("http://", i, true)) return 0
                    var end = i
                    while (end < s.length && !s[end].isWhitespace() && s[end] !in "<>\"`") end++
                    // The sentence's punctuation isn't part of the address.
                    while (end > i && (s[end - 1] in ".,;:!?'*_~" || s[end - 1] == ')' && s.substring(i, end).let { u -> u.count { it == ')' } > u.count { it == '(' } })) end--
                    val url = s.substring(i, end)
                    if (!isSafeUrl(url)) return 0
                    styled(Span.Style.LINK, url) { out.append(url) }
                    return end
                }
            }
            return 0
        }

        /** The closing [marker] for one at [open], or -1 if it's just a character. */
        private fun closing(s: String, open: Int, marker: String, unmatched: MutableSet<String>): Int {
            val c = marker[0]
            val from = open + marker.length
            if (marker in unmatched || from >= s.length || s[from].isWhitespace()) return -1
            // snake_case is a word.
            if (c == '_' && open > 0 && s[open - 1].isLetterOrDigit()) return -1
            var end = s.indexOf(marker, from + 1)
            while (end >= 0) {
                val after = end + marker.length
                val partOfDouble = marker.length == 1 && (s[end - 1] == c || after < s.length && s[after] == c)
                val insideWord = c == '_' && after < s.length && s[after].isLetterOrDigit()
                // In "**a *b***" the first of the three closes what is inside.
                if (marker.length == 2 && after < s.length && s[after] == c && s.getOrNull(after + 1) != c) end++
                if (!partOfDouble && !insideWord && !s[end - 1].isWhitespace()) return end
                end = s.indexOf(marker, end + 1)
            }
            unmatched += marker
            return -1
        }

        /** `[label](address)` with the bracket at [open]. */
        private fun link(s: String, open: Int, nesting: Int): Int {
            var depth = 0
            var close = open
            val limit = minOf(s.length, open + 1_000)
            while (close < limit) {
                if (s[close] == '[') depth++ else if (s[close] == ']' && --depth == 0) break
                close++
            }
            if (close >= limit || close + 1 >= s.length || s[close + 1] != '(') return 0
            var end = close + 2
            var parens = 1
            val stop = minOf(s.length, end + MAX_URL)
            while (end < stop) {
                if (s[end] == '(') parens++ else if (s[end] == ')' && --parens == 0) break
                end++
            }
            if (end >= stop) return 0
            val target = s.substring(close + 2, end).trim()
            // A title in quotes may follow the address.
            val url = target.substringBefore(" \"").trim().removeSurrounding("<", ">")
            val label = s.substring(open + 1, close)
            if (isSafeUrl(url)) styled(Span.Style.LINK, url) { read(label.ifBlank { url }, MAX_NESTING) }
            else {
                read(label, nesting + 1)
                if (url.isNotEmpty()) out.append(" (").append(url).append(')')
            }
            return end + 1
        }
    }
}
