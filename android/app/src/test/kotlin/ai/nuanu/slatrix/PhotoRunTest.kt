package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageReaction
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeLeft
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import kotlin.math.abs

/** A run of photos in the real conversation: one row, though everything the conversation does is about one of its messages. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "en-rUS-w320dp-h704dp-xhdpi")
class PhotoRunTest {
    @get:Rule val compose = createComposeRule()
    private var state by mutableStateOf(ConversationState())
    private val read = mutableListOf<String>()
    private val seen = mutableListOf<String?>()
    private val loads = mutableListOf<String>()
    private val asked = mutableListOf<String>()

    @Before fun larger() = RuntimeEnvironment.setFontScale(1.15f)

    private fun text(index: Int) = ConversationMessage("t$index", "\$t$index", "@sam:example.org", "Sam", "Message $index", null, at(index), MessageKind.Text,
        MessageSendState.Sent, false, "S", 1)
    private fun texts(range: IntRange) = range.map(::text)
    private fun at(index: Int) = 1_700_000_000_000L + index * 60_000L

    /** One of Mira's photos, seconds after the one before. */
    private fun photo(index: Int, after: Int = 0) = ConversationMessage("p$index", "\$p$index", "@mira:example.org", "Mira", "photo$index.jpg", null,
        at(after) + index * 1_000L, MessageKind.Attachment, MessageSendState.Sent, false, "M", 0, grouped = index > 0,
        attachment = MessageAttachment(MessageAttachment.Kind.Image, "photo$index.jpg", "image/jpeg", 1_024, 800, 600, TestMediaSource("photo$index")))
    private fun photos(count: Int, after: Int = 0) = List(count) { photo(it, after) }

    @androidx.compose.runtime.Composable
    private fun Screen(threadRoot: String?) = SlatrixTheme {
        LiveChannelScreen(RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0), state, ComposerState(loading = false),
            {}, {}, {}, { asked += "older" }, { read += it }, {}, {}, {}, onOpenThread = { asked += "thread $it" }, threadRoot = threadRoot,
            actions = MessageActions(onQuote = { asked += "reply ${it.id}" }, onForward = { asked += "forward ${it.id}" }),
            loadPicture = { picture, _, _, _ -> loads += picture.name; null }, onOpenReplies = { root, _ -> asked += "thread $root" },
            onHighlightSeen = { seen += it.eventId }, onLanded = { state = state.copy(landed = true) })
    }

    private fun show(opened: ConversationState, threadRoot: String? = null) {
        state = opened.copy(loading = false)
        compose.setContent { Screen(threadRoot) }
        compose.waitForIdle()
    }

    private fun tile(place: Int, of: Int) = compose.onNodeWithContentDescription("Photo $place of $of", substring = true)
    private fun bounds(place: Int, of: Int) = tile(place, of).fetchSemanticsNode().boundsInRoot
    private fun top(message: String) = compose.onNodeWithText(message, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot.top

    // capability: message.photo-grid
    @Test fun aRunOfPhotosIsOneGridAndAPhotoThatJoinsItMovesNoneOfTheOthers() {
        show(ConversationState(texts(1..30) + photos(3, after = 31), hasMore = false))
        val first = bounds(1, 3)
        assertEquals("Side by side", first.top, bounds(2, 3).top)
        state = state.copy(rows = state.rows + photo(3, after = 31))
        compose.waitForIdle()
        assertEquals("At the newest, in the same place", first, bounds(1, 4))
        assertEquals("And none loads again", listOf("photo0.jpg", "photo1.jpg", "photo2.jpg", "photo3.jpg"), loads)
        assertEquals("What joined is read", "\$p3", read.last())
    }

    // capability: message.photo-grid
    @Test fun aPhotoThatJoinsAGridBelowTheReaderLeavesTheReaderInPlace() {
        show(ConversationState(texts(1..30) + photos(2, after = 31) + texts(40..42), hasMore = false))
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(3)
        compose.waitForIdle()
        val before = top("Message 30")
        val rows = state.rows.toMutableList().apply { add(32, photo(2, after = 31)) }
        compose.runOnIdle { state = state.copy(rows = rows) }
        compose.waitForIdle()
        tile(3, 3).assertExists()
        assertEquals(before, top("Message 30"), 1f)
    }

    // capability: message.photo-grid
    // capability: conversation.jump-to-message
    @Test fun aJumpToAPhotoShowsItsGridWhereverInItThePhotoIs() {
        show(ConversationState(texts(1..30) + photos(7, after = 31) + texts(40..80), hasMore = false, highlight = "\$p2"))
        tile(3, 7).assertIsDisplayed()
        compose.waitUntil { seen.isNotEmpty() }
        assertEquals(listOf("\$p2"), seen.distinct())

        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        tile(1, 7).assertDoesNotExist()
        state = state.copy(highlight = "\$p6", jump = 1, landed = false)
        compose.waitForIdle()
        tile(5, 7).assertIsDisplayed()
        compose.waitUntil { "\$p6" in seen }
    }

    // capability: message.photo-grid
    // capability: conversation.unread-line
    @Test fun theNewLineStartsAGridOfItsOwn() {
        show(ConversationState(texts(1..30) + photos(6, after = 31), hasMore = false, firstUnread = "\$p2", startsAtUnread = true))
        compose.onNodeWithText("New").assertIsDisplayed()
        val line = compose.onNodeWithText("New").fetchSemanticsNode().boundsInRoot
        assertTrue("The read ones end above it", bounds(2, 2).bottom <= line.top)
        assertTrue("The unread ones start under it", bounds(1, 4).top >= line.bottom)
    }

    // capability: message.photo-grid
    @Test fun theReadersPlaceInAGridIsKeptWhenThePhoneTurns() {
        state = ConversationState(texts(1..30) + photos(4, after = 31) + texts(40..80), loading = false, hasMore = false)
        val restoration = StateRestorationTester(compose)
        restoration.setContent { Screen(null) }
        // Past the end's own item and the forty-one messages after the photos.
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(42)
        val before = bounds(4, 4)
        restoration.emulateSavedInstanceStateRestore()
        assertEquals(before, bounds(4, 4))
    }

    // capability: message.photo-grid
    // capability: conversation.jump-to-message
    @Test fun aJumpToAPhotoFromAnotherOldPlaceEasesInFromTheFirstFrame() {
        show(ConversationState(texts(100..160), hasMore = false))
        compose.runOnIdle { state = state.copy(rows = texts(100..160), focused = true) }
        // Where the photos will be once their rows are in.
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(40)
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread {
            state = state.copy(rows = texts(1..30) + photos(4, after = 31) + texts(40..80), highlight = "\$p2", jump = 1)
            Snapshot.sendApplyNotifications()
        }
        val way = List(30) { compose.mainClock.advanceTimeByFrame(); tile(3, 4).fetchSemanticsNode().positionInRoot.y }
        assertTrue("$way", abs(way.first() - way.last()) in 100f..330f)
        compose.mainClock.autoAdvance = true
    }

    // capability: message.photo-grid
    // capability: thread.open
    @Test fun olderRepliesThatJoinTheFrontOfAGridLeaveTheReaderInPlace() {
        val photos = photos(4, after = 11)
        show(ConversationState(listOf(text(0)) + photos.drop(2) + texts(20..60), hasMore = false, replies = 50), threadRoot = "\$t0")
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(2)
        compose.waitForIdle()
        assertTrue("The grid is the row the list holds on to", bounds(1, 2).bottom > 0)
        val before = top("Message 21")
        compose.runOnIdle { state = state.copy(rows = listOf(text(0)) + texts(1..10) + photos + texts(20..60)) }
        compose.waitForIdle()
        assertEquals(before, top("Message 21"), 1f)
    }

    // capability: message.photo-grid
    // capability: conversation.history
    @Test fun aScreenOfGridsAsksForOlderMessages() {
        show(ConversationState(photos(12), hasMore = true))
        assertTrue("older" in asked)
    }

    // capability: message.photo-grid
    @Test fun aPhotoInAGridAnswersForItself() {
        show(ConversationState(photos(3), hasMore = false))
        tile(2, 3).performTouchInput { down(center); repeat(14) { moveBy(Offset(16f, 0f)) }; up() }
        compose.waitForIdle()
        assertEquals("A swipe replies to it", listOf("reply p1"), asked)
        asked.clear()

        tile(1, 3).performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").performClick()
        compose.waitForIdle()
        assertEquals("Its menu is about it", listOf("thread \$p0"), asked)
    }

    // capability: message.photo-grid
    // capability: message.media-viewer
    @Test fun theViewerGoesOnToThePhotosAGridHasNoRoomFor() {
        show(ConversationState(photos(7), hasMore = false))
        compose.onNodeWithContentDescription("Photo 5 of 7, 2 more").performClick()
        repeat(2) {
            compose.onNode(isDialog()).performTouchInput { swipeLeft() }
            compose.waitForIdle()
        }
        compose.onNodeWithContentDescription("Forward").performClick()
        assertEquals(listOf("forward p6"), asked)
    }

    // capability: message.photo-grid
    // capability: message.thread-summary
    @Test fun aPhotosReactionsAndRepliesShowOnItsTile() {
        val replies = MessageThread(3, "Sam", at(40))
        show(ConversationState(photos(7).map { when (it.id) {
            "p1" -> it.copy(reactions = listOf(MessageReaction("🎉", 2, false, listOf("@sam:example.org", "@lee:example.org"))), thread = replies)
            "p5" -> it.copy(thread = replies.copy(replies = 1))
            else -> it
        } }, hasMore = false, names = mapOf("@sam:example.org" to "Sam Okafor", "@lee:example.org" to "Lee Park")))
        val chips = compose.onNodeWithText("3", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        assertTrue("On the photo they are about", bounds(2, 7).let { it.contains(chips.topLeft) && it.contains(chips.bottomRight - Offset(1f, 1f)) })
        compose.onNodeWithContentDescription("3 replies").performClick()
        compose.onNodeWithContentDescription("1 reply").performClick()
        assertEquals("Also when it is behind the last one", listOf("thread \$p1", "thread \$p5"), asked)
        compose.onNodeWithContentDescription("🎉 2").performClick()
        compose.onNodeWithText("Sam Okafor and Lee Park").assertIsDisplayed()
    }

    // capability: message.photo-grid
    // capability: message.seen
    @Test fun aGridSaysItIsSendingUntilAllOfItIsAndAPhotoThatFailsLeavesIt() {
        fun mine(states: List<MessageSendState>) = photos(states.size).mapIndexed { index, photo ->
            photo.copy(own = true, senderId = "@you:example.org", sendState = states[index],
                eventId = photo.eventId.takeIf { states[index] == MessageSendState.Sent }) }
        val sent = MessageSendState.Sent
        val sending = MessageSendState.Sending
        show(ConversationState(mine(listOf(sending, sending, sent)), "@you:example.org", hasMore = false))
        fun marks(label: String) = compose.onAllNodesWithContentDescription(label, useUnmergedTree = true).fetchSemanticsNodes().size
        assertEquals(1, marks("Sending…"))
        state = state.copy(rows = mine(listOf(sent, sent, sent)))
        compose.waitForIdle()
        assertEquals(0, marks("Sending…"))
        state = state.copy(rows = mine(listOf(sent, sent, MessageSendState.Failed)))
        compose.waitForIdle()
        tile(2, 2).assertIsDisplayed()
        compose.onNodeWithContentDescription("photo2.jpg").assertIsDisplayed()
        assertEquals(1, marks("Not sent"))
    }

    // capability: message.photo-grid
    // capability: thread.open
    @Test fun aThreadsRepliesMakeGridsButNeverWithItsRoot() {
        show(ConversationState(photos(4), hasMore = false, replies = 3), threadRoot = "\$p0")
        compose.onNodeWithContentDescription("photo0.jpg").assertIsDisplayed()
        val bar = compose.onNodeWithText("3 replies").fetchSemanticsNode().boundsInRoot
        assertTrue(bounds(1, 3).top >= bar.bottom)
        assertFalse("The root has no grid", compose.onAllNodesWithContentDescription("of 4", substring = true).fetchSemanticsNodes().isNotEmpty())
    }
}
