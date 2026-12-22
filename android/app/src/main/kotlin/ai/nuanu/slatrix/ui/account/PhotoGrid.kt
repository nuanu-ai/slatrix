package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.ui.designsystem.FadingImage
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathOperation
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.addOutline
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.boundsInParent
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.platform.ViewConfiguration
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.min

/** What a grid's photos answer to, each for itself. */
internal class PhotoActions(
    val onView: (ConversationMessage, tile: Pair<Int, Int>) -> Unit,
    val onMenu: (ConversationMessage) -> Unit,
    /** The finger comes down on a photo, before anything else hears of it. */
    val onTouch: (ConversationMessage) -> Unit = {},
    /** Where a photo shows, or the tile that stands for it; null once it is gone. */
    val onPlaced: (ConversationMessage, LayoutCoordinates?) -> Unit = { _, _ -> },
    val onShowReactions: (ConversationMessage) -> Unit = {},
    /** Null inside a thread, where a photo starts no other. */
    val onOpenReplies: ((String, Int) -> Unit)? = null,
)

/**
 * One sender's run of pictures, from `photoGrids`: two above, up to three below, and how many more on the last. A new
 * picture only ever divides the row below, so the ones above stay put while an album arrives. [lit] is outlined at
 * [strength] from 0 to 1, read as it draws; one without a tile of its own lights the last.
 */
@Composable
internal fun PhotoGrid(photos: List<ConversationMessage>, shape: Shape, load: PictureLoader, actions: PhotoActions, modifier: Modifier = Modifier,
    lit: ConversationMessage? = null, strength: () -> Float = { 0f }) {
    val shown = photos.take(PHOTOS_SHOWN)
    val color = SlatrixTheme.colors.highlight.copy(alpha = 1f)
    // Where the lit tile is in the grid.
    var ring by remember { mutableStateOf<Rect?>(null) }
    BoxWithConstraints(modifier) {
        val width = min(maxWidth, UiMetrics.PhotoGridMax)
        val height = width * UiMetrics.PhotoRow
        Column(Modifier.width(width).clip(shape).ringed(shape, color, { ring.takeIf { lit != null } }, strength),
            verticalArrangement = Arrangement.spacedBy(UiMetrics.PhotoGap)) {
            for (row in listOf(shown.take(2), shown.drop(2))) if (row.isNotEmpty()) {
                Row(Modifier.fillMaxWidth().height(height), horizontalArrangement = Arrangement.spacedBy(UiMetrics.PhotoGap)) {
                    for (photo in row) key(photo.id) {
                        val index = shown.indexOf(photo)
                        // By its place, not its width, so no later picture makes it load again: the third starts out alone in its row.
                        val tile = with(LocalDensity.current) { (if (index == 2) width else width / 2).roundToPx() to height.roundToPx() }
                        // The last tile stands for every photo from it on.
                        val held = if (index == shown.lastIndex) photos.drop(index) else listOf(photo)
                        val placed = Modifier.onPlaced { place ->
                            held.forEach { actions.onPlaced(it, place) }
                            if (held.any { it.id == lit?.id }) ring = place.parentLayoutCoordinates?.let { row -> place.boundsInParent().translate(row.boundsInParent().topLeft) }
                        }
                        held.forEach { key(it.id) { DisposableEffect(Unit) { onDispose { actions.onPlaced(it, null) } } } }
                        Photo(held, "Photo ${index + 1} of ${photos.size}", tile, load, actions, placed.weight(1f).fillMaxHeight())
                    }
                }
            }
        }
    }
}

