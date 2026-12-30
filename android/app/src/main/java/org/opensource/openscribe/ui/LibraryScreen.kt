package org.opensource.openscribe.ui

import android.content.Context
import android.text.format.DateFormat
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.FloatingActionButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Date
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow as Updates
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.sync.AccountState
import org.opensource.openscribe.sync.ActionItem
import org.opensource.openscribe.sync.CloudError
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.DocumentSummary
import org.opensource.openscribe.sync.Library
import org.opensource.openscribe.sync.SyncResult
import org.opensource.openscribe.sync.SyncState

enum class LibraryFilter(val label: String) { ALL("All"), MEETINGS("Meetings"), NOTES("Notes"), TODO("To do") }

private const val PAGE = 100

/** [messageHeight] is what a message at the bottom covers now, so the button can stay above it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LibraryScreen(model: AppModel, account: AccountState, messageHeight: Dp, accountButton: @Composable () -> Unit, onSignIn: () -> Unit) {
    val library = LibraryHub.library
    val scope = rememberCoroutineScope()
    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(LibraryFilter.ALL) }
    var limit by rememberSaveable(query, filter) { mutableIntStateOf(PAGE) }
    val sync by LibraryHub.sync.collectAsStateWithLifecycle()
    val online by LibraryHub.online.collectAsStateWithLifecycle()
    val copies by LibraryHub.copies.collectAsStateWithLifecycle()
    val refused by remember { library.pending.map { it.refused } }.collectAsStateWithLifecycle(0)
    val unreadable by library.unreadable.collectAsStateWithLifecycle()
    val signedIn = account is AccountState.SignedIn
    val days = rememberDays()

    val found by remember(query, filter, limit) { library.find(query, filter, limit) }.collectAsStateWithLifecycle(null)
    val rows = remember(found, days) {
        found?.let { documentRows(it.documents, days.zone, days::label) + todoRows(it.todos, days.zone, days::label) }
    }
    val list = rememberSaveable(query, filter, saver = LazyListState.Saver) { LazyListState() }

    // Something new at the top is shown, unless the person has scrolled down to read.
    val top = rows?.firstOrNull { it !is LibraryRow.Day }?.key
    var lastTop by rememberSaveable(query, filter) { mutableStateOf(top) }
    LaunchedEffect(top) {
        if (top != null && lastTop != null && top != lastTop && list.firstVisibleItemIndex <= 2) list.scrollToItem(0)
        lastTop = top
    }
    // The list stays where it is when a card is put above it, which would leave the card out of sight.
    val notice = noticeFor(account, sync, online, copies, refused, unreadable, onSignIn)
    LaunchedEffect(notice?.text) {
        if (notice != null && list.firstVisibleItemIndex <= 2) list.scrollToItem(0)
    }
    val nearEnd by remember(list) { derivedStateOf { (list.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0) >= list.layoutInfo.totalItemsCount - 20 } }
    LaunchedEffect(nearEnd, found) {
        val size = found?.let { it.documents.size + it.todos.size } ?: 0
        if (nearEnd && size >= limit) limit += PAGE
    }

    var refreshing by remember { mutableStateOf(false) }
    fun refresh() {
        if (refreshing) return
        refreshing = true
        scope.launch {
            try {
                val error = (LibraryHub.syncNow() as? SyncResult.Failed)?.error
                // What needs the person has a card of its own.
                if (error != null && error.retryable) model.show(
                    Message(if (error == CloudError.Network) "Couldn't reach OpenScribe Cloud. Check your connection." else "Couldn't sync just now. It will try again.")
                )
            } finally {
                refreshing = false
            }
        }
    }

    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize()) {
            ScreenHeader(
                "Library",
                if (signedIn) Modifier.semantics { customActions = listOf(CustomAccessibilityAction("Sync now") { refresh(); true }) } else Modifier,
            ) { accountButton() }
            SearchField(query, { query = it }, Modifier.padding(horizontal = Gutter))
            Filters(filter) { filter = it }
            val content: @Composable () -> Unit = {
                LazyColumn(Modifier.fillMaxSize(), list, contentPadding = PaddingValues(start = Gutter, end = Gutter, bottom = 88.dp)) {
                    if (notice != null) item("notice") {
                        NoticeCard(notice.text, notice.action, notice.onAction, Modifier.padding(top = 4.dp).semantics { liveRegion = LiveRegionMode.Polite })
                    }
                    when {
                        rows == null -> {}
                        rows.isEmpty() -> item("empty") { Empty(query, filter, account, sync) }
                        else -> items(rows, key = { it.key }, contentType = { it::class }) { row ->
                            when (row) {
                                is LibraryRow.Day -> DayHeading(row.label)
                                is LibraryRow.Entry -> EntryRow(row.summary, days) { model.openDocument(row.summary.id) }
                                is LibraryRow.Todo -> TodoRow(row.item) { model.openDocument(row.item.meetingId) }
                            }
                        }
                    }
                }
            }
            if (signedIn) PullToRefreshBox(refreshing, ::refresh, Modifier.weight(1f)) { content() }
            else Box(Modifier.weight(1f)) { content() }
        }
        FloatingActionButton(
            onClick = model::newNote, Modifier.align(Alignment.BottomEnd).padding(bottom = messageHeight).padding(Gutter).size(54.dp).semantics { contentDescription = "New note" },
            shape = RoundedCornerShape(17.dp), containerColor = MaterialTheme.colorScheme.primary, contentColor = MaterialTheme.colorScheme.onPrimary,
            elevation = FloatingActionButtonDefaults.elevation(0.dp, 0.dp, 0.dp, 0.dp),
        ) { Icon(FlowIcons.Add, null, Modifier.size(24.dp)) }
    }
}

private class Found(val documents: List<DocumentSummary> = emptyList(), val todos: List<ActionItem> = emptyList())

private fun Library.find(query: String, filter: LibraryFilter, limit: Int): Updates<Found> {
    if (filter == LibraryFilter.TODO) return actionItems(if (query.isBlank()) limit else 2_000).map { Found(todos = matching(it, query)) }
    val kind = when (filter) {
        LibraryFilter.MEETINGS -> Document.MEETING
        LibraryFilter.NOTES -> Document.NOTE
        else -> null
    }
    return (if (query.isBlank()) recent(kind, limit) else search(query, kind, limit)).map { Found(it) }
}

@Composable
private fun SearchField(query: String, onQuery: (String) -> Unit, modifier: Modifier) {
    val colors = MaterialTheme.colorScheme
    val focus = LocalFocusManager.current
    BasicTextField(
        query, onQuery, modifier.fillMaxWidth().semantics { contentDescription = "Search notes and meetings" },
        singleLine = true, textStyle = FlowText.body.copy(color = colors.onSurface), cursorBrush = SolidColor(colors.primary),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
        decorationBox = { field ->
            Row(
                Modifier.heightIn(min = 48.dp).clip(RoundedCornerShape(24.dp)).background(colors.surfaceContainer)
                    .border(flowBorder(), RoundedCornerShape(24.dp)).padding(start = 16.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(FlowIcons.Search, null, Modifier.size(20.dp), tint = colors.onSurfaceVariant)
                Box(Modifier.weight(1f).padding(vertical = 8.dp)) {
                    if (query.isEmpty()) OneLine("Search notes and meetings", FlowText.body, colors.onSurfaceVariant)
                    field()
                }
                if (query.isNotEmpty()) IconButton({ onQuery("") }, Modifier.size(48.dp)) {
                    Icon(FlowIcons.Close, "Clear search", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
                } else Box(Modifier.size(width = 6.dp, height = 1.dp))
            }
        },
    )
}

@Composable
private fun Filters(selected: LibraryFilter, onSelect: (LibraryFilter) -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = Gutter).padding(top = 4.dp).selectableGroup(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        LibraryFilter.entries.forEach { filter ->
            val on = filter == selected
            Box(
                Modifier.heightIn(min = 48.dp).selectable(on, role = Role.RadioButton, interactionSource = null, indication = null) { onSelect(filter) },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    filter.label,
                    Modifier.clip(CircleShape).background(if (on) colors.primaryContainer else Color.Transparent)
                        .border(if (on) BorderStroke(1.dp, Color.Transparent) else flowBorder(), CircleShape).padding(horizontal = 13.dp, vertical = 6.dp),
                    style = FlowText.small, color = if (on) colors.onPrimaryContainer else colors.onSurfaceVariant, maxLines = 1,
                )
            }
        }
    }
}

private class Notice(val text: String, val action: String? = null, val onAction: () -> Unit = {})

/** At most one card, for what matters most. Nothing while all is well. */
private fun noticeFor(
    account: AccountState, sync: SyncState, online: Boolean, copies: Int, refused: Int, unreadable: Boolean, onSignIn: () -> Unit,
): Notice? {
    val signedIn = account is AccountState.SignedIn
    return when {
        unreadable -> Notice("This phone couldn't read your library. Free up some space, then open the app again.")
        (account as? AccountState.SignedOut)?.expired == true -> Notice("Sign in again to keep your notes in sync.", "Sign in", onSignIn)
        signedIn && sync.error == CloudError.SignInAgain -> Notice("Sign in again to get notes from your other devices.", "Sign in", onSignIn)
        copies > 0 -> Notice(
            if (copies == 1) "A note was changed on two devices. Both versions are here, one marked as a copy."
            else "$copies notes were changed on two devices. Both versions are here, one marked as a copy.",
            "OK", LibraryHub::copiesSeen,
        )
        signedIn && sync.error == CloudError.Storage -> Notice("This phone couldn't save everything. Free up some space.")
        signedIn && refused > 0 -> Notice(
            if (refused == 1) "1 note can't be uploaded. It is marked in the list, and still on this phone."
            else "$refused notes can't be uploaded. They are marked in the list, and still on this phone.",
        )
        signedIn && !online -> Notice("Offline. Changes sync when you're connected again.")
        else -> null
    }
}

