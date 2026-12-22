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
import ai.nuanu.slatrix.ui.account.LiveMessageRow
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.account.rememberVideoPlayback
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.provider.Settings
import android.view.View
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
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
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.percentOffset
import androidx.compose.ui.test.performTouchInput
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

    private fun show() = compose.setContent {
        CompositionLocalProvider(
            LocalUriHandler provides object : UriHandler { override fun openUri(uri: String) { opened += uri } },
            LocalHapticFeedback provides object : HapticFeedback { override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) { felt += hapticFeedbackType } },
        ) {
            SlatrixTheme {
                LiveChannelScreen(RoomSummary("!room:example.org", "design", false, "", UnreadBadge.None, "D", 0),
                    ConversationState(listOf(message), "@you:example.org", loading = false, hasMore = false), ComposerState(loading = false),
                    {}, {}, {}, {}, {}, {}, {}, {}, actions = actions, onOpenMessage = { opened += "parent" }, onPerson = { opened += it },
                    onOpenThread = {}, onOpenReplies = { _, _ -> opened += "thread" })
            }
        }
    }

    /** The open message sheet shows its message a second time, over the first. */
    private fun text(part: String) = compose.onAllNodes(hasText(part, substring = true), useUnmergedTree = true).onFirst()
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

    @Test fun aLongPressOnAnAttachmentOpensTheMenuOnce() {
        message = message.copy(body = "a.md", kind = MessageKind.Attachment, attachment = MessageAttachment(MessageAttachment.Kind.File, "a.md", null, 2_400,
            null, null, TestMediaSource("mxc://example.org/file")))
        show()
        text("a.md").performTouchInput { longClick() }
        compose.onNodeWithText("Reply in thread").assertIsDisplayed()
        assertEquals(listOf(HapticFeedbackType.LongPress), felt)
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
    @Test fun aDeletedMessageFadesBeforeItsBubbleShrinks() {
        message = message.copy(body = "One\nTwo\nThree")
        compose.mainClock.autoAdvance = false
        show()
        compose.mainClock.advanceTimeBy(500)
        val before = text("Three").fetchSemanticsNode().boundsInRoot
        compose.runOnUiThread { message = message.copy(kind = MessageKind.Deleted); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeBy(48)
        assertEquals("What it said goes first, in place", before, text("Three").fetchSemanticsNode().boundsInRoot)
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

    @Test fun aHighlightLightsTheBubbleAndNothingAroundIt() {
        lateinit var root: View
        var strength by mutableFloatStateOf(0f)
        compose.setContent {
            root = LocalView.current
            SlatrixTheme {
                LiveMessageRow(message, true, false, false, null, emptyMap(), null, {}, null, null, {}, { _, _, _, _ -> null },
                    rememberVideoPlayback { error("Nothing plays here") }, false, {}, {}, {}, { null }, null, false, highlight = { strength }) {}
            }
        }
        fun pixels() = compose.runOnIdle { Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) } }
        val dark = pixels()
        strength = 1f
        val lit = pixels()
        val words = text("The build is green").fetchSemanticsNode().boundsInRoot
        fun changed(x: Float, y: Float) = dark.getPixel(x.toInt(), y.toInt()) != lit.getPixel(x.toInt(), y.toInt())
        assertTrue("The bubble lights up", changed(words.left - 4, words.center.y))
        assertFalse("The room beside it stays", changed(root.width - 4f, words.center.y))
        assertFalse("and so does the gap above it", changed(words.center.x, 4f))
    }

    // capability: message.pin
    // capability: message.save
    @Test fun aPinnedOrSavedMessageSaysSoByItsTime() {
        show()
        compose.onNodeWithContentDescription("Pinned", useUnmergedTree = true).assertDoesNotExist()
        compose.runOnIdle { actions = MessageActions(pinned = setOf("\$m"), saved = setOf("\$m")) }
        compose.onNodeWithContentDescription("Pinned", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("Saved for later", useUnmergedTree = true).assertIsDisplayed()
    }
}