@Composable
private fun Photo(held: List<ConversationMessage>, label: String, tile: Pair<Int, Int>, load: PictureLoader, actions: PhotoActions, modifier: Modifier) {
    val message = held.first()
    val more = held.size - 1
    val attachment = message.attachment ?: return
    val colors = SlatrixTheme.colors
    val loaded = pictureState(attachment, tile.first, tile.second, false, allowAnimation = false, load)
    val reactions = held.flatMap { it.reactions }.groupBy { it.key }.map { (_, same) ->
        same.first().copy(count = same.sumOf { it.count }, mine = same.any { it.mine }, senders = same.flatMap { it.senders }.distinct())
    }
    val root = held.filter { it.eventId != null && it.shownThread != null }.maxByOrNull { it.shownThread?.lastReplyAt ?: 0 }
    val touch by rememberUpdatedState { actions.onTouch(message) }
    Box(modifier.background(colors.sunken)
        .semantics { contentDescription = listOfNotNull(label, "$more more".takeIf { more > 0 }).joinToString(", ") }
        .pointerInput(Unit) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false, PointerEventPass.Initial); touch() } }
        .combinedClickable(onClickLabel = "View image", onLongClickLabel = "Message actions", role = Role.Image, onLongClick = { actions.onMenu(message) },
            onClick = { actions.onView(message, tile) }), contentAlignment = Alignment.Center) {
        if (loaded.settled && loaded.bitmap == null) Icon(Icons.Outlined.Image, null, Modifier.size(UiMetrics.LargeIcon), tint = colors.textSecondary)
        else FadingImage(loaded.bitmap, Modifier.fillMaxSize(), placeholder = blurred(attachment))
        if (more > 0) Box(Modifier.fillMaxSize().background(colors.mediaShade))
        else message.uploadProgress?.let {
            CircularProgressIndicator({ it }, Modifier.background(colors.mediaShade, CircleShape).padding(UiMetrics.GapTiny).size(UiMetrics.LargeIcon),
                color = colors.onMedia, trackColor = colors.onMedia.copy(alpha = 0f))
        }
        val thread = root?.shownThread.takeIf { actions.onOpenReplies != null }
        val type = MaterialTheme.typography
        // The time's room at the foot, and as many lines of chips above as leave some for how many more there are.
        val foot = with(LocalDensity.current) { type.labelSmall.lineHeight.toDp() } + UiMetrics.GapSmall
        val lines = if (more == 0) Int.MAX_VALUE else with(LocalDensity.current) {
            ((tile.second - foot.toPx() - type.headlineSmall.fontSize.toPx()) / (type.labelMedium.lineHeight.toPx() + UiMetrics.GapSmall.toPx())).toInt().coerceAtLeast(1)
        }
        Column(Modifier.fillMaxSize()) {
            Exact { FlowRow(maxLines = lines) {
                // A few of the emoji people chose, and how many reactions they all make.
                if (reactions.isNotEmpty()) {
                    val emoji = reactions.take(REACTIONS_SHOWN).joinToString("") { it.key }
                    val count = "${reactions.sumOf { it.count }}"
                    Chip(count, "$emoji $count", "See who reacted", { actions.onShowReactions(message.copy(reactions = reactions)) }) {
                        // As many as fit whole; the rest would go on the next line.
                        Text(emoji, Modifier.weight(1f, fill = false), style = type.labelMedium, maxLines = 1, overflow = TextOverflow.Clip)
                    }
                }
                if (thread != null) {
                    val replies = if (thread.replies == 1) "1 reply" else "${thread.replies} replies"
                    Chip("${thread.replies}", replies, "View thread", { root?.eventId?.let { actions.onOpenReplies?.invoke(it, thread.replies) } },
                        Modifier.semantics { if (thread.unread) stateDescription = "Unread replies" }, dot = thread.unread) {
                        Icon(Icons.Outlined.ChatBubbleOutline, null, Modifier.size(UiMetrics.TimeMark * LocalDensity.current.fontScale), tint = colors.onMedia)
                    }
                }
            } }
            if (more > 0) Box(Modifier.weight(1f).fillMaxWidth().then(if (reactions.isEmpty() && thread == null) Modifier else Modifier.padding(bottom = foot)),
                contentAlignment = Alignment.Center) {
                Text("+$more", Modifier.wrapContentHeight(unbounded = true), style = type.headlineSmall, color = colors.onMedia)
            }
        }
    }
}

/** Outlines the part of [shape] that [tile] takes, inside its edge, which is round only where the grid is. */
private fun Modifier.ringed(shape: Shape, color: Color, tile: () -> Rect?, strength: () -> Float) = drawWithContent {
    drawContent()
    val light = strength()
    val rect = tile()?.takeIf { light > 0f } ?: return@drawWithContent
    val grid = Path().apply { addOutline(shape.createOutline(size, layoutDirection, this@drawWithContent)) }
    val edge = Path.combine(PathOperation.Intersect, grid, Path().apply { addRect(rect) })
    clipPath(edge) { drawPath(edge, color, alpha = light, style = Stroke(UiMetrics.LineGap.toPx() * 2)) }
}

/** Buttons that answer only where they are: with more room around them, as Android gives small ones, they would take the photo's taps. */
@Composable
private fun Exact(content: @Composable () -> Unit) {
    val usual = LocalViewConfiguration.current
    val exact = remember(usual) { object : ViewConfiguration by usual { override val minimumTouchTargetSize get() = DpSize.Zero } }
    CompositionLocalProvider(LocalViewConfiguration provides exact, content)
}

/** What people answered a photo with, small enough to leave it in view. */
@Composable
private fun Chip(text: String, spoken: String, action: String, onClick: () -> Unit, modifier: Modifier = Modifier, dot: Boolean = false,
    mark: @Composable RowScope.() -> Unit) {
    val colors = SlatrixTheme.colors
    // The room around it takes the finger too.
    Row(modifier.clip(MaterialTheme.shapes.small).clickable(onClickLabel = action, role = Role.Button, onClick = onClick).padding(UiMetrics.GapTiny)
        .background(colors.mediaShade, MaterialTheme.shapes.small).padding(horizontal = UiMetrics.GapTiny),
        Arrangement.spacedBy(UiMetrics.TicksGap), Alignment.CenterVertically) {
        mark()
        Text(text, Modifier.semantics { contentDescription = spoken }, style = MaterialTheme.typography.labelMedium, color = colors.onMedia, maxLines = 1)
        if (dot) Box(Modifier.padding(start = UiMetrics.TicksGap).size(UiMetrics.GapSmall).background(colors.onMedia, CircleShape))
    }
}

private const val PHOTOS_SHOWN = 5
private const val REACTIONS_SHOWN = 3

/** The corners a picture takes [inset] inside [bubble], so both curves share a center. */
internal class InsideBubble(private val bubble: Shape, private val inset: Dp) : Shape {
    override fun createOutline(size: Size, layoutDirection: LayoutDirection, density: Density): Outline {
        val edge = with(density) { inset.toPx() }
        val outer = bubble.createOutline(Size(size.width + 2 * edge, size.height + 2 * edge), layoutDirection, density)
        val round = (outer as? Outline.Rounded)?.roundRect ?: return Outline.Rectangle(Rect(Offset.Zero, size))
        fun inner(corner: CornerRadius) = CornerRadius((corner.x - edge).coerceAtLeast(0f))
        return Outline.Rounded(RoundRect(0f, 0f, size.width, size.height, inner(round.topLeftCornerRadius),
            inner(round.topRightCornerRadius), inner(round.bottomRightCornerRadius), inner(round.bottomLeftCornerRadius)))
    }
}