@Composable
private fun Empty(query: String, filter: LibraryFilter, account: AccountState, sync: SyncState) {
    when {
        query.isNotBlank() -> EmptyMessage("Nothing found", "Try fewer or shorter words.")
        account is AccountState.SignedIn && sync.running && filter == LibraryFilter.ALL -> Column(
            Modifier.fillMaxWidth().padding(vertical = 48.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 3.dp)
            Text("Getting your notes and meetings", style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        filter == LibraryFilter.TODO -> EmptyMessage("Nothing to do", "Action items from your meetings show up here.")
        filter == LibraryFilter.MEETINGS -> EmptyMessage("No meetings yet", "Meetings you record on your computer show up here.")
        account is AccountState.SignedIn -> EmptyMessage("No notes yet", "Write one here, or save one by voice in Talk.")
        else -> EmptyMessage("No notes yet", "Write one here. To see the notes and meetings from your computer, sign in from the account button.")
    }
}

@Composable
private fun DayHeading(label: String) =
    Text(label, Modifier.padding(top = 12.dp, bottom = 2.dp).semantics { heading() }, style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun EntryRow(summary: DocumentSummary, days: Days, onClick: () -> Unit) {
    val (title, preview) = remember(summary) { rowText(summary) }
    val meeting = summary.kind == Document.MEETING
    val muted = MaterialTheme.colorScheme.onSurfaceVariant
    ListRow(onClick, icon = { FirstLine(FlowText.strong) { Icon(if (meeting) FlowIcons.Meeting else FlowIcons.Note, if (meeting) "Meeting" else "Note", Modifier.size(20.dp), tint = muted) } }) {
        OneLine(title, FlowText.strong)
        if (preview != null) OneLine(preview, FlowText.small, muted)
        OneLine(listOfNotNull(days.time(summary.createdAt), if (meeting) durationLabel(summary.durationSeconds) else null).joinToString(", "), FlowText.small, muted)
        if (summary.refused) Text("Can't be uploaded. Try making it shorter.", style = FlowText.small, color = problemColor)
    }
}

@Composable
private fun TodoRow(item: ActionItem, onClick: () -> Unit) {
    ListRow(onClick, icon = { BulletDot(FlowText.body, Modifier.padding(horizontal = 7.dp)) }) {
        Text(remember(item) { Markdown.inline(item.text).text }, style = FlowText.body)
        OneLine(item.meetingTitle.ifBlank { "Untitled meeting" }, FlowText.small, MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/** In the middle of the first line of a text in [style] next to it, at any font size. */
@Composable
private fun FirstLine(style: TextStyle, modifier: Modifier = Modifier, content: @Composable () -> Unit) =
    Box(modifier.height(with(LocalDensity.current) { style.lineHeight.toDp() }), contentAlignment = Alignment.Center) { content() }

@Composable
fun BulletDot(style: TextStyle, modifier: Modifier = Modifier) =
    FirstLine(style, modifier) { Box(Modifier.size(6.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary)) }

@Composable
private fun ListRow(onClick: () -> Unit, icon: @Composable () -> Unit, text: @Composable () -> Unit) {
    Column {
        Row(Modifier.fillMaxWidth().clickable(onClick = onClick).heightIn(min = 48.dp).padding(vertical = 11.dp), horizontalArrangement = Arrangement.spacedBy(13.dp)) {
            icon()
            Column(Modifier.weight(1f)) { text() }
        }
        HorizontalDivider(color = Flow.colors.line)
    }
}

/** Dates and times as this phone writes them. */
data class Days(val today: LocalDate, val zone: ZoneId, private val context: Context, private val locale: java.util.Locale, private val hours24: Boolean) {
    private val thisYear by lazy { DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(locale, "EEEEdMMMM"), locale) }
    private val otherYear by lazy { DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(locale, "dMMMMyyyy"), locale) }
    private val clock by lazy { DateFormat.getTimeFormat(context) }

    fun label(day: LocalDate): String = dayLabel(day, today) { it.format(if (it.year == today.year) thisYear else otherYear) }
    fun time(at: Long): String = clock.format(Date(at))
    /** "Today at 11:00". */
    fun moment(at: Long): String = label(java.time.Instant.ofEpochMilli(at).atZone(zone).toLocalDate()) + " at " + time(at)
}

/** Follows midnight, the time zone and the 24-hour setting. */
@Composable
fun rememberDays(): Days {
    val context = LocalContext.current
    val locale = LocalConfiguration.current.locales[0]
    fun read() = Days(LocalDate.now(), ZoneId.systemDefault(), context, locale, DateFormat.is24HourFormat(context))
    var days by remember(locale) { mutableStateOf(read()) }
    LifecycleResumeEffect(locale) {
        days = read()
        onPauseOrDispose {}
    }
    LaunchedEffect(locale) {
        while (true) {
            delay(60_000)
            days = read()
        }
    }
    return days
}
