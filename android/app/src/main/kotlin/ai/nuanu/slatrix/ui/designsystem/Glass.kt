package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.node.DrawModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.invalidateDraw
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.dp
import dev.chrisbanes.haze.HazeState
import dev.chrisbanes.haze.HazeStyle
import dev.chrisbanes.haze.HazeTint
import dev.chrisbanes.haze.hazeEffect
import dev.chrisbanes.haze.hazeSource
import dev.chrisbanes.haze.rememberHazeState

/**
 * Whether frosted glass runs live backdrop blur in this subtree. Covered and sliding-out pages set this to `false` so
 * overlapping pages fall back to a translucent solid tint instead of stacking GPU blur passes during transitions.
 */
val LocalGlassActive = compositionLocalOf { true }

/** What a [glass] surface blurs: mark it with [glassSource], and keep the glass outside it. */
@Composable
fun rememberGlass(): HazeState = rememberHazeState()

@Composable
fun Modifier.glassSource(state: HazeState): Modifier = if (LocalGlassActive.current) hazeSource(state) else this

/**
 * Frosted glass: what scrolls beneath, blurred and washed with [tint], inside [shape] with a hairline edge. With
 * [lifted] it floats over the screen on a soft shadow, as the tab capsule does.
 */
@Composable
fun Modifier.glass(state: HazeState, tint: Color, shape: Shape, lifted: Boolean = false): Modifier {
    val colors = SlatrixTheme.colors
    val fill = if (LocalGlassActive.current) {
        Modifier.hazeEffect(state, HazeStyle(backgroundColor = colors.canvas, tint = HazeTint(tint), blurRadius = UiMetrics.GlassBlur, noiseFactor = 0f))
    } else {
        Modifier.background(tint)
    }
    return (if (lifted) shadow(UiMetrics.GlassLift, shape, ambientColor = colors.glassShadow, spotColor = colors.glassShadow) else this)
        .clip(shape)
        .then(fill)
        .border(UiMetrics.Hairline, colors.glassEdge, shape)
}

/** A chat's glass across the screen, with a hairline toward the messages: under the header, or [atFoot] over the composer. */
@Composable
fun Modifier.glassBar(state: HazeState, atFoot: Boolean = false): Modifier {
    val colors = SlatrixTheme.colors
    val fill = if (LocalGlassActive.current) {
        Modifier.hazeEffect(state, HazeStyle(backgroundColor = colors.canvas, tint = HazeTint(colors.glassHeader), blurRadius = UiMetrics.GlassBlur,
            noiseFactor = 0f))
    } else {
        Modifier.background(colors.glassHeader)
    }
    return then(fill).drawWithContent {
        drawContent()
        val y = if (atFoot) 0f else size.height
        drawLine(colors.glassEdge, Offset(0f, y), Offset(size.width, y), UiMetrics.Hairline.toPx())
    }
}

/** Stands a new sheet off the wallpaper, close to it, so on a deeper shadow than what floats over the screen. */
@Composable
fun Modifier.sheetLift(shape: Shape): Modifier {
    val shade = SlatrixTheme.colors.glassShadow.copy(alpha = 1f)
    return shadow(UiMetrics.SheetLift, shape, clip = false, ambientColor = shade, spotColor = shade)
}

/** A bubble's fill in [shape], skipping the edge pass when [edge] is transparent. */
fun Modifier.bubble(shape: Shape, fill: Color, edge: Color): Modifier = this then BubbleElement(shape, fill, edge)

// An element compared by value, so recomposing a bubble's row, or the composer on every keystroke, leaves it alone.
private data class BubbleElement(val shape: Shape, val fill: Color, val edge: Color) : ModifierNodeElement<BubbleNode>() {
    override fun create() = BubbleNode(shape, fill, edge)
    override fun update(node: BubbleNode) {
        node.shape = shape
        node.fill = fill
        node.edge = edge
        node.outline = null
        node.invalidateDraw()
    }
}

private class BubbleNode(var shape: Shape, var fill: Color, var edge: Color) : Modifier.Node(), DrawModifierNode {
    var outline: Outline? = null
    private var outlineSize = Size.Unspecified

    override fun ContentDrawScope.draw() {
        if (outline == null || outlineSize != size) {
            outline = shape.createOutline(size, layoutDirection, this)
            outlineSize = size
        }
        val outline = outline!!
        if (edge.alpha > 0f) translate(top = UiMetrics.Hairline.toPx() * 2) { drawOutline(outline, edge) }
        drawOutline(outline, fill)
        drawContent()
    }
}

/**
 * A chat bubble, rounded all round except toward its author: a corner that meets the same author's bubble above or
 * below is tighter, and the last of a run ends in the tail, tighter still, so a run reads as one and ends once.
 */
fun bubbleShape(own: Boolean, grouped: Boolean, last: Boolean): RoundedCornerShape {
    val round = DesignTokens.radii.getValue("bubble").dp
    val joined = DesignTokens.radii.getValue("small").dp
    val tail = DesignTokens.radii.getValue("extraSmall").dp
    val top = if (grouped) joined else round
    val bottom = if (last) tail else joined
    return if (own) RoundedCornerShape(round, top, bottom, round) else RoundedCornerShape(top, round, round, bottom)
}
