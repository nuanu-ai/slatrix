package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ThreadFeedItem
import ai.nuanu.slatrix.core.ThreadFeedMessage
import ai.nuanu.slatrix.core.ThreadFeedState
import ai.nuanu.slatrix.ui.account.ActivityScreen
import ai.nuanu.slatrix.ui.account.ThreadsFeed
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class ThreadsFeedScreenTest {
    @get:Rule val compose = createComposeRule()

    // capability: threads.feed
    @Test fun activitysThreadsFilterListsYourThreadsAndOpensOne() {
        val thread = ThreadFeedItem("!design:example.org", "design", false, "\$root",
            ThreadFeedMessage("Sam", "S", 0, "Shall we ship?", 1_000), ThreadFeedMessage("Mira", "M", 1, "Yes, Friday", 2_000),
            replies = 3, unread = true)
        var opened: ThreadFeedItem? = null
        compose.setContent {
            SlatrixTheme {
                ActivityScreen(emptyList(), {}, { opened = it }) { onOpenThread, unreadOnly ->
                    ThreadsFeed(ThreadFeedState(listOf(thread), loading = false), unreadOnly, onOpenThread = onOpenThread)
                }
            }
        }
        compose.onNodeWithText("Shall we ship?").assertDoesNotExist()
        compose.onNodeWithText("Threads").performClick()
        compose.onNodeWithText("#design").assertExists()
        compose.onNodeWithText("Yes, Friday", substring = true).assertExists()
        compose.onNodeWithText("3 replies").assertExists()
        compose.onNodeWithText("Shall we ship?").performClick()
        compose.runOnIdle { assertEquals(thread, opened) }
    }

    // capability: threads.feed
    @Test fun theUnreadsChipFiltersThreadsFeedToUnreadThreadsOnly() {
        val unread = ThreadFeedItem("!design:example.org", "design", false, "\$a",
            ThreadFeedMessage("Sam", "S", 0, "Unread thread", 2_000), ThreadFeedMessage("Mira", "M", 1, "New reply", 3_000),
            replies = 1, unread = true)
        val read = ThreadFeedItem("!general:example.org", "general", false, "\$b",
            ThreadFeedMessage("Sam", "S", 0, "Read thread", 1_000), ThreadFeedMessage("Alex", "A", 2, "Done", 1_500),
            replies = 1, unread = false)
        compose.setContent {
            SlatrixTheme {
                ActivityScreen(emptyList(), {}, {}) { onOpenThread, unreadOnly ->
                    ThreadsFeed(ThreadFeedState(listOf(unread, read), loading = false), unreadOnly, onOpenThread = onOpenThread)
                }
            }
        }
        compose.onNodeWithText("Threads").performClick()
        compose.onNodeWithText("Unread thread").assertExists()
        compose.onNodeWithText("Read thread").assertExists()

        compose.onNodeWithText("Unreads").performClick()
        compose.onNodeWithText("Unread thread").assertExists()
        compose.onNodeWithText("Read thread").assertDoesNotExist()

        compose.onNodeWithText("Unreads").performClick()
        compose.onNodeWithText("Read thread").assertExists()
    }

    // capability: threads.feed
    @Test fun markAllReadShowsOnlyWhenUnreadThreadsExistAndInvokesCallback() {
        val unread = ThreadFeedItem("!design:example.org", "design", false, "\$a",
            ThreadFeedMessage("Sam", "S", 0, "Unread thread", 2_000), ThreadFeedMessage("Mira", "M", 1, "New reply", 3_000),
            replies = 1, unread = true)
        val read = unread.copy(unread = false)
        val state = androidx.compose.runtime.mutableStateOf(ThreadFeedState(listOf(read), loading = false))
        var marked = 0
        compose.setContent {
            SlatrixTheme {
                ThreadsFeed(state.value, onOpenThread = {}, onMarkAllRead = { marked++ })
            }
        }
        compose.onNodeWithText("Mark all read").assertDoesNotExist()
        compose.runOnIdle { state.value = ThreadFeedState(listOf(unread), loading = false) }
        compose.waitForIdle()
        compose.onNodeWithText("Mark all read").performClick()
        compose.runOnIdle { assertEquals(1, marked) }
    }
}
