package org.opensource.openscribe.ui

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.delay
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.NoteTalkState
import org.opensource.openscribe.R
import org.opensource.openscribe.TalkUi
import org.opensource.openscribe.link.LinkPhase
import org.opensource.openscribe.sync.LibraryDocument

private const val MIC_OFF = "Microphone access is off. Allow it in Settings → Apps → OpenScribe → Permissions."

/** Hold to talk: into a note on this phone, or into whatever is open on the Mac. */
@Composable
fun TalkScreen(paired: Boolean, accountButton: @Composable () -> Unit, onOpenNote: (LibraryDocument) -> Unit, onOpenClipboard: () -> Unit) {
    val context = LocalContext.current
    val talk by LinkHub.talk.collectAsStateWithLifecycle()
    val note by LibraryHub.noteTalk.state.collectAsStateWithLifecycle()
    var choice by remember { mutableStateOf(LinkHub.prefs.talkToMac) }
    var askMic by rememberSaveable { mutableStateOf(false) }
    var micDenied by rememberSaveable { mutableStateOf(false) }
    val micLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        micDenied = !granted
        // The service adds the microphone type now that it is allowed.
        if (granted) LinkHub.micPermissionChanged.value++
    }
    LifecycleResumeEffect(Unit) {
        if (context.hasPermission(Manifest.permission.RECORD_AUDIO)) micDenied = false
        onPauseOrDispose {}
    }

    // A recording that is under way, perhaps started with the talk button from another app, decides what is shown.
    val macBusy = talk is TalkUi.Recording || talk is TalkUi.Transcribing
    val noteBusy = note.phase != NoteTalkState.Phase.Idle
    val toMac = paired && if (macBusy != noteBusy) macBusy else choice ?: true
    val onPress: (() -> Boolean) -> Boolean = { start ->
        if (context.hasPermission(Manifest.permission.RECORD_AUDIO)) start() else {
            askMic = true
            false
        }
    }

    Column(Modifier.fillMaxSize()) {
        ScreenHeader("Talk") { accountButton() }
        if (paired) Segments(listOf(false to "Save as note", true to "Type on Mac"), toMac, onSelect = {
            // The choice can't change what is already being said.
            if (!macBusy && !noteBusy) {
                choice = it
                LinkHub.prefs.talkToMac = it
            }
        }, Modifier.padding(horizontal = Gutter))
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).heightIn(min = maxHeight).padding(horizontal = Gutter),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.SpaceBetween,
            ) {
                // Same height as nothing below, so the button stays in the middle.
                Spacer(Modifier.height(1.dp))
                if (toMac) TalkToMac(talk, micDenied, onPress = { onPress(LinkHub::startTalk) })
                else TalkToNote(note, micDenied, onOpenClipboard, onPress = { onPress { talk !is TalkUi.Recording && LibraryHub.noteTalk.start() } })
                Box(Modifier.padding(bottom = 16.dp)) { if (toMac) ResultCard(talk) else NoteResult(note, onOpenNote) }
            }
        }
    }

    if (askMic) AlertDialog(
        onDismissRequest = { askMic = false },
        icon = { Icon(FlowIcons.Mic, null) },
        title = { Text("Talk through your phone") },
        text = {
            Text(
                if (toMac) "While you talk, OpenScribe streams your voice to ${LinkHub.macName} over your Wi-Fi. The Mac " +
                    "turns it into text and types it. The microphone is only on while the talk button is red."
                else "While you talk, OpenScribe records your voice and sends it to the speech service set up on your Mac, which " +
                    "turns it into text. The microphone is only on while the talk button is red."
            )
        },
        confirmButton = {
            TextButton(onClick = {
                askMic = false
                micLauncher.launch(Manifest.permission.RECORD_AUDIO)
            }) { Text("Allow microphone") }
        },
        dismissButton = { TextButton(onClick = { askMic = false }) { Text("Not now") } },
    )
}

/** Milliseconds since [startedAt], while there is a recording. */
@Composable
private fun elapsedSince(startedAt: Long?): Long {
    val elapsed by produceState(0L, startedAt) {
        while (startedAt != null) {
            value = System.currentTimeMillis() - startedAt
            delay(200)
        }
    }
    return elapsed
}

private fun clock(elapsedMs: Long): String = (elapsedMs / 1000).let { "%d:%02d".format(it / 60, it % 60) }

