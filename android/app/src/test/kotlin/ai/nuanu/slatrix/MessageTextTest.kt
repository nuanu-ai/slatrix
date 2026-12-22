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
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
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
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import kotlin.system.measureTimeMillis

/** How a message's text is set: tables, code, emoji and pills, in a real row. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w320dp-h704dp-xhdpi")
class MessageTextTest {
    @get:Rule val compose = createComposeRule()
    private var quoted: ConversationMessage? = null

    private fun show(body: String, html: String? = null, own: Boolean = false) = showing(body, own) { html }

    private fun showing(body: String = "body", own: Boolean = false, html: () -> String?) = compose.setContent {
        SlatrixTheme {
            LiveChannelScreen(RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0),
                ConversationState(listOf(ConversationMessage("m", "\$m", "@mira:example.org", "Mira", body, html(), 1_700_000_000_000L,
                    MessageKind.Text, MessageSendState.Sent, own, "M", 0)), loading = false, hasMore = false, ownUserId = "@me:example.org"),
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

    private fun hidden() = compose.onNode(SemanticsMatcher.keyIsDefined(SemanticsProperties.HorizontalScrollAxisRange))
        .fetchSemanticsNode().config[SemanticsProperties.HorizontalScrollAxisRange].maxValue()

    // capability: message.tables
    @Test fun aTableWrapsItsTextToFitBeforeItScrolls() {
        show("words", "<table><tr><th>Question</th><th>Answer</th></tr><tr><td>When</td>" +
            "<td>On Monday after lunch, if the regression run is done by then and nobody finds a blocker</td></tr></table>")
        assertEquals("All of it fits", 0f, hidden())
        val answer = layout("On Monday")
        for (line in 1 until answer.lineCount) {
            assertTrue("Between words", answer.layoutInput.text[answer.getLineEnd(line - 1) - 1].isWhitespace())
        }
        assertEquals("A short column keeps its line", 1, layout("Question").lineCount)
    }

    // On a small phone with larger text, as many people have it.
    private fun assertFits(table: String, own: Boolean) {
        RuntimeEnvironment.setFontScale(1.15f)
        show("table", table, own)
        assertEquals("All of it fits", 0f, hidden())
    }

    // capability: message.tables
    @Test fun aTableOfWordsAndPillsFits() = assertFits("<table><tr><th>Вопрос</th><th>Решение</th></tr><tr><td>Когда <b>катим</b></td>" +
        "<td>В понедельник после обеда, если к этому времени закончится регресс и никто не найдёт блокеров</td></tr>" +
        "<tr><td>Кто дежурит</td><td><code>on-call</code> и <a href=\"https://matrix.to/#/@lena:example.org\">Лена М</a></td></tr></table>", own = true)

    // capability: message.tables
    @Test fun aWordTooLongForItsColumnBreaksRatherThanMakeTheTableScroll() = assertFits("<table><tr><th>Вопрос</th><th>Решение</th></tr>" +
        "<tr><td>Кто дежурит</td><td><a href=\"https://matrix.to/#/@k:example.org\">Константин Константинопольский (Platform Infrastructure)</a></td></tr></table>",
        own = false).also {
            val name = layout("Константинопольский")
            val text = name.layoutInput.text
            val broken = (1 until name.lineCount).map { name.getLineEnd(it - 1) }.filterNot { text[it - 1].isWhitespace() }
            val word = text.indexOf("Константинопольский").let { it..it + "Константинопольский".length }
            assertTrue("Only the word that can't fit breaks: ${broken.map { text.substring(0, it) }}", broken.all { it in word })
        }

    // capability: message.tables
    @Test fun aTableThatHasToScrollKeepsItsWordsWhole() {
        RuntimeEnvironment.setFontScale(1.15f)
        show("table", "<table><tr><th>Регион</th><th>Комментарий</th><th>Ошибки</th></tr>" +
            "<tr><td>eu-west</td><td>Очередь подросла, но уже падает</td><td>0,02 %</td></tr></table>")
        assertTrue("Three columns are too wide", hidden() > 0f)
        assertEquals(1, layout("eu-west").lineCount)
    }

    // capability: message.tables
    @Test fun breakingAWordIsOnlyForATableThatThenFits() {
        show("wide", wide)
        assertTrue("Four columns are too wide", hidden() > 0f)
        assertEquals("A word too long to fit is whole when it scrolls anyway", 1, layout("notifications-worker").lineCount)
    }

    // One cell can hold a whole message, and mixed directions cost the most to lay out.
    // capability: message.tables
    @Test fun aLongCellInTwoDirectionsLaysOutInBudget() {
        fun table(cell: String) = "<table><tr><td>notes</td><td>$cell</td></tr></table>"
        val html = mutableStateOf(table("short שלום"))
        showing { html.value }
        compose.waitForIdle()
        val long = table("release שחרור ".repeat(1_500) + "end")
        val elapsed = measureTimeMillis {
            compose.runOnIdle { html.value = long }
            compose.waitForIdle()
        }
        assertEquals("It is laid out", 1, compose.onAllNodesWithText("end", substring = true, useUnmergedTree = true).fetchSemanticsNodes().size)
        assertTrue("A 21,000-letter cell took $elapsed ms", elapsed < 500)
    }

    // capability: message.rich-text
    @Test fun aListsTextKeepsRoomBesideHugeNumbers() {
        RuntimeEnvironment.setFontScale(2f)
        show("list", "<ol start=\"1000000\"><li>Up".repeat(4) + "<ol start=\"1000000\"><li>Go</li></ol>" + "</li></ol>".repeat(4))
        assertEquals(1, layout("Go").lineCount)
    }

    // capability: message.rich-text
    @Test fun aHugeNumberTakesRoomFromItsOwnItemOnly() {
        show("list", "<ol start=\"1000000\"><li>Up<ul><li>Go</li></ul></li></ol>")
        assertTrue("The list inside starts where a short number would put it", left("Go") < left("Up"))
    }

    // capability: message.rich-text
    @Test fun aDeepListsTextKeepsRoom() {
        RuntimeEnvironment.setFontScale(2f)
        show("list", "<ul><li>Up".repeat(12) + "<ul><li>Go</li></ul><pre><code>ok</code></pre>" + "</li></ul>".repeat(12))
        assertEquals(1, layout("Go").lineCount)
        assertTrue("The code block shows too", node("ok").fetchSemanticsNode().boundsInRoot.width > 0f)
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
