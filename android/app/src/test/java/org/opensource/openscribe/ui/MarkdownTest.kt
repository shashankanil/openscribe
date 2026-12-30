package org.opensource.openscribe.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.opensource.openscribe.ui.Span.Style

class MarkdownTest {
    private fun text(markdown: String) = Markdown.inline(markdown).text
    private fun spans(markdown: String) = Markdown.inline(markdown).let { i -> i.spans.map { Triple(i.text.substring(it.start, it.end), it.style, it.url) } }

    @Test fun aMacSummaryBecomesHeadingsAndBullets() {
        val blocks = Markdown.parse("## Summary\n\n- Walked through onboarding [00:12, 03:04]\n\n## Decisions\n\nNone identified.\n\n## Action items\n\n- Send the invitations\n  Mira, Friday\n- Finish")
        assertEquals(
            listOf("Heading", "Item", "Heading", "Paragraph", "Heading", "Item", "Item"), blocks.map { it::class.simpleName },
        )
        val first = blocks[1] as Block.Item
        assertEquals("Walked through onboarding [00:12, 03:04]", first.text.text)
        assertEquals(Style.MUTED, first.text.spans.single().style)
        assertEquals("Mira, Friday", (blocks[5] as Block.Item).detail!!.text)
        assertEquals("Finish", (blocks[6] as Block.Item).text.text)
    }

    @Test fun listsKeepTheirNumbersDepthAndBoxes() {
        val items = Markdown.parse("1. one\n   * two\n- [ ] open\n- [x] done\n12) twelve\nand more").map { it as Block.Item }
        assertEquals(listOf("1.", null, null, null, "12)"), items.map { it.marker })
        assertEquals(listOf(0, 1, 0, 0, 0), items.map { it.depth })
        assertEquals(listOf(null, null, false, true, null), items.map { it.checked })
        assertEquals("twelve and more", items.last().text.text)
    }

    @Test fun paragraphsKeepTheirLineBreaks() {
        assertEquals(listOf("one\ntwo", "three"), Markdown.parse("one\r\ntwo\r\n\r\nthree").map { (it as Block.Paragraph).text.text })
    }

    @Test fun quotesCodeAndRules() {
        val blocks = Markdown.parse("> said\n> twice\n\n```kotlin\nval a = \"**\"\n\n- b\n```\n---\n* * *\n```\nopen")
        assertEquals(Block.Quote(Inline("said\ntwice")), blocks[0])
        assertEquals(Block.Code("val a = \"**\"\n\n- b"), blocks[1])
        assertEquals(listOf(Block.Rule, Block.Rule, Block.Code("open")), blocks.drop(2))
    }

    @Test fun emphasisIsStyledAndItsMarksAreGone() {
        assertEquals(listOf(Triple("bold", Style.BOLD, null), Triple("it", Style.ITALIC, null)), spans("a **bold** and *it*"))
        assertEquals("nested one", text("**nested *one***"))
        assertEquals(listOf(Triple("a*b", Style.CODE, null)), spans("`a*b`"))
        assertEquals(listOf(Triple("gone", Style.STRIKE, null)), spans("~~gone~~"))
        // Ordinary text that only looks like markup.
        listOf("snake_case_name", "2 * 3 * 4", "a ** b", "5 > 3 # not a heading", "~ about", "* ", "[x]", "a[1](", "`", "**", "_").forEach { assertEquals(it, text(it)) }
        assertEquals("*not*", text("\\*not\\*"))
    }

    @Test fun onlyWebAndMailLinksCanBeOpened() {
        assertEquals(listOf(Triple("the plan", Style.LINK, "https://a.example/x_(1)")), spans("see [the plan](https://a.example/x_(1) \"title\")."))
        assertEquals(listOf(Triple("https://a.example/b?c=d", Style.LINK, "https://a.example/b?c=d")), spans("(https://a.example/b?c=d)."))
        assertEquals(listOf(Triple("mailto:a@b.example", Style.LINK, "mailto:a@b.example")), spans("<mailto:a@b.example>"))
        assertEquals("a picture", text("![a picture](https://a.example/p.png)"))
        listOf("javascript:alert(1)", "intent://x#Intent;end", "openscribe://auth?code=1", "file:///data", "content://x", "tel:112", "https://", "data:text/html,x").forEach {
            assertFalse(it, Markdown.isSafeUrl(it))
            val inline = Markdown.inline("[tap]($it)")
            assertTrue(it, inline.spans.none { span -> span.style == Style.LINK })
            assertTrue(it, inline.text.startsWith("tap ("))
        }
    }

    @Test fun htmlIsJustText() {
        val html = "<script>alert(1)</script> <b>x</b> <img src=x onerror=y>"
        assertEquals(html, (Markdown.parse(html).single() as Block.Paragraph).text.text)
    }

    @Test fun spansAlwaysFitTheText() {
        val random = java.util.Random(7)
        val pieces = listOf("*", "**", "_", "`", "[", "]", "(", ")", "https://a.b", "~~", "\\", "word", " ", "\n", "- ", "# ", "> ", "!", "<", ">", "[01:02]", "😀", "```")
        repeat(3_000) {
            val source = (0..random.nextInt(25)).joinToString("") { pieces[random.nextInt(pieces.size)] }
            Markdown.preview(source)
            val inline = Markdown.inline(source)
            inline.spans.forEach { assertTrue(source, it.start >= 0 && it.start < it.end && it.end <= inline.text.length) }
        }
    }

    @Test(timeout = 20_000) fun hostileTextIsStillQuick() {
        listOf("*a", "[", "[a](", "`", "_a", "**", "https://", "![", "<", "~~a").forEach { Markdown.parse(it.repeat(200_000 / it.length)) }
        Markdown.parse("- a\n b\n".repeat(20_000))
        Markdown.parse("- a\n" + " b\n".repeat(20_000))
    }

    @Test fun previewsArePlain() {
        assertEquals("Remove the billing step. Pilot starts with 20 teams.", Markdown.preview("## Summary\n\n- Remove the **billing** step [04:10]\n- Pilot starts with 20 teams."))
        assertEquals("Only a heading", Markdown.preview("# Only a heading"))
        assertEquals("", Markdown.preview(" \n"))
    }

    @Test fun longTextIsCutWithoutLosingWords() {
        val text = (1..2_000).joinToString(" ") { "word$it." }
        val parts = Markdown.pieces(text, 500)
        assertTrue(parts.all { it.length <= 500 })
        assertEquals(text, parts.joinToString(" "))
        assertEquals("😀".repeat(400), Markdown.pieces("😀".repeat(400), 101).joinToString(""))
    }
}
