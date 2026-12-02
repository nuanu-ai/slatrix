package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextOverflow
import kotlin.math.PI
import kotlin.math.sin

/**
 * Quiet live status text with an optional breathing dot and a contrast-preserving specular sheen swept inside
 * the draw phase. Light glyphs brighten toward white and dark glyphs deepen toward black so contrast never drops
 * below the base text color on any theme or surface; when reduced motion is active no infinite animation runs.
 */
@Composable
fun ShimmerText(
    text: String,
    modifier: Modifier = Modifier,
    style: TextStyle,
    color: Color,
    showDot: Boolean = false,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val reduced = scope.coroutineContext.isMotionReduced(context)
    val sheen = remember(color) { shimmerSheenColor(color) }
    val phase: State<Float> = if (reduced) {
        remember { mutableFloatStateOf(0f) }
    } else {
        rememberInfiniteTransition(label = "shimmer").animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = ShimmerCycleMillis, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "shimmerPhase",
        )
    }

    Row(
        modifier = modifier,
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny),
    ) {
        if (showDot) {
            Box(
                Modifier
                    .size(UiMetrics.ShimmerDot)
                    .graphicsLayer {
                        if (reduced) {
                            alpha = DotMaxAlpha
                            scaleX = 1f
                            scaleY = 1f
                        } else {
                            val pulse = 0.5f - 0.5f * sin((phase.value * 2.0 * PI + PI / 2.0)).toFloat()
                            alpha = DotMinAlpha + (DotMaxAlpha - DotMinAlpha) * pulse
                            val scale = DotMinScale + (1f - DotMinScale) * pulse
                            scaleX = scale
                            scaleY = scale
                        }
                    }
                    .background(color, CircleShape),
            )
        }
        val sweep = if (reduced) {
            Modifier
        } else {
            Modifier
                .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
                .drawWithContent {
                    drawContent()
                    val width = size.width
                    if (width > 0f) {
                        val band = width * ShimmerBandShare
                        val center = -band + (width + 2f * band) * phase.value
                        drawRect(
                            brush = Brush.horizontalGradient(
                                colors = listOf(Color.Transparent, sheen, Color.Transparent),
                                startX = center - band,
                                endX = center + band,
                            ),
                            topLeft = Offset.Zero,
                            size = size,
                            blendMode = BlendMode.SrcAtop,
                        )
                    }
                }
        }
        Text(
            text = text,
            modifier = sweep,
            style = style,
            color = color,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/** Moves light glyphs toward white and dark glyphs toward black so [BlendMode.SrcAtop] strictly preserves or raises WCAG contrast. */
internal fun shimmerSheenColor(base: Color): Color =
    if (base.luminance() >= ShimmerLightGlyphThreshold) Color.White.copy(alpha = ShimmerLightSheenAlpha)
    else Color.Black.copy(alpha = ShimmerDarkSheenAlpha)

/** The effective glyph color at the center of the shimmer sweep when composited onto [base]. */
internal fun shimmerPeakColor(base: Color): Color {
    val peakRgb = shimmerSheenColor(base).compositeOver(base.copy(alpha = 1f))
    return peakRgb.copy(alpha = base.alpha)
}

private const val ShimmerCycleMillis = 1_800
private const val ShimmerLightGlyphThreshold = 0.35f
private const val ShimmerLightSheenAlpha = 0.50f
private const val ShimmerDarkSheenAlpha = 0.42f
private const val ShimmerBandShare = 0.36f
private const val DotMinAlpha = 0.48f
private const val DotMaxAlpha = 1f
private const val DotMinScale = 0.86f
