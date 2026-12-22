package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale

/**
 * A picture that fades in once it loads, as [placeholder] fades out or over whatever else holds its place. One already
 * loaded when its row appears is there at once, and with the system's animations off so is a late one.
 */
@Composable
internal fun FadingImage(image: ImageBitmap?, modifier: Modifier = Modifier, contentScale: ContentScale = ContentScale.Crop,
    placeholder: ImageBitmap? = null) {
    val shown = animateFloatAsState(if (image == null) 0f else 1f, tween(UiMetrics.PictureFadeMillis, easing = LinearEasing), label = "picture")
    val fading by remember(shown) { derivedStateOf { shown.value < 1f } }
    // Added up in a layer of their own, the two shares always make a whole, so what is behind never shows through.
    val mixed = placeholder != null && fading
    Box(if (mixed) modifier.graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen } else modifier, propagateMinConstraints = true) {
        if (mixed) Image(placeholder, null, Modifier.graphicsLayer { alpha = 1f - shown.value }, contentScale = ContentScale.FillBounds)
        image?.let {
            Image(it, null, Modifier.graphicsLayer { alpha = shown.value; if (mixed) blendMode = BlendMode.Plus }, contentScale = contentScale)
        }
    }
}
