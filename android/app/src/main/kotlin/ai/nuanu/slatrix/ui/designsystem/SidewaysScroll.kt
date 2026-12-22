package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.foundation.gestures.ScrollableDefaults
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.scrollBy
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.LayoutDirection
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * Scrolls content wider than its message sideways, faded at an edge that hides more of it. Unlike [horizontalScroll]
 * alone, it leaves a drag it can't follow to the row, so a swipe right still replies while the content is at its start.
 */
@Composable
fun Modifier.scrollsSideways(): Modifier {
    val state = rememberScrollState()
    val fling = ScrollableDefaults.flingBehavior()
    val scope = rememberCoroutineScope()
    // The way the finger moves to see more.
    val onward = if (LocalLayoutDirection.current == LayoutDirection.Rtl) 1f else -1f
    return graphicsLayer {
        compositingStrategy = if (state.maxValue > 0) CompositingStrategy.Offscreen else CompositingStrategy.Auto
    }.drawWithContent {
        drawContent()
        val reach = UiMetrics.EdgeFade.toPx()
        fade(left = onward > 0, shown = 1f - (state.maxValue - state.value) / reach)
        fade(left = onward < 0, shown = 1f - state.value / reach)
    }.pointerInput(state, onward) {
        var flinging: Job? = null
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            flinging?.cancel()
            val velocity = VelocityTracker()
            val start = awaitHorizontalTouchSlopOrCancellation(down.id) { change, past ->
                // Just at the slop, what is past it is still 0 and has no direction.
                if (if ((change.position.x - down.position.x) * onward > 0) state.canScrollForward else state.canScrollBackward) {
                    change.consume()
                    state.dispatchRawDelta(past * onward)
                }
            } ?: return@awaitEachGesture
            val lifted = horizontalDrag(start.id) { change ->
                velocity.addPosition(change.uptimeMillis, change.position)
                state.dispatchRawDelta(change.positionChange().x * onward)
                change.consume()
            }
            if (lifted) flinging = scope.launch {
                state.scroll { with(fling) { performFling(velocity.calculateVelocity().x * onward) } }
            }
        }
    }.semantics {
        scrollBy { x, _ -> scope.launch { state.animateScrollBy(x) }; state.maxValue > 0 }
    }.horizontalScroll(state, enabled = false)
}

/** Fades one side of the content out, all the way while [shown] is 0 and not at all from 1. */
private fun ContentDrawScope.fade(left: Boolean, shown: Float) {
    if (shown >= 1f) return
    val reach = UiMetrics.EdgeFade.toPx()
    val edge = if (left) 0f else size.width
    val inside = if (left) reach else size.width - reach
    drawRect(
        Brush.horizontalGradient(0f to Color.Black, 1f to Color.Black.copy(alpha = shown.coerceAtLeast(0f)), startX = inside, endX = edge),
        topLeft = Offset(if (left) 0f else inside, 0f),
        size = Size(reach, size.height),
        blendMode = BlendMode.DstIn,
    )
}
