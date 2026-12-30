package org.opensource.openscribe.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp

/** The outlined icons of docs/mockups/phone-library.html, on a 24 unit grid. */
object FlowIcons {
    val Note = icon("M6 3h9l4 4v14H6zM9 12h7M9 16h5")
    val Meeting = icon(
        "M12.4 8a3.4 3.4 0 1 1-6.8 0a3.4 3.4 0 1 1 6.8 0M3 20c0-3.6 2.6-6 6-6s6 2.4 6 6" +
            "M15.5 5a3.2 3.2 0 0 1 0 6.2M17.5 14.4c2.2.8 3.5 2.9 3.5 5.6"
    )
    val Mic = icon("M12 3a3 3 0 0 1 3 3v5a3 3 0 0 1-6 0V6a3 3 0 0 1 3-3zM5.5 11.5a6.5 6.5 0 0 0 13 0M12 18v3", 1.5f)
    val Clipboard = icon("M7 5h10a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2zM9 5V3h6v2")
    val Library = icon("M4 5h16M4 12h16M4 19h10")
    val Search = icon("M17.5 11a6.5 6.5 0 1 1-13 0a6.5 6.5 0 1 1 13 0M16 16l4.5 4.5")
    val Back = icon("M14 5l-7 7l7 7")
    val Add = icon("M12 5v14M5 12h14")
    val Close = icon("M6 6l12 12M18 6L6 18")
    val Delete = icon("M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13M10 11v5M14 11v5")
    val Person = icon("M15.6 8a3.6 3.6 0 1 1-7.2 0a3.6 3.6 0 1 1 7.2 0M5 20c0-3.8 3-6.2 7-6.2s7 2.4 7 6.2")

    private fun icon(path: String, stroke: Float = 1.7f): ImageVector =
        ImageVector.Builder(defaultWidth = 24.dp, defaultHeight = 24.dp, viewportWidth = 24f, viewportHeight = 24f).addPath(
            pathData = addPathNodes(path), stroke = SolidColor(Color.Black), strokeLineWidth = stroke,
            strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round,
        ).build()
}
