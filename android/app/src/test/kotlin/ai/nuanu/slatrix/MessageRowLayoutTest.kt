package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageReaction
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.core.ReplyPreview
import ai.nuanu.slatrix.ui.account.LiveMessageRow
import ai.nuanu.slatrix.ui.account.rememberVideoPlayback
import ai.nuanu.slatrix.ui.account.timeLabel
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.bubble
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.layout.LayoutInfo
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import java.util.Locale
import kotlin.math.abs
import kotlinx.coroutines.awaitCancellation
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** The real message row, measured: its time stays in the corner and nothing overlaps, clips or moves, whatever it holds. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "en-rUS-w640dp-h1600dp-xhdpi")
class MessageRowLayoutTest {
    @get:Rule val compose = createComposeRule()
    private val locale = Locale.getDefault()
    @After fun restoreLocale() = Locale.setDefault(locale)

    private data class Case(val content: String = "ok", val width: Int = 320, val scale: Float = 1f, val rtl: Boolean = false,
        val clock: Locale = Locale.US, val who: String = "named", val quote: String = "none", val replies: Int = 0,
        val state: MessageSendState = MessageSendState.Sent, val seen: Boolean = false, val reactions: Int = 0)

    private val source = TestMediaSource("mxc://example.org/file")
    private fun file(kind: MessageAttachment.Kind, name: String, width: Int? = null, height: Int? = null) =
        MessageAttachment(kind, name, null, 2_400_000, width, height, source, durationMillis = 14_000)
    private val attachments = mapOf(
        "photo" to file(MessageAttachment.Kind.Image, "a.jpg", 1200, 900),
        "tall photo with a caption" to file(MessageAttachment.Kind.Image, "b.jpg", 900, 1200),
        "tiny photo" to file(MessageAttachment.Kind.Image, "dot.png", 24, 24),
        "video" to file(MessageAttachment.Kind.Video, "clip.mp4", 720, 1280),
        "file" to file(MessageAttachment.Kind.File, "The report for the third quarter, final v3.pdf"),
        "short file with a caption" to file(MessageAttachment.Kind.File, "a.md"),
        "audio" to file(MessageAttachment.Kind.Audio, "voice.ogg"),
    )
    /** What a message says, plain or as HTML; an attachment's is its caption. */
    private val texts = mapOf(
        "ok" to "ок", "emoji" to "👍", "one line" to "Who is on call today?",
        "wrapping" to "Смотрю, через полчаса отпишусь, если ошибок не будет до десяти",
        "long words" to "Высокопревосходительствующий электрофотополупроводниковый прибор",
        "url" to "https://example.org/rollouts/2026/very-long-path-that-wraps-over-several-lines",
        "arabic" to "سأرسل التقرير قبل نهاية اليوم إن شاء الله، شكرا لكم", "hebrew" to "בסדר גמור, נדבר מחר",
        "two lines" to "First line\nand more", "tall photo with a caption" to "The view from the window", "short file with a caption" to "Notes",
    )
    private val html = mapOf(
        "code" to "Run <pre><code class=\"language-sh\">./deploy --all --wait\n</code></pre>",
        "quote last" to "Yes<blockquote>Shall we ship?</blockquote>",
        "list" to "<p>The plan:</p><ul><li>check staging</li><li>turn on the flag for one percent</li></ul>",
    )
    private val contents = (texts.keys + html.keys + attachments.keys + listOf("edited", "edited code", "deleted", "encrypted")).toList()

    private fun message(case: Case): ConversationMessage {
        val plain = case.content.removePrefix("edited ")
        val name = when (case.who) { "long name" -> "Константин Константинопольский (Platform)"; else -> "Mira" }
        return ConversationMessage("m", "\$m", "@mira:example.org", name, texts[plain] ?: attachments[plain]?.name ?: "Edited text", html[plain],
            1_700_000_000_000L, when {
                case.content == "deleted" -> MessageKind.Deleted
                case.content == "encrypted" -> MessageKind.Encrypted
                plain in attachments -> MessageKind.Attachment
                else -> MessageKind.Text
            }, case.state, case.who == "yours", "M", 1, grouped = case.who == "grouped", edited = case.content.startsWith("edited"),
            reactions = listOf("👍", "🎉", "❤️", "🔥", "👀", "🙏", "✅", "😂", "🚀", "😍", "a long custom one that no phone could ever fit", "💯")
                .take(case.reactions).mapIndexed { index, key -> MessageReaction(key, 1 + index * 13, index == 0, emptyList()) },
            replyTo = when (case.quote) {
                "short" -> ReplyPreview("\$q", ReplyPreview.State.Ready, "Sam", "Ship it?")
                "long" -> ReplyPreview("\$q", ReplyPreview.State.Ready, "Sam", "Please fix the header copy before the release goes out tonight")
                "loading" -> ReplyPreview("\$q", ReplyPreview.State.Loading)
                else -> null
            },
            thread = MessageThread(case.replies, "Sam", System.currentTimeMillis() - 3_600_000L, unread = case.replies > 1), seen = case.seen,
            attachment = attachments[plain])
    }

