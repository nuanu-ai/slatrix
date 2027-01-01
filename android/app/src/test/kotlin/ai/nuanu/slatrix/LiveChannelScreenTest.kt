package ai.nuanu.slatrix

import androidx.compose.ui.unit.height
import ai.nuanu.slatrix.core.MessageSurface
import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.DayDivider
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.core.ReplyPreview
import ai.nuanu.slatrix.core.ThreadOrigin
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.WorkspaceCover
import ai.nuanu.slatrix.ui.account.LiveWorkspace
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.designsystem.DesignTokens
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import android.app.Application
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Looper
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import ai.nuanu.slatrix.ui.account.timeLabel
import androidx.test.core.app.ApplicationProvider
import androidx.compose.ui.test.performClick
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import android.graphics.Bitmap
import ai.nuanu.slatrix.ui.account.AvatarLoader
import ai.nuanu.slatrix.ui.account.LocalAvatarLoader
import kotlinx.coroutines.CompletableDeferred
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.hasProgressBarRangeInfo
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.material3.Text
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.click
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.unit.width
import org.robolectric.RuntimeEnvironment
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.test.swipeRight
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.ui.account.LocalConnection
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.onFirst
import java.time.LocalDate
import java.time.ZoneId
import java.util.SimpleTimeZone
import java.util.TimeZone
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNotEquals
import ai.nuanu.slatrix.ui.account.lastReplyLabel
import java.time.Instant
import java.util.Locale
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.ui.unit.dp
import org.junit.Rule
import ai.nuanu.slatrix.core.MessageReaction
import androidx.compose.ui.semantics.SemanticsProperties
import kotlin.math.abs
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class LiveChannelScreenTest {
    @get:Rule val compose = createComposeRule()
    private val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)

    // capability: conversation.history
    @Test fun olderHistoryLoadsAsTheReaderNearsTheTop() {
        val many = (1..200).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState())
        var requests = 0
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, { requests++ }, {}, {}, {}, {})
            }
        }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals("Nothing pages before the cached messages land", 0, requests) }
        compose.runOnIdle { state.value = ConversationState(many, loading = false) }
        compose.onNodeWithText("Message 200").assertExists()
        compose.runOnIdle { assertEquals("The newest page is far from the top", 0, requests) }
        compose.onNodeWithText("Earlier messages").assertDoesNotExist()

        repeat(20) { compose.onNode(hasScrollToIndexAction()).performTouchInput { swipeDown() } }
        compose.waitUntil { requests == 1 }
        compose.runOnIdle { state.value = state.value.copy(loadingHistory = true) }
        compose.waitForIdle()
        compose.runOnIdle { state.value = state.value.copy(loadingHistory = false) }
        compose.waitForIdle()
        compose.waitUntil("A page that showed nothing asks again while the top is near") { requests == 2 }
    }

    // capability: conversation.history
    // Cached messages are readable while history loads, and keep their place when it arrives.
    @Test fun aConversationShowsItsCacheWhileTheFirstPageLoads() {
        val state = mutableStateOf(ConversationState(listOf(message("Message 39", 39), message("Message 40", 40)), loading = false))
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme { bubble = SlatrixTheme.colors.bubbleIn.toArgb(); LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        assertTrue("The cached message is already painted", drawn("Message 40"))
        val before = compose.onNodeWithText("Message 40").fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { state.value = state.value.copy(rows = (1..40).map { message("Message $it", minutes = it) }) }
        compose.waitUntil { drawn("Message 40") }
        assertEquals(before, compose.onNodeWithText("Message 40").fetchSemanticsNode().boundsInRoot)
    }

    @Test fun aShortConversationShowsItsCacheBeforeHistoryFinishes() {
        val state = mutableStateOf(ConversationState(listOf(message("Hello", 0)), loading = false))
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme { bubble = SlatrixTheme.colors.bubbleIn.toArgb(); LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        assertTrue(drawn("Hello"))
        compose.runOnIdle { state.value = state.value.copy(hasMore = false) }
        compose.waitUntil { drawn("Hello") }
    }

    /** The screen over [state], which takes back its ask to show a send once the screen has. */
    private fun sendingScreen(state: androidx.compose.runtime.MutableState<ConversationState>,
        summary: androidx.compose.runtime.State<RoomSummary> = mutableStateOf(room)) = compose.setContent {
        SlatrixTheme {
            LiveChannelScreen(summary.value, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                onSendShown = { state.value = state.value.copy(sendToShow = false) })
        }
    }

    // capability: composer.send
    // As on the Mac, what you send brings the conversation to it, even when the server confirms it before it shows and
    // the conversation's summary changes with it.
    @Test fun yourSendBringsTheConversationToItHoweverSoonItIsConfirmed() {
        val rows = (1..80).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(rows, loading = false, hasMore = false))
        val summary = mutableStateOf(room)
        sendingScreen(state, summary)
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(40)
        compose.onNodeWithText("Message 80").assertDoesNotExist()
        compose.runOnIdle {
            state.value = state.value.copy(sendToShow = true)
            summary.value = summary.value.copy(topic = "Ship on Friday")
        }
        compose.waitForIdle()
        compose.runOnIdle { state.value = state.value.copy(rows = rows + message("On my way", minutes = 81, sender = "Jordan")) }
        compose.onNodeWithText("On my way").assertIsDisplayed()
    }

    // capability: composer.send
    // Sent while reading older messages, it waits for the newest to load, and only then goes there.
    @Test fun aSendFromOlderMessagesLeavesTheViewAloneUntilTheNewestAreBack() {
        val rows = (1..80).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(rows, loading = false, hasMore = false, focused = true))
        sendingScreen(state)
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(40)
        val before = compose.onNodeWithText("Message 39", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { state.value = state.value.copy(sendToShow = true) }
        compose.waitForIdle()
        assertEquals(before, compose.onNodeWithText("Message 39", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot)

        val newest = (81..160).map { message("Message $it", minutes = it) } + message("On my way", minutes = 161, sender = "Jordan")
        compose.runOnIdle { state.value = state.value.copy(rows = newest, focused = false) }
        compose.onNodeWithText("On my way").assertIsDisplayed()
        compose.runOnIdle { assertFalse(state.value.sendToShow) }
    }

    // capability: message.thread-summary
    @Test fun aLateThreadSummaryKeepsTheMessageBeingReadInPlace() {
        lateRowUpdateKeepsReadingPosition { it.copy(thread = MessageThread(2, "Sam", null)) }
        compose.onNodeWithText("2 replies").assertExists()
    }

    // capability: message.edited
    @Test fun anEditBelowTheMessageBeingReadKeepsItsPlace() {
        lateRowUpdateKeepsReadingPosition { it.copy(body = "An edited message\nwith several new lines\narriving below the reader", edited = true) }
    }

    private fun lateRowUpdateKeepsReadingPosition(update: (ConversationMessage) -> ConversationMessage) {
        val rows = (1..80).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(rows, loading = false, hasMore = false))
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                onOpenThread = {}) }
        }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(40)
        val before = compose.onNodeWithText("Message 39", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { state.value = state.value.copy(rows = rows.map { if (it.body == "Message 40") update(it) else it }) }
        compose.waitForIdle()
        assertEquals(before, compose.onNodeWithText("Message 39", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot)
    }

    private var screen: android.view.View? = null
    private var bubble = 0

    /** Whether the message's bubble reaches the screen: its fill is the color drawn most inside its bounds. */
    // capability: message.reactions.toggle
    // As on the Mac: a solid accent chip on someone else's white bubble shouts louder than the message.
    @Test fun yourReactionOnSomeoneElsesMessageIsALightTintNotTheAccentsFill() {
        var accent = 0
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme {
                bubble = SlatrixTheme.colors.bubbleIn.toArgb()
                accent = SlatrixTheme.colors.accentFill.toArgb()
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", 0).copy(reactions = listOf(
                    MessageReaction("👀", 5, true, listOf("@jordan:example.org"))))), "@jordan:example.org", loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val chip = compose.onNode(SemanticsMatcher.expectValue(SemanticsProperties.Selected, true)).fetchSemanticsNode().boundsInRoot
        val image = compose.runOnIdle {
            val view = checkNotNull(screen).rootView
            Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also { view.draw(android.graphics.Canvas(it)) }
        }
        val fill = (chip.left.toInt() until chip.right.toInt()).flatMap { x ->
            (chip.top.toInt() until chip.bottom.toInt()).map { y -> image.getPixel(x, y) }
        }.groupingBy { it }.eachCount().maxBy { it.value }.key
        fun distance(a: Int, b: Int) = listOf(16, 8, 0).sumOf { abs((a shr it and 0xff) - (b shr it and 0xff)) }
        assertTrue("The chip is closer to the bubble than to the accent", distance(fill, bubble) < distance(fill, accent))
        assertNotEquals("The chip still reads as yours", bubble, fill)
    }

    // As in Slack: the pressed message comes up to sit sharp just above the sheet, and the rest of the conversation recedes.
    @Test fun aLongPressedMessageStandsJustAboveItsSheet() {
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme {
                bubble = SlatrixTheme.colors.bubbleIn.toArgb()
                LiveChannelScreen(room, ConversationState(listOf(message("First", 0)) + (1..8).map { message("Reply $it", it) },
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    actions = MessageActions(onQuote = {}))
            }
        }
        val first = compose.onNodeWithText("First", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        compose.onNodeWithText("First").performTouchInput { longClick() }
        val sheet = compose.onNode(SemanticsMatcher.expectValue(SemanticsProperties.PaneTitle, "Message from Mira")).fetchSemanticsNode()
            .boundsInRoot.top
        compose.waitForIdle()
        val image = compose.runOnIdle {
            val view = checkNotNull(screen).rootView
            Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also { view.draw(android.graphics.Canvas(it)) }
        }
        // Inside the bubble's inset, left of its text: only a bubble that hasn't receded keeps the bubble's own color.
        val x = (first.left - with(compose.density) { UiMetrics.GapTiny.toPx() }).toInt()
        val sharp = (0 until image.height).filter { image.getPixel(x, it) == bubble }
        assertTrue("Nothing in the conversation stays sharp", sharp.isNotEmpty())
        assertTrue("The message ends just above the sheet, not at ${sharp.last()} of $sheet",
            sharp.last() < sheet && sharp.last() > sheet - with(compose.density) { (UiMetrics.Touch * 2).toPx() })
        assertTrue("The message left its place: $first ${sharp.first()}..${sharp.last()} $sheet", first.bottom.toInt() !in sharp)
    }

    private fun drawn(text: String, expectedColor: Int = bubble): Boolean {
        // The text alone, inside its bubble: a plain wallpaper can outnumber a short bubble across its whole row.
        val bounds = compose.onNodeWithText(text, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        val image = compose.runOnIdle {
            val view = checkNotNull(screen).rootView
            Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also { view.draw(android.graphics.Canvas(it)) }
        }
        val colors = mutableListOf<Int>()
        for (x in bounds.left.toInt() until bounds.right.toInt().coerceAtMost(image.width))
            for (y in bounds.top.toInt() until bounds.bottom.toInt().coerceAtMost(image.height)) colors += image.getPixel(x, y)
        return colors.groupingBy { it }.eachCount().maxBy { it.value }.key == expectedColor
    }

    @Test fun aPageThatLandsWithinAFrameAsksAgainWhileTheTopIsNear() {
        val state = mutableStateOf(ConversationState(listOf(message("Message 100", minutes = 100)), loading = false))
        var requests = 0
        compose.setContent {
            SlatrixTheme {
                // A page from the local cache: its messages arrive before the screen ever sees it loading.
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {
                    requests++
                    if (requests < 5) state.value = state.value.copy(rows = listOf(message("Message ${100 - requests}", minutes = 100 - requests)) +
                        state.value.rows)
                }, {}, {}, {}, {})
            }
        }
        compose.waitUntil("Each page that leaves the top in view asks for another") { requests >= 3 }
    }

    @Test fun aFailedPageWaitsForRetryInsteadOfAskingAgain() {
        var requests = 0
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", minutes = 0)), loading = false,
                    error = "Couldn’t load older messages."), ComposerState(loading = false), {}, {}, {}, { requests++ }, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Couldn’t load older messages.").assertIsDisplayed()
        compose.runOnIdle { assertEquals(0, requests) }
    }

    @Test fun theHistoryIndicatorSitsAboveTheOldestMessageAndCoversNone() {
        val many = (1..40).map { message("Message $it", minutes = it) }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(many, loading = false, loadingHistory = true),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        repeat(10) { compose.onNode(hasScrollToIndexAction()).performTouchInput { swipeDown() } }
        val indicator = compose.onNode(progress).fetchSemanticsNode().boundsInRoot
        assertTrue("The indicator sits above the oldest message",
            indicator.bottom <= compose.onNodeWithText("Message 1").fetchSemanticsNode().boundsInRoot.top)
        compose.onAllNodes(hasText("Message", substring = true) or hasText("Mira")).fetchSemanticsNodes().forEach {
            assertFalse("The indicator covers a message", indicator.top < it.boundsInRoot.bottom && it.boundsInRoot.top < indicator.bottom)
        }
    }

    @Test fun theHistoryIndicatorWaitsBeforeShowingAndStaysAcrossBackToBackPages() {
        val state = mutableStateOf(ConversationState(listOf(message("Hello", minutes = 0)), loading = false, loadingHistory = true))
        compose.mainClock.autoAdvance = false
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        compose.mainClock.advanceTimeBy(200)
        compose.onNode(progress).assertDoesNotExist()
        compose.mainClock.advanceTimeBy(400)
        compose.onNode(progress).assertExists()

        compose.runOnIdle { state.value = state.value.copy(loadingHistory = false) }
        compose.mainClock.advanceTimeBy(100)
        compose.runOnIdle { state.value = state.value.copy(loadingHistory = true) }
        compose.mainClock.advanceTimeBy(100)
        compose.onNode(progress).assertExists()
    }

    // A conversation with nothing cached waits for its first page with no message to sit above, which showed a blank screen.
    @Test fun aConversationWithNothingCachedShowsTheIndicatorWhileItsFirstPageLoads() {
        compose.mainClock.autoAdvance = false
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(emptyList(), loading = false, loadingHistory = true),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.mainClock.advanceTimeBy(600)
        compose.onNode(progress).assertExists()
    }

    // capability: conversation.intro
    @Test fun theStartOfAChannelOrDirectMessageShowsItsIntro() {
        val state = mutableStateOf(ConversationState(listOf(message("Hello", minutes = 0)), loading = false))
        val current = mutableStateOf(room)
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(current.value, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        compose.onNodeWithText("Hello").assertIsDisplayed()
        compose.onNodeWithText("This is the very beginning of the #design channel.").assertDoesNotExist()

        compose.runOnIdle { state.value = state.value.copy(hasMore = false) }
        compose.onNodeWithText("This is the very beginning of the #design channel.").assertIsDisplayed()
        compose.runOnIdle { current.value = RoomSummary("!mira:example.org", "Mira Chen", true, "", UnreadBadge.None, "MC", 2) }
        compose.onNodeWithText("This conversation is just between Mira Chen and you.").assertIsDisplayed()
    }

    // capability: conversation.day-dividers
    @Test fun dayDividersReadTodayYesterdayOrTheDate() {
        fun noon(day: LocalDate) = day.atTime(12, 0).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
        val today = LocalDate.now()
        val rows = listOf(
            DayDivider("older", noon(LocalDate.of(2023, 10, 23))), message("Back then", minutes = 0),
            DayDivider("yesterday", noon(today.minusDays(1))), message("Yesterday's", minutes = 1),
            DayDivider("today", noon(today)), message("Today's", minutes = 2),
        )
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(rows, loading = false, hasMore = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Today").assertIsDisplayed()
        compose.onNodeWithText("Yesterday").assertIsDisplayed()
        compose.onNodeWithText("Oct 23rd, 2023").assertIsDisplayed()
    }

    // capability: conversation.grouping
    @Test fun aGroupedMessageDropsAvatarAndNameAndKeepsItsTime() {
        val at = LocalDate.now().atTime(9, 41).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
        val rows = listOf(message("First", minutes = 0).copy(timestamp = at), message("Second", minutes = 0).copy(timestamp = at, grouped = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(rows, loading = false, hasMore = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Second").assertIsDisplayed()
        compose.onAllNodesWithText("Mira", useUnmergedTree = true).assertCountEquals(1)
        compose.onAllNodesWithText("M", useUnmergedTree = true).assertCountEquals(1)
        compose.onNode(hasText("Second", substring = true) and hasText("9:41", substring = true)).assertIsDisplayed()
    }

    // capability: people.avatars
    @Test fun aMessageGroupShowsItsSendersPictureOnceLoadedWithoutMovingTheRow() {
        val picture = CompletableDeferred<ImageBitmap>()
        val rows = listOf(message("First", minutes = 0).copy(avatarUrl = "mxc://example.org/mira"))
        var view: android.view.View? = null
        compose.setContent {
            view = LocalView.current
            CompositionLocalProvider(LocalAvatarLoader provides object : AvatarLoader {
                override suspend fun load(url: String, sizePx: Int) = picture.await().takeIf { url == "mxc://example.org/mira" }
            }) {
                SlatrixTheme {
                    LiveChannelScreen(room, ConversationState(rows, loading = false, hasMore = false), ComposerState(loading = false),
                        {}, {}, {}, {}, {}, {}, {}, {})
                }
            }
        }
        val before = compose.onNodeWithText("First").fetchSemanticsNode().boundsInRoot
        compose.runOnIdle {
            picture.complete(Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888).apply { eraseColor(android.graphics.Color.RED) }.asImageBitmap())
        }
        compose.waitForIdle()

        assertEquals("The row keeps its place and height", before, compose.onNodeWithText("First").fetchSemanticsNode().boundsInRoot)
        // The picture covers the initials, in the same tile.
        val at = compose.onNodeWithText("M", useUnmergedTree = true).fetchSemanticsNode().boundsInWindow.center
        val pixel = compose.runOnIdle {
            val root = checkNotNull(view).rootView
            val bitmap = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888)
            root.draw(android.graphics.Canvas(bitmap))
            bitmap.getPixel(at.x.toInt(), at.y.toInt())
        }
        assertEquals(android.graphics.Color.RED, pixel)
    }

    // capability: message.retry-failed
    // capability: message.copy-text
    @Test fun theMessageSheetCopiesTextAndRetriesOrDeletesAFailedMessage() {
        val failed = message("Lost on the way", minutes = 1, sender = "Jordan", state = MessageSendState.Failed)
            .copy(transactionId = "txn", canRetry = true)
        var retried: ConversationMessage? = null
        var deleted: ConversationMessage? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Ship it", minutes = 0), failed), loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, onRetrySend = { retried = it }, onDeleteUnsent = { deleted = it })
            }
        }
        compose.onNodeWithText("Ship it")
            .assert(SemanticsMatcher.keyNotDefined(SemanticsActions.OnClick).and(SemanticsMatcher.keyIsDefined(SemanticsActions.OnLongClick)))
            .performTouchInput { longClick() }
        compose.onNodeWithText("Retry").assertDoesNotExist()
        compose.onNodeWithText("Copy text").performClick()
        compose.waitUntil { clipboard.primaryClip?.getItemAt(0)?.text?.toString() == "Ship it" }
        compose.onNodeWithText("Copy text").assertDoesNotExist()

        compose.onNodeWithText("Lost on the way").performClick()
        compose.onNodeWithText("Retry").performClick()
        compose.runOnIdle { assertEquals(failed, retried) }
        // Its sheet opens on a tap, near where the finger was, so a delete that loses the text asks first.
        compose.onNodeWithText("Lost on the way").performTouchInput { longClick() }
        compose.onNodeWithText("Delete message").performClick()
        compose.runOnIdle { assertNull(deleted) }
        compose.onNodeWithText("Delete").performClick()
        compose.runOnIdle { assertEquals(failed, deleted) }
    }

    // capability: message.seen
    @Test fun yourSentMessagesTickOnceAndTwiceWhenSeenWhileOthersAndSendingOnesShowNone() {
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(
                    message("Read already", minutes = 0, sender = "Jordan").copy(seen = true),
                    message("Not yet", minutes = 1, sender = "Jordan"),
                    message("Theirs", minutes = 2),
                    message("On its way", minutes = 3, sender = "Jordan", state = MessageSendState.Sending),
                ), loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onAllNodesWithContentDescription("Seen", useUnmergedTree = true).assertCountEquals(1)
        compose.onAllNodesWithContentDescription("Sent", useUnmergedTree = true).assertCountEquals(1)
    }

    @Test fun theHeaderNamesTheChannelInPrimaryTextAndSendEndsTheComposerToolbar() {
        compose.setContent {
            SlatrixTheme(dark = false) {
                LiveChannelScreen(room.copy(topic = "Launch reviews"), ConversationState(loading = false, hasMore = false),
                    ComposerState(text = "Draft", loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("design", useUnmergedTree = true).performSemanticsAction(SemanticsActions.GetTextLayoutResult) { action ->
            val layouts = mutableListOf<TextLayoutResult>()
            action(layouts)
            assertEquals(DesignTokens.colors(false).getValue("textPrimary"), layouts.single().layoutInput.style.color)
        }
        compose.onNodeWithContentDescription("Message #design").performClick()
        val field = compose.onNodeWithContentDescription("Message #design").fetchSemanticsNode().boundsInRoot
        val send = compose.onNodeWithContentDescription("Send message").fetchSemanticsNode().boundsInRoot
        val mention = compose.onNodeWithContentDescription("Mention someone").fetchSemanticsNode().boundsInRoot
        assertTrue("Send ends the toolbar row under the field, as in Slack",
            send.top >= field.bottom && send.center.y in mention.top..mention.bottom && send.left > mention.right)
    }

    // capability: channel.read-only
    @Test fun aChannelYouCantPostInSaysSoInPlaceOfTheComposerAndItsThreadsDoToo() {
        val threadRoot = mutableStateOf<String?>(null)
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room.copy(canPost = false), ConversationState(listOf(message("Welcome", minutes = 1)),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    threadRoot = threadRoot.value)
            }
        }
        compose.onNodeWithText("Welcome").assertIsDisplayed()
        compose.onNodeWithText("You don’t have permission to post in this channel.").assertIsDisplayed()
        compose.onNodeWithContentDescription("Message #design").assertDoesNotExist()

        compose.runOnIdle { threadRoot.value = "\$Welcome" }
        compose.onNodeWithText("You don’t have permission to post in this channel.").assertIsDisplayed()
        compose.onNodeWithContentDescription("Add a reply").assertDoesNotExist()
    }

    @Test fun theMemberLineHoldsItsPlaceUntilTheCountArrivesAndADirectMessageHasNone() {
        val shown = mutableStateOf(room.copy(topic = "Launch reviews"))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(shown.value, ConversationState(loading = false, hasMore = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val waiting = compose.onNodeWithText("design").fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { shown.value = shown.value.copy(memberCount = 1) }
        compose.onNodeWithText("1 member").assertIsDisplayed()
        assertEquals("Nothing moves when the count arrives", waiting, compose.onNodeWithText("design").fetchSemanticsNode().boundsInRoot)

        compose.runOnIdle { shown.value = RoomSummary("!sam:example.org", "Sam", true, "", UnreadBadge.None, "S", 0, memberCount = 2) }
        compose.waitForIdle()
        compose.onNodeWithText("2 members").assertDoesNotExist()
    }

    // capability: app.offline-banner
    @Test fun aChannelsHeaderSaysItIsReconnectingInPlaceOfItsMemberLine() {
        val connection = mutableStateOf(ConnectionState.Reconnecting)
        compose.setContent {
            SlatrixTheme {
                CompositionLocalProvider(LocalConnection provides connection.value) {
                    LiveChannelScreen(room.copy(memberCount = 3), ConversationState(loading = false, hasMore = false),
                        ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
                }
            }
        }
        val members = hasText("3 members")
        compose.waitUntil(5_000) { compose.onAllNodes(members).fetchSemanticsNodes().isEmpty() }
        // The header reads as one button, so its lines are told apart inside it.
        val name = compose.onNodeWithText("design", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        val said = compose.onNodeWithText("Reconnecting…", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        assertTrue("Under the channel's name", said.left == name.left && said.top >= name.bottom)

        compose.runOnIdle { connection.value = ConnectionState.Connected }
        compose.waitUntil(5_000) { compose.onAllNodes(members).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Reconnecting…").assertDoesNotExist()
    }

    @Test fun aPrivateChannelsIntroShowsItsLockRatherThanAHash() {
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room.copy(isPrivate = true), ConversationState(loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("This is the very beginning of the design channel.").assertIsDisplayed()
        compose.onNodeWithText("# design").assertDoesNotExist()
        compose.onAllNodesWithContentDescription("Private channel").assertCountEquals(2)
        // Slack's composer names a private channel without a hash too.
        compose.onNodeWithContentDescription("Message design").assertIsDisplayed()
    }

    // capability: thread.open
    @Test fun aMessagesRepliesBarOpensItsThreadWithTheCountItShowsAndItsMenuToReply() {
        var counted: Pair<String, Int>? = null
        var opened: String? = null
        var viewed: String? = null
        compose.setContent {
            SlatrixTheme {
                // The device counts no replies on it; the server's list of the room's threads counts five.
                LiveChannelScreen(room, ConversationState(listOf(message("Can we ship Friday?", 0).copy(thread = MessageThread(0, null, null),
                    listedThread = MessageThread(5, "Sam", null))), loading = false, hasMore = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {}, onOpenThread = { viewed = it }, onOpenReplies = { root, replies -> counted = root to replies },
                    onReplyInThread = { opened = it })
            }
        }
        compose.onNodeWithText("5 replies", useUnmergedTree = true).performTouchInput { click() }
        compose.runOnIdle { assertEquals("\$Can we ship Friday?" to 5, counted) }
        compose.onNodeWithText("Can we ship Friday?").performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").performClick()
        compose.runOnIdle { assertEquals("\$Can we ship Friday?", opened) }
        assertNull(viewed)
    }

    // capability: message.reply
    @Test fun swipingAMessageRightQuotesItAndASmallNudgeDoesNot() {
        var quoted: String? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Can we ship Friday?", 0), message("Yes", 1, sender = "Jordan")),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    actions = MessageActions(onQuote = { quoted = it.body }))
            }
        }
        compose.onNodeWithText("Can we ship Friday?").performTouchInput { swipeRight(startX = centerX, endX = centerX + width / 20f) }
        compose.runOnIdle { assertEquals("A nudge doesn't reply", null, quoted) }
        compose.onNodeWithText("Can we ship Friday?").performTouchInput { swipeRight(startX = left + width / 10f, endX = right) }
        compose.runOnIdle { assertEquals("Can we ship Friday?", quoted) }
        compose.onNodeWithText("Yes").performTouchInput { swipeRight(startX = left + width / 10f, endX = right) }
        compose.runOnIdle { assertEquals("Your own message replies the same way", "Yes", quoted) }
    }

    @Test fun anEditedMessageKeepsItsRepliesBar() {
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Review: two nits", 0).copy(edited = true, thread = MessageThread(2, "Sam", null))),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, onOpenThread = {})
            }
        }
        compose.onNodeWithText("2 replies", useUnmergedTree = true).assertIsDisplayed()
    }

    @Test fun aMessageWhoseThreadCountsNoRepliesShowsNoRepliesBar() {
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Review: two nits", 0).copy(thread = MessageThread(0, null, null),
                    listedThread = MessageThread(0, null, null))),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, onOpenThread = {})
            }
        }
        compose.onNodeWithText("Review: two nits", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("0 replies", useUnmergedTree = true).assertDoesNotExist()
    }

    // capability: thread.send-to-channel
    @Test fun aCopyOfAThreadReplySaysItRepliedToAThreadAndOpensIt() {
        fun copy(id: String, body: String, reply: String) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body, null,
            0L, MessageKind.Text, MessageSendState.Sent, false, "S", 0,
            replyTo = ReplyPreview(reply, ReplyPreview.State.Ready, "Sam", body), repliedToThread = true)
        val origin = CompletableDeferred<ThreadOrigin?>()
        var replying: String? = null
        var opened: String? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(copy("copy", "On it", "\$reply"), copy("quote", "Done", "\$plain")),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onOpenThread = { opened = it }, loadThreadOrigin = { if (it == "\$reply") origin.await() else null },
                    onReplyInThread = { replying = it })
            }
        }
        // Until the thread is known its line holds its place, so the row keeps its height when it lands.
        compose.onNodeWithText("replied to a thread:").assertIsDisplayed()
        val before = compose.onNodeWithText("On it").getUnclippedBoundsInRoot()
        // A message whose quote turns out not to be in a thread quotes it as any reply does.
        compose.onAllNodesWithText("Done").assertCountEquals(2)

        origin.complete(ThreadOrigin("\$root", "Can we ship Friday?"))
        compose.onNodeWithText("Can we ship Friday?").assertIsDisplayed().performClick()
        assertEquals(before, compose.onNodeWithText("On it").getUnclippedBoundsInRoot())
        compose.runOnIdle { assertEquals("\$root", opened) }
        assertNull("Viewing a thread isn't replying in it", replying)
    }

    private val clipboard get() = ApplicationProvider.getApplicationContext<Context>().getSystemService(ClipboardManager::class.java)

    private val progress = hasProgressBarRangeInfo(ProgressBarRangeInfo.Indeterminate)

    // capability: notifications.alert
    @Test fun onlyTheNewestMessagesInViewCountAsWatched() {
        val many = (1..80).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(many, loading = false, highlight = "\$Message 20"))
        var watching: Boolean? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onWatching = { watching = it })
            }
        }
        compose.onNodeWithText("Message 20").assertIsDisplayed()
        compose.runOnIdle { assertNotEquals("Opened at an older message", true, watching) }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        compose.runOnIdle { assertEquals("Back at the newest", true, watching) }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(40)
        compose.runOnIdle { assertEquals("Reading older messages", false, watching) }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        compose.runOnIdle { state.value = state.value.copy(focused = true) }
        compose.runOnIdle { assertEquals("At the end of what is loaded around an old message", false, watching) }
    }

    // capability: conversation.sheets
    @Test fun theReaderIsAtAConversationOnceItShowsAndNoSooner() {
        val state = mutableStateOf(ConversationState(emptyList(), loading = true))
        val told = mutableListOf<Boolean>()
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, onPresent = { told += it }) }
        }
        compose.runOnIdle { assertFalse("Nothing is there to tell yet", true in told) }
        compose.runOnIdle { state.value = ConversationState(listOf(message("Hello", minutes = 1)), loading = false) }
        compose.runOnIdle { assertEquals(true, told.lastOrNull()) }
    }

    // capability: conversation.sheets
    @Test fun theReaderIsStillAtAConversationBehindADialogOfTheSystem() {
        val owner = object : LifecycleOwner { override val lifecycle = LifecycleRegistry(this) }
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        var present: Boolean? = null
        var watching: Boolean? = null
        compose.setContent {
            SlatrixTheme { CompositionLocalProvider(LocalLifecycleOwner provides owner) {
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", minutes = 1)), loading = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {}, onWatching = { watching = it }, onPresent = { present = it })
            } }
        }
        compose.runOnIdle { assertEquals(listOf(true, true), listOf(present, watching)) }
        compose.runOnIdle { owner.lifecycle.currentState = Lifecycle.State.STARTED }
        compose.runOnIdle { assertEquals("What comes now is not read, but nothing on screen changes", listOf(true, false), listOf(present, watching)) }
        compose.runOnIdle { owner.lifecycle.currentState = Lifecycle.State.CREATED }
        compose.runOnIdle { assertEquals(false, present) }
    }

    // capability: message.media-viewer
    @Test fun aPictureOverTheConversationKeepsNewMessagesUnread() {
        val picture = message("office.jpg", minutes = 1).copy(kind = MessageKind.Attachment, attachment = MessageAttachment(
            MessageAttachment.Kind.Image, "office.jpg", "image/jpeg", 2_000_000, 1600, 900, TestMediaSource("mxc://example.org/office")))
        val state = mutableStateOf(ConversationState(listOf(picture), loading = false))
        var watching: Boolean? = null
        var read: String? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, { read = it }, {}, {}, {},
                    onWatching = { watching = it })
            }
        }
        compose.onNodeWithContentDescription("office.jpg").performClick()
        compose.onNodeWithContentDescription("Save to device").assertIsDisplayed()
        compose.runOnIdle {
            assertEquals(false, watching)
            state.value = state.value.copy(rows = state.value.rows + message("Seen it?", minutes = 2))
        }
        compose.runOnIdle { assertEquals("\$office.jpg", read) }

        compose.onNodeWithContentDescription("Close").performClick()
        compose.runOnIdle {
            assertEquals(true, watching)
            assertEquals("\$Seen it?", read)
        }
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpLandsOnceThoughThePhoneTurns() = staysWhereTheReaderWentWhenThePhoneTurns(
        ConversationState((1..80).map { message("Message $it", minutes = it) }, loading = false, highlight = "\$Message 20"))

    // capability: conversation.unread-line
    @Test fun theNewLineIsGoneToOnceThoughThePhoneTurns() = staysWhereTheReaderWentWhenThePhoneTurns(
        ConversationState((1..80).map { message("Message $it", minutes = it) }, loading = false,
            firstUnread = "\$Message 20", startsAtUnread = true))

    private fun staysWhereTheReaderWentWhenThePhoneTurns(opened: ConversationState) {
        val state = mutableStateOf(opened)
        val restoration = StateRestorationTester(compose)
        restoration.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onLanded = { state.value = state.value.copy(landed = true) })
            }
        }
        compose.onNodeWithText("Message 20").assertIsDisplayed()
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(20)
        compose.onNodeWithText("Message 59").assertIsDisplayed()

        restoration.emulateSavedInstanceStateRestore()
        compose.onNodeWithText("Message 59").assertIsDisplayed()
        compose.onNodeWithText("Message 20").assertDoesNotExist()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpShowsItsMessageAndAsksForNewerOnceTheNewestShows() {
        val many = (1..200).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(many, loading = false, highlight = "\$Message 20", focused = true))
        var newer = 0
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onLoadNewer = { newer++ })
            }
        }
        compose.onNodeWithText("Message 20").assertIsDisplayed()
        compose.onNodeWithText("Message 200").assertDoesNotExist()
        compose.runOnIdle { assertEquals("Newer messages wait until the reader reaches the newest", 0, newer) }

        // On the conversation itself: a swipe that starts on the composer doesn't scroll it.
        repeat(30) { compose.onNode(hasScrollToIndexAction()).performTouchInput { swipeUp() } }
        compose.waitUntil { newer > 0 }
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpWithinTheOpenConversationShowsItsMessageEachTime() {
        val many = (1..200).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(many, loading = false, hasMore = false))
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        compose.onNodeWithText("Message 200").assertIsDisplayed()
        state.value = state.value.copy(highlight = "\$Message 20", jump = 1)
        compose.onNodeWithText("Message 20").assertIsDisplayed()

        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        compose.onNodeWithText("Message 20").assertDoesNotExist()
        state.value = state.value.copy(jump = 2)
        compose.onNodeWithText("Message 20").assertIsDisplayed()
    }

    @Test fun theNameInTheHeaderIsTheOneWayToDetails() {
        var opened = 0
        val dm = room.copy(name = "Wanda Moss", direct = true)
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(dm, ConversationState(listOf(message("Hello", 0)), loading = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {}, onOpenDetails = { opened++ })
            }
        }
        compose.onNodeWithContentDescription("Conversation details").assertDoesNotExist()
        compose.onNodeWithText("Wanda Moss").performClick()
        compose.runOnIdle { assertEquals(1, opened) }
    }

    // A direct message with one person names them in its header, so their bubbles leave out the name and the picture.
    @Test fun aDirectMessageWithOnePersonShowsNoSenderAndAGroupOneDoes() {
        val shown = mutableStateOf(room.copy(name = "Mira Chen", direct = true, memberCount = 2))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(shown.value, ConversationState(listOf(message("Hello", 0)), loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Hello").assertIsDisplayed()
        compose.onNodeWithContentDescription("Mira’s profile").assertDoesNotExist()
        compose.onAllNodesWithText("Mira").assertCountEquals(0)

        compose.runOnIdle { shown.value = shown.value.copy(memberCount = 3) }
        compose.onNodeWithContentDescription("Mira’s profile").assertIsDisplayed()
        compose.onAllNodesWithText("Mira").assertCountEquals(1)
    }

    // capability: conversation.read
    @Test fun aLongUnreadMessageReadsOnceItShowsNotWhenItsEndScrollsIn() {
        val long = (1..120).joinToString(" ") { "Line $it of the release notes." }
        val read = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", 0), message(long, 1)), loading = false,
                    firstUnread = "\$$long", startsAtUnread = true), ComposerState(loading = false), {}, {}, {}, {},
                    { read += it }, {}, {}, {})
            }
        }
        compose.onNodeWithText("New").assertIsDisplayed()
        compose.waitUntil { read.isNotEmpty() }
        compose.runOnIdle { assertEquals("\$$long", read.last()) }
    }

    @Test fun aMessageThatArrivesWhileTheConversationIsOpenAddsNoNewLine() {
        val state = mutableStateOf(ConversationState(listOf(message("Hello", 0)), loading = false))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Hello").assertIsDisplayed()
        compose.runOnIdle {
            state.value = state.value.copy(rows = state.value.rows + message("Back from lunch", 1), firstUnread = "\$Back from lunch")
        }
        compose.onNodeWithText("Back from lunch").assertIsDisplayed()
        compose.onNodeWithText("New").assertDoesNotExist()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadConversationOpensWithItsNewLineAtTheTopAndKeepsItOnceRead() {
        val many = (1..200).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(many, loading = false, firstUnread = "\$Message 185", startsAtUnread = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("New").assertIsDisplayed()
        val header = compose.onNodeWithContentDescription("Back").fetchSemanticsNode().boundsInRoot
        val newLine = compose.onNodeWithText("New").fetchSemanticsNode().boundsInRoot
        assertTrue("The line clears the header over the list", newLine.top >= header.bottom)
        compose.onNodeWithText("Message 185").assertIsDisplayed()
        // Older messages scroll on under the glass header, above the line.
        compose.onAllNodesWithText("Message 184").fetchSemanticsNodes().forEach { assertTrue(it.boundsInRoot.bottom <= newLine.top) }
        compose.onNodeWithText("Message 200").assertIsNotDisplayed()

        // Reading moves the SDK's marker after the newest message; the line stays until the reader leaves.
        compose.runOnIdle { state.value = state.value.copy(firstUnread = null) }
        compose.onNodeWithText("New").assertIsDisplayed()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadConversationOpensAtItsNewLineFromItsCachedRowsAndStaysThereAsTheLiveOnesTakeOver() {
        val many = (1..60).map { message("Message $it", minutes = it) }
        var landed = 0
        var read = 0
        val state = mutableStateOf(ConversationState(many, preview = true, hasMore = false, firstUnread = "\$Message 40", startsAtUnread = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, { read++ }, {}, {}, {}, onLanded = { landed++ })
            }
        }
        val opened = compose.onNodeWithText("New").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        compose.onNodeWithText("Message 60").assertIsNotDisplayed()
        assertEquals("Nothing is read or settled by what may be out of date", 0 to 0, landed to read)
        // No count yet: around an older message there is none, and it would only blink.
        compose.onNodeWithContentDescription("Jump to recent messages").assertIsDisplayed()

        compose.mainClock.autoAdvance = false
        fun own(prefix: String, rows: List<ConversationMessage>) = rows.map { it.copy(id = "$prefix-${it.id}") }
        // The conversation's own rows, live with one that came meanwhile, or loaded around where the unread ones start.
        for (rows in listOf(state.value.copy(rows = own("around", many.drop(20).dropLast(5)), loading = false, preview = false, focused = true, hasMore = true),
            state.value.copy(rows = own("live", many + message("Message 61", minutes = 61)), loading = false, preview = false))) {
            compose.runOnUiThread { state.value = rows }
            repeat(20) {
                compose.mainClock.advanceTimeByFrame()
                assertEquals("Focused ${rows.focused}, frame $it", opened, compose.onNodeWithText("New").fetchSemanticsNode().boundsInRoot)
            }
        }
        assertEquals(1, landed)
    }

    // capability: conversation.unread-line
    @Test fun aConversationThatFailsToLoadFromItsCachedRowsStillOpensAtItsNewLineOnceItLoads() {
        val many = (1..60).map { message("Message $it", minutes = it) }
        var landed = 0
        val cached = ConversationState(many, preview = true, hasMore = false, firstUnread = "\$Message 40", startsAtUnread = true)
        val state = mutableStateOf(cached)
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, onLanded = { landed++ }) }
        }
        val opened = compose.onNodeWithText("New").fetchSemanticsNode().boundsInRoot
        state.value = cached.copy(rows = emptyList(), loading = false, preview = false, error = "Couldn’t load this conversation.", failed = true)
        compose.waitForIdle()
        assertEquals("Nothing opened yet", 0, landed)
        state.value = ConversationState(many.map { it.copy(id = "live-${it.id}") }, loading = false, firstUnread = "\$Message 40", startsAtUnread = true)
        assertEquals(opened, compose.onNodeWithText("New").assertIsDisplayed().fetchSemanticsNode().boundsInRoot)
        assertEquals(1, landed)
    }

    // capability: conversation.unread-line
    @Test fun liveRowsThatTakeOverUnderAFingerKeepWhatItIsReading() {
        val many = (1..60).map { message("Message $it", minutes = it) }
        val state = mutableStateOf(ConversationState(many, preview = true, hasMore = false, firstUnread = "\$Message 40", startsAtUnread = true))
        compose.setContent {
            SlatrixTheme { LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
        }
        compose.onNode(hasScrollToIndexAction()).performTouchInput { down(center); moveBy(Offset(0f, -viewConfiguration.touchSlop - 40f)) }
        val read = compose.onNodeWithText("Message 42").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        state.value = ConversationState((many + (61..160).map { message("Message $it", minutes = it) }).map { it.copy(id = "live-${it.id}") }, loading = false,
            firstUnread = "\$Message 40", startsAtUnread = true)
        assertEquals(read, compose.onNodeWithText("Message 42").assertIsDisplayed().fetchSemanticsNode().boundsInRoot)
        compose.onNode(hasScrollToIndexAction()).performTouchInput { up() }
    }

    // capability: conversation.jump-to-newest
    @Test fun aReaderWhoScrolledUpGetsBackToTheNewestFromAButtonOverTheComposer() {
        val many = (1..200).map { message("Message $it", minutes = it) }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(many, loading = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithContentDescription("Jump to recent messages").assertDoesNotExist()
        repeat(3) { compose.onNode(hasScrollToIndexAction()).performTouchInput { swipeDown() } }
        compose.onNodeWithText("Message 200").assertIsNotDisplayed()
        val button = compose.onNodeWithContentDescription("Jump to recent messages").assertIsDisplayed()
        assertTrue("It never covers the composer", button.fetchSemanticsNode().boundsInRoot.bottom <=
            compose.onNodeWithContentDescription("Message #design").fetchSemanticsNode().boundsInRoot.top)

        button.performClick()
        compose.onNodeWithText("Message 200").assertIsDisplayed()
        compose.onNodeWithContentDescription("Jump to recent messages").assertDoesNotExist()
    }

    @Test fun aReaderScrolledUpInsideALongNewestMessageGetsTheButton() {
        val long = message((1..120).joinToString("\n") { "Line $it" }, minutes = 61)
        val rows = (1..60).map { message("Message $it", minutes = it) } + long
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(rows, loading = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        // A slow drag of half the screen, which stays inside the newest message.
        compose.onNode(hasScrollToIndexAction()).performTouchInput { swipeDown(centerY / 2, centerY * 3 / 2, durationMillis = 1_000) }
        compose.onNodeWithText("Message 60").assertIsNotDisplayed()
        compose.onNodeWithText(long.body).assertIsDisplayed()
        compose.onNodeWithContentDescription("Jump to recent messages").assertIsDisplayed()
    }

    // capability: conversation.jump-to-newest
    @Test fun theButtonTakesAConversationOpenedAtAnOlderMessageLiveToItsNewest() {
        val state = mutableStateOf(ConversationState((1..60).map { message("Message $it", minutes = it) }, loading = false,
            highlight = "\$Message 20", focused = true))
        var live = 0
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onShowNewest = { live++ })
            }
        }
        compose.onNodeWithText("Message 20").assertIsDisplayed()
        compose.onNodeWithContentDescription("Jump to recent messages").performClick()
        compose.runOnIdle { assertEquals(1, live) }
        compose.runOnIdle { state.value = ConversationState((1..200).map { message("Message $it", minutes = it) }, loading = false) }
        compose.onNodeWithText("Message 200").assertIsDisplayed()
    }

    @Test fun theJumpButtonLeavesTheNewestLoadedMessageClear() {
        // Opened at an older message, the button shows from the start, over the bottom of what has loaded.
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState((1..3).map { message("Message $it with enough words to run the width", minutes = it, sender = "Jordan") },
                    loading = false, hasMore = false, highlight = "\$Message 2 with enough words to run the width", focused = true),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val button = compose.onNodeWithContentDescription("Jump to recent messages").getUnclippedBoundsInRoot()
        val newest = compose.onNodeWithText("Message 3 with enough words to run the width", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("The newest message $newest ends above the button $button", newest.bottom <= button.top)
    }

    @Test fun aConversationWithNothingToResumeOpensAtItsNewestEvenWithAReadMarkerBehind() {
        // The fully-read marker can trail the read receipt, so the SDK's marker alone doesn't make a conversation unread.
        val many = (1..200).map { message("Message $it", minutes = it) }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(many, loading = false, firstUnread = "\$Message 185"),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("Message 200").assertIsDisplayed()
    }

    // capability: composer.typing
    @Test fun whoIsTypingShowsOverTheConversationsEndWithoutMovingIt() {
        val typing = mutableStateOf(emptyList<String>())
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", minutes = 0)), loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, typing = typing.value)
            }
        }
        val before = compose.onNodeWithText("Hello").fetchSemanticsNode().boundsInRoot
        compose.runOnIdle { typing.value = listOf("Sam") }
        compose.onNodeWithText("Sam is typing…").assertIsDisplayed()
        assertEquals(before, compose.onNodeWithText("Hello").fetchSemanticsNode().boundsInRoot)
        compose.runOnIdle { typing.value = listOf("Sam", "Mira") }
        compose.onNodeWithText("Sam and Mira are typing…").assertIsDisplayed()
        compose.runOnIdle { typing.value = listOf("Sam", "Mira", "Quinn") }
        compose.onNodeWithText("Several people are typing…").assertIsDisplayed()
        compose.runOnIdle { typing.value = emptyList() }
        compose.onNodeWithText("typing", substring = true).assertDoesNotExist()
    }

    @Test fun aThreadOverAConversationReturnsToTheSamePlaceButLeavingOpensItAtTheNewest() {
        val state = ConversationState((1..200).map { message("Message $it", minutes = it) }, loading = false)
        val page = mutableStateOf<String?>("design")
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(listOfNotNull(
                    WorkspaceCover("design") {
                        LiveChannelScreen(room, state, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
                    }.takeIf { page.value != null },
                    WorkspaceCover("thread") { Text("Thread") }.takeIf { page.value == "thread" },
                )) { Text("Home") }
            }
        }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(60)
        compose.onNodeWithText("Message 140").assertIsDisplayed()

        compose.runOnIdle { page.value = "thread" }
        compose.onNodeWithText("Thread").assertIsDisplayed()
        compose.runOnIdle { page.value = "design" }
        compose.onNodeWithText("Message 140").assertIsDisplayed()

        compose.runOnIdle { page.value = null }
        compose.onNodeWithText("Home").assertIsDisplayed()
        compose.runOnIdle { page.value = "design" }
        compose.onNodeWithText("Message 200").assertIsDisplayed()
    }

    @Test fun messagesPassUnderTheComposerWhileTheNewestStaysAboveIt() {
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState((0 until 30).map { message("Message $it", it) }, loading = false, hasMore = false),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val field = compose.onNodeWithContentDescription("Message #design").getUnclippedBoundsInRoot()
        val messages = compose.onNode(hasScrollToIndexAction()).getUnclippedBoundsInRoot()
        val newest = compose.onNodeWithText("Message 29", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("messages end at ${messages.bottom}, the field starts at ${field.top}", messages.bottom > field.top)
        assertTrue("the newest ends at ${newest.bottom}", newest.bottom <= field.top)
    }

    @Test fun onlyTheLastBubbleOfARunHasTheTail() {
        assertNotEquals(bubbleShape(own = false, grouped = false, last = true), bubbleShape(own = false, grouped = false, last = false))
        assertNotEquals(bubbleShape(own = true, grouped = true, last = true), bubbleShape(own = true, grouped = true, last = false))
    }

    @Test fun aLongMessagesBubbleTakesMostOfANarrowPhonesWidth() {
        RuntimeEnvironment.setQualifiers("w320dp-h704dp-xxhdpi")
        val long = "The new onboarding flow is up on staging, and the empty states need a careful look before Friday."
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message(long, 0), message("$long Agreed.", 1, sender = "Jordan")),
                    loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val width = compose.onRoot().getUnclippedBoundsInRoot().width
        val theirs = compose.onNodeWithText(long, useUnmergedTree = true).getUnclippedBoundsInRoot()
        val mine = compose.onNodeWithText("$long Agreed.", useUnmergedTree = true).getUnclippedBoundsInRoot()
        // At 320 dp theirs leaves a narrow gutter, as Telegram's do, not the room a wide phone gives it.
        assertTrue("Theirs reaches past 87% of the width, ending at ${theirs.right}", theirs.right >= width * 0.87f)
        assertTrue("Mine starts within the first 20%, at ${mine.left}", mine.left <= width * 0.2f)
    }

    @Test fun initialLoadAndBackwardHistoryPagingAppearAtFullOpacityWhileLiveArrivalsFadeIn() {
        val state = mutableStateOf(ConversationState(emptyList(), loading = true, hasMore = true))
        var accent = 0
        compose.mainClock.autoAdvance = false
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme {
                bubble = SlatrixTheme.colors.bubbleIn.toArgb()
                accent = SlatrixTheme.colors.accentFill.toArgb()
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.mainClock.advanceTimeByFrame()

        val initial = (21..40).map { message("Message $it", minutes = it) }
        compose.runOnUiThread {
            state.value = ConversationState(initial, loading = false, hasMore = true)
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeBy(16)
        assertTrue("Initial page must appear at full opacity without ghost fade-in", drawn("Message 40"))

        compose.mainClock.advanceTimeBy(800)
        // Scroll to the top of the initial page, then prepend older history.
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(initial.size)
        compose.mainClock.advanceTimeBy(200)
        val withHistory = (1..40).map { message("Message $it", minutes = it) }
        compose.runOnUiThread {
            state.value = state.value.copy(rows = withHistory, hasMore = false)
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeBy(16)
        assertTrue("Backward-paged history must appear at full opacity without ghost fade-in", drawn("Message 20"))

        // Return to the newest end and append a live outgoing message (distinct accent bubble color over wallpaper):
        // live arrivals still fade in smoothly instead of snapping.
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(0)
        compose.mainClock.advanceTimeBy(400)
        compose.runOnUiThread {
            state.value = state.value.copy(rows = withHistory + message("Live arrival", minutes = 41, sender = "Jordan"))
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeBy(16)
        assertFalse("Live new message fades in instead of snapping at 16ms", drawn("Live arrival", accent))
        compose.mainClock.advanceTimeBy(800)
        assertTrue("Live new message settles at full opacity", drawn("Live arrival", accent))
    }

    @Test fun firstHistoryPageAfterAnEmptyInitialResetAppearsAtFullOpacity() {
        val state = mutableStateOf(ConversationState(emptyList(), loading = false, hasMore = true, loadingHistory = true))
        compose.mainClock.autoAdvance = false
        compose.setContent {
            screen = LocalView.current
            SlatrixTheme {
                bubble = SlatrixTheme.colors.bubbleIn.toArgb()
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.mainClock.advanceTimeByFrame()

        val firstPage = (1..20).map { message("Message $it", minutes = it) }
        compose.runOnUiThread {
            state.value = ConversationState(firstPage, loading = false, hasMore = false, loadingHistory = false)
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeBy(16)
        assertTrue("First history page arriving into an empty initial reset must not fade in as ghosts", drawn("Message 20"))
    }

    // capability: conversation.sheets
    @Test fun aSheetStandsNearerASheetThanABubbleOrTheNewLine() {
        val sheets = (1..3).map { message("Report $it", minutes = it).copy(laid = MessageSurface.NewSheet) }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(message("Hello", minutes = 0)) + sheets, loading = false, hasMore = false,
                    firstUnread = "\$Report 3"), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        val (afterBubble, afterSheet, afterLine) = (1..3).map { number ->
            compose.onNode(hasText("Report $number") and SemanticsMatcher.keyIsDefined(SemanticsActions.OnLongClick)).getUnclippedBoundsInRoot().height }
        assertEquals(4f, (afterBubble - afterSheet).value, 0.5f)
        assertEquals(afterBubble.value, afterLine.value, 0.5f)
    }

    // capability: conversation.unread-line
    @Test fun oldestUnreadMessageStartsAtTopWithoutOverscrollingAndShortUnreadChannelStaysAboveComposer() {
        val tall = (1..25).map { message("Message $it", minutes = it) }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(tall, loading = false, hasMore = true,
                    firstUnread = "\$Message 1", startsAtUnread = true), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("New").assertIsDisplayed()
        compose.onNodeWithText("Message 1").assertIsDisplayed()
        val header = compose.onNodeWithContentDescription("Back").fetchSemanticsNode().boundsInRoot
        val newLine = compose.onNodeWithText("New").fetchSemanticsNode().boundsInRoot
        assertTrue("The New line sits at the top below the header ($newLine vs $header)",
            newLine.top >= header.bottom && newLine.top - header.bottom < with(compose.density) { 80.dp.toPx() })
    }

    @Test fun aShortUnreadChannelWithHistoryIndicatorStaysAnchoredAboveTheComposer() {
        val shortRows = listOf(message("Hello", minutes = 0), message("Unread follow-up", minutes = 1))
        val state = mutableStateOf(ConversationState(shortRows, loading = false, hasMore = true, loadingHistory = true,
            firstUnread = "\$Hello", startsAtUnread = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNodeWithText("New").assertIsDisplayed()
        compose.onNodeWithText("Hello").assertIsDisplayed()
        compose.onNodeWithText("Unread follow-up").assertIsDisplayed()
        val composerTop = compose.onNodeWithContentDescription("Message #design").getUnclippedBoundsInRoot().top
        val before = compose.onNodeWithText("Unread follow-up", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Short unread channel sits right above the composer ($before vs $composerTop)",
            before.bottom <= composerTop && composerTop - before.bottom < 64.dp)

        // Switching from HistoryProgress to ConversationIntro must not shift the short unread channel.
        compose.runOnIdle { state.value = state.value.copy(hasMore = false, loadingHistory = false) }
        compose.waitForIdle()
        assertEquals(before, compose.onNodeWithText("Unread follow-up", useUnmergedTree = true).getUnclippedBoundsInRoot())
    }

    @Test fun aDeletedMessageShowsPlaceholderAndHidesReactionsQuoteRepliesBarAndAttachment() {
        val original = message("Confidential note", minutes = 1)
        val deleted = message("This message was deleted", minutes = 0).copy(
            kind = MessageKind.Deleted,
            reactions = listOf(MessageReaction("🤷‍♂️", 1, false, listOf("@sam:example.org"))),
            replyTo = ReplyPreview("\$parent", ReplyPreview.State.Ready, "Sam", "Quoted parent"),
            thread = MessageThread(2, "Sam", System.currentTimeMillis() - 3_600_000L),
            attachment = MessageAttachment(MessageAttachment.Kind.File, "secret.pdf", "application/pdf", 1_024L,
                null, null, TestMediaSource("mxc://example.org/secret")),
        )
        val state = mutableStateOf(ConversationState(listOf(deleted, original), loading = false, hasMore = false))
        var quoted: String? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    actions = MessageActions(onQuote = { quoted = it.body }), onOpenThread = {})
            }
        }
        // Deleted message keeps placeholder, hides reactions/quote/replies/attachment, and blocks swipe-to-reply.
        compose.onNodeWithText("This message was deleted.").assertIsDisplayed()
        compose.onNodeWithText("🤷‍♂️", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithText("Quoted parent", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithText("2 replies", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithText("secret.pdf", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithText("This message was deleted.").performTouchInput { swipeRight(startX = left + width / 10f, endX = right) }
        compose.runOnIdle { assertNull("Deleted message must not swipe-to-reply", quoted) }

        // Long-press a live message, then redact it while its sheet is open: Copy text must disappear immediately.
        compose.onNodeWithText("Confidential note").performTouchInput { longClick() }
        compose.onNodeWithText("Copy text").assertIsDisplayed()
        compose.runOnIdle {
            state.value = state.value.copy(rows = listOf(deleted, original.copy(kind = MessageKind.Deleted, body = "This message was deleted")))
        }
        compose.waitForIdle()
        compose.onNodeWithText("Copy text").assertDoesNotExist()
    }

    // capability: message.thread-summary
    @Test fun theThreadRepliesBarShowsConciseRelativeTimeWithoutTruncatingOnNarrowPhones() {
        RuntimeEnvironment.setQualifiers("w320dp-h704dp-xxhdpi")
        val now = System.currentTimeMillis()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(
                    message("Plan?", minutes = 0).copy(thread = MessageThread(1, "Sam", now - 3_600_000L)),
                    message("Follow-up", minutes = 1).copy(thread = MessageThread(12, "Mira", now - 25 * 60_000L)),
                    message("Archive", minutes = 2).copy(thread = MessageThread(3, "Sam", now - 2 * 86_400_000L)),
                    message("Fresh", minutes = 3).copy(thread = MessageThread(4, "Mira", now - 10_000L)),
                ), loading = false, hasMore = false), ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, onOpenThread = {})
            }
        }
        fun assertNoEllipsis(label: String) {
            compose.onNodeWithText(label, useUnmergedTree = true).assertIsDisplayed()
                .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { action ->
                    val layouts = mutableListOf<TextLayoutResult>()
                    action(layouts)
                    val layout = layouts.single()
                    assertFalse("Compact reply time '$label' must not truncate on a 320dp phone", layout.isLineEllipsized(0))
                    assertEquals("All characters of '$label' must be visible", label.length, layout.getLineEnd(0, visibleEnd = true))
                }
        }
        compose.onNodeWithText("1 reply", useUnmergedTree = true).assertIsDisplayed()
        assertNoEllipsis("1h ago")
        assertNoEllipsis("25m ago")
        assertNoEllipsis("2d ago")
        assertNoEllipsis("Just now")

        // Deterministic boundary coverage: future clock skew, minute/hour/day thresholds, 7+ day same/prior year, locale.
        val utc = ZoneId.of("UTC")
        val ref = Instant.parse("2026-06-15T12:00:00Z").toEpochMilli()
        assertEquals("Just now", lastReplyLabel(ref + 30_000L, ref, Locale.US, utc))
        assertEquals("Just now", lastReplyLabel(ref - 59_000L, ref, Locale.US, utc))
        assertEquals("1m ago", lastReplyLabel(ref - 60_000L, ref, Locale.US, utc))
        assertEquals("59m ago", lastReplyLabel(ref - 59 * 60_000L, ref, Locale.US, utc))
        assertEquals("1h ago", lastReplyLabel(ref - 3_600_000L, ref, Locale.US, utc))
        assertEquals("23h ago", lastReplyLabel(ref - 23 * 3_600_000L, ref, Locale.US, utc))
        assertEquals("1d ago", lastReplyLabel(ref - 86_400_000L, ref, Locale.US, utc))
        assertEquals("6d ago", lastReplyLabel(ref - 6 * 86_400_000L, ref, Locale.US, utc))
        assertEquals("Jun 8", lastReplyLabel(ref - 7 * 86_400_000L, ref, Locale.US, utc))
        assertEquals("Oct 23, 2024", lastReplyLabel(Instant.parse("2024-10-23T12:00:00Z").toEpochMilli(), ref, Locale.US, utc))
        val german = lastReplyLabel(ref - 7 * 86_400_000L, ref, Locale.GERMANY, utc)
        assertTrue("German locale orders day before month: $german", german.startsWith("8"))
    }

    @Test fun olderHistoryPageMovesDayDividerImmediatelyWithoutSlidingOverMessages() {
        val today = LocalDate.of(2025, 11, 20).atTime(12, 0).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
        val state = mutableStateOf(ConversationState(
            rows = listOf(DayDivider("d-today", today), message("Newest", minutes = 10)),
            loading = false,
            hasMore = true,
        ))
        compose.setContent {
            SlatrixTheme(dark = true) {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {})
            }
        }
        compose.waitForIdle()
        compose.onNodeWithText("Nov 20", substring = true, useUnmergedTree = true).assertIsDisplayed()

        // Pause the clock when older same-day messages arrive above the newest message: the same DayDivider shifts up.
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread {
            state.value = state.value.copy(
                rows = listOf(
                    DayDivider("d-today", today),
                    message("Older 1", minutes = 1),
                    message("Older 2", minutes = 2),
                    message("Newest", minutes = 10),
                ),
                hasMore = false,
            )
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()

        val dividerMidFlight = compose.onNodeWithText("Nov 20", substring = true, useUnmergedTree = true).getUnclippedBoundsInRoot()
        val older1MidFlight = compose.onNodeWithText("Older 1", useUnmergedTree = true).getUnclippedBoundsInRoot()
        compose.mainClock.advanceTimeBy(1_000)
        val dividerSettled = compose.onNodeWithText("Nov 20", substring = true, useUnmergedTree = true).getUnclippedBoundsInRoot()

        assertTrue("DayDivider must sit above Older 1 immediately instead of sliding across bubbles ($dividerMidFlight vs $older1MidFlight)",
            dividerMidFlight.bottom <= older1MidFlight.top)
        assertEquals("DayDivider must land directly at its final position without placement animation drift",
            dividerSettled, dividerMidFlight)

        // When the first live message arrives below, existing bubbles must stay near their prior Y position rather than
        // sweeping in from the viewport edge due to missing prior placement offsets.
        val beforeLive = compose.onNodeWithText("Newest", useUnmergedTree = true).getUnclippedBoundsInRoot()
        compose.runOnUiThread {
            state.value = state.value.copy(rows = state.value.rows + message("Fresh live reply", minutes = 11))
            androidx.compose.runtime.snapshots.Snapshot.sendApplyNotifications()
        }
        compose.mainClock.advanceTimeByFrame()
        val midLive = compose.onNodeWithText("Newest", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Existing message must stay near its prior position on first live arrival ($midLive vs $beforeLive)",
            midLive.top <= beforeLive.top && beforeLive.top - midLive.top < 120.dp)
        compose.mainClock.advanceTimeBy(1_000)
    }

    // capability: conversation.day-dividers
    @Test fun dayLabelsTurnOverAtMidnight() = daysTurnOver { announce(Intent.ACTION_DATE_CHANGED) }

    // capability: conversation.floating-date
    @Test fun theFloatingDayTurnsOverToo() = daysTurnOver(messages = 60, before = {
        compose.onNode(hasScrollToIndexAction()).performTouchInput { down(center); moveBy(Offset(0f, 60f)); moveBy(Offset(0f, 60f)) }
        compose.waitForIdle()
    }) { announce(Intent.ACTION_DATE_CHANGED) }

    @Test fun daysAndTimesFollowTheTimeZone() = daysTurnOver { announce(Intent.ACTION_TIMEZONE_CHANGED) }

    @Test fun dayLabelsTurnOverWhenTheConversationComesBack() = daysTurnOver { life ->
        life.currentState = Lifecycle.State.STARTED
        compose.waitForIdle()
        life.currentState = Lifecycle.State.RESUMED
    }

    private fun announce(action: String) {
        ApplicationProvider.getApplicationContext<Application>().sendBroadcast(Intent(action))
        shadowOf(Looper.getMainLooper()).idle()
    }

    /** A message from twenty minutes ago is from today at noon and from yesterday just after midnight, so the zone moves the clock there. */
    private fun daysTurnOver(messages: Int = 1, before: () -> Unit = {}, notice: (LifecycleRegistry) -> Unit) {
        val zone = TimeZone.getDefault()
        val now = System.currentTimeMillis()
        fun clock(minutes: Int) {
            val offset = Math.floorMod(minutes - (now / 60_000 % 1_440).toInt() + 720, 1_440) - 720
            TimeZone.setDefault(SimpleTimeZone(offset * 60_000, "GMT%+03d:%02d".format(offset / 60, abs(offset % 60))))
        }
        try {
            clock(12 * 60)
            val owner = object : LifecycleOwner {
                val registry = LifecycleRegistry(this)
                override val lifecycle get() = registry
            }
            compose.runOnUiThread { owner.registry.currentState = Lifecycle.State.RESUMED }
            val at = now - 20 * 60_000
            val state = ConversationState(listOf(DayDivider("day", at)) + (1..messages).map { message("Just now $it", minutes = it).copy(timestamp = at) }, loading = false, hasMore = false)
            compose.setContent {
                CompositionLocalProvider(LocalLifecycleOwner provides owner, LocalConnection provides ConnectionState.Connected) {
                    SlatrixTheme { LiveChannelScreen(room, state, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}) }
                }
            }
            before()
            compose.onNodeWithText("Today").assertExists()
            clock(10)
            compose.runOnUiThread { notice(owner.registry) }
            compose.waitForIdle()
            compose.onNodeWithText("Yesterday").assertExists()
            compose.onAllNodes(hasText(timeLabel(at), substring = true), useUnmergedTree = true).onFirst().assertExists()
        } finally {
            TimeZone.setDefault(zone)
        }
    }

    private fun message(body: String, minutes: Int, sender: String = "Mira", state: MessageSendState = MessageSendState.Sent) =
        ConversationMessage(body, "\$$body", "@${sender.lowercase()}:example.org", sender, body, null,
            1_700_000_000_000L + minutes * 600_000L, MessageKind.Text, state, sender == "Jordan", sender.take(1), 0)
}
