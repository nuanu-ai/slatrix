package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.RoomListState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.LiveHomeScreen
import ai.nuanu.slatrix.ui.account.LocalConnection
import ai.nuanu.slatrix.ui.account.LocalConnectionRetry
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import android.app.Application
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.ParameterizedRobolectricTestRunner
import org.robolectric.ParameterizedRobolectricTestRunner.Parameters
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Home while the connection is down, at the size of the Slack reference captures and on a narrow phone with larger type. */
@RunWith(ParameterizedRobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w411dp-h914dp-420dpi")
class OfflineBannerScreenshots(private val dark: Boolean, private val connection: ConnectionState) {
    @get:Rule val compose = createComposeRule()

    @Test fun render() = capture("")

    @Config(qualifiers = "w320dp-h704dp-xhdpi", fontScale = 1.15f)
    @Test fun renderNarrow() = capture("-narrow")

    @Config(qualifiers = "w320dp-h704dp-xhdpi", fontScale = 1.15f)
    @Test fun renderChannel() = capture("-channel") {
        val rows = (1..12).map { n ->
            val sender = listOf("Mira", "Jordan", "Sam")[n % 3]
            ConversationMessage("m$n", "\$m$n", "@${sender.lowercase()}:example.org", sender, "Launch note number $n.", null,
                1_761_134_400_000L + n * 600_000L, MessageKind.Text, MessageSendState.Sent, false, sender.take(1), n % 3)
        }
        LiveChannelScreen(RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0, memberCount = 3),
            ConversationState(rows, loading = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
    }

    private fun capture(size: String, screen: @Composable () -> Unit = {
        val rooms = listOf(
            RoomSummary("!design:example.org", "design", false, "", UnreadBadge.Count("1"), "D", 0),
            RoomSummary("!general:example.org", "general", false, "", UnreadBadge.None, "G", 2),
            RoomSummary("!wm:example.org", "Wanda Moss", true, "", UnreadBadge.None, "WM", 1),
        )
        LiveHomeScreen("@alex:example.org", RoomListState(rooms, loading = false, spacesKnown = true), {}, {}, {})
    }) {
        compose.setContent {
            SlatrixTheme(dark = dark) {
                CompositionLocalProvider(LocalConnection provides connection, LocalConnectionRetry provides {}, content = screen)
            }
        }
        compose.waitUntil(5_000) { compose.onAllNodes(hasText(connection.label), useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        // Long enough for your own dot to go hollow, as it has by the time any of these shows.
        compose.mainClock.advanceTimeBy(UiMetrics.ConnectionNoticeMillis + 100)
        compose.waitForIdle()
        compose.onRoot().captureRoboImage("build/outputs/roborazzi/Connection-$connection$size-${if (dark) "dark" else "light"}.png")
    }

    companion object {
        @JvmStatic @Parameters(name = "dark={0} {1}")
        fun cases(): List<Array<Any>> = listOf(false, true).flatMap { dark ->
            listOf(ConnectionState.Reconnecting, ConnectionState.Offline, ConnectionState.Stalled).map { arrayOf(dark, it) }
        }
    }
}
