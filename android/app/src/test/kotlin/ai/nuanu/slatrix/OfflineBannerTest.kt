package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.RoomListState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveHomeScreen
import ai.nuanu.slatrix.ui.account.LiveYouScreen
import ai.nuanu.slatrix.ui.account.ProvideConnection
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.ui.designsystem.AppColors
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.test.onNodeWithContentDescription
import kotlin.math.abs
import android.app.Application
import androidx.compose.ui.test.hasAnySibling
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class OfflineBannerTest {
    @get:Rule val compose = createComposeRule()

    // capability: app.own-presence
    @Test fun yourOwnDotIsGreenWhileConnectedAndHollowOnceTheConnectionIsLost() {
        val connection = MutableStateFlow(ConnectionState.Connected)
        lateinit var view: View
        lateinit var colors: AppColors
        compose.setContent {
            view = LocalView.current
            SlatrixTheme {
                colors = SlatrixTheme.colors
                ProvideConnection(connection) { LiveHomeScreen("@alex:example.org", RoomListState(loading = false), {}, {}, {}) }
            }
        }
        val you = compose.onNodeWithContentDescription("You").fetchSemanticsNode().boundsInRoot
        // The dot's middle sits this far right and down from the avatar's.
        val reach = with(compose.density) { UiMetrics.HeaderAvatar.toPx() } * 0.42f
        fun dot(): Color {
            compose.waitForIdle()
            val picture = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also { view.draw(Canvas(it)) }
            return Color(picture.getPixel((you.center.x + reach).toInt(), (you.center.y + reach).toInt()))
        }
        fun near(a: Color, b: Color) = listOf(a.red - b.red, a.green - b.green, a.blue - b.blue).all { abs(it) < 0.02f }
        assertTrue("Green while connected", near(colors.presenceActive, dot()))
        connection.value = ConnectionState.Offline
        compose.mainClock.advanceTimeBy(UiMetrics.ConnectionNoticeMillis + 100)
        assertTrue("Hollow once the connection is lost", !near(colors.presenceActive, dot()))
        connection.value = ConnectionState.Connected
        compose.mainClock.advanceTimeBy(100)
        assertTrue("Green again once it's back", near(colors.presenceActive, dot()))
    }

    private val rooms = RoomListState(listOf(RoomSummary("!general:example.org", "general", false, "", UnreadBadge.None, "G", 0)),
        loading = false, spacesKnown = true)

    /** Whether what says this stands on the header's line, beside your avatar. */
    private fun inTheHeader(text: String): Boolean {
        val you = compose.onNodeWithContentDescription("You").fetchSemanticsNode().boundsInRoot
        val said = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot
        return said.top >= you.top && said.bottom <= you.bottom
    }

    // capability: app.offline-banner
    @Test fun theHeaderSaysItIsReconnectingInPlaceOfItsTitleAndABannerOffersToTryNowOnlyOnceThatHasTakenLong() {
        val connection = MutableStateFlow(ConnectionState.Reconnecting)
        var retried = false
        compose.setContent {
            SlatrixTheme { ProvideConnection(connection, { retried = true }) { LiveHomeScreen("@alex:example.org", rooms, {}, {}, {}) } }
        }
        val title = hasText("All conversations")
        compose.waitUntil(5_000) { compose.onAllNodes(title).fetchSemanticsNodes().isEmpty() }
        assertTrue(inTheHeader("Reconnecting…"))
        // While it reconnects there is nothing to press.
        compose.onNodeWithText("Try now").assertDoesNotExist()

        connection.value = ConnectionState.Stalled
        val stalled = hasText("Can’t connect. Still trying…")
        compose.waitUntil(5_000) { compose.onAllNodes(stalled).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(title).assertExists()
        compose.onNodeWithText("Try now").performClick()
        assertTrue(retried)
        connection.value = ConnectionState.Connected
        compose.waitUntil(5_000) { compose.onAllNodes(stalled).fetchSemanticsNodes().isEmpty() }
    }

    // capability: auth.sign-in
    @Test fun anExpiredSessionOffersToSignInAgainOverItsWorkspace() {
        var asked = false
        compose.setContent {
            SlatrixTheme { ProvideConnection(MutableStateFlow(ConnectionState.Reconnecting), onRetry = {}, onSignInAgain = { asked = true }) {
                LiveHomeScreen("@alex:example.org", RoomListState(loading = false), {}, {}, {}) } }
        }
        compose.onNodeWithText("Your session expired.").assertExists()
        // It is the one thing said: the header doesn't say it is reconnecting over it.
        compose.mainClock.advanceTimeBy(UiMetrics.ConnectionNoticeMillis + 100)
        compose.onNodeWithText("Reconnecting…").assertDoesNotExist()
        compose.onNodeWithText("Sign in again").performClick()
        assertTrue(asked)
    }

    // capability: app.offline-banner
    @Test fun theHeaderSaysOfflineOnceADropLastsNothingUnderItMovesAndItsTitleReturnsWithTheConnection() {
        val offline = MutableStateFlow(ConnectionState.Connected)
        compose.setContent {
            SlatrixTheme { ProvideConnection(offline) { LiveHomeScreen("@alex:example.org", rooms, {}, {}, {}) } }
        }
        val before = compose.onNodeWithText("general").fetchSemanticsNode().boundsInRoot
        val notice = hasText("You’re offline")

        offline.value = ConnectionState.Offline
        compose.waitForIdle()
        compose.onNode(notice).assertDoesNotExist()
        compose.waitUntil(5_000) { compose.onAllNodes(notice).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(inTheHeader("You’re offline"))
        assertEquals("Nothing under it moves", before, compose.onNodeWithText("general").fetchSemanticsNode().boundsInRoot)

        offline.value = ConnectionState.Connected
        compose.waitUntil(5_000) { compose.onAllNodes(notice).fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithText("All conversations").assertExists()
    }
}
