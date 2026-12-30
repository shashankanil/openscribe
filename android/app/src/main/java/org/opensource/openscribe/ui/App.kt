package org.opensource.openscribe.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.NoteTalkState
import org.opensource.openscribe.TalkUi
import org.opensource.openscribe.sync.AccountState

/** Everything: the first launch, then Library, Talk and Clipboard. */
@Composable
fun App(model: AppModel) {
    val pairing by LinkHub.pairing.collectAsStateWithLifecycle()
    val account by LibraryHub.account.account.collectAsStateWithLifecycle()
    var welcomed by remember { mutableStateOf(LinkHub.prefs.welcomed) }
    var pairOnly by rememberSaveable { mutableStateOf(false) }
    var showSettings by rememberSaveable { mutableStateOf(false) }
    var addingMac by rememberSaveable { mutableStateOf(false) }

    // Whoever paired a Mac with an earlier version, or ever signed in, belongs in the app.
    val known = pairing != null || account is AccountState.SignedIn || (account as? AccountState.SignedOut)?.last != null
    LaunchedEffect(known) {
        if (known && !welcomed) {
            LinkHub.prefs.welcomed = true
            welcomed = true
        }
    }
    when {
        !welcomed && !known -> when {
            account is AccountState.Loading -> Surface(Modifier.fillMaxSize()) {}
            pairOnly -> {
                BackHandler { pairOnly = false }
                PairingScreen(onPaired = { LinkHub.pair(it) }, onCancel = { pairOnly = false })
            }
            else -> WelcomeScreen(onPairOnly = { pairOnly = true })
        }
        addingMac -> {
            BackHandler { addingMac = false }
            PairingScreen(onPaired = { LinkHub.pair(it); addingMac = false }, another = true, onCancel = { addingMac = false })
        }
        showSettings -> {
            BackHandler { showSettings = false }
            SettingsScreen(onBack = { showSettings = false })
        }
        else -> Tabs(model, account, paired = pairing != null, onOpenSettings = { showSettings = true }, onAddMac = { addingMac = true })
    }
    KeepScreenOn()
}

/** While the microphone is live, on any tab, so a long hands-free dictation isn't cut off. */
@Composable
private fun KeepScreenOn() {
    val view = LocalView.current
    val talk by LinkHub.talk.collectAsStateWithLifecycle()
    val note by LibraryHub.noteTalk.state.collectAsStateWithLifecycle()
    val recording = talk is TalkUi.Recording || note.phase is NoteTalkState.Phase.Recording
    DisposableEffect(recording) {
        view.keepScreenOn = recording
        onDispose { view.keepScreenOn = false }
    }
}

