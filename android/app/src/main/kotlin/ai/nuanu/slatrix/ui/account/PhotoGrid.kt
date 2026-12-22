package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.ui.designsystem.FadingImage
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.min

/**
 * One sender's run of pictures, from `photoGrids`: two above, up to three below, and how many more on the last. A new
 * picture only ever divides the row below, so the ones above stay put while an album arrives. A tap opens a picture
 * and a long press acts on it alone; [time] is the last one's, over the grid's end corner.
 */
@Composable
internal fun PhotoGrid(photos: List<ConversationMessage>, shape: Shape, load: PictureLoader, onLongPress: (ConversationMessage) -> Unit,
    onView: (ConversationMessage, tile: Pair<Int, Int>) -> Unit, modifier: Modifier = Modifier, time: @Composable () -> Unit) {
    val shown = photos.take(PHOTOS_SHOWN)
    BoxWithConstraints(modifier) {
        val width = min(maxWidth, UiMetrics.PhotoGridMax)
        val height = width * UiMetrics.PhotoRow
        Column(Modifier.width(width).clip(shape), verticalArrangement = Arrangement.spacedBy(UiMetrics.PhotoGap)) {
            for (row in listOf(shown.take(2), shown.drop(2))) if (row.isNotEmpty()) {
                Row(Modifier.fillMaxWidth().height(height), horizontalArrangement = Arrangement.spacedBy(UiMetrics.PhotoGap)) {
                    for (photo in row) key(photo.id) {
                        val index = shown.indexOf(photo)
                        // By its place, not its width, so no later picture makes it load again: the third starts out alone in its row.
                        val tile = with(LocalDensity.current) { (if (index == 2) width else width / 2).roundToPx() to height.roundToPx() }
                        Photo(photo, "Photo ${index + 1} of ${photos.size}", if (index == shown.lastIndex) photos.size - shown.size else 0, tile, load,
                            { onLongPress(photo) }, { onView(photo, tile) }, Modifier.weight(1f).fillMaxHeight())
                    }
                }
            }
        }
        Box(Modifier.align(Alignment.BottomEnd).padding(UiMetrics.GapSmall)
            .background(SlatrixTheme.colors.mediaShade, MaterialTheme.shapes.small).padding(horizontal = UiMetrics.GapTiny)) { time() }
    }
}

@Composable
private fun Photo(message: ConversationMessage, label: String, more: Int, tile: Pair<Int, Int>, load: PictureLoader, onLongPress: () -> Unit,
    onView: () -> Unit, modifier: Modifier) {
    val attachment = message.attachment ?: return
    val colors = SlatrixTheme.colors
    val loaded = pictureState(attachment, tile.first, tile.second, false, allowAnimation = false, load)
    // A few of the emoji people chose, and how many reactions they all make.
    val reactions = message.reactions.takeIf { it.isNotEmpty() && more == 0 }?.let { all ->
        all.take(REACTIONS_SHOWN).joinToString("") { it.key } + " " + all.sumOf { it.count }
    }
    Box(modifier.background(colors.sunken)
        .semantics { contentDescription = listOfNotNull(label, reactions, "$more more".takeIf { more > 0 }).joinToString(", ") }
        .combinedClickable(onClickLabel = "View image", onLongClickLabel = "Message actions", role = Role.Image, onLongClick = onLongPress,
            onClick = onView), contentAlignment = Alignment.Center) {
        if (loaded.settled && loaded.bitmap == null) Icon(Icons.Outlined.Image, null, Modifier.size(UiMetrics.LargeIcon), tint = colors.textSecondary)
        else FadingImage(loaded.bitmap, Modifier.fillMaxSize(), placeholder = blurred(attachment))
        if (more > 0) Box(Modifier.fillMaxSize().background(colors.mediaShade), contentAlignment = Alignment.Center) {
            Text("+$more", style = MaterialTheme.typography.headlineSmall, color = colors.onMedia)
        }
        else message.uploadProgress?.let {
            CircularProgressIndicator({ it }, Modifier.background(colors.mediaShade, CircleShape).padding(UiMetrics.GapTiny).size(UiMetrics.LargeIcon),
                color = colors.onMedia, trackColor = colors.onMedia.copy(alpha = 0f))
        }
        // Up here it never meets the time.
        reactions?.let {
            Text(it, Modifier.align(Alignment.TopStart).padding(UiMetrics.GapTiny).background(colors.mediaShade, MaterialTheme.shapes.small)
                .padding(horizontal = UiMetrics.GapTiny), style = MaterialTheme.typography.labelMedium, color = colors.onMedia, maxLines = 1)
        }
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