    private var case by mutableStateOf(Case())
    private fun show() = compose.setContent {
        val shown = case
        CompositionLocalProvider(LocalDensity provides Density(2f, shown.scale),
            LocalLayoutDirection provides if (shown.rtl) LayoutDirection.Rtl else LayoutDirection.Ltr) {
            SlatrixTheme(dark = false) {
                val videos = rememberVideoPlayback { error("Nothing plays here") }
                // The states and reactions of one message change in place, as they do in a conversation.
                key(shown.copy(state = MessageSendState.Sent, seen = false, reactions = 0)) {
                    Box(Modifier.width(shown.width.dp).testTag("row").wrapContentHeight(Alignment.Top, unbounded = true)) {
                        LiveMessageRow(message(shown), true, false, shown.who != "nameless", null, emptyMap(), { _, _ -> }, {}, {}, { _, _ -> }, {},
                            { _, _, _, _ -> awaitCancellation() }, videos, false, {}, {}, {}, { null }, {}, false) {}
                    }
                }
            }
        }
    }

    /** A text or a picture of a tick: where it is, and where its lines are. */
    private class Part(val node: SemanticsNode, val layout: TextLayoutResult?) {
        val bounds = Rect(node.positionInRoot, Size(node.size.width.toFloat(), node.size.height.toFloat()))
        val text = layout?.layoutInput?.text?.text ?: node.config.getOrNull(SemanticsProperties.ContentDescription)?.first().orEmpty()
        val lines = layout?.run { (0 until lineCount).map { Rect(getLineLeft(it), getLineTop(it), getLineRight(it), getLineBottom(it)).translate(bounds.topLeft) } }.orEmpty()
        fun within(description: (SemanticsNode) -> Boolean) = generateSequence(node) { it.parent }.any(description)
    }

