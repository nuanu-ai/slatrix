package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.account.MessageActions
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** How a message's text is set: tables, code, emoji and pills, in a real row. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w320dp-h704dp-xhdpi")
class MessageTextTest {
    @get:Rule val compose = createComposeRule()
    private var quoted: ConversationMessage? = null

    private fun show(body: String, html: String? = null) = compose.setContent {
        SlatrixTheme {
            LiveChannelScreen(RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0),
                ConversationState(listOf(ConversationMessage("m", "\$m", "@mira:example.org", "Mira", body, html, 1_700_000_000_000L,
                    MessageKind.Text, MessageSendState.Sent, false, "M", 0)), loading = false, hasMore = false, ownUserId = "@me:example.org"),
                ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, actions = MessageActions(onQuote = { quoted = it }))
        }
    }

    private fun node(text: String) = compose.onNodeWithText(text, substring = true, useUnmergedTree = true)
    private fun left(text: String) = node(text).fetchSemanticsNode().positionInRoot.x
    private fun layout(text: String) = mutableListOf<TextLayoutResult>()
        .also { results -> node(text).performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(results) } }.single()

    /** Drags the row sideways from [text], in steps a finger would take. */
    private fun drag(text: String, by: Float) {
        node(text).performTouchInput { down(center); repeat(10) { moveBy(Offset(by / 10, 0f)) }; up() }
        compose.waitForIdle()
    }

    private val wide = "<table><tr><th>Service</th><th>Owner</th><th>Errors</th><th>Last deploy</th></tr>" +
        "<tr><td>notifications-worker</td><td>Oleg</td><td>0,11 %</td><td>10:04</td></tr></table>"

    // capability: message.tables
    @Test fun aWideTableScrollsInsideItsMessageAndASwipeRightAtItsStartStillReplies() {
        show("wide", wide)
        val start = left("notifications-worker")
        drag("notifications-worker", -with(compose.density) { 80.dp.toPx() })
        assertTrue("The table moved", left("notifications-worker") < start)
        drag("notifications-worker", with(compose.density) { 300.dp.toPx() })
        assertEquals("Back at its start", start, left("notifications-worker"), 1f)
        assertNull("Scrolling back is not a reply", quoted)

        drag("notifications-worker", with(compose.density) { 100.dp.toPx() })
        assertNotNull("At its start the table leaves the swipe to the row", quoted)
    }

    // capability: message.tables
    @Test fun aTableWrapsItsTextToFitBeforeItScrolls() {
        show("words", "<table><tr><th>Question</th><th>Answer</th></tr><tr><td>When</td>" +
            "<td>On Monday after lunch, if the regression run is done by then and nobody finds a blocker</td></tr></table>")
        val scroll = compose.onNode(SemanticsMatcher.keyIsDefined(SemanticsProperties.HorizontalScrollAxisRange)).fetchSemanticsNode()
        assertEquals("All of it fits", 0f, scroll.config[SemanticsProperties.HorizontalScrollAxisRange].maxValue())
        val answer = layout("On Monday")
        for (line in 1 until answer.lineCount) {
            assertTrue("Between words", answer.layoutInput.text[answer.getLineEnd(line - 1) - 1].isWhitespace())
        }
        assertEquals("A short column keeps its line", 1, layout("Question").lineCount)
    }

    // capability: message.rich-text
    @Test fun aLongLineOfCodeScrollsInsteadOfWrapping() {
        show("code", "<pre><code>val answer = computeSomethingLong(42, \"text\").orElseThrow()\nreturn</code></pre>")
        assertEquals(2, layout("computeSomethingLong").lineCount)
        fun scrolled() = node("computeSomethingLong").fetchSemanticsNode().config[SemanticsProperties.HorizontalScrollAxisRange].value()
        assertEquals(0f, scrolled())
        drag("computeSomethingLong", -with(compose.density) { 80.dp.toPx() })
        assertTrue("The code moved", scrolled() > 0f)
    }

    // capability: message.large-emoji
    @Test fun aMessageOfOnlyEmojiShowsThemLarge() {
        show("🎉🎉")
        assertEquals(32.sp, layout("🎉").layoutInput.style.fontSize)
    }

    // capability: message.mention-pills
    @Test fun aNameTooLongForALineBreaksBetweenItsWords() {
        show("name", "Ask <a href=\"https://matrix.to/#/@max:example.org\">Maximilian Featherstonehaugh (Infrastructure)</a> now")
        val layout = layout("Maximilian")
        val text = layout.layoutInput.text.text
        assertTrue("The name takes more than a line", layout.getLineForOffset(text.indexOf("Maximilian")) < layout.getLineForOffset(text.indexOf(")")))
        for (line in 1 until layout.lineCount) {
            val end = layout.getLineEnd(line - 1)
            assertTrue("\"${text.substring(0, end)}|${text.substring(end)}\" breaks inside a word", text[end - 1].isWhitespace())
        }
    }

    // capability: message.rich-text
    @Test fun inlineCodeStaysOffTheLettersAroundIt() {
        show("code", "File<code>a.kt</code>here, <code>b.kt</code>.")
        val text = layout("a.kt").layoutInput.text
        val pills = text.getStringAnnotations("slatrix.pill", 0, text.length).sortedBy { it.start }
        assertTrue(text[pills[0].start - 1].isWhitespace() && text[pills[0].end].isWhitespace())
        assertEquals("Punctuation follows at once", '.', text[pills[1].end])
    }
}