/** What the button is doing, under it. */
@Composable
private fun StatusText(title: String, detail: String, live: Boolean, isError: Boolean = false, heard: String? = null) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (live) {
                Box(Modifier.size(10.dp).clip(CircleShape).background(MaterialTheme.colorScheme.error))
                Spacer(Modifier.width(8.dp))
            }
            Text(title, style = FlowText.strong.copy(fontSize = 18.sp, lineHeight = 25.sp), textAlign = TextAlign.Center)
        }
        Text(
            detail, style = FlowText.small, textAlign = TextAlign.Center,
            color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
        )
        // What the phone has transcribed so far, newest words visible.
        val text = heard?.trim()?.takeIf { it.isNotEmpty() }
        if (text != null) Text(
            "Hearing: " + text.takeLast(HEARD_CHARS).let { if (text.length > HEARD_CHARS) "…" + it.substringAfter(' ') else it },
            Modifier.padding(top = 4.dp), style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center,
            maxLines = 2, overflow = TextOverflow.Ellipsis,
        )
    }
}

/** About two lines. */
private const val HEARD_CHARS = 90

// MARK: Save as note

@Composable
private fun TalkToNote(state: NoteTalkState, micDenied: Boolean, onOpenClipboard: () -> Unit, onPress: () -> Boolean) {
    val view = LocalView.current
    val haptics = remember { LinkHub.prefs.haptics }
    val level by LibraryHub.noteLevel.collectAsStateWithLifecycle()
    val speech by LinkHub.noteSpeech.collectAsStateWithLifecycle(null)
    val recording = state.phase as? NoteTalkState.Phase.Recording
    val elapsed = elapsedSince(recording?.startedAt)
    val mode = when {
        recording != null -> if (recording.locked) TalkMode.LOCKED else TalkMode.HOLDING
        state.phase == NoteTalkState.Phase.WritingUp -> TalkMode.BUSY
        speech != LinkHub.NoteSpeech.READY -> TalkMode.DISABLED
        else -> TalkMode.IDLE
    }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        TalkPad(
            mode, level, haptics, onPress = onPress,
            onRelease = { LibraryHub.noteTalk.end() },
            onLock = {
                LibraryHub.noteTalk.lock()
                view.announceForAccessibility("Recording. Tap the button when you're done.")
            },
            onCancel = { LibraryHub.noteTalk.cancel() },
            labels = TalkLabels(
                idle = "Record a note. Hold to talk", holding = "Recording. Release to save", locked = "Save note",
                busy = "Writing it up", disabled = "Record a note, not set up yet",
            ),
            doubleTapToLock = true,
        )
        when (mode) {
            TalkMode.HOLDING -> StatusText(clock(elapsed), "Release to save", live = true, heard = recording?.heard)
            TalkMode.LOCKED -> StatusText(clock(elapsed), "Tap the button to save", live = true, heard = recording?.heard)
            TalkMode.BUSY -> StatusText("Writing it up…", "It will be in your library", live = false)
            TalkMode.IDLE -> StatusText("Hold to talk", if (micDenied) MIC_OFF else "Tap twice to keep recording", live = false, isError = micDenied)
            TalkMode.DISABLED -> speech?.let { SpeechNeeded(it, onOpenClipboard) }
        }
    }
}

/** What has to happen before this phone can write down what is said. */
@Composable
private fun SpeechNeeded(speech: LinkHub.NoteSpeech, onOpenClipboard: () -> Unit) {
    StatusText(
        "Speech isn't set up yet",
        when (speech) {
            LinkHub.NoteSpeech.NO_MAC -> "This phone uses the speech service set up on your Mac. Pair your Mac to talk into notes."
            LinkHub.NoteSpeech.NOT_SUPPORTED -> "The speech service on ${LinkHub.macName} only works from the Mac. Choose another one there to talk into notes."
            else -> "On ${LinkHub.macName}, open OpenScribe → Phone and turn on “Transcribe on the phone”. Then connect this phone once."
        },
        live = false,
    )
    if (speech == LinkHub.NoteSpeech.NO_MAC) TextButton(onOpenClipboard, Modifier.padding(top = 4.dp)) { Text("Pair a Mac") }
}

