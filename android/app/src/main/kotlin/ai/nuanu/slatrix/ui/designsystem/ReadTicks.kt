package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics

/**
 * By your message's time, as messengers draw it: a clock while it is [sending], one tick once the server has it, two once
 * someone has [seen] it. All take the same room, which grows with the text beside them. [ink] is read as it draws.
 */
@Composable
fun ReadTicks(sending: Boolean, seen: Boolean, ink: () -> Color) {
    val scale = LocalDensity.current.fontScale
    // Each mark turns into the next in place, and only draws anew.
    val fade = Motion.ticks<Float>()
    val clock = animateFloatAsState(if (sending) 1f else 0f, fade)
    val pair = animateFloatAsState(if (seen && !sending) 1f else 0f, fade)
    Canvas(Modifier.padding(start = UiMetrics.TicksGap * scale).size(UiMetrics.TicksWidth * scale, UiMetrics.TicksHeight * scale)
        .semantics { contentDescription = if (sending) "Sending…" else if (seen) "Seen" else "Sent" }) {
        // Drawn on a 21 by 16 grid, each mark ending at its right edge; the second tick of a pair runs parallel to the first.
        fun p(x: Float, y: Float) = Offset(x * size.width / 21, y * size.height / 16)
        fun tick(start: Offset, corner: Offset, end: Offset) = Path().apply {
            moveTo(start.x, start.y)
            lineTo(corner.x, corner.y)
            lineTo(end.x, end.y)
        }
        val color = ink()
        val stroke = Stroke(size.width * 0.1f, cap = StrokeCap.Round, join = StrokeJoin.Round)
        if (clock.value > 0f) {
            drawCircle(color, p(0f, 6.5f).y, p(13.4f, 8f), clock.value, stroke)
            drawPath(tick(p(13.4f, 4.5f), p(13.4f, 8f), p(15.9f, 9.5f)), color, clock.value, stroke)
        }
        if (pair.value > 0f) {
            drawPath(tick(p(1f, 8.5f), p(5.5f, 13f), p(14f, 3f)), color, pair.value, stroke)
            drawPath(tick(p(10f, 11.5f), p(11.5f, 13f), p(20f, 3f)), color, pair.value, stroke)
        }
        val one = 1f - clock.value - pair.value
        if (one > 0f) drawPath(tick(p(7f, 8.5f), p(11.5f, 13f), p(20f, 3f)), color, one, stroke)
    }
}
