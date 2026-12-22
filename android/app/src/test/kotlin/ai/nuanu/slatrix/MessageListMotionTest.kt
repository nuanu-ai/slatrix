package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import android.graphics.Bitmap
import android.graphics.Canvas
import android.provider.Settings
import android.view.View
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.Density
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ApplicationProvider
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Where the conversation's list is and how it gets there, frame by frame, on the smallest phone it is used on. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "en-rGB-w320dp-h704dp-xhdpi")
class MessageListMotionTest {
    @get:Rule val compose = createComposeRule()
    private val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0, memberCount = 12)
    private var state by mutableStateOf(ConversationState())
    private var draft by mutableStateOf(ComposerState(loading = false))
    private lateinit var root: View
    private var white = 0
    private val watching = mutableListOf<Boolean>()
    private var showNewest = {}
    private var font = 1.15f

    private fun say(n: Int, body: String = "Message $n", own: Boolean = false) = ConversationMessage("m$n", "\$m$n", if (own) "@me:example.org" else "@mira:example.org",
        "Mira", body, null, 1_700_000_000_000L + n * 60_000L, MessageKind.Text, MessageSendState.Sent, own, "M", 0)

    private fun show(rows: List<ConversationMessage>, thread: Boolean = false) {
        state = ConversationState(rows, "@me:example.org", loading = false, hasMore = false)
        compose.setContent {
            root = LocalView.current
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, font)) {
                SlatrixTheme(dark = false) {
                    white = SlatrixTheme.colors.bubbleIn.toArgb()
                    LiveChannelScreen(room, state, draft, { draft = draft.copy(text = it) }, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$m1".takeIf { thread },
                        onSendShown = { state = state.copy(sendToShow = false) }, onWatching = { watching += it }, onShowNewest = { showNewest() })
                }
            }
        }
        compose.waitForIdle()
    }

    private val list get() = compose.onNode(hasScrollToIndexAction())
    private fun find(text: String): Rect? = compose.onAllNodes(hasText(text), useUnmergedTree = true).fetchSemanticsNodes().firstOrNull()?.boundsInRoot
    private fun at(text: String) = checkNotNull(find(text)) { "“$text” is not on screen" }
    /** Where the header ends and the composer begins, with nothing between them but messages. */
    private val header get() = compose.onNodeWithContentDescription("Back").fetchSemanticsNode().boundsInRoot.bottom
    private val field get() = compose.onNode(hasSetTextAction()).fetchSemanticsNode().boundsInRoot.top

    /** Makes [change], then reads [look] on each of the next [count] frames. */
    private fun <T> frames(count: Int, change: () -> Unit, look: () -> T): List<T> {
        compose.mainClock.autoAdvance = false
        change()
        compose.runOnUiThread { Snapshot.sendApplyNotifications() }
        return List(count) { compose.mainClock.advanceTimeByFrame(); look() }
    }

    private fun pixels() = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888).also { root.draw(Canvas(it)) }
    /** What the bubble with [text] is filled with, beside its first letter. */
    private fun fill(text: String) = find(text)?.let { pixels().getPixel(it.left.toInt(), it.top.toInt() + 1) }

    /** How much of the screen is others' bubbles, by a sparse look at its pixels. */
    private fun bubbles(): Int {
        val shown = pixels()
        return (0 until root.height step 8).sumOf { y -> (0 until root.width step 8).count { x -> shown.getPixel(x, y) == white } }
    }

    private fun jumpTo(n: Int) = compose.runOnUiThread { state = state.copy(highlight = "\$m$n", jump = state.jump + 1) }
    private fun type(text: String) = compose.onNode(hasSetTextAction()).performTextReplacement(text)

    // capability: conversation.jump-to-message
    @Test fun aJumpToAMessageOnScreenMovesNothing() {
        show((1..100).map { say(it) })
        val rest = at("Message 97")
        val full = bubbles()
        for ((frame, seen) in frames(20, { jumpTo(96) }) { at("Message 97") to bubbles() }.withIndex()) {
            assertEquals("Frame $frame", rest, seen.first)
            assertTrue("Frame $frame shows the conversation: ${seen.second} of $full", seen.second > full / 2)
        }
    }

    // capability: conversation.jump-to-message
    @Test fun aFarJumpLandsNearItsMessageAndEasesTheLastOfTheWay() {
        show((1..100).map { say(it) })
        val full = bubbles()
        val seen = frames(30, { jumpTo(20) }) { find("Message 20") to bubbles() }
        assertTrue("Never blank: ${seen.map { it.second }} of $full", seen.all { it.second > full / 2 })
        val way = seen.mapNotNull { it.first?.top }
        assertTrue("There within two frames", way.size >= 28)
        val steps = way.zipWithNext { a, b -> abs(b - a) }
        assertTrue("It moves in: $way", abs(way.first() - way.last()) in 100f..330f)
        assertTrue("and slows down: $steps", steps.take(3).sum() > steps.drop(6).take(3).sum())
        assertEquals("then rests", way[way.size - 2], way.last())
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpShowsAllOfItsMessageWhereverItIs() = jumpsShowAll(thread = false)
    @Test fun aJumpInAThreadShowsAllOfItsMessageWhereverItIs() = jumpsShowAll(thread = true)

    private fun jumpsShowAll(thread: Boolean) {
        val long = (1..8).joinToString("\n") { "Line $it" }
        show((1..60).map { say(it, if (it == 30) long else "Message $it") }, thread)
        for (target in listOf(2, 3, 30, 59, 60, 1)) {
            jumpTo(target)
            compose.waitForIdle()
            val shown = at(if (target == 30) long else "Message $target")
            assertTrue("Message $target is at $shown, between $header and $field", shown.top >= header && shown.bottom <= field)
        }
    }

    @Test fun atTheLargestTypeAJumpStillShowsAllOfItsMessage() { font = 2f; jumpsShowAll(thread = false) }

    // capability: conversation.jump-to-newest
    @Test fun theWayBackFromAfarSkipsTheRoad() {
        show((1..400).map { say(it) })
        list.performScrollToIndex(360)
        compose.waitForIdle()
        val button = compose.onNodeWithContentDescription("Jump to recent messages")
        compose.mainClock.autoAdvance = false
        button.performClick()
        val seen = List(30) {
            compose.mainClock.advanceTimeByFrame()
            listOf(100, 200, 300).firstOrNull { find("Message $it") != null } to find("Message 400")?.bottom
        }
        assertEquals("Nothing on the way shows", emptyList<Int>(), seen.mapNotNull { it.first })
        // Off screen it has no height; the list lands before the first frame is laid out.
        val way = seen.drop(1).mapNotNull { it.second }.filter { it > 0 }
        assertTrue("It eases in: ${seen.map { it.second }}", way.first() - way.last() in 100f..330f)
        assertTrue("and ends above the composer", way.last() <= field)
    }

    /** The rows over the field open with it, so from here on only the field itself grows. */
    private fun openComposer() { compose.onNode(hasSetTextAction()).performClick(); compose.waitForIdle() }

    private fun toThreadsEnd(last: String) {
        list.performScrollToIndex(state.rows.size + 1)
        compose.waitForIdle()
        assertTrue(at(last).bottom <= field)
    }

    // capability: thread.open
    @Test fun aThreadAtItsEndStaysAboveAGrowingComposer() {
        show((1..30).map { say(it) }, thread = true)
        openComposer()
        toThreadsEnd("Message 30")
        val gap = field - at("Message 30").bottom
        val open = field
        val grown = frames(40, { type("One\nTwo\nThree\nFour") }) { field - at("Message 30").bottom }
        assertTrue("The composer grew", field < open - 40)
        assertTrue("The newest keeps its distance of $gap: $grown", grown.all { abs(it - gap) <= 2 })
    }

    @Test fun aThreadReadInTheMiddleKeepsTheRowAboveTheComposer() {
        show((1..60).map { say(it) }, thread = true)
        openComposer()
        list.performScrollToIndex(20)
        compose.waitForIdle()
        val row = (20..60).map { "Message $it" }.last { text -> find(text)?.let { it.bottom <= field } == true }
        val top = at("Message 22").top
        val gap = field - at(row).bottom
        val open = field
        val grown = frames(40, { type("One\nTwo\nThree\nFour") }) { field - at(row).bottom }
        assertTrue("The composer grew", field < open - 40)
        assertTrue("$row keeps its distance of $gap: $grown", grown.all { abs(it - gap) <= 2 })
        frames(40, { type("") }) { }
        assertEquals("and all comes back with the composer", top, at("Message 22").top, 2f)
    }

    private fun arrives(row: ConversationMessage, sent: Boolean = false) = compose.runOnUiThread { state = state.copy(rows = state.rows + row, sendToShow = sent) }

    /** What came and what it came after are one list: they keep their distance, only go up, and stop where they rest. */
    private fun ridesUp(after: String, change: () -> Unit) {
        val rest = at(after).top
        watching.clear()
        val seen = frames(40, change) {
            assertEquals("No way back shows for what comes by itself", 0,
                compose.onAllNodes(hasContentDescription("Jump to recent messages")).fetchSemanticsNodes().size)
            at(after).top to find("Just came")?.takeIf { it.height > 0 }?.top
        }
        val way = seen.map { it.first }
        assertEquals("It starts from where it was: $way", rest, way.first(), 2f)
        assertTrue("goes up: $way", way.last() < rest - 40)
        assertTrue("without a step back: $way", way.zipWithNext().all { (a, b) -> b <= a })
        assertTrue("and not in one leap: $way", way.zipWithNext().all { (a, b) -> a - b < (rest - way.last()) / 2 })
        val apart = seen.last().let { checkNotNull(it.second) - it.first }
        assertTrue("$apart apart all the way: $seen", seen.all { (old, new) -> new == null || abs(new - old - apart) <= 2 })
        assertTrue("It ends above the composer", at("Just came").bottom <= field)
        assertEquals("The reader is at the newest all along", emptyList<Boolean>(), watching.filter { !it })
    }

    @Test fun aMessageRidesUpWithTheChannelFromBehindTheComposer() {
        show((1..60).map { say(it) })
        ridesUp("Message 60") { arrives(say(61, "Just came")) }
    }

    @Test fun atTheLargestTypeAMessageRidesUpToo() {
        font = 2f
        show((1..60).map { say(it) })
        ridesUp("Message 60") { arrives(say(61, "Just came")) }
    }

    @Test fun aMessageRidesUpWithAChannelTooShortToScroll() {
        show((1..3).map { say(it) })
        ridesUp("Message 3") { arrives(say(4, "Just came")) }
    }

    // capability: composer.send
    @Test fun yourOwnMessageRidesUpTheSameWay() {
        show((1..60).map { say(it) })
        ridesUp("Message 60") { arrives(say(61, "Just came", own = true), sent = true) }
    }

    @Test fun aReplyRidesUpWithAThreadAtItsEnd() {
        show((1..30).map { say(it) }, thread = true)
        toThreadsEnd("Message 30")
        ridesUp("Message 30") { arrives(say(31, "Just came")) }
    }

    @Test fun aMessageThatComesWhileAnotherRidesJoinsIt() {
        show((1..60).map { say(it) })
        frames(3, { arrives(say(61, "Just came")) }) { }
        val before = at("Message 60").top
        val way = listOf(before) + frames(40, { arrives(say(62, "And another")) }) { at("Message 60").top }
        assertTrue("It never leaps or turns back: $way", way.zipWithNext().all { (a, b) -> a - b in -2f..70f })
        assertTrue(at("And another").bottom <= field)
    }

    @Test fun aMessageTallerThanHalfTheScreenOnlyFadesIn() {
        show((1..60).map { say(it) })
        val long = (1..20).joinToString("\n") { "Line $it" }
        val way = frames(20, { arrives(say(61, long)) }) { find(long)?.top }.drop(2)
        assertEquals("In its place from the start: $way", 1, way.distinct().size)
    }

    @Test fun whatComesWhileTheReaderIsElsewhereMovesNothing() {
        show((1..60).map { say(it) })
        list.performScrollToIndex(20)
        compose.waitForIdle()
        val rest = at("Message 35")
        assertEquals(setOf(rest), frames(20, { arrives(say(61, "Just came")) }) { at("Message 35") }.toSet())
    }

    // capability: composer.send
    @Test fun whatYouSendFromOlderMessagesBringsYouToIt() {
        show((1..60).map { say(it) })
        list.performScrollToIndex(40)
        compose.waitForIdle()
        arrives(say(61, "Just came", own = true), sent = true)
        compose.waitForIdle()
        assertTrue(at("Just came").bottom <= field && at("Just came").top > field - 160)
    }

    @Test fun withAnimationsOffAMessageIsThereAtOnce() {
        val resolver = ApplicationProvider.getApplicationContext<Application>().contentResolver
        val scale = Settings.Global.getFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
        Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
        try { landsAtOnce() } finally { Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, scale) }
    }

    private fun landsAtOnce() {
        show((1..60).map { say(it) })
        val way = frames(10, { arrives(say(61, "Just came")) }) { at("Message 60").top }
        assertEquals("One place from the first frame: $way", 1, way.distinct().size)
        assertTrue(at("Just came").bottom <= field)
        assertEquals("and a far message too", 1, frames(10, { jumpTo(20) }) { find("Message 20")?.top }.drop(1).distinct().size)
    }

    @Test fun aMessageThatCameWhileAwayIsSolidWhenScrolledTo() {
        show((1..60).map { say(it) })
        list.performScrollToIndex(20)
        arrives(say(61, "Just came"))
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        list.performScrollToIndex(0)
        compose.mainClock.advanceTimeByFrame()
        assertEquals("Solid at once", white, fill("Just came"))
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpIntoHistoryNotLoadedIsNearItsMessageInEveryFrame() {
        val live = (101..200).map { say(it) }
        show(live)
        list.performScrollToIndex(5)
        compose.waitForIdle()
        val full = bubbles()
        val there = frames(30, { compose.runOnUiThread { state = state.copy(rows = (1..60).map { say(it) }, focused = true, highlight = "\$m20", jump = 1) } }) {
            (find("Message 20")?.top ?: 0f) to bubbles()
        }
        assertTrue("Never blank or elsewhere: $there of $full", there.all { it.first > 0 && it.second > full / 2 })
        assertTrue("It only eases in: $there", there.zipWithNext().all { (a, b) -> abs(a.first - b.first) < 120 })
        showNewest = { state = state.copy(rows = live, focused = false, highlight = null) }
        val back = frames(5, { compose.onNodeWithContentDescription("Jump to recent messages").performClick() }) { find("Message 200")?.bottom }
        assertTrue("and back at the newest: $back", back.drop(1).all { it != null && it > 0 && it <= field })
    }

    // capability: conversation.jump-to-message
    @Test fun aFarMessageIsLitAsItComesIn() {
        show((1..100).map { say(it) })
        val fills = frames(20, { jumpTo(20) }) { fill("Message 20") }
        assertTrue("$fills", fills.drop(1).none { it == null || it == white })
    }

    @Test fun aThreadAtItsEndStaysAboveTheKeyboard() {
        show((1..30).map { say(it) }, thread = true)
        toThreadsEnd("Message 30")
        val gap = field - at("Message 30").bottom
        val open = field
        for (height in listOf(200, 500, 0)) {
            val keyboard = WindowInsetsCompat.Builder().setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, height))
                .setVisible(WindowInsetsCompat.Type.ime(), height > 0).build()
            compose.runOnUiThread { ViewCompat.dispatchApplyWindowInsets(root, keyboard) }
            compose.waitForIdle()
            assertEquals("The composer sits on the keyboard", open - height, field, 1f)
            assertEquals("and the newest on the composer", gap, field - at("Message 30").bottom, 2f)
        }
    }

    // capability: conversation.jump-to-newest
    @Test fun theWayBackStaysPutWhileAJumpEasesIn() {
        show((1..100).map { say(it) })
        list.performScrollToIndex(20)
        compose.waitForIdle()
        val button = compose.onNodeWithContentDescription("Jump to recent messages").fetchSemanticsNode().boundsInRoot
        fun edge() = pixels().getPixel(button.center.x.toInt(), button.top.toInt() + 4)
        assertEquals(white, edge())
        assertEquals("Solid and full size in every frame", setOf(white), frames(20, { jumpTo(20) }) { edge() }.toSet())
    }

    // capability: conversation.jump-to-message
    @Test fun aReaderWhoScrollsAsAJumpEasesInKeepsTheListAndSeesItsMessageLit() {
        show((1..100).map { say(it) })
        frames(4, { jumpTo(20) }) { }
        list.performTouchInput { down(center); moveBy(Offset(0f, 60f)); moveBy(Offset(0f, 40f)) }
        val held = List(10) { compose.mainClock.advanceTimeByFrame(); at("Message 20").top }
        assertEquals("The finger has the list: $held", 1, held.drop(1).distinct().size)
        assertNotEquals("and the message is lit", white, fill("Message 20"))
    }

    private fun drag(by: Float) = list.performTouchInput { down(center); moveBy(Offset(0f, by / 2)); moveBy(Offset(0f, by / 2)) }
    private val wayBack get() = compose.onAllNodes(hasContentDescription("jump to recent", substring = true, ignoreCase = true)).fetchSemanticsNodes().isNotEmpty()

    @Test fun aReaderWhoDragsAwayAsAMessageRidesInIsLeftThere() {
        show((1..60).map { say(it) })
        frames(3, { arrives(say(61, "Just came")) }) { }
        drag(300f)
        compose.mainClock.advanceTimeByFrame()
        val held = at("Message 55").top
        val seen = frames(15, { arrives(say(62, "And another")) }) { at("Message 55").top }
        assertEquals("Nothing pulls the list from the finger: $seen", setOf(held), seen.toSet())
        assertTrue("and the way back shows", wayBack)
        list.performTouchInput { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        assertEquals("The conversation knows they left", false, watching.last())
    }

    @Test fun aReaderWhoDragsAwayAsManyMessagesComeInIsLeftThere() {
        show((1..60).map { say(it) })
        frames(4, { compose.runOnUiThread { state = state.copy(rows = state.rows + (61..90).map { say(it) }) } }) { }
        drag(500f)
        list.performTouchInput { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        assertTrue("The way back shows", wayBack)
        val rest = (1..90).last { n -> find("Message $n")?.let { it.bottom in header..field } == true }.let { "Message $it" }
        val place = at(rest)
        arrives(say(91, "Just came"))
        compose.waitForIdle()
        assertEquals("What comes next moves nothing", place, at(rest))
    }

    // capability: conversation.jump-to-newest
    @Test fun theWayBackEndsAtWhatCameMeanwhile() = endsAtWhatCame(thread = false)
    @Test fun theWayBackInAThreadEndsAtWhatCameMeanwhile() = endsAtWhatCame(thread = true)

    private fun endsAtWhatCame(thread: Boolean) {
        show((1..200).map { say(it) }, thread)
        list.performScrollToIndex(if (thread) 20 else 180)
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.onNodeWithContentDescription("Jump to recent messages").performClick()
        repeat(5) { compose.mainClock.advanceTimeByFrame() }
        arrives(say(201, "Just came"))
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        assertTrue("${at("Just came")} is above the composer at $field", at("Just came").let { it.height > 40 && it.bottom <= field })
        assertTrue(!wayBack)
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpToAMessageTallerThanTheScreenShowsItsStart() = showsTheStart(thread = false)
    @Test fun aJumpInAThreadToAMessageTallerThanTheScreenShowsItsStart() = showsTheStart(thread = true)

    private fun showsTheStart(thread: Boolean) {
        val tall = (1..40).joinToString("\n") { "Line $it" }
        show((1..60).map { say(it, if (it == 30) tall else "Message $it") }, thread)
        jumpTo(30)
        compose.waitForIdle()
        val top = compose.onAllNodes(hasText(tall), useUnmergedTree = true).fetchSemanticsNodes().single().let { it.positionInRoot.y }
        // Its sender's name stands between.
        assertTrue("It starts at $top, right under the header at $header", top - header in 0f..140f)
    }

    // capability: conversation.jump-to-message
    @Test fun fromOneOldPlaceToAnotherNotLoadedItIsNearItsMessageFromTheFirstFrame() {
        show((101..160).map { say(it) })
        val place = (101..160).map { say(it) }
        compose.runOnUiThread { state = state.copy(rows = place, focused = true) }
        compose.waitForIdle()
        list.performScrollToIndex(30)
        compose.waitForIdle()
        val way = frames(30, { compose.runOnUiThread { state = state.copy(rows = (1..60).map { say(it) }, highlight = "\$m33", jump = state.jump + 1) } }) {
            find("Message 33")?.top ?: 0f
        }
        assertTrue("It eases in, lit, wherever the list stood: $way", abs(way.first() - way.last()) in 100f..330f)
    }
}