/** The note that was just saved, or the recording that still has to become one. */
@Composable
private fun NoteResult(state: NoteTalkState, onOpenNote: (LibraryDocument) -> Unit) {
    if (state.phase != NoteTalkState.Phase.Idle) return
    val days = rememberDays()
    val result = state.result
    var confirmDelete by rememberSaveable { mutableStateOf(false) }
    val live = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (result is NoteTalkState.Result.Saved) FlowCard(live, onClick = { onOpenNote(result.note) }) {
            Column(Modifier.padding(horizontal = 15.dp, vertical = 13.dp)) {
                Text("Saved to Library, ${days.time(result.at)}", Modifier.padding(bottom = 3.dp), style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(result.note.document.body, style = FlowText.body, maxLines = 4, overflow = TextOverflow.Ellipsis)
            }
        }
        val problem = (result as? NoteTalkState.Result.Failed)?.problem
        if (problem != null || state.waiting > 0) FlowCard(live) {
            Column(Modifier.padding(start = 15.dp, end = 15.dp, top = 13.dp, bottom = if (state.waiting > 0) 4.dp else 13.dp)) {
                if (problem != null) Text(talkProblem(problem), style = FlowText.body)
                if (state.waiting > 0) {
                    Text(
                        if (state.waiting == 1) "1 recording is kept on this phone until it is a note." else "${state.waiting} recordings are kept on this phone until they are notes.",
                        style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                        TextButton({ confirmDelete = true }) { Text("Delete", color = MaterialTheme.colorScheme.onSurfaceVariant) }
                        TextButton({ LibraryHub.noteTalk.retry() }) { Text("Try again") }
                    }
                }
            }
        }
    }
    if (confirmDelete) AlertDialog(
        onDismissRequest = { confirmDelete = false },
        title = { Text(if (state.waiting == 1) "Delete the recording?" else "Delete ${state.waiting} recordings?") },
        text = { Text("What you said hasn't been written down yet. This can't be undone.") },
        confirmButton = { TextButton({ confirmDelete = false; LibraryHub.noteTalk.discard() }) { Text("Delete") } },
        dismissButton = { TextButton({ confirmDelete = false }) { Text("Cancel") } },
    )
}

private fun talkProblem(problem: NoteTalkState.Problem): String = when (problem) {
    NoteTalkState.Problem.MICROPHONE -> "The microphone isn't available. Another app may be using it."
    NoteTalkState.Problem.STORAGE -> "This phone couldn't save it. Free up some space, then try again."
    NoteTalkState.Problem.NOTHING_HEARD -> "Didn't catch that. Speak up a little, or hold the phone closer."
    NoteTalkState.Problem.NO_SPEECH_SETTINGS -> "This phone has no speech service to write it down with. Connect to your Mac, then try again."
    NoteTalkState.Problem.KEY_REFUSED -> "The speech service refused the key from your Mac. Check it there, then try again."
    NoteTalkState.Problem.UNREACHABLE -> "Couldn't reach the speech service. Check your connection, then try again."
    NoteTalkState.Problem.SERVICE -> "The speech service couldn't write it down."
    NoteTalkState.Problem.TOO_LONG -> "It is too long for one note."
    NoteTalkState.Problem.NO_LIBRARY -> "The account it was recorded for isn't on this phone anymore."
}

// MARK: Type on Mac

@Composable
private fun TalkToMac(talk: TalkUi, micDenied: Boolean, onPress: () -> Boolean) {
    val view = LocalView.current
    val haptics = remember { LinkHub.prefs.haptics }
    val level by LinkHub.level.collectAsStateWithLifecycle()
    val link by LinkHub.link.collectAsStateWithLifecycle()
    val recording = talk as? TalkUi.Recording
    val mode = when {
        recording?.locked == true -> TalkMode.LOCKED
        recording != null -> TalkMode.HOLDING
        talk is TalkUi.Transcribing -> TalkMode.BUSY
        link.phase != LinkPhase.CONNECTED -> TalkMode.DISABLED
        else -> TalkMode.IDLE
    }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        TalkPad(
            mode = mode,
            level = level,
            haptics = haptics,
            onPress = onPress,
            onRelease = { LinkHub.endTalk() },
            onLock = {
                LinkHub.lockTalk()
                view.announceForAccessibility("Hands-free. Tap send when you're done.")
            },
            onCancel = { LinkHub.cancelTalk() },
        )
        TalkStatus(mode, recording, talk, elapsedSince(recording?.startedAt), micDenied)
    }
}

