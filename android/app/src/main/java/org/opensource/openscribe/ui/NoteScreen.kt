package org.opensource.openscribe.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.byValue
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import org.opensource.openscribe.sync.WriteError

/** A note, ready to type in. Everything is saved as it is typed (see [AppModel]). */
@Composable
fun NoteScreen(note: OpenDocument.Note, onBack: () -> Unit, onDelete: () -> Unit, onDiscard: () -> Unit) {
    val problem by note.draft.problem.collectAsStateWithLifecycle()
    val copied by note.draft.copied.collectAsStateWithLifecycle()
    val base by note.draft.base.collectAsStateWithLifecycle()
    val days = rememberDays()
    val bodyFocus = remember { FocusRequester() }
    var focused by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(note) {
        if (note.isNew && !focused) bodyFocus.requestFocus()
        focused = true
    }

    Column(Modifier.fillMaxSize()) {
        DocumentHeader(null, onBack) {
            IconButton(onDelete, Modifier.size(48.dp)) { Icon(FlowIcons.Delete, "Delete note", Modifier.size(21.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
        val message = problem?.let(::saveProblem) ?: if (copied) "This note was also changed on another device. Your version is this copy." else null
        if (message != null) Text(
            message, Modifier.padding(horizontal = Gutter).padding(bottom = 8.dp).semantics { liveRegion = LiveRegionMode.Polite },
            style = FlowText.small, color = if (problem != null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Field(
            note.title, "Title", FlowText.document, Modifier.fillMaxWidth().heightIn(min = 48.dp),
            // A title is one line, however long. Enter goes on to the text.
            input = InputTransformation.byValue { _, typed -> if ('\n' in typed) typed.toString().replace('\n', ' ') else typed },
            limits = TextFieldLineLimits.MultiLine(maxHeightInLines = 3), action = ImeAction.Next, onNext = { bodyFocus.requestFocus() },
        )
        base?.let { Text(days.moment(it.document.createdAt), Modifier.padding(horizontal = Gutter), style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        Field(note.body, "Write something", FlowText.body, Modifier.weight(1f).fillMaxWidth().focusRequester(bodyFocus))
    }

    note.stuck?.let { error ->
        AlertDialog(
            onDismissRequest = { note.stuck = null },
            title = { Text("This note isn't saved") },
            text = { Text(saveProblem(error)) },
            confirmButton = { TextButton({ note.stuck = null }) { Text("Keep editing") } },
            dismissButton = { TextButton({ note.stuck = null; onDiscard() }) { Text("Leave without saving") } },
        )
    }
}

private fun saveProblem(error: WriteError): String = when (error) {
    WriteError.TOO_LONG -> "It is too long to save. Move part of it to another note."
    WriteError.STORAGE -> "This phone couldn't save it. Free up some space, then try again."
    WriteError.NO_LIBRARY -> "The account it belongs to isn't on this phone anymore. Copy the text to keep it."
    else -> "It couldn't be saved."
}

@Composable
private fun Field(
    state: TextFieldState, label: String, style: TextStyle, modifier: Modifier, input: InputTransformation? = null,
    limits: TextFieldLineLimits = TextFieldLineLimits.Default, action: ImeAction = ImeAction.Unspecified, onNext: (() -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    BasicTextField(
        state, modifier.semantics { contentDescription = label }, inputTransformation = input, lineLimits = limits,
        textStyle = style.copy(color = colors.onSurface), cursorBrush = SolidColor(colors.primary), scrollState = rememberScrollState(),
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = action),
        onKeyboardAction = onNext?.let { next -> androidx.compose.foundation.text.input.KeyboardActionHandler { next() } },
        decorator = { field ->
            Box(Modifier.padding(horizontal = Gutter, vertical = 10.dp)) {
                if (state.text.isEmpty()) Text(label, style = style, color = colors.onSurfaceVariant)
                field()
            }
        },
    )
}
