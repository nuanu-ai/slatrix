package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageReaction
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.core.ReplyPreview
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.LocalConnection
import ai.nuanu.slatrix.ui.account.LocalPictures
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.account.SessionPictures
import ai.nuanu.slatrix.ui.account.dayLabel
import ai.nuanu.slatrix.ui.account.timeLabel
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.view.View
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.click
import androidx.compose.ui.test.doubleClick
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeLeft
import androidx.compose.ui.test.swipeRight
import java.io.ByteArrayOutputStream
import java.util.Base64
import kotlin.math.abs
import kotlinx.coroutines.awaitCancellation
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
    /** What a picture loads, by its name; nothing unless a test says. */
    private var bytes: suspend (String) -> ByteArray? = { null }
    private lateinit var root: View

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
        root = LocalView.current
        CompositionLocalProvider(LocalPictures provides remember { SessionPictures() }, LocalConnection provides ConnectionState.Connected) { LiveChannelScreen(RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0), state, ComposerState(loading = false),
            {}, {}, {}, { asked += "older" }, { read += it }, {}, {}, {}, onOpenThread = { asked += "thread $it" }, threadRoot = threadRoot,
            actions = MessageActions(listOf("👍"), onReact = { message, key -> asked += "$key ${message.id}" }, onQuote = { asked += "reply ${it.id}" },
                onForward = { asked += "forward ${it.id}" }, onDelete = { asked += "delete ${it.id}" }), onLoadNewer = { asked += "newer $it" },
            loadPicture = { picture, _, _, _ -> loads += picture.name; bytes(picture.name) }, onOpenReplies = { root, _ -> asked += "thread $root" },
            onHighlightSeen = { seen += it.eventId }, onOpenMessage = { asked += "open $it"; state = state.copy(highlight = it, jump = state.jump + 1, landed = false) }, onLanded = { state = state.copy(landed = true) }) }
    }

    private fun show(opened: ConversationState, threadRoot: String? = null) {
        state = opened.copy(loading = false)
        compose.setContent { Screen(threadRoot) }
        compose.waitForIdle()
    }

    private fun tile(place: Int, of: Int) = compose.onNodeWithContentDescription("Photo $place of $of", substring = true)
    private fun bounds(place: Int, of: Int) = tile(place, of).fetchSemanticsNode().boundsInRoot
    /** A picture of one [color], so a test can tell whose is where. */
    private fun solid(color: Int) = ByteArrayOutputStream().also {
        Bitmap.createBitmap(64, 64, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }.compress(Bitmap.CompressFormat.PNG, 100, it)
    }.toByteArray()
    private fun drawn() = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) }
    private fun Bitmap.at(place: Offset) = getPixel(place.x.toInt(), place.y.toInt())
    private fun ConversationMessage.deleted() = copy(kind = MessageKind.Deleted, body = "", attachment = null)
    private fun change(id: String, to: (ConversationMessage) -> ConversationMessage) = compose.runOnIdle {
        state = state.copy(rows = state.rows.map { if (it.id == id) to(it as ConversationMessage) else it })
    }
    private fun top(message: String) = compose.onNodeWithText(message, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot.top

    // capability: message.photo-grid
    @Test fun aRunOfPhotosIsOneGridAndAPhotoThatJoinsItMovesNoneOfTheOthers() {
        show(ConversationState(texts(1..30) + photos(3, after = 31), hasMore = false))
        assertEquals("Read as it opens", listOf("\$p2"), read)
        val first = bounds(1, 3)
        assertEquals("Side by side", first.top, bounds(2, 3).top)
        state = state.copy(rows = state.rows + photo(3, after = 31))
        compose.waitForIdle()
        assertEquals("At the newest, in the same place", first, bounds(1, 4))
        assertEquals("And none loads again", listOf("photo0.jpg", "photo1.jpg", "photo2.jpg", "photo3.jpg"), loads)
        assertEquals("What joined is read", "\$p3", read.last())
        for (index in 4..6) {
            compose.runOnIdle { state = state.copy(rows = state.rows + photo(index, after = 31)) }
            compose.waitForIdle()
            assertEquals("With a tile of its own or behind the last", "\$p$index", read.last())
        }
    }

    // capability: message.photo-grid
    // capability: conversation.jump-to-message
    @Test fun aPhotoIsStillSeenOnceAnOlderOneTakesItsRowOver() {
        show(ConversationState(texts(1..30) + photos(4, after = 31).drop(1), hasMore = false))
        compose.runOnIdle { state = state.copy(rows = texts(1..30) + photos(4, after = 31), highlight = "\$p2") }
        compose.waitForIdle()
        assertEquals(listOf("\$p2"), seen.distinct())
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
        swipeToReply(2, 3)
        assertEquals("A swipe replies to it", listOf("reply p1"), asked)
        asked.clear()

        tile(1, 3).performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").performClick()
        compose.waitForIdle()
        assertEquals("Its menu is about it", listOf("thread \$p0"), asked)
    }

    private fun swipeToReply(place: Int, of: Int) {
        tile(place, of).performTouchInput { down(center); repeat(14) { moveBy(Offset(16f, 0f)) }; up() }
        compose.waitForIdle()
    }

    // capability: message.photo-grid
    @Test fun aPhotoOnItsWayAgainKeepsNoneOfTheOthersFromAnswering() {
        show(ConversationState(photos(3).map { if (it.id == "p0") it.copy(own = true, eventId = null, sendState = MessageSendState.Sending) else it.copy(own = true) }, hasMore = false))
        swipeToReply(1, 3)
        assertEquals("Nothing can quote it yet", emptyList<String>(), asked)
        swipeToReply(2, 3)
        assertEquals(listOf("reply p1"), asked)
    }

    // capability: message.photo-grid
    // capability: message.media-viewer
    @Test fun aChangeTheServerRefusesIsSaidOverTheViewer() {
        show(ConversationState(photos(3), hasMore = false))
        tile(2, 3).performClick()
        compose.runOnIdle { state = state.copy(notice = "Couldn’t delete this message.") }
        compose.onNode(hasText("Couldn’t delete this message.") and hasAnyAncestor(isDialog())).assertIsDisplayed()
        compose.runOnIdle { state = state.copy(notice = null) }
        compose.onNode(hasText("Couldn’t delete this message.")).assertDoesNotExist()
    }

    // capability: message.photo-grid
    // capability: message.media-viewer
    @Test fun aPhotoStillUploadingOffersNoMoreUntilThereIsSomethingToDo() {
        val sent = photo(1).copy(own = true)
        show(ConversationState(listOf(photo(0), sent.copy(eventId = null, sendState = MessageSendState.Sending)), hasMore = false))
        tile(2, 2).performClick()
        compose.onNodeWithContentDescription("More").assertDoesNotExist()
        change("p1") { sent.copy(eventId = null, sendState = MessageSendState.Failed) }
        compose.onNodeWithContentDescription("More").assertIsDisplayed()
        change("p1") { sent }
        compose.onNodeWithContentDescription("More").assertIsDisplayed()
    }

    /** The viewer on a narrow phone says when a photo was sent and which one it is, whatever gives way to that. */
    private fun theViewerSaysTimeAndPlace() {
        show(ConversationState(photos(7), hasMore = false))
        tile(3, 7).performClick()
        val said = compose.onNodeWithText("3/7", substring = true, useUnmergedTree = true)
        val layouts = mutableListOf<TextLayoutResult>()
        said.performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertTrue(layouts.single().layoutInput.text.contains(timeLabel(photo(2).timestamp)))
        val lines = layouts.single().multiParagraph
        assertFalse("All of it", lines.didExceedMaxLines)
        assertTrue("and none past its edge", (0 until lines.lineCount).all { lines.getLineRight(it) <= layouts.single().size.width })
        assertTrue(said.fetchSemanticsNode().boundsInRoot.right <= compose.onNodeWithContentDescription("More").fetchSemanticsNode().boundsInRoot.left)
    }

    // capability: message.media-viewer
    @Test fun theViewerSaysTheTimeAndThePlaceOnANarrowPhone() = theViewerSaysTimeAndPlace()

    // capability: message.media-viewer
    @Test fun theViewerSaysTheTimeAndThePlaceAtTheLargestText() {
        RuntimeEnvironment.setFontScale(2f)
        theViewerSaysTimeAndPlace()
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
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Forward").performClick()
        compose.waitForIdle()
        assertEquals(listOf("forward p6"), asked)
        compose.onNodeWithContentDescription("More").assertDoesNotExist()
    }

    // capability: message.photo-grid
    // capability: message.media-viewer
    @Test fun aPhotoBehindTheLastTileIsReactedToAndDeletedFromTheViewer() {
        show(ConversationState(photos(7).map { it.copy(own = true) }, hasMore = false))
        compose.onNodeWithContentDescription("Photo 5 of 7, 2 more").performClick()
        compose.onNode(isDialog()).performTouchInput { swipeLeft() }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithContentDescription("React with 👍").performClick()
        compose.waitForIdle()
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Delete message").performScrollTo().performClick()
        compose.onNodeWithText("Delete").performClick()
        compose.waitForIdle()
        assertEquals(listOf("👍 p5", "delete p5"), asked)

        compose.onNode(isDialog()).performTouchInput { doubleClick() }
        change("p5") { it.deleted() }
        compose.waitForIdle()
        compose.onNodeWithText("6/6", substring = true).assertExists()
        compose.onNode(isDialog()).performTouchInput { swipeRight() }
        compose.waitForIdle()
        compose.onNodeWithText("5/6", substring = true).assertExists()
        compose.onNode(isDialog()).performTouchInput { swipeLeft() }
        compose.waitForIdle()

        val last = state.rows.last() as ConversationMessage
        change("p6") { it.deleted() }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("More").assertDoesNotExist()
        change("p6") { last }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("More").assertDoesNotExist()
    }

    // capability: message.photo-grid
    // capability: message.reactions.show
    @Test fun theLastTileShowsTheReactionsToThePhotosBehindIt() {
        val sam = "@sam:example.org"
        val lee = "@lee:example.org"
        show(ConversationState(photos(7).map { when (it.id) {
            "p5" -> it.copy(reactions = listOf(MessageReaction("🎉", 2, false, listOf(sam, lee))))
            "p6" -> it.copy(reactions = listOf(MessageReaction("🎉", 1, false, listOf(sam)), MessageReaction("👀", 1, false, listOf(lee))))
            else -> it
        } }, hasMore = false, names = mapOf(sam to "Sam Okafor", lee to "Lee Park")))
        compose.onNodeWithContentDescription("🎉👀 4").performClick()
        compose.onNodeWithText("Sam Okafor and Lee Park").assertIsDisplayed()
        compose.onNodeWithText("Lee Park").assertIsDisplayed()
    }

    /** The last tile with all it can say: reactions, a thread, how many more there are and the time. */
    private fun fullLastTile() {
        show(ConversationState(photos(7).map { when (it.id) {
            "p5" -> it.copy(thread = MessageThread(12, "Sam", at(40), unread = true), reactions = listOf(MessageReaction("🎉", 2, false, listOf("@sam:example.org"))))
            "p6" -> it.copy(reactions = listOf(MessageReaction("👀", 3, false, listOf("@sam:example.org")), MessageReaction("👍", 1, false, listOf("@lee:example.org"))))
            else -> it
        } }, hasMore = false))
        val count = said("6")
        assertTrue("The count shows whole", count.width > 0 && count.right < bounds(5, 7).right)
        assertTrue("The number is below it", said("+2").center.y > count.bottom)
        assertTrue("and above the time", said("+2").center.y < said(timeLabel(photo(6).timestamp)).top)
    }
    private fun said(text: String) = compose.onNodeWithText(text, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot

    // capability: message.photo-grid
    @Test fun whatTheLastTileSaysNeverRunsTogether() {
        fullLastTile()
        assertTrue(said("+2").center.y > said("12").bottom)
        val under = said("12").bottomCenter + Offset(0f, 12f)
        compose.onRoot().performTouchInput { click(under) }
        compose.onNode(isDialog()).assertExists("A tap right under the thread opens the photo")
        assertEquals(emptyList<String>(), asked)
    }

    // capability: message.photo-grid
    @Test fun theLastTilesNumbersStillShowAtTheLargestText() {
        RuntimeEnvironment.setFontScale(2f)
        fullLastTile()
        assertTrue("With an emoji before the count", said("🎉👀👍").width > 0)
    }

    // capability: message.photo-grid
    // capability: conversation.history
    @Test fun olderMessagesStillLoadOnceAGridComesApart() {
        show(ConversationState(texts(1..80) + photos(3, after = 81), hasMore = true))
        assertFalse("Too far away yet", "older" in asked)
        change("p1") { it.copy(sendState = MessageSendState.Failed) }
        compose.waitForIdle()
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(78)
        compose.waitForIdle()
        assertTrue("older" in asked)
    }

    // capability: message.photo-grid
    // capability: conversation.history
    @Test fun newerMessagesGoOnLoadingWhenAPageOnlyAddsToTheGrid() {
        show(ConversationState(texts(1..30) + photos(2, after = 31), hasMore = false, focused = true))
        assertTrue("$asked", asked.any { it.startsWith("newer") })
        asked.clear()
        state = state.copy(rows = state.rows + photo(2, after = 31))
        compose.waitForIdle()
        assertTrue("$asked", asked.any { it.startsWith("newer") })
    }

    // capability: message.photo-grid
    // capability: conversation.history
    @Test fun aLongGridReachesTheNewestMessagesByItsNewestPhoto() {
        show(ConversationState(photos(7), hasMore = false, focused = true))
        assertEquals(listOf("newer \$p6"), asked)
    }

    // capability: message.photo-grid
    // capability: conversation.read
    @Test fun aPhotoIsReadOnceItsOwnTileShows() {
        show(ConversationState(texts(1..30) + photos(4, after = 31), hasMore = false, highlight = "\$t5"))
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(2)
        compose.waitForIdle()
        assertTrue("The grid begins to show", bounds(1, 4).top < root.height)
        assertTrue("Its newest photo does not", bounds(4, 4).run { isEmpty || top >= root.height })
        assertEquals(emptyList<String>(), read)
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(1)
        compose.waitForIdle()
        assertEquals("\$p3", read.last())
    }

    private fun below(count: Int) = compose.onAllNodesWithContentDescription(
        if (count == 1) "1 new message, jump to recent" else "$count new messages, jump to recent").fetchSemanticsNodes().isNotEmpty()
    private fun scrollTo(index: Int) { compose.onNode(hasScrollToIndexAction()).performScrollToIndex(index); compose.waitForIdle() }
    private val composer get() = compose.onNode(hasSetTextAction()).fetchSemanticsNode().boundsInRoot.top

    // capability: message.photo-grid
    // capability: conversation.new-below
    @Test fun photosThatComeBelowCountOneByOneUntilTheirOwnTilesShow() {
        show(ConversationState(texts(1..30), hasMore = false))
        scrollTo(20)
        compose.runOnIdle { state = state.copy(rows = state.rows + photos(3, after = 31)) }
        compose.waitForIdle()
        assertTrue("Each of them counts", below(3))
        read.clear()
        // The grid is laid out right behind the composer.
        scrollTo(2)
        assertTrue("None shows yet", below(3))
        var steps = 0
        while (below(3) && steps++ < 60) { compose.onNode(hasScrollToIndexAction()).performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, -10f) }; compose.waitForIdle() }
        assertTrue("The two above have been seen, the one below them has not", below(1))
        assertTrue("and it is still behind the composer", bounds(3, 3).let { it.isEmpty || it.top >= composer - 40f })
        assertEquals(emptyList<String>(), read)
        scrollTo(0)
        assertEquals("\$p2", read.last())
        scrollTo(20)
        assertTrue("Nothing is left", listOf(1, 2, 3).none(::below))
    }

    // capability: message.photo-grid
    // capability: conversation.new-below
    @Test fun whatIsLeftUnderTheNewLineCountsEachPhoto() {
        show(ConversationState(texts(1..60) + photos(3, after = 61), hasMore = false, firstUnread = "\$t31", startsAtUnread = true))
        val last = (31..60).last { n -> compose.onAllNodesWithText("Message ${n - 1}", useUnmergedTree = true).fetchSemanticsNodes().any { !it.boundsInRoot.isEmpty && it.boundsInRoot.bottom < composer } }
        assertTrue("Message $last is the last on screen", below(60 - last + 3))
    }

    // capability: message.photo-grid
    // capability: conversation.back-from-quote
    @Test fun aQuoteOfAPhotoLeadsToItsGridAndBack() {
        val reply = text(60).copy(replyTo = ReplyPreview("\$p2", ReplyPreview.State.Ready, "Mira", "Quoted photo"))
        show(ConversationState(texts(1..20) + photos(4, after = 21) + texts(40..59) + reply + texts(61..80), hasMore = false))
        scrollTo(18)
        compose.onNodeWithText("Quoted photo", substring = true, useUnmergedTree = true).performClick()
        compose.waitForIdle()
        tile(3, 4).assertIsDisplayed()
        compose.onNodeWithContentDescription("Back to where you were").performClick()
        compose.waitForIdle()
        assertEquals(listOf("open \$p2", "open \$t60"), asked)
        compose.onNodeWithText("Message 60", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("Back to where you were").assertDoesNotExist()
    }

    // capability: message.photo-grid
    // capability: conversation.floating-date
    @Test fun theDayFloatsOverAGridWithNoDayAboveItLoaded() {
        show(ConversationState(photos(7) + texts(40..70), hasMore = true))
        val header = compose.onNodeWithContentDescription("Back").fetchSemanticsNode().boundsInRoot.bottom
        scrollTo(31)
        compose.mainClock.advanceTimeBy(3_000)
        compose.mainClock.autoAdvance = false
        val list = compose.onNode(hasScrollToIndexAction())
        list.performTouchInput { down(center); moveBy(Offset(0f, -40f)); moveBy(Offset(0f, -20f)) }
        repeat(60) { if (bounds(1, 7).top >= header) { list.performTouchInput { moveBy(Offset(0f, -20f)) }; compose.mainClock.advanceTimeByFrame() } }
        compose.mainClock.advanceTimeBy(300)
        assertTrue("The grid runs under the header", bounds(1, 7).top < header && bounds(5, 7).bottom > header)
        val day = said(dayLabel(photo(0).timestamp))
        assertTrue("and its day is right below: $day", day.top - header in 0f..60f)
        list.performTouchInput { up() }
        compose.mainClock.autoAdvance = true
    }

    // capability: message.photo-grid
    // capability: thread.read-state
    @Test fun aPhotoInAThreadIsReadOnceItsOwnTileShows() {
        show(ConversationState(texts(0..20) + photos(4, after = 31), hasMore = false, replies = 24), threadRoot = "\$t0")
        val list = compose.onNode(hasScrollToIndexAction())
        fun down() { list.performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, 20f) }; compose.waitForIdle() }
        // Where the composer's glass starts, a little above its field.
        val edge = composer - 40f
        fun shows(place: Int) = compose.onAllNodesWithContentDescription("Photo $place of 4").fetchSemanticsNodes().any { it.boundsInRoot.height > 0 && it.boundsInRoot.top < edge }
        while (!shows(1)) down()
        assertFalse("Its newest photo does not show yet", shows(4))
        assertEquals(emptyList<String>(), read)
        while (!shows(4)) down()
        assertEquals("\$p3", read.last())
    }

    // capability: message.photo-grid
    @Test fun aPhotoDeletedUnderTheFingerPassesNothingOnToAnother() {
        for (held in listOf(false, true)) {
            if (held) compose.runOnIdle { state = state.copy(rows = photos(4)) } else show(ConversationState(photos(4), hasMore = false))
            val finger = compose.onNode(hasScrollToIndexAction())
            val place = bounds(4, 4).center - finger.fetchSemanticsNode().boundsInRoot.topLeft
            finger.performTouchInput { down(place); if (!held) repeat(3) { moveBy(Offset(16f, 0f)) } }
            change("p3") { it.deleted() }
            compose.waitForIdle()
            finger.performTouchInput { if (held) advanceEventTime(1_000) else repeat(14) { moveBy(Offset(16f, 0f)) }; move(); up() }
            compose.waitForIdle()
            assertEquals(emptyList<String>(), asked)
            compose.onNodeWithText("Reply in thread").assertDoesNotExist()
        }
    }

    private fun staysAsTheSecondJoins(mime: String, picture: ByteArray) {
        val single = photo(0).let { it.copy(attachment = it.attachment?.copy(mimeType = mime)) }
        bytes = { if (state.rows.size == 1) picture else awaitCancellation() }
        show(ConversationState(listOf(single), hasMore = false))
        val before = compose.onNodeWithContentDescription("photo0.jpg").fetchSemanticsNode().boundsInRoot.center
        compose.waitUntil { compose.waitForIdle(); drawn().at(before) == Color.RED }
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { state = state.copy(rows = listOf(single, photo(1))); Snapshot.sendApplyNotifications() }
        val frames = List(6) { compose.mainClock.advanceTimeByFrame(); drawn().at(bounds(1, 2).center) }
        assertEquals("The same picture in every frame", List(6) { Color.RED }, frames)
        compose.mainClock.autoAdvance = true
    }

    // capability: message.photo-grid
    // capability: message.image
    @Test fun aPictureStaysInSightAsTheSecondOneMakesItATile() = staysAsTheSecondJoins("image/jpeg", solid(Color.RED))

    // capability: message.photo-grid
    // capability: message.image
    @Test fun aMovingPictureStaysInSightAsTheSecondOneMakesItATile() = staysAsTheSecondJoins("image/gif", Base64.getDecoder().decode(
        "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"))

    // capability: message.photo-grid
    @Test fun aPhotoThatJoinsUnderAnOpenMenuJoinsTheGridItLifts() {
        bytes = { name -> solid(if (name == "photo2.jpg") Color.BLUE else Color.RED) }
        show(ConversationState(photos(2), hasMore = false))
        tile(1, 2).performTouchInput { longClick() }
        compose.waitForIdle()
        compose.runOnIdle { state = state.copy(rows = photos(3)) }
        // The row itself is hidden while its copy is up, so any of it is the copy's.
        compose.waitUntil(5_000) { compose.waitForIdle(); drawn().let { all -> (0 until all.height step 8).any { all.getPixel(all.width / 2, it) == Color.BLUE } } }
    }

    // capability: message.photo-grid
    @Test fun theShadeOnAPictureIsNoWiderThanWhatItSays() {
        bytes = { solid(Color.RED) }
        show(ConversationState(listOf(photo(0).copy(own = true, sendState = MessageSendState.Failed)), hasMore = false))
        val said = compose.onNodeWithText("Not sent", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        compose.waitUntil { compose.waitForIdle(); drawn().at(said.topLeft - Offset(0f, 40f)) == Color.RED }
        assertTrue("Shade around it", drawn().at(said.centerLeft - Offset(4f, 0f)) != Color.RED)
        assertEquals("None beyond", Color.RED, drawn().at(said.centerLeft - Offset(16f, 0f)))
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
