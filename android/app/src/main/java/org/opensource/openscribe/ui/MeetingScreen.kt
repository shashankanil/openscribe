package org.opensource.openscribe.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.sync.Document

/** The back arrow, a title and what else the screen needs, over a document. */
@Composable
fun DocumentHeader(title: String?, onBack: () -> Unit, actions: @Composable RowScope.() -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().statusBarsPadding().padding(start = 4.dp, end = 6.dp, top = 2.dp).heightIn(min = 52.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onBack, Modifier.size(48.dp)) { Icon(FlowIcons.Back, "Back", Modifier.size(22.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
        Text(
            title.orEmpty(), Modifier.weight(1f).padding(start = 2.dp, end = 10.dp).then(if (title != null) Modifier.semantics { heading() } else Modifier),
            style = FlowText.document, maxLines = 2, overflow = TextOverflow.Ellipsis,
        )
        actions()
    }
}

@Composable
fun LoadingDocument(onBack: () -> Unit) {
    Column(Modifier.fillMaxSize()) { DocumentHeader(null, onBack) }
}

/** A meeting from a computer, to read. */
@Composable
fun MeetingScreen(document: Document, onBack: () -> Unit) {
    val days = rememberDays()
    var tab by rememberSaveable(document.id) { mutableIntStateOf(0) }
    val notesList = rememberLazyListState()
    val transcriptList = rememberLazyListState()
    // Reading hours of text takes a moment, so not on the main thread.
    val notes by produceState<List<Block>?>(null, document) { value = withContext(Dispatchers.Default) { meetingNotes(document) } }
    val transcript by produceState<List<Passage>?>(null, document) {
        value = withContext(Dispatchers.Default) { transcriptPassages(document.transcript.orEmpty()) }
    }

    Column(Modifier.fillMaxSize()) {
        DocumentHeader(document.title.ifBlank { "Untitled meeting" }, onBack)
        Text(
            listOfNotNull(days.moment(document.createdAt), durationLabel(document.durationSeconds)).joinToString(", "),
            Modifier.padding(horizontal = Gutter), style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(Modifier.padding(horizontal = Gutter - 11.dp).selectableGroup()) {
            DocumentTab("Notes", tab == 0) { tab = 0 }
            DocumentTab("Transcript", tab == 1) { tab = 1 }
        }
        HorizontalDivider(Modifier.padding(horizontal = Gutter), color = Flow.colors.line)
        if (tab == 0) Rows(notes, notesList, "No notes from this meeting") { list ->
            itemsIndexed(list, contentType = { _, block -> block::class }) { i, block -> BlockRow(block, first = i == 0) }
        } else Rows(transcript, transcriptList, "No transcript from this meeting") { list ->
            itemsIndexed(list, contentType = { _, _ -> "passage" }) { _, passage -> PassageRow(passage) }
        }
    }
}

@Composable
private fun <T> Rows(list: List<T>?, state: LazyListState, empty: String, content: LazyListScope.(List<T>) -> Unit) {
    when {
        list == null -> Box(Modifier.fillMaxWidth().padding(48.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 3.dp) }
        list.isEmpty() -> EmptyMessage(empty, null)
        else -> LazyColumn(Modifier.fillMaxSize(), state, contentPadding = PaddingValues(start = Gutter, end = Gutter, top = 12.dp, bottom = 24.dp)) { content(list) }
    }
}

@Composable
private fun DocumentTab(label: String, selected: Boolean, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Box(
        Modifier.selectable(selected, role = Role.Tab, onClick = onClick).heightIn(min = 48.dp).padding(horizontal = 11.dp)
            .drawBehind { if (selected) drawRect(colors.primary, Offset(0f, size.height - 2.dp.toPx()), Size(size.width, 2.dp.toPx())) },
        contentAlignment = Alignment.Center,
    ) { Text(label, style = FlowText.item, color = if (selected) colors.onSurface else colors.onSurfaceVariant) }
}

@Composable
private fun PassageRow(passage: Passage) {
    Column(Modifier.fillMaxWidth().padding(bottom = 14.dp).semantics(mergeDescendants = true) {}) {
        if (passage.time != null) Text(
            listOfNotNull(passage.speaker, passage.time).joinToString(", "), style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (passage.text.isNotEmpty()) Text(passage.text, style = FlowText.body)
    }
}

@Composable
private fun BlockRow(block: Block, first: Boolean) {
    val colors = MaterialTheme.colorScheme
    when (block) {
        is Block.Heading -> Text(
            styled(block.text), Modifier.padding(top = if (first) 0.dp else 16.dp, bottom = 4.dp).semantics { heading() },
            style = if (block.level == 1) FlowText.strong.copy(fontSize = FlowText.document.fontSize) else FlowText.item.copy(fontWeight = FontWeight.SemiBold),
        )
        is Block.Paragraph -> Text(styled(block.text), Modifier.padding(bottom = 8.dp), style = FlowText.body)
        is Block.Item -> Row(
            Modifier.fillMaxWidth().padding(start = 16.dp * block.depth, top = 4.dp, bottom = 4.dp).semantics(mergeDescendants = true) {},
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            when {
                block.checked != null -> Text(if (block.checked) "☑" else "☐", Modifier.semantics { contentDescription = if (block.checked) "Done" else "Not done" }, style = FlowText.item, color = colors.onSurfaceVariant)
                block.marker != null -> Text(block.marker, style = FlowText.item, color = colors.primary)
                else -> BulletDot(Modifier.padding(top = 7.dp))
            }
            Column(Modifier.weight(1f)) {
                Text(styled(block.text), style = FlowText.item)
                block.detail?.let { Text(styled(it), style = FlowText.small, color = colors.onSurfaceVariant) }
            }
        }
        is Block.Quote -> {
            val line = Flow.colors.line
            Text(
                styled(block.text), Modifier.padding(vertical = 4.dp).drawBehind { drawRect(line, size = Size(3.dp.toPx(), size.height)) }.padding(start = 14.dp),
                style = FlowText.item, color = colors.onSurfaceVariant,
            )
        }
        is Block.Code -> Text(
            block.text, Modifier.fillMaxWidth().padding(vertical = 4.dp).background(colors.surfaceContainer, RoundedCornerShape(8.dp)).padding(10.dp),
            style = FlowText.small, fontFamily = FontFamily.Monospace,
        )
        Block.Rule -> HorizontalDivider(Modifier.padding(vertical = 10.dp), color = Flow.colors.line)
    }
}

/** [text] with its styles. Links open in the browser, and only the kinds [Markdown.isSafeUrl] allows. */
@Composable
private fun styled(text: Inline): AnnotatedString {
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    return remember(text, colors) {
        buildAnnotatedString {
            append(text.text)
            text.spans.forEach { span ->
                val url = span.url
                when {
                    url != null -> addLink(
                        LinkAnnotation.Url(url, TextLinkStyles(SpanStyle(color = colors.primary, textDecoration = TextDecoration.Underline))) {
                            if (!context.openInBrowser(url)) LinkHub.toast("No app on this phone can open that link")
                        },
                        span.start, span.end,
                    )
                    else -> addStyle(
                        when (span.style) {
                            Span.Style.BOLD -> SpanStyle(fontWeight = FontWeight.SemiBold)
                            Span.Style.ITALIC -> SpanStyle(fontStyle = FontStyle.Italic)
                            Span.Style.CODE -> SpanStyle(fontFamily = FontFamily.Monospace)
                            Span.Style.STRIKE -> SpanStyle(textDecoration = TextDecoration.LineThrough)
                            Span.Style.MUTED, Span.Style.LINK -> SpanStyle(color = colors.onSurfaceVariant)
                        },
                        span.start, span.end,
                    )
                }
            }
        }
    }
}
