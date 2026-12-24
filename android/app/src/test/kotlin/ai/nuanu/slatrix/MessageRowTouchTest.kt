package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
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
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.provider.Settings
import android.view.View
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.click
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.percentOffset
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import androidx.test.espresso.Espresso
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** A message under the finger: held, swiped, tapped and changed while it is, in the real conversation. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "en-rUS-w411dp-h892dp-xhdpi")
class MessageRowTouchTest {
    @get:Rule val compose = createComposeRule()
    private var message by mutableStateOf(ConversationMessage("m", "\$m", "@mira:example.org", "Mira", "The build is green", null, 1_700_000_000_000L,
        MessageKind.Text, MessageSendState.Sent, false, "M", 0))
    private var actions by mutableStateOf(MessageActions())
    private val opened = mutableListOf<String>()
    private val felt = mutableListOf<HapticFeedbackType>()
    private var jumpTo: String? = null
    private lateinit var root: View
    private var bubble = 0

    private fun show() = compose.setContent {
        root = LocalView.current
        CompositionLocalProvider(
            LocalUriHandler provides object : UriHandler { override fun openUri(uri: String) { opened += uri } },
            LocalHapticFeedback provides object : HapticFeedback { override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) { felt += hapticFeedbackType } },
        ) {
            SlatrixTheme {
                LiveChannelScreen(RoomSummary("!room:example.org", "design", false, "", UnreadBadge.None, "D", 0),
                    ConversationState(listOf(message), "@you:example.org", loading = false, hasMore = false, highlight = jumpTo), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {}, actions = actions, onOpenMessage = { opened += "parent" }, onPerson = { opened += it },
                    onOpenThread = {}, onOpenReplies = { _, _ -> opened += "thread" },
                    onOpenFile = { opened += it.name; null })
            }
        }
    }

    /** The open message sheet shows its message a second time, over the first. */
    private fun text(part: String) = compose.onAllNodes(hasText(part, substring = true), useUnmergedTree = true).onFirst()
    private fun pixels() = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) }
    private fun left(part: String) = text(part).fetchSemanticsNode().boundsInRoot.left

    // capability: message.reply
    // A receipt or a reaction can land at any moment, the middle of a swipe included.
    @Test fun aBubbleSwipedWhileItsMessageChangesStillRepliesAndComesHome() {
        var quoted: ConversationMessage? = null
        actions = MessageActions(onQuote = { quoted = it })
        show()
        val rest = left("The build is green")
        text("The build is green").performTouchInput { down(center); repeat(14) { moveBy(Offset(16f, 0f)) } }
        val changed = message.copy(readBy = listOf("@sam:example.org"))
        compose.runOnIdle { message = changed }
        compose.waitForIdle()
        text("The build is green").performTouchInput { up() }
        compose.waitForIdle()
        assertEquals("The swipe still quotes the message, as it is now", changed, quoted)
        assertEquals("and the bubble is back where it was", rest, left("The build is green"), 1f)
    }

    @Test fun aBubbleWhoseMessageIsDeletedMidSwipeComesHome() {
        actions = MessageActions(onQuote = {})
        show()
        val rest = left("The build is green")
        text("The build is green").performTouchInput { down(center); repeat(8) { moveBy(Offset(16f, 0f)) } }
        compose.runOnIdle { }
        assertTrue("It follows the finger", left("The build is green") > rest + 50)
        compose.runOnIdle { message = message.copy(kind = MessageKind.Deleted) }
        compose.waitForIdle()
        assertEquals(rest, left("This message was deleted."), 1f)
    }

    @Test fun aLongPressAnywhereInABubbleOpensItsMenuAndATapStillOpensWhatIsUnderIt() {
        message = message.copy(body = "", formattedBody = "<a href=\"https://example.org/report\">the whole quarterly report</a><br>" +
            "<a href=\"https://matrix.to/#/@sam:example.org\">Sam</a>",
            replyTo = ReplyPreview("\$parent", ReplyPreview.State.Ready, "Quinn", "Is it ready?"), thread = MessageThread(3, "Quinn", 1_700_000_100_000L))
        show()
        fun body(x: Float, y: Float): Pair<() -> SemanticsNodeInteraction, Offset> = { text("quarterly report") } to Offset(x, y)
        val parts = mapOf("a link" to (body(.5f, .25f) to "https://example.org/report"), "a mention" to (body(.05f, .75f) to "@sam:example.org"),
            "the quote" to (({ text("Is it ready?") } to Offset(.5f, .5f)) to "parent"), "the sender" to (({ text("Mira") } to Offset(.5f, .5f)) to "@mira:example.org"),
            "the replies bar" to (({ text("3 replies") } to Offset(.5f, .5f)) to "thread"))
        for ((name, part) in parts) {
            val (place, opens) = part
            val (node, at) = place
            node().performTouchInput { down(percentOffset(at.x, at.y)); advanceEventTime(viewConfiguration.longPressTimeoutMillis + 100); move() }
            compose.waitForIdle()
            assertTrue("Holding $name opens the menu", compose.onAllNodesWithText("Copy text").fetchSemanticsNodes().isNotEmpty())
            node().performTouchInput { up() }
            compose.waitForIdle()
            assertEquals("and letting go opens nothing else", emptyList<String>(), opened)
            assertTrue("$name answers with a tick", HapticFeedbackType.LongPress in felt)
            Espresso.pressBack()
            compose.waitForIdle()
            node().performTouchInput { click(percentOffset(at.x, at.y)) }
            compose.waitForIdle()
            assertEquals("A tap on $name", listOf(opens), opened)
            opened.clear()
            felt.clear()
        }
    }

    @Test fun aTapBesideABubbleOpensNoLinkFromIt() {
        message = message.copy(body = "", formattedBody = "<a href=\"https://example.org/report\">" + "Documentation ".repeat(5).trim() + "</a>")
        show()
        val layouts = mutableListOf<TextLayoutResult>()
        text("Documentation").fetchSemanticsNode().config[SemanticsActions.GetTextLayoutResult].action!!(layouts)
        val lines = layouts.single()
        assertTrue("It wraps", lines.lineCount > 1)
        val y = lines.getLineBottom(0) / 2
        text("Documentation").performTouchInput { click(Offset(lines.getLineRight(0) + 24.dp.toPx(), y)) }
        compose.runOnIdle { assertEquals("Past the bubble", emptyList<String>(), opened) }
        text("Documentation").performTouchInput { click(Offset(lines.getLineRight(0) - 24.dp.toPx(), y)) }
        compose.runOnIdle { assertEquals("On the link", listOf("https://example.org/report"), opened) }
    }

    @Test fun aLongPressOnAnAttachmentOpensTheMenuOnce() {
        message = message.copy(body = "a.md", kind = MessageKind.Attachment, attachment = MessageAttachment(MessageAttachment.Kind.File, "a.md", null, 2_400,
            null, null, TestMediaSource("mxc://example.org/file")))
        show()
        text("a.md").performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").assertIsDisplayed()
        assertEquals(listOf(HapticFeedbackType.LongPress), felt)
    }

    @Test fun aLongPressOnAFailedMessageOpensItsMenuOnce() {
        message = message.copy(own = true, eventId = null, transactionId = "t", sendState = MessageSendState.Failed, canRetry = true)
        show()
        text("The build is green").performTouchInput { longClick() }
        compose.onNodeWithText("Delete message").assertIsDisplayed()
        assertEquals(listOf(HapticFeedbackType.LongPress), felt)
    }

    // What an attachment holds may take a press without a long press of its own.
    @Test fun aLongPressOnAWaveformOrOnOpenInAnotherAppOpensTheMenu() {
        message = message.copy(body = "voice.ogg", kind = MessageKind.Attachment, attachment = MessageAttachment(MessageAttachment.Kind.Audio, "voice.ogg", "audio/ogg",
            24_000, null, null, TestMediaSource("mxc://example.org/voice"), durationMillis = 15_000, waveform = listOf(120, 600, 900, 300), isVoice = true))
        show()
        fun holds(node: () -> SemanticsNodeInteraction) {
            node().performTouchInput { longClick() }
            compose.onNodeWithText("Reply in thread").assertIsDisplayed()
            assertEquals(listOf(HapticFeedbackType.LongPress), felt)
            Espresso.pressBack()
            compose.waitForIdle()
            felt.clear()
        }
        holds { compose.onAllNodesWithContentDescription("Playback position", useUnmergedTree = true).onFirst() }
        text("Voice message").performClick()
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Open in another app", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        holds { text("Open in another app") }
        assertEquals("and letting go opens nothing", emptyList<String>(), opened)
        text("Open in another app").performClick()
        compose.waitForIdle()
        assertEquals(listOf("voice.ogg"), opened)
    }

    // The row knows its quote came late and reserved a width for it; the copy starts with the quote there.
    @Test fun theBubbleLiftedOverTheMenuIsAsWideAsItsRow() {
        val quote = ReplyPreview("\$q", ReplyPreview.State.Loading)
        message = message.copy(body = "ok", replyTo = quote)
        show()
        compose.runOnIdle { message = message.copy(replyTo = quote.copy(state = ReplyPreview.State.Ready, senderName = "Sam", body = "Ship it?")) }
        compose.waitForIdle()
        val edge = left("ok").toInt() - 6
        val y = text("ok").fetchSemanticsNode().boundsInRoot.center.y.toInt()
        /** How far the bubble's fill runs unbroken, anywhere up the screen but for what spans it all. */
        fun width() = pixels().let { shown ->
            (0 until shown.height).map { row -> (edge until shown.width).takeWhile { shown.getPixel(it, row) == bubble }.size }.filter { edge + it < shown.width - 40 }.max()
        }
        bubble = pixels().getPixel(edge, y)
        val rest = width()
        text("ok").performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").assertIsDisplayed()
        compose.waitForIdle()
        assertTrue("A copy of the message is up", rest > 100)
        assertEquals(rest, width())
    }

    @Test fun aHoldGoesOnWhileItsMessageChanges() {
        show()
        text("The build is green").performTouchInput { down(center); advanceEventTime(200); move() }
        compose.runOnIdle { message = message.copy(readBy = listOf("@sam:example.org")) }
        text("The build is green").performTouchInput { advanceEventTime(viewConfiguration.longPressTimeoutMillis); move(); up() }
        compose.onNodeWithText("Copy text").assertIsDisplayed()
        assertEquals("The bubble and the row behind it answer once", listOf(HapticFeedbackType.LongPress), felt)
    }

    @Test fun aBubbleGivesAsAHoldNearsItsMenuAndComesBackWhenLetGo() {
        show()
        fun width() = text("The build is green").fetchSemanticsNode().boundsInRoot.width
        val rest = width()
        compose.mainClock.autoAdvance = false
        text("The build is green").performTouchInput { down(center) }
        compose.mainClock.advanceTimeBy(150)
        assertEquals("A tap moves nothing", rest, width(), 0.1f)
        compose.mainClock.advanceTimeBy(210)
        assertTrue("${width()} of $rest", width() < rest * 0.995f)
        text("The build is green").performTouchInput { up() }
        compose.mainClock.advanceTimeBy(1_000)
        assertEquals(rest, width(), 0.1f)
        compose.onNodeWithText("Copy text").assertDoesNotExist()
    }

    // capability: message.reactions.toggle
    @Test fun aReactionGivesUnderTheFingerAndAnswersWithATick() {
        var toggled = 0
        actions = MessageActions(onReact = { _, _ -> toggled++ })
        message = message.copy(reactions = listOf(MessageReaction("🎉", 128, false, emptyList())))
        show()
        fun width() = text("128").fetchSemanticsNode().boundsInRoot.width
        val rest = width()
        text("128").performTouchInput { down(center) }
        compose.mainClock.advanceTimeBy(200)
        assertEquals("A pressed chip is a little smaller", rest * 0.95f, width(), 0.5f)
        text("128").performTouchInput { up() }
        compose.waitForIdle()
        assertEquals(1, toggled)
        assertTrue("$felt", HapticFeedbackType.Confirm in felt)
        assertEquals(rest, width(), 0.5f)
    }

    @Test fun aNewReactionSpringsInTheFirstOneToo() {
        val party = MessageReaction("🎉", 128, false, emptyList())
        compose.mainClock.autoAdvance = false
        show()
        compose.mainClock.advanceTimeBy(500)
        fun width() = text("128").fetchSemanticsNode().boundsInRoot.width
        compose.runOnUiThread { message = message.copy(reactions = listOf(party)); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeBy(32)
        val early = width()
        compose.mainClock.advanceTimeBy(1_000)
        assertTrue("$early grows to ${width()}", early < width() * 0.95f)
    }

    @Test fun aReactionsCountRollsToTheNext() {
        message = message.copy(reactions = listOf(MessageReaction("🎉", 128, false, emptyList())))
        compose.mainClock.autoAdvance = false
        show()
        compose.mainClock.advanceTimeBy(500)
        compose.runOnUiThread { message = message.copy(reactions = listOf(MessageReaction("🎉", 129, false, emptyList()))); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeBy(48)
        assertTrue("129 comes from below as 128 leaves over it", text("129").fetchSemanticsNode().positionInRoot.y > text("128").fetchSemanticsNode().positionInRoot.y)
        compose.mainClock.advanceTimeBy(300)
        text("128").assertDoesNotExist()
    }

    // capability: message.deleted
    @Test fun aDeletedMessageFadesInPlaceAndAnswersNothingBeforeItsBubbleShrinks() {
        message = message.copy(body = "", formattedBody = "One<br>Two<br><a href=\"https://example.org/report\">Three</a>")
        compose.mainClock.autoAdvance = false
        show()
        compose.mainClock.advanceTimeBy(500)
        val before = text("Three").fetchSemanticsNode().boundsInRoot
        /** How far the darkest of its pixels is from the bubble around it. */
        fun ink(): Int {
            val shown = pixels()
            val bubble = Color.red(shown.getPixel(before.left.toInt() - 6, before.center.y.toInt()))
            return (before.left.toInt() until before.left.toInt() + 60).maxOf { x -> (before.bottom.toInt() - 40 until before.bottom.toInt()).maxOf { y ->
                bubble - Color.red(shown.getPixel(x, y)) } }
        }
        val full = ink()
        compose.runOnUiThread { message = message.copy(kind = MessageKind.Deleted); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeBy(64)
        assertEquals("What it said goes first, in place", before, text("Three").fetchSemanticsNode().boundsInRoot)
        val half = ink()
        assertTrue("$half of $full is left", half in full / 10..full * 9 / 10)
        text("Three").performTouchInput { click(percentOffset(.1f, .85f)) }
        assertEquals("A tap on what is leaving", emptyList<String>(), opened)
        compose.mainClock.advanceTimeBy(200)
        text("Three").assertDoesNotExist()
        text("This message was deleted.").assertExists()
    }

    @Test fun withAnimationsOffADeletedMessageIsGoneAtOnce() {
        val resolver = ApplicationProvider.getApplicationContext<Application>().contentResolver
        val scale = Settings.Global.getFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
        Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
        try {
            compose.mainClock.autoAdvance = false
            show()
            compose.mainClock.advanceTimeBy(500)
            compose.runOnUiThread { message = message.copy(kind = MessageKind.Deleted); Snapshot.sendApplyNotifications() }
            compose.mainClock.advanceTimeBy(48)
            text("The build is green").assertDoesNotExist()
        } finally {
            Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, scale)
        }
    }

    // capability: message.thread-summary
    @Test fun theRepliesBarsTimeKeepsUpWithTheClock() {
        message = message.copy(thread = MessageThread(2, "Sam", System.currentTimeMillis() - 58_000L))
        show()
        text("Just now").assertExists()
        compose.waitUntil(10_000) { compose.onAllNodesWithText("1m ago", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun aJumpLightsTheBubbleAndNothingAroundIt() {
        jumpTo = "\$m"
        compose.mainClock.autoAdvance = false
        show()
        compose.mainClock.advanceTimeBy(500)
        val words = text("The build is green").fetchSemanticsNode().boundsInRoot
        val lit = pixels()
        compose.mainClock.advanceTimeBy(5_000)
        val dark = pixels()
        fun changed(x: Float, y: Float) = dark.getPixel(x.toInt(), y.toInt()) != lit.getPixel(x.toInt(), y.toInt())
        assertTrue("The bubble lights up", changed(words.left - 6, words.center.y))
        assertFalse("The room beside it stays", changed(root.width - 4f, words.center.y))
        assertFalse("and so does the gap above it", changed(words.center.x, words.top - 60))
    }

    // capability: message.pin
    // capability: message.save
    @Test fun aPinnedOrSavedMessageSaysSoByItsTime() {
        show()
        compose.onNodeWithContentDescription("Pinned", useUnmergedTree = true).assertDoesNotExist()
        compose.runOnIdle { actions = MessageActions(pinned = setOf("\$m")) }
        compose.onNodeWithContentDescription("Pinned", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("Saved for later", useUnmergedTree = true).assertDoesNotExist()
        compose.runOnIdle { actions = MessageActions(saved = setOf("\$m")) }
        compose.onNodeWithContentDescription("Pinned", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithContentDescription("Saved for later", useUnmergedTree = true).assertIsDisplayed()
    }
}
