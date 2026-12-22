package ai.nuanu.slatrix.ui.designsystem

import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.unit.dp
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
@Config(application = Application::class, sdk = [35], qualifiers = "w320dp-h704dp-xhdpi")
class SidewaysScrollTest {
    @get:Rule val compose = createComposeRule()

    // The gap between two columns can sit right at the edge, where there is nothing to fade.
    // capability: message.tables
    @Test fun anEdgeThatHidesMoreShowsItEvenOverEmptySpace() {
        lateinit var view: View
        compose.setContent {
            view = LocalView.current
            SlatrixTheme {
                Box(Modifier.fillMaxSize().background(SlatrixTheme.colors.canvas).scrollsSideways()) { Box(Modifier.width(1_000.dp)) }
            }
        }
        fun edges() = compose.runOnIdle {
            val root = view.rootView
            val image = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) }
            listOf(1, root.width / 2, root.width - 2).map { image.getPixel(it, root.height / 2) }
        }
        edges().let { (start, middle, end) ->
            assertEquals("Nothing is hidden at the start", middle, start)
            assertNotEquals("More is hidden at the end", middle, end)
        }
        compose.onNode(SemanticsMatcher.keyIsDefined(SemanticsActions.ScrollBy)).performSemanticsAction(SemanticsActions.ScrollBy) { it(5_000f, 0f) }
        edges().let { (start, middle, end) ->
            assertNotEquals("More is hidden at the start", middle, start)
            assertEquals("Nothing is hidden at the end", middle, end)
        }
    }
}