@Composable
private fun Tabs(model: AppModel, account: AccountState, paired: Boolean, onOpenSettings: () -> Unit, onAddMac: () -> Unit) {
    // Without an account, the phone is a Mac's microphone and clipboard, and opens there as it always has.
    val home = if (paired && (account as? AccountState.SignedOut)?.last == null && account !is AccountState.SignedIn) Tab.TALK else Tab.LIBRARY
    val tab = model.tab ?: home
    val open = model.open
    val snackbars = remember { SnackbarHostState() }
    var messageHeight by remember { mutableIntStateOf(0) }
    var showAccount by rememberSaveable { mutableStateOf(false) }
    val screens = rememberSaveableStateHolder()

    LaunchedEffect(model) {
        model.messages.collect { message ->
            // The newest message matters most; an older one doesn't hold it up.
            snackbars.currentSnackbarData?.dismiss()
            launch {
                val result = snackbars.showSnackbar(
                    message.text, message.action, withDismissAction = false,
                    duration = if (message.action != null) SnackbarDuration.Long else SnackbarDuration.Short,
                )
                if (result == SnackbarResult.ActionPerformed) message.onAction()
            }
        }
    }

    BackHandler(tab != home) { model.select(home) }
    BackHandler(tab == Tab.LIBRARY && open != null) { model.leaveDocument() }

    val accountButton: @Composable () -> Unit = { AccountButton(account) { showAccount = true } }
    Scaffold(
        contentWindowInsets = WindowInsets(0),
        snackbarHost = { SnackbarHost(snackbars, Modifier.onSizeChanged { messageHeight = it.height }) { Snackbar(it, shape = RoundedCornerShape(16.dp)) } },
        bottomBar = {
            BottomBar(tab) { chosen ->
                // Tapping Library again goes back to the list.
                if (chosen == tab && chosen == Tab.LIBRARY && open != null) model.leaveDocument() else model.select(chosen)
            }
        },
    ) { padding ->
        Box(
            // The keyboard covers the bar instead of pushing it up.
            Modifier.fillMaxSize().padding(padding).consumeWindowInsets(padding).imePadding()
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
        ) {
            when (tab) {
                Tab.LIBRARY -> when (open) {
                    null -> screens.SaveableStateProvider("library") { LibraryScreen(model, account, with(LocalDensity.current) { messageHeight.toDp() }, accountButton, onSignIn = { showAccount = true }) }
                    OpenDocument.Loading -> LoadingDocument { model.leaveDocument() }
                    is OpenDocument.Meeting -> MeetingScreen(open.document, onBack = { model.leaveDocument() })
                    is OpenDocument.Note -> NoteScreen(open, onBack = { model.leaveDocument() }, onDelete = { model.deleteNote(open) }, onDiscard = { model.leaveDocument(withoutSaving = true) })
                }
                Tab.TALK -> screens.SaveableStateProvider("talk") {
                    TalkScreen(paired, accountButton, onOpenNote = { note -> model.openDocument(note.id, note.library); model.select(Tab.LIBRARY) }, onOpenClipboard = { model.select(Tab.CLIPBOARD) })
                }
                Tab.CLIPBOARD -> screens.SaveableStateProvider("clipboard") {
                    if (paired) ClipboardScreen(onOpenSettings, onAddMac, accountButton)
                    else Column {
                        ScreenHeader("Clipboard") { accountButton() }
                        PairingScreen(onPaired = { LinkHub.pair(it) }, Modifier.weight(1f))
                    }
                }
            }
        }
    }

    if (showAccount) AccountSheet(onOpenSettings = { showAccount = false; onOpenSettings() }, onDismiss = { showAccount = false })
}

@Composable
private fun BottomBar(selected: Tab, onSelect: (Tab) -> Unit) {
    Surface(color = MaterialTheme.colorScheme.background) {
        Column(Modifier.navigationBarsPadding().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))) {
            HorizontalDivider(color = Flow.colors.line)
            Row(Modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.SpaceEvenly) {
                BarItem("Library", FlowIcons.Library, selected == Tab.LIBRARY, Modifier.weight(1f)) { onSelect(Tab.LIBRARY) }
                BarItem("Talk", FlowIcons.Mic, selected == Tab.TALK, Modifier.weight(1f)) { onSelect(Tab.TALK) }
                BarItem("Clipboard", FlowIcons.Clipboard, selected == Tab.CLIPBOARD, Modifier.weight(1f)) { onSelect(Tab.CLIPBOARD) }
            }
        }
    }
}

@Composable
private fun BarItem(label: String, icon: ImageVector, selected: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
    Column(
        modifier.selectable(selected, role = Role.Tab, onClick = onClick).heightIn(min = 60.dp).padding(top = 9.dp, bottom = 9.dp, start = 4.dp, end = 4.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Icon(icon, null, Modifier.size(20.dp), tint = color)
        // Grows with the font size until the word no longer fits a third of the screen.
        BasicText(
            label, style = TextStyle(fontSize = 12.sp), color = { color }, maxLines = 1,
            autoSize = TextAutoSize.StepBased(minFontSize = 6.sp, maxFontSize = 12.sp, stepSize = 0.5.sp),
        )
    }
}