@Composable
private fun TalkStatus(mode: TalkMode, recording: TalkUi.Recording?, talk: TalkUi, elapsedMs: Long, micDenied: Boolean) {
    val mac = LinkHub.macName
    val target = recording?.target ?: (talk as? TalkUi.Transcribing)?.target
    val pastes = (recording?.pasted ?: (talk as? TalkUi.Transcribing)?.pasted) != false
    val destination = if (target != null && pastes) "$target on $mac" else mac
    val clock = clock(elapsedMs)
    val experienced = LinkHub.prefs.talkCount >= 5

    val (title, detail) = when (mode) {
        TalkMode.DISABLED -> "Talk" to "Available once $mac is connected"
        TalkMode.IDLE -> "Hold to talk" to (
            LinkHub.prefs.talkKey?.takeIf { LinkHub.talkKeyServiceOn.value }?.let { "Or hold ${it.name} from any app" }
                ?: if (experienced) "Tap for hands-free" else "Release to send · or tap once for hands-free"
            )
        TalkMode.HOLDING -> clock to "Typing into $destination · release to send"
        TalkMode.LOCKED -> "$clock · hands-free" to "Tap ➤ to send to $destination"
        TalkMode.BUSY -> "Writing it up…" to (if (target != null && pastes) "Then typing into $target" else "On $mac")
    }
    val denied = micDenied && mode == TalkMode.IDLE
    StatusText(title, if (denied) MIC_OFF else detail, live = mode == TalkMode.HOLDING || mode == TalkMode.LOCKED, isError = denied, heard = recording?.heard)
}

/** The outcome of the last dictation, just above the talk button where the eye already is. */
@Composable
private fun ResultCard(talk: TalkUi) {
    val mac = LinkHub.macName
    val shown = talk is TalkUi.Done || talk is TalkUi.Failed || talk is TalkUi.Discarded
    AnimatedVisibility(shown, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        // Hold on to the last outcome while the card animates away.
        var last by remember { mutableStateOf(talk) }
        if (shown) last = talk
        val (title, body, isError) = when (val t = last) {
            is TalkUi.Done -> Triple(
                when {
                    t.text.isEmpty() -> "Nothing to type"
                    t.pasted == false -> "Saved to Notes on $mac"
                    t.target != null -> "Typed into ${t.target}"
                    else -> "Typed on $mac"
                },
                t.text.takeIf { it.isNotEmpty() },
                false,
            )
            TalkUi.Discarded -> Triple(
                "Didn't catch that",
                "It was too short or too quiet. Hold the button while you speak, or speak up a little.",
                true,
            )
            is TalkUi.Failed -> Triple("Couldn't send", t.message, true)
            else -> Triple("", null, false)
        }
        Card(
            Modifier.fillMaxWidth(),
            colors = CardDefaults.cardColors(
                containerColor = if (isError) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.surfaceContainerHighest,
            ),
        ) {
            Row(Modifier.padding(start = 14.dp, top = 12.dp, end = 4.dp, bottom = 4.dp)) {
                Box(
                    Modifier.padding(top = 6.dp).size(8.dp).clip(CircleShape)
                        .background(if (isError) MaterialTheme.colorScheme.error else Flow.colors.success),
                )
                Spacer(Modifier.width(10.dp))
                Column(Modifier.weight(1f)) {
                    Text(
                        title,
                        style = MaterialTheme.typography.labelLarge,
                        color = if (isError) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurface,
                    )
                    if (body != null) {
                        Text(
                            if (last is TalkUi.Done) "“$body”" else body,
                            style = MaterialTheme.typography.bodyMedium,
                            color = if (isError) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 3,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    val done = last as? TalkUi.Done
                    if (done != null && done.text.isNotEmpty()) {
                        FilledTonalButton(
                            onClick = { LinkHub.copyToPhone(done.text) },
                            modifier = Modifier.padding(top = 6.dp, bottom = 6.dp).height(34.dp),
                            contentPadding = ButtonDefaults.ButtonWithIconContentPadding,
                        ) {
                            Icon(painterResource(R.drawable.ic_copy), null, Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Copy to phone", style = MaterialTheme.typography.labelMedium)
                        }
                    } else Spacer(Modifier.height(8.dp))
                }
                IconButton(onClick = { LinkHub.clearTalkResult() }) {
                    Icon(Icons.Filled.Close, "Dismiss", tint = if (isError) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}