    private inner class Measured {
        val row = Part(compose.onNodeWithTag("row", useUnmergedTree = true).fetchSemanticsNode(), null)
        private val parts = buildList {
            fun visit(node: SemanticsNode) {
                val layouts = mutableListOf<TextLayoutResult>()
                node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layouts)
                val row = node.config.getOrNull(SemanticsActions.OnClick)?.label == "Message actions"
                if (!row && (layouts.isNotEmpty() || SemanticsProperties.ContentDescription in node.config || SemanticsActions.OnClick in node.config))
                    add(Part(node, layouts.firstOrNull()))
                // What a node hides from TalkBack is not on screen either.
                if (!node.config.isClearingSemantics) node.children.forEach(::visit)
            }
            row.node.children.forEach(::visit)
        }
        val chips = parts.filter { SemanticsProperties.Selected in it.node.config }
        private val beside = parts.filter { part ->
            part.within { SemanticsProperties.Selected in it.config || it.config.getOrNull(SemanticsProperties.ContentDescription)?.first().orEmpty().endsWith("profile") } ||
                part.layout == null && part.text == "Not sent"
        }
        // The initials on the bar's face are a picture, and shrink to fit it.
        val inside = parts - beside.toSet() - parts.filter { it.text == "S" }.toSet()
        private val words = setOf(timeLabel(1_700_000_000_000L), "Not sent", "Sending…")
        val time = inside.single { it.layout != null && it.text in words }
        val stamp = inside.filter { it === time || it.layout == null && it.text in setOf("Sent", "Seen", "Sending…") }.map { it.bounds }
            .reduce { a, b -> Rect(minOf(a.left, b.left), minOf(a.top, b.top), maxOf(a.right, b.right), maxOf(a.bottom, b.bottom)) }
        /** The bubble's own bounds, from the layout that draws its fill. */
        val bubble = generateSequence<LayoutInfo>(time.node.layoutInfo) { it.parentInfo }.flatMap { it.getModifierInfo() }
            .first { it.modifier::class == Modifier.bubble(RectangleShape, Color.Unspecified, Color.Unspecified)::class }.coordinates
            .let { Rect(it.positionInRoot(), Size(it.size.width.toFloat(), it.size.height.toFloat())) }
        val texts = inside.filter { it.layout != null && it !== time }
        /** Everything in the bubble by what it says, to compare one state of a message with another. */
        val places get() = listOf(bubble) + inside.filter { it !== time && it.text !in setOf("Sent", "Seen", "Sending…") }.map { it.bounds }
    }

    private fun measure(next: Case): Measured {
        compose.runOnIdle { Locale.setDefault(next.clock); case = next }
        compose.waitForIdle()
        return compose.runOnIdle { Measured() }
    }

    /** What is wrong with a row, in words; nothing when it holds. */
    private fun problems(case: Case, seen: Measured): List<String> = buildList {
        val dp = 2f
        fun end(outer: Rect, inner: Rect) = if (case.rtl) inner.left - outer.left else outer.right - inner.right
        fun Rect.holds(other: Rect) = other.left >= left - 1 && other.right <= right + 1 && other.top >= top - 1 && other.bottom <= bottom + 1
        val media = seen.inside.firstOrNull { it.layout == null && it.text == attachments[case.content]?.name }?.takeIf { "file" !in case.content && case.content != "audio" }
        val captioned = "caption" in case.content
        if (media == null || captioned) {
            if (abs(end(seen.bubble, seen.stamp) - 10 * dp) > 1) add("the time ends ${end(seen.bubble, seen.stamp) / dp} dp from the bubble's edge")
        } else {
            val picture = if (media.bounds.width > seen.stamp.width + 24 * dp) media.bounds else seen.bubble
            if (!picture.holds(seen.stamp) || end(picture, seen.stamp) > 16 * dp + 1) add("the time ${seen.stamp} is not in the corner of its picture $picture")
        }
        val row = Rect(seen.row.bounds.left, 0f, seen.row.bounds.right, Float.MAX_VALUE)
        if (!row.holds(seen.bubble)) add("the bubble ${seen.bubble} leaves the screen $row")
        seen.inside.forEach { if (!seen.bubble.holds(it.bounds)) add("“${it.text}” ${it.bounds} leaves the bubble ${seen.bubble}") }
        seen.chips.forEach { if (!row.holds(it.bounds)) add("a chip ${it.bounds} leaves the screen") }
        val bar = seen.inside.firstOrNull { it.node.config.getOrNull(SemanticsActions.OnClick)?.label == "View thread" }?.bounds
        val controls = seen.inside.filter { SemanticsActions.OnClick in it.node.config && it !== media && it.node.config.getOrNull(SemanticsActions.OnClick)?.label != "Open file" &&
            it.node.config.getOrNull(SemanticsActions.OnClick)?.label != "Play audio" &&
            // A link is part of its text, whose lines count instead.
            it.node.parent?.config?.contains(SemanticsActions.GetTextLayoutResult) != true }
        val stamp = seen.stamp.deflate(1f)
        (seen.texts.flatMap { it.lines } + seen.chips.map { it.bounds } + controls.map { it.bounds }).filter { it.overlaps(stamp) }
            .forEach { add("the time $stamp overlaps $it") }
        seen.chips.forEach { chip -> seen.texts.flatMap { it.lines }.filter { it.overlaps(chip.bounds.deflate(1f)) }.forEach { add("a chip ${chip.bounds} covers a text $it") } }
        for (part in seen.inside.filter { it.layout != null } + seen.chips.filter { it.layout != null }) {
            // A name, a quote, a file's name and a bar may end in an ellipsis; nothing may lose a line, and the time not a letter.
            val text = part.layout!!.multiParagraph
            if (text.height > part.bounds.height + dp || part === seen.time && text.maxIntrinsicWidth > part.bounds.width + dp) add("“${part.text}” is cut")
        }
        // The message's own last line, when the time stands on it.
        val last = seen.texts.filter { bar == null || it.bounds.top < bar.top }.maxByOrNull { it.lines.last().bottom }
        if (last != null && last.lines.last().run { seen.stamp.top < bottom - 1 && seen.stamp.bottom > top + 1 } && media == null) {
            val off = last.bounds.top + last.layout!!.lastBaseline - seen.time.bounds.top - seen.time.layout!!.firstBaseline
            if (abs(off) > 1) add("the time stands $off px off its line")
        }
        val foot = if (bar == null) seen.bubble.bottom else bar.top - 1 * dp
        if (last != null && media == null) {
            if (last.lines.last().top > seen.stamp.bottom) add("the time stands above the last line")
            if (last.lines.last().bottom <= seen.stamp.top + 1 && abs(foot - seen.stamp.bottom - 6 * dp) > 1) add("the time leaves a gap below")
        }
    }

    /** Few cases that still put every value of each property beside every value of each other. */
    private fun pairs(): List<Case> {
        val properties = listOf(contents, listOf(280, 320, 360, 411, 600), listOf(0.85f, 1f, 1.15f, 1.5f, 2f), listOf(false, true), listOf(Locale.US, Locale.UK),
            listOf("yours", "named", "long name", "grouped", "nameless"), listOf("none", "short", "long", "loading"), listOf(0, 1, 12))
        val open = properties.indices.flatMap { a -> (a + 1 until properties.size).flatMap { b ->
            properties[a].indices.flatMap { x -> properties[b].indices.map { y -> (a to x) to (b to y) } } } }.toMutableSet()
        val cases = mutableListOf<Case>()
        while (open.isNotEmpty()) {
            val (first, second) = open.first()
            val chosen = mutableMapOf(first, second)
            fun covered(property: Int, value: Int) = chosen.filterKeys { it != property }
                .map { if (it.key < property) it.toPair() to (property to value) else (property to value) to it.toPair() }
            for (property in properties.indices - chosen.keys)
                chosen[property] = properties[property].indices.maxBy { value -> covered(property, value).count { it in open } }
            for (property in properties.indices) open -= covered(property, chosen.getValue(property)).toSet()
            @Suppress("UNCHECKED_CAST") fun <T> value(property: Int) = properties[property][chosen.getValue(property)] as T
            cases += Case(value(0), value(1), value(2), value(3), value(4), value(5), value(6), value(7))
        }
        return cases
    }

    @Test fun theTimeKeepsItsCornerAndNothingOverlapsClipsOrMovesInAnyMessage() {
        show()
        val problems = pairs().flatMap { case ->
            val plain = measure(case)
            val found = problems(case, plain).toMutableList()
            for (count in listOf(1, 5, 12)) if (case.content != "deleted") {
                val reacted = measure(case.copy(reactions = count))
                found += problems(case, reacted)
                if (reacted.places != plain.places || reacted.stamp != plain.stamp) found += "$count reactions move the message"
                if (reacted.chips.size != count) found += "${reacted.chips.size} of $count chips show"
                val foot = reacted.chips.maxOf { it.bounds.bottom }
                if (abs(reacted.row.node.children.maxOf { Part(it, null).bounds.bottom } - maxOf(foot, reacted.bubble.bottom)) > 1) found += "$count reactions leave a gap below"
            }
            if (case.who == "yours") for ((state, read) in listOf(MessageSendState.Sending to false, MessageSendState.Sent to true, MessageSendState.Failed to false)) {
                val next = measure(case.copy(state = state, seen = read))
                found += problems(case, next)
                if (next.places != plain.places || state != MessageSendState.Failed && next.stamp != plain.stamp) found += "$state, seen $read moves the message"
            }
            found.map { "$it: $case" }
        }
        assertTrue("${problems.size} problems in ${pairs().size} messages\n" + problems.take(40).joinToString("\n"), problems.isEmpty())
    }

    // The bubble grows for its time before the time takes a line, and only then does it cost a line.
    @Test fun aBubbleGrowsForItsTimeAndOnlyAtItsWidestGivesItALine() {
        show()
        val alone = measure(Case("ok", who = "grouped"))
        val line = alone.texts.single().bounds
        assertEquals("One line of text is one line of bubble", line.height + 24f, alone.bubble.height, 1f)
        assertEquals("As wide as its text, a gap and its time", line.width + 16f + alone.stamp.width + 40f, alone.bubble.width, 1f)

        val one = measure(Case("one line", who = "grouped", scale = 1.15f, width = 280))
        val text = one.texts.single().bounds
        assertTrue("Its time no longer fits beside it", text.width + 16f + one.stamp.width > 280 * 2 - 16 - 80 - 48 - 40)
        assertTrue("so it stands under the text", one.stamp.top >= text.bottom - 1)
        assertEquals("on a line of its own height alone", text.height + one.time.bounds.height + 24f, one.bubble.height, 1f)
    }

    // A short message stays short under what is above and below it.
    @Test fun aQuoteAFileAndTheRepliesBarHugWhatTheyHold() {
        show()
        val widest = measure(Case("wrapping", width = 411)).bubble.width
        for (case in listOf(Case(quote = "short", width = 411), Case("short file with a caption", width = 411), Case(replies = 1, width = 411))) {
            val shown = measure(case)
            assertTrue("$case takes ${shown.bubble.width} of $widest px", shown.bubble.width < widest * 0.75f)
        }
        val bar = measure(Case("wrapping", replies = 12, width = 411))
        val open = bar.inside.first { it.node.config.getOrNull(SemanticsActions.OnClick)?.label == "View thread" }
        assertEquals("The bar runs the bubble's width", bar.bubble.width, open.bounds.width, 1f)
    }
}
