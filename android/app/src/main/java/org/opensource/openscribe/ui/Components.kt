package org.opensource.openscribe.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.opensource.openscribe.sync.Account
import org.opensource.openscribe.sync.AccountState

/** The space at the sides of the approved screens. */
val Gutter = 18.dp

/** Text sizes of the approved screens that Material's scale doesn't have. */
object FlowText {
    val screen = style(22.sp, 27.sp, FontWeight.SemiBold)
    val document = style(19.sp, 24.sp, FontWeight.SemiBold)
    val strong = style(15.sp, 21.sp, FontWeight.SemiBold)
    val body = style(15.sp, 22.sp)
    val item = style(14.sp, 20.sp)
    val small = style(13.sp, 19.sp)

    /** Every line is as tall as it says. Compose would cut the first and last short, which pulls single lines together. */
    fun style(size: TextUnit, line: TextUnit, weight: FontWeight? = null) = TextStyle(
        fontSize = size, lineHeight = line, fontWeight = weight,
        lineHeightStyle = LineHeightStyle(LineHeightStyle.Alignment.Center, LineHeightStyle.Trim.None),
    )
}

/** Small words about a problem. The palette's plain red is too light to read at this size on the light background. */
val problemColor: Color @Composable get() = MaterialTheme.colorScheme.onErrorContainer

/** The title row of Library and Talk. */
@Composable
fun ScreenHeader(title: String, modifier: Modifier = Modifier, actions: @Composable RowScope.() -> Unit) {
    Row(
        modifier.fillMaxWidth().statusBarsPadding().padding(start = Gutter, end = 10.dp, top = 2.dp).heightIn(min = 52.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, Modifier.weight(1f).semantics { heading() }, style = FlowText.screen)
        actions()
    }
}

/** Opens the account sheet. Shows who is signed in by their initial. */
@Composable
fun AccountButton(state: AccountState, onClick: () -> Unit) {
    val account = (state as? AccountState.SignedIn)?.account
    IconButton(onClick = onClick, Modifier.size(48.dp).semantics { contentDescription = "Account" }) {
        Box(
            Modifier.size(32.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primaryContainer),
            contentAlignment = Alignment.Center,
        ) {
            val color = MaterialTheme.colorScheme.onPrimaryContainer
            val initial = account?.let(::initial)
            if (initial == null) Icon(FlowIcons.Person, null, Modifier.size(20.dp), tint = color)
            // As big as the circle allows, whatever the font scale.
            else with(LocalDensity.current) { Text(initial, color = color, style = FlowText.style(14.dp.toSp(), 18.dp.toSp(), FontWeight.SemiBold), maxLines = 1) }
        }
    }
}

private fun initial(account: Account): String? {
    val name = account.name.ifBlank { account.email }.trim()
    if (name.isEmpty()) return null
    return name.substring(0, name.offsetByCodePoints(0, 1)).uppercase()
}

@Composable
fun PrimaryButton(text: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true) {
    Button(onClick, modifier.fillMaxWidth().heightIn(min = 50.dp), enabled = enabled, shape = RoundedCornerShape(25.dp), contentPadding = ButtonPadding) {
        Text(text, style = FlowText.strong, textAlign = TextAlign.Center)
    }
}

@Composable
fun SecondaryButton(text: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    OutlinedButton(
        onClick, modifier.fillMaxWidth().heightIn(min = 50.dp), shape = RoundedCornerShape(25.dp), border = flowBorder(), contentPadding = ButtonPadding,
        colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.onSurface),
    ) { Text(text, style = FlowText.strong, textAlign = TextAlign.Center) }
}

private val ButtonPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp)

/** The card of the approved screens. */
@Composable
fun FlowCard(modifier: Modifier = Modifier, onClick: (() -> Unit)? = null, content: @Composable () -> Unit) {
    val shape = RoundedCornerShape(16.dp)
    Surface(
        modifier.fillMaxWidth().clip(shape).then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier),
        shape = shape, color = MaterialTheme.colorScheme.surfaceContainer, border = flowBorder(), content = content,
    )
}

/** Something the person should know or do, above a list. */
@Composable
fun NoticeCard(text: String, action: String?, onAction: () -> Unit, modifier: Modifier = Modifier) {
    FlowCard(modifier) {
        Row(Modifier.padding(start = 15.dp, end = if (action == null) 15.dp else 4.dp).heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(text, Modifier.weight(1f).padding(vertical = 10.dp), style = FlowText.small)
            if (action != null) TextButton(onAction) { Text(action) }
        }
    }
}

/** A title, an explanation and a switch, all one control. */
@Composable
fun SwitchRow(title: String, detail: String, checked: Boolean, onChange: (Boolean) -> Unit, modifier: Modifier = Modifier) {
    Row(
        modifier.fillMaxWidth().toggleable(checked, role = Role.Switch, onValueChange = onChange).padding(horizontal = 15.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = FlowText.strong)
            Text(detail, style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.width(14.dp))
        Switch(checked, onCheckedChange = null)
    }
}

/** One of a few exclusive choices, side by side: the choice on the Talk screen. */
@Composable
fun <T> Segments(options: List<Pair<T, String>>, selected: T, onSelect: (T) -> Unit, modifier: Modifier = Modifier) {
    val outer = RoundedCornerShape(26.dp)
    Row(
        modifier.fillMaxWidth().clip(outer).background(MaterialTheme.colorScheme.surfaceContainer)
            .border(flowBorder(), outer).padding(horizontal = 4.dp).selectableGroup(),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        options.forEach { (value, label) ->
            val on = value == selected
            Box(
                Modifier.weight(1f).heightIn(min = 48.dp).clip(RoundedCornerShape(22.dp))
                    .selectable(on, role = Role.RadioButton) { onSelect(value) }.padding(vertical = 4.dp)
                    .clip(RoundedCornerShape(22.dp)).background(if (on) MaterialTheme.colorScheme.primaryContainer else Color.Transparent)
                    .heightIn(min = 40.dp).padding(horizontal = 6.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    label, style = FlowText.item, textAlign = TextAlign.Center,
                    fontWeight = if (on) FontWeight.SemiBold else FontWeight.Normal,
                    color = if (on) MaterialTheme.colorScheme.onPrimaryContainer else MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

/** The words in the middle of an empty list. */
@Composable
fun EmptyMessage(title: String, detail: String?, modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 48.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(title, style = FlowText.strong, textAlign = TextAlign.Center)
        if (detail != null) Text(
            detail, Modifier.padding(top = 4.dp), style = FlowText.small, textAlign = TextAlign.Center,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

/** One line of a list row that never wraps. */
@Composable
fun OneLine(text: String, style: TextStyle, color: Color = MaterialTheme.colorScheme.onSurface) =
    Text(text, style = style, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis)
