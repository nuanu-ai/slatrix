package ai.nuanu.slatrix.ui.designsystem

import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.test.junit4.createComposeRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35])
class FadingImageTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var view: View
    private val image = mutableStateOf<ImageBitmap?>(null)

    private fun show(first: ImageBitmap?) {
        compose.mainClock.autoAdvance = false
        image.value = first
        compose.setContent {
            view = LocalView.current
            Box(Modifier.fillMaxSize().background(Color.White)) {
                FadingImage(image.value, Modifier.fillMaxSize(), placeholder = picture(Color.Green))
            }
        }
        compose.mainClock.advanceTimeByFrame()
    }

    private fun picture(color: Color) = Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888).apply { eraseColor(color.toArgb()) }.asImageBitmap()

    private fun load(color: Color) {
        compose.runOnIdle { image.value = picture(color) }
        compose.waitForIdle()
    }

    private fun pixel() = compose.runOnIdle {
        val root = view.rootView
        Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) }.getPixel(root.width / 2, root.height / 2)
    }

    // capability: message.image
    @Test fun aPictureThatLoadsLateFadesInOverItsPlaceholder() {
        show(null)
        assertEquals("The placeholder holds its place", Color.Green.toArgb(), pixel())
        load(Color.Red)
        compose.mainClock.advanceTimeBy(60)
        val halfway = pixel()
        assertNotEquals("Still coming in", Color.Red.toArgb(), halfway)
        assertNotEquals("Already coming in", Color.Green.toArgb(), halfway)
        compose.mainClock.advanceTimeBy(500)
        assertEquals(Color.Red.toArgb(), pixel())
    }

    // capability: message.image
    @Test fun aPictureAlreadyLoadedIsThereAtOnce() {
        show(picture(Color.Red))
        assertEquals(Color.Red.toArgb(), pixel())
    }

    // capability: message.image
    @Test fun aPicturesClearPartsDoNotKeepShowingItsPlaceholder() {
        show(null)
        load(Color.Transparent)
        compose.mainClock.advanceTimeBy(500)
        assertEquals(Color.White.toArgb(), pixel())
    }
}
