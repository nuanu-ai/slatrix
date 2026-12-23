package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationRow
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.DayDivider
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.ReplyPreview
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.LocalConnection
import ai.nuanu.slatrix.ui.account.dayLabel
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasProgressBarRangeInfo
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.hasAnyDescendant
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.Density
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Away from the newest message: how many came below, the way back after a quote, and what day it is. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "en-rGB-w320dp-h704dp-xhdpi")
class ReadingPlaceScreenTest {
    @get:Rule val compose = createComposeRule()
    private val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0, memberCount = 12)
    private var state by mutableStateOf(ConversationState())
    private var connection by mutableStateOf(ConnectionState.Connected)
    private val opened = mutableListOf<String>()
    private val read = mutableListOf<String>()
    private val below = mutableListOf<String>()
    private var font = 1.15f
    /** What a message opened by the reader does: shown at once, unless a check stands in for a server. */
    private var follow: (String) -> Unit = { jumps(it) }
    private val restoration = StateRestorationTester(compose)

    private fun say(n: Int, own: Boolean = false, day: Int = 0, replyTo: Int? = null) = ConversationMessage("m$n", "\$m$n",
        if (own) "@me:example.org" else "@mira:example.org", "Mira", "Message $n", null, START + day * DAY + n * 60_000L, MessageKind.Text,
        MessageSendState.Sent, own, "M", 0, replyTo = replyTo?.let { ReplyPreview("\$m$it", ReplyPreview.State.Ready, "Mira", "Quoted $it") })

    private fun show(rows: List<ConversationRow>, thread: Boolean = false, set: ConversationState.() -> ConversationState = { this }) {
        state = ConversationState(rows, "@me:example.org", loading = false, hasMore = false).set()
        restoration.setContent {
            CompositionLocalProvider(LocalConnection provides connection, LocalDensity provides Density(LocalDensity.current.density, font)) {
                SlatrixTheme {
                    LiveChannelScreen(room, state, ComposerState(loading = false), {}, {}, {}, {}, onRetry = {}, onRetrySend = {}, onDeleteUnsent = {}, threadRoot = "\$m1".takeIf { thread },
                        onOpenMessage = { opened += it; follow(it) }, onRead = { read += it }, onNewestBelow = { below += it })
                }
            }
        }
        compose.waitForIdle()
    }

    private val list get() = compose.onNode(hasScrollToIndexAction())
    private fun scrollTo(index: Int) { list.performScrollToIndex(index); compose.waitForIdle() }
    private fun arrives(vararg rows: ConversationRow) { compose.runOnIdle { state = state.copy(rows = state.rows + rows) }; compose.waitForIdle() }
    private fun find(text: String): Rect? = compose.onAllNodes(hasText(text), useUnmergedTree = true).fetchSemanticsNodes().map { it.boundsInRoot }.firstOrNull { !it.isEmpty }
    private val header get() = compose.onNodeWithContentDescription("Back").fetchSemanticsNode().boundsInRoot.bottom
    private val field get() = compose.onNode(hasSetTextAction()).fetchSemanticsNode().boundsInRoot.top
    private fun button(description: String) = compose.onAllNodes(hasContentDescription(description)).fetchSemanticsNodes().isNotEmpty()
    private val newest = "Jump to recent messages"
    private val back = "Back to where you were"

    // capability: conversation.new-below
    @Test fun messagesThatComeBelowAreCountedUntilTheyAreSeen() {
        show((1..60).map { say(it) })
        scrollTo(30)
        assertTrue("What was read isn't counted", button(newest))
        arrives(say(61))
        assertTrue(button("1 new message, jump to recent"))
        arrives(say(62), say(63, own = true), say(64))
        assertTrue("Your own doesn't count", button("3 new messages, jump to recent"))
        // Message 62 at the bottom, with your own and 64 still below.
        scrollTo(3)
        assertTrue("Only what is still below counts", button("1 new message, jump to recent"))
        scrollTo(30)
        assertTrue("and scrolling up brings none back", button("1 new message, jump to recent"))
        scrollTo(0)
        scrollTo(30)
        assertTrue("nor is there any once the newest was seen", button(newest))
    }

    // capability: conversation.new-below
    @Test fun anUnreadConversationCountsWhatIsLeftBelowItsNewLine() {
        show((1..60).map { say(it) }) { copy(firstUnread = "\$m31", startsAtUnread = true) }
        // As for reading, any part of a message above the composer has been seen, so its row starts where the one before ends.
        val last = (31..60).last { n -> find("Message ${n - 1}")?.let { it.bottom < field } == true }
        assertTrue("Message $last is the last on screen", button("${60 - last} new messages, jump to recent"))
    }

    @Test fun repliesBelowAreCountedInAThreadToo() {
        show((1..30).map { say(it) }, thread = true)
        assertTrue("A thread opens at its root with nothing new", button(newest))
        arrives(say(31), say(32))
        assertTrue(button("2 new messages, jump to recent"))
    }

    @Test fun openedAroundAnOlderMessageItCountsNothing() {
        show((1..60).map { say(it) }) { copy(focused = true, highlight = "\$m20", firstUnread = "\$m10") }
        assertTrue(button(newest))
    }

    // capability: conversation.back-from-quote
    @Test fun afterAQuoteAWayBackLeadsToTheReply() {
        show((1..100).map { if (it == 60) say(it, replyTo = 20) else say(it) })
        scrollTo(36)
        assertTrue("There is no way back yet", !button(back))
        compose.onNode(hasText("Quoted 20", substring = true), useUnmergedTree = true).performClick()
        compose.waitForIdle()
        assertTrue("The quoted message shows", find("Message 20") != null)
        compose.onNodeWithContentDescription(back).performClick()
        compose.waitForIdle()
        assertEquals(listOf("\$m20", "\$m60"), opened)
        assertTrue("and the reply again", find("Message 60") != null)
        assertTrue("where the way back is done", !button(back) && button(newest))
    }

    // capability: conversation.back-from-quote
    @Test fun aQuoteOnScreenNeedsNoWayBack() {
        show((1..100).map { if (it == 60) say(it, replyTo = 58) else say(it) })
        scrollTo(38)
        compose.onNode(hasText("Quoted 58", substring = true), useUnmergedTree = true).performClick()
        compose.waitForIdle()
        assertEquals(listOf("\$m58"), opened)
        assertTrue(find("Message 58") != null && find("Message 60") != null)
        assertTrue(!button(back))
    }

    // capability: conversation.back-from-quote
    @Test fun quotesFollowedOneAfterAnotherLeadBackOneAtATime() {
        show((1..100).map { when (it) { 80 -> say(it, replyTo = 50); 50 -> say(it, replyTo = 20); else -> say(it) } })
        scrollTo(16)
        for (quoted in listOf(50, 20)) {
            compose.onNode(hasText("Quoted $quoted", substring = true), useUnmergedTree = true).performClick()
            compose.waitForIdle()
        }
        for (reply in listOf(50, 80)) {
            compose.onNodeWithContentDescription(back).performClick()
            compose.waitForIdle()
            assertTrue("Back at Message $reply", find("Message $reply") != null)
        }
        assertTrue(!button(back))
    }

    private fun jumps(id: String) { state = state.copy(highlight = id, jump = state.jump + 1, finding = null) }
    private fun change(change: () -> Unit) { compose.runOnIdle(change); compose.waitForIdle() }
    private fun tapQuote(quoted: Int) {
        compose.onNode(hasText("Quoted $quoted", substring = true), useUnmergedTree = true).performClick()
        compose.waitForIdle()
    }

    // capability: conversation.back-from-quote
    @Test fun aQuoteThatDoesNotOpenLeavesNoWayBackBehind() {
        show((1..100).map { if (it == 60) say(it, replyTo = 20) else say(it) })
        // Message 20 was the last one opened, so only a new jump tells that it opened again.
        change { jumps("\$m20") }
        for (target in listOf("\$m30", "\$m20")) {
            scrollTo(36)
            follow = { state = state.copy(finding = it) }
            tapQuote(20)
            change { state = state.copy(finding = null) }
            change { jumps(target) }
            assertTrue("Opened another way, $target has none", !button(back))
            change { jumps("\$m20") }
        }
    }

    // capability: conversation.back-from-quote
    @Test fun aQuoteGivenUpForAnotherMessageLeavesNoWayBackBehind() {
        show((1..100).map { if (it == 60) say(it, replyTo = 20) else say(it) })
        scrollTo(36)
        follow = { state = state.copy(finding = it) }
        tapQuote(20)
        change { state = state.copy(finding = "\$m30") }
        change { jumps("\$m30") }
        assertTrue(find("Message 30") != null && !button(back))
    }

    // capability: conversation.back-from-quote
    @Test fun aWayBackStaysWhenTheNextJumpFails() {
        show((1..100).map { when (it) { 80 -> say(it, replyTo = 50); 50 -> say(it, replyTo = 20); else -> say(it) } })
        scrollTo(16)
        tapQuote(50)
        follow = { state = state.copy(finding = it) }
        tapQuote(20)
        change { state = state.copy(finding = null) }
        assertTrue("From the quote that opened", button(back))
        compose.onNodeWithContentDescription(back).performClick()
        compose.waitForIdle()
        assertEquals("\$m80", opened.last())
        change { state = state.copy(finding = null) }
        assertTrue("The way back didn't open either", button(back))
        follow = { jumps(it) }
        compose.onNodeWithContentDescription(back).performClick()
        compose.waitForIdle()
        assertTrue(find("Message 80") != null && !button(back))
    }

    // capability: conversation.back-from-quote
    @Test fun aQuoteTappedAsAnotherEasesInKeepsItsWayBack() {
        show((1..100).map { when (it) { 60 -> say(it, replyTo = 20); 21 -> say(it, replyTo = 90); else -> say(it) } })
        scrollTo(36)
        compose.mainClock.autoAdvance = false
        compose.onNode(hasText("Quoted 20", substring = true), useUnmergedTree = true).performClick()
        compose.mainClock.advanceTimeUntil { find("Quoted 90") != null }
        assertTrue("Still easing in", !button(back))
        follow = { state = state.copy(finding = it) }
        // As TalkBack taps it: a finger down on the moving list only stops it.
        compose.onAllNodes(hasClickAction() and hasAnyDescendant(hasText("Quoted 90", substring = true)), useUnmergedTree = true)
            .onLast().performSemanticsAction(SemanticsActions.OnClick)
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        assertEquals(listOf("\$m20", "\$m90"), opened)
        change { jumps("\$m90") }
        follow = { jumps(it) }
        compose.onNodeWithContentDescription(back).performClick()
        compose.waitForIdle()
        assertTrue(find("Message 21") != null && opened.last() == "\$m21")
    }

    // capability: conversation.back-from-quote
    @Test fun turningThePhoneWhileAQuoteLoadsKeepsTheWayBack() {
        show((1..100).map { if (it == 60) say(it, replyTo = 20) else say(it) })
        scrollTo(36)
        follow = { state = state.copy(finding = it) }
        tapQuote(20)
        restoration.emulateSavedInstanceStateRestore()
        change { jumps("\$m20") }
        assertTrue(find("Message 20") != null && button(back))
    }

    // capability: conversation.read
    @Test fun aMessageAllBehindTheComposerIsNeitherReadNorSeen() {
        show((1..60).map { say(it) })
        scrollTo(30)
        arrives(say(61))
        read.clear()
        // The one before it at the composer's edge, so the newest is laid out, wholly behind the glass.
        scrollTo(2)
        assertTrue(button("1 new message, jump to recent"))
        assertEquals(emptyList<String>(), read)
        scrollTo(0)
        assertEquals(listOf("\$m61"), read)
    }

    // capability: conversation.read
    @Test fun openingAtTheNewLineReportsTheNewestMessageBelowSoTheConversationIsRead() {
        show((1..60).map { say(it) }) { copy(firstUnread = "\$m31", startsAtUnread = true) }
        assertEquals(listOf("\$m60"), below)
        assertEquals(emptyList<String>(), read)
    }

    @Test fun howeverManyMessagesComeAtOnceTheReaderStaysWhereTheyAre() {
        show((1..100).map { say(it) })
        scrollTo(40)
        val place = find("Message 58")
        arrives(*(101..350).map { say(it) }.toTypedArray())
        assertEquals(place, find("Message 58"))
        assertTrue(button("99+ new messages, jump to recent"))
    }

    private val days = (0..9).flatMap { day -> listOf(DayDivider("d$day", START + day * DAY)) + (1..12).map { say(day * 12 + it, day = day) } }
    private fun label(day: Int) = dayLabel(START + day * DAY)
    /** Whether the day of what is at the top floats right under the header. */
    private fun floats(day: String) = find(day)?.let { it.top - header in 0f..60f } == true
    private fun topDay() = label(((1..120).first { m -> find("Message $m")?.let { it.bottom > header } == true } - 1) / 12)

    // capability: conversation.floating-date
    @Test fun theDayFloatsOverTheMessagesWhileTheyScroll() {
        show(days)
        scrollTo(60)
        compose.mainClock.advanceTimeBy(3_000)
        val day = topDay()
        assertTrue("At rest no day floats", !floats(day))
        compose.mainClock.autoAdvance = false
        list.performTouchInput { down(center); moveBy(Offset(0f, 40f)); moveBy(Offset(0f, 20f)) }
        compose.mainClock.advanceTimeBy(300)
        assertTrue("$day floats under the header", floats(topDay()))
        list.performTouchInput { up() }
        compose.mainClock.advanceTimeBy(600)
        assertTrue("It stays a moment", floats(topDay()))
        compose.mainClock.advanceTimeBy(3_000)
        assertTrue("then goes", !floats(topDay()))
    }

    // capability: conversation.floating-date
    @Test fun theNextDayPushesTheFloatingOneUp() {
        show(days)
        scrollTo(60)
        val top = header
        compose.mainClock.autoAdvance = false
        list.performTouchInput { down(center) }
        var pushed = 0
        val labels = mutableSetOf<String>()
        repeat(160) { step ->
            list.performTouchInput { moveBy(Offset(0f, if (step < 80) 20f else -20f)) }
            compose.mainClock.advanceTimeByFrame()
            if (step < 12) return@repeat
            val chips = (0..9).flatMap { day -> compose.onAllNodes(hasText(label(day)), useUnmergedTree = true).fetchSemanticsNodes().map { day to it.boundsInRoot } }
                .filter { (_, box) -> !box.isEmpty && box.bottom > top && box.top < top + 200 }
            assertTrue("A day shows at the top at step $step", chips.isNotEmpty())
            labels += label(chips.minBy { (_, box) -> box.top }.first)
            for ((a, one) in chips) for ((b, two) in chips) assertTrue("One day never covers another: $chips", a >= b || !one.overlaps(two))
            if (chips.any { (_, box) -> box.top < top }) pushed++
        }
        assertTrue("One gives way under the header", pushed > 0)
        assertTrue("Several days went by: $labels", labels.size >= 2)
    }

    @Test fun theDayStaysOutOfTheConnectionBannersWay() {
        show(days)
        scrollTo(60)
        compose.runOnIdle { connection = ConnectionState.Offline }
        compose.mainClock.autoAdvance = false
        compose.mainClock.advanceTimeBy(3_000)
        list.performTouchInput { down(center); moveBy(Offset(0f, 40f)); moveBy(Offset(0f, 20f)) }
        compose.mainClock.advanceTimeBy(300)
        assertTrue(find(ConnectionState.Offline.label) != null && !floats(topDay()))
    }

    @Test fun theCountLeavesTheArrowAndTheWayBackClearAtAnyFontSize() {
        font = 2f
        show((1..100).map { if (it == 60) say(it, replyTo = 20) else say(it) })
        scrollTo(39)
        compose.onNode(hasText("Quoted 20", substring = true), useUnmergedTree = true).performClick()
        arrives(say(101))
        fun box(description: String) = compose.onNodeWithContentDescription(description).fetchSemanticsNode().boundsInRoot
        val (above, below) = box(back) to box("1 new message, jump to recent")
        val count = compose.onAllNodes(hasText("1"), useUnmergedTree = true).fetchSemanticsNodes().single().boundsInRoot
        assertTrue("$above, $count and the arrow in $below", count.top >= above.bottom && count.bottom <= below.center.y - 24f)
    }

    @Test fun atTheVeryBeginningNoDayFloats() {
        show(days)
        scrollTo(131)
        compose.mainClock.autoAdvance = false
        list.performTouchInput { down(center); moveBy(Offset(0f, -30f)); moveBy(Offset(0f, -10f)) }
        compose.mainClock.advanceTimeBy(300)
        assertTrue("The intro is still at the top", compose.onAllNodes(hasText("This is the very beginning", substring = true)).fetchSemanticsNodes().isNotEmpty())
        assertEquals("Only the day in the conversation itself", 1, compose.onAllNodes(hasText(label(0)), useUnmergedTree = true).fetchSemanticsNodes().size)
    }

    private fun sets(change: ConversationState.() -> ConversationState) = compose.runOnUiThread { state = state.change(); Snapshot.sendApplyNotifications() }
    private fun busy() = compose.onAllNodes(hasProgressBarRangeInfo(ProgressBarRangeInfo.Indeterminate)).fetchSemanticsNodes().map { it.boundsInRoot }

    // capability: conversation.jump-to-message
    @Test fun aSlowQuoteDrawsALineUnderTheHeaderAndMovesNothing() {
        show((1..60).map { say(it) })
        compose.mainClock.autoAdvance = false
        val rest = find("Message 58")
        sets { copy(finding = "\$old") }
        compose.mainClock.advanceTimeBy(300)
        assertTrue("A quick one shows nothing", busy().isEmpty())
        compose.mainClock.advanceTimeBy(300)
        val line = busy().single()
        // Material gives the line a taller box for TalkBack, centered on it.
        assertTrue("A line where the header ends, just below $header: $line", line.center.y - header in 0f..30f)
        assertEquals(rest, find("Message 58"))
        sets { copy(finding = null) }
        compose.mainClock.advanceTimeBy(300)
        assertTrue("It goes with the wait", busy().isEmpty())
        assertEquals(rest, find("Message 58"))
    }

    private companion object {
        const val START = 1_700_000_000_000L
        const val DAY = 86_400_000L
    }
}
