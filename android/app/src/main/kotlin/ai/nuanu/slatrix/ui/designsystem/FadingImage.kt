package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale

/**
 * A picture that fades in over [placeholder], or whatever holds its place, once it loads. One already loaded when its
 * row appears is there at once, and with the system's animations off so is a late one.
 */
@Composable
internal fun FadingImage(image: ImageBitmap?, modifier: Modifier = Modifier, contentScale: ContentScale = ContentScale.Crop,
    placeholder: ImageBitmap? = null) {
    val shown = animateFloatAsState(if (image == null) 0f else 1f, tween(UiMetrics.PictureFadeMillis, easing = LinearEasing), label = "picture")
    // Gone once covered, or it would show through a picture with clear parts.
    val covered by remember(shown) { derivedStateOf { shown.value == 1f } }
    if (placeholder != null && !covered) Image(placeholder, null, modifier, contentScale = ContentScale.FillBounds)
    image?.let { Image(it, null, modifier.graphicsLayer { alpha = shown.value }, contentScale = contentScale) }
}
