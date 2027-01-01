package ai.nuanu.slatrix.ui.account

import kotlin.math.ceil
import kotlin.math.roundToInt

import androidx.compose.ui.text.TextLayoutResult

import androidx.compose.ui.layout.layout

import androidx.compose.ui.layout.VerticalAlignmentLine

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.MessageBlock
import ai.nuanu.slatrix.core.MessageBodyRenderer
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageRun
import ai.nuanu.slatrix.core.MessageTextStyle
import ai.nuanu.slatrix.core.withTiedWords
import ai.nuanu.slatrix.ui.designsystem.AppColors
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import ai.nuanu.slatrix.ui.designsystem.message
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.ResolvedTextDirection
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.offset

/** One line of a message, without its line break, and the block it sits in. */
private class Line(val runs: MutableList<MessageRun> = mutableListOf(), var block: MessageBlock? = null, var endsParagraph: Boolean = false) {
    val marker get() = runs.firstOrNull()?.takeIf { it.marker }
    val heading get() = (block?.heading ?: 0) > 0
}

/**
 * Lines that sit together: text, a heading's line, or a list item with its marker, which an item's continued text
 * leaves empty. One after a blank line or a paragraph's end starts a [paragraph].
 */
private sealed interface Piece {
    val lines: List<Line>
    val paragraph: Boolean
    data class Text(override val lines: List<Line>, override val paragraph: Boolean = false) : Piece {
        val heading get() = lines.first().heading
    }
    data class Item(val depth: Int, val marker: String, override val lines: List<Line>, override val paragraph: Boolean = false) : Piece
}

/** What each run shows, with the words that share a line tied across runs of different styles; code keeps its text. */
private fun Line.tied(longest: Int): List<String> {
    if (block?.code == true) return runs.map { it.text }
    var end = 0
    val tied = runs.joinToString("") { it.unbroken() }.withTiedWords(longest)
    return runs.map { run ->
        val start = end
        end += run.text.length
        if (MessageTextStyle.Code in run.styles) run.text else tied.substring(start, end)
    }
}

private fun headingScale(level: Int?) = when (level) {
    1 -> UiMetrics.Heading1Scale
    2 -> UiMetrics.Heading2Scale
    else -> 1f
}

/** A mention keeps to one line, name and all, unless it is long. */
private fun MessageRun.unbroken() =
    if (mention != null && text.length <= MentionUnbroken) text.replace(' ', '\u00A0').replace('-', '\u2011') else text

/** The room between two neighbours in a message, in multiples of its text size. A quote, code block or table is null. */
private fun room(above: Piece?, below: Piece?): Float = when {
    (below as? Piece.Text)?.heading == true -> UiMetrics.HeadingGapAbove
    (above as? Piece.Text)?.heading == true -> UiMetrics.HeadingGapBelow
    above == null || below == null || above is Piece.Item != below is Piece.Item -> UiMetrics.BlockGap
    below is Piece.Item && below.marker.isNotEmpty() -> UiMetrics.ItemGap
    below.paragraph -> UiMetrics.ParagraphGap
    below is Piece.Item -> UiMetrics.ItemGap
    else -> 0f
}

private fun lines(runs: List<MessageRun>): List<Line> {
    val lines = mutableListOf(Line())
    for (run in runs) {
        run.text.split('\n').forEachIndexed { index, part ->
            if (index > 0) {
                // A line break belongs to the line it ends.
                lines.last().block = lines.last().block ?: run.block
                lines.last().endsParagraph = run.endsParagraph
                lines += Line()
            }
            if (part.isNotEmpty()) {
                lines.last().runs += run.copy(text = part)
                lines.last().block = lines.last().block ?: run.block
            }
        }
    }
    if (lines.size > 1 && lines.last().runs.isEmpty()) lines.removeAt(lines.lastIndex)
    return lines
}

private fun pieces(lines: List<Line>): List<Piece> {
    val pieces = mutableListOf<Piece>()
    var paragraph = false
    for (line in lines) {
        val depth = line.block?.list ?: 0
        val marker = line.marker
        val last = pieces.lastOrNull()
        // A code block keeps its blank lines as written.
        if (line.runs.isEmpty() && line.block?.code != true) {
            paragraph = pieces.isNotEmpty()
            continue
        }
        when {
            marker != null -> pieces += Piece.Item(depth, marker.text.trimEnd(), listOf(Line(line.runs.drop(1).toMutableList(), line.block)), paragraph)
            depth > 0 && !paragraph && last is Piece.Item && last.depth == depth -> pieces[pieces.lastIndex] = last.copy(lines = last.lines + line)
            depth > 0 -> pieces += Piece.Item(depth, "", listOf(line), paragraph)
            !paragraph && !line.heading && last is Piece.Text && !last.heading -> pieces[pieces.lastIndex] = last.copy(lines = last.lines + line)
            else -> pieces += Piece.Text(listOf(line), paragraph)
        }
        paragraph = line.endsParagraph
    }
    return pieces
}

/** Lines in a quote, a code block, both or neither, grouped as the Mac draws them; a nested quote shows one bar. */
private fun groups(runs: List<MessageRun>): List<Pair<MessageBlock, List<Piece>>> =
    lines(runs).fold(mutableListOf<MutableList<Line>>()) { groups, line ->
        val last = groups.lastOrNull()?.last()?.block ?: MessageBlock()
        val block = line.block ?: MessageBlock()
        if (groups.isNotEmpty() && (last.quote > 0) == (block.quote > 0) && last.code == block.code) groups.last() += line
        else groups += mutableListOf(line)
        groups
    }.map { (it.first().block ?: MessageBlock()) to pieces(it) }

internal const val PILL_ANNOTATION_TAG = "slatrix.pill"
/** Narrow no-break space keeps rounded pill padding inside text layout so adjacent text and punctuation never collide. */
private const val PILL_PAD = "\u202F"
/** Breakable thin space separates immediately adjacent pills without gluing them together across line wraps. */
private const val PILL_SEPARATOR = "\u2009"

internal enum class PillKind(val annotation: String) {
    Mention("mention"),
    MentionYou("mention_you"),
    Code("code"),
}

internal data class TextPill(val start: Int, val end: Int, val kind: PillKind, val color: Color)

internal data class StyledMessageText(val text: AnnotatedString, val pills: List<TextPill>)

internal data class PillRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
    val color: Color,
    val outlined: Boolean = false,
)

private fun pillIdentity(run: MessageRun, me: String?): Pair<String, PillKind>? = when {
    run.mention != null -> "m:${run.mention}" to if (run.mention == me || run.mention == "@room") PillKind.MentionYou else PillKind.Mention
    MessageTextStyle.Code in run.styles && !run.block.code -> "c" to PillKind.Code
    else -> null
}

private fun buildStyledText(
    lines: List<Line>,
    colors: AppColors,
    baseSize: TextUnit,
    codeSize: TextUnit,
    emote: Boolean,
    edited: Boolean,
    editedFontSize: TextUnit,
    me: String?,
    longest: Int,
    onMention: ((String) -> Unit)?,
): StyledMessageText {
    val pills = mutableListOf<TextPill>()
    fun spanStyleFor(run: MessageRun, yours: Boolean): SpanStyle {
        val code = MessageTextStyle.Code in run.styles
        val heading = run.block.heading
        val decorations = listOfNotNull(
            TextDecoration.LineThrough.takeIf { MessageTextStyle.Strike in run.styles },
            TextDecoration.Underline.takeIf {
                MessageTextStyle.Underline in run.styles ||
                    run.link != null && run.mention == null && colors.underlineLinks
            },
        )
        val size = when {
            code -> codeSize
            heading in 1..2 -> baseSize * headingScale(heading)
            else -> TextUnit.Unspecified
        }
        return SpanStyle(
            color = when {
                run.mention != null -> if (yours) colors.mentionYouText else colors.mentionText
                run.link != null -> colors.accent
                heading > 0 -> colors.textPrimary
                else -> Color.Unspecified
            },
            fontWeight = when {
                MessageTextStyle.Bold in run.styles || heading > 0 -> FontWeight.Bold
                yours && colors.mentionYouFill == Color.Transparent -> FontWeight.Medium
                else -> null
            },
            fontStyle = FontStyle.Italic.takeIf { MessageTextStyle.Italic in run.styles },
            fontFamily = FontFamily.Monospace.takeIf { code },
            fontSize = size,
            textDecoration = decorations.takeIf { it.isNotEmpty() }?.let(TextDecoration::combine),
        )
    }

    fun AnnotatedString.Builder.appendLines() {
        lines.forEachIndexed { lineIndex, line ->
            if (lineIndex > 0) append('\n')
            val tied = line.tied(longest)
            var runIndex = 0
            var previousWasPill = false
            while (runIndex < line.runs.size) {
                val first = line.runs[runIndex]
                val identity = pillIdentity(first, me)
                if (identity == null) {
                    val style = spanStyleFor(first, yours = false)
                    val link = first.link
                    val shown = tied[runIndex]
                    if (link != null) withLink(LinkAnnotation.Url(link, TextLinkStyles(style))) { append(shown) }
                    else withStyle(style) { append(shown) }
                    previousWasPill = false
                    runIndex++
                    continue
                }
                val (key, kind) = identity
                var groupEnd = runIndex + 1
                while (groupEnd < line.runs.size && pillIdentity(line.runs[groupEnd], me)?.first == key) groupEnd++
                val group = line.runs.subList(runIndex, groupEnd)
                fun touches(run: Int, letter: (String) -> Char) = line.runs.getOrNull(run)
                    ?.takeIf { pillIdentity(it, me) == null && letter(it.text).isLetterOrDigit() } != null
                val yours = kind == PillKind.MentionYou
                val fill = when (kind) {
                    PillKind.MentionYou -> colors.mentionYouFill
                    PillKind.Mention -> colors.mentionFill
                    PillKind.Code -> colors.inlineCode
                }
                // Where the whole message says it names you, your name stands in the text as a word.
                val bare = fill == Color.Transparent
                if (previousWasPill) append(PILL_SEPARATOR) else if (!bare && touches(runIndex - 1, String::last)) append(PILL_PAD)
                val unbroken = group.sumOf { it.text.length } <= MentionUnbroken

                val person = first.mention?.takeIf { it != "@room" }
                val pillStart = length
                if (!bare) append(PILL_PAD)
                if (person != null && onMention != null) {
                    val linkColor = if (yours) colors.mentionYouText else colors.mentionText
                    // Keep link annotation strictly on the mention text so accessibility labels exclude padding chars.
                    withLink(LinkAnnotation.Clickable(person, TextLinkStyles(SpanStyle(color = linkColor))) { onMention(person) }) {
                        for (run in group) {
                            val shown = if (unbroken) run.text.replace(' ', '\u00A0').replace('-', '\u2011') else run.text
                            withStyle(spanStyleFor(run, yours)) { append(shown) }
                        }
                    }
                } else {
                    for (run in group) {
                        val shown = if (run.mention == null || !unbroken) run.text else run.text.replace(' ', '\u00A0').replace('-', '\u2011')
                        val runStyle = spanStyleFor(run, yours)
                        val link = run.link
                        if (link != null && run.mention == null) {
                            withLink(LinkAnnotation.Url(link, TextLinkStyles(runStyle))) { append(shown) }
                        } else {
                            withStyle(runStyle) { append(shown) }
                        }
                    }
                }
                if (!bare) {
                    append(PILL_PAD)
                    val pillEnd = length
                    addStringAnnotation(PILL_ANNOTATION_TAG, kind.annotation, pillStart, pillEnd)
                    pills += TextPill(pillStart, pillEnd, kind, fill)
                    if (touches(groupEnd, String::first)) append(PILL_PAD)
                }
                previousWasPill = !bare
                runIndex = groupEnd
            }
        }
    }

    val text = buildAnnotatedString {
        if (emote) withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { appendLines() } else appendLines()
        if (edited) withStyle(SpanStyle(color = colors.textSecondary, fontSize = editedFontSize)) { append(" (edited)") }
    }
    return StyledMessageText(text, pills)
}

private class GlyphSpan(val left: Float, val right: Float, val startOffset: Int, val endOffset: Int)

/** Computes rounded pill rectangles per disjoint visual run on each line, handling wrapped and mixed-direction BiDi text. */
internal fun computePillRects(layout: TextLayoutResult, pills: List<TextPill>, wrapPadPx: Float): List<PillRect> {
    val text = layout.layoutInput.text
    if (pills.isEmpty() || layout.lineCount == 0 || text.isEmpty()) return emptyList()
    val maxWidth = layout.size.width.toFloat()
    val rects = ArrayList<PillRect>(pills.size)
    for (pill in pills) {
        val start = pill.start.coerceIn(0, text.length)
        val end = pill.end.coerceIn(0, text.length)
        if (start >= end) continue
        val firstLine = layout.getLineForOffset(start)
        val lastLine = layout.getLineForOffset(end - 1)
        for (line in firstLine..lastLine) {
            val lineStart = layout.getLineStart(line)
            val lineEnd = layout.getLineEnd(line, visibleEnd = true)
            var segStart = maxOf(start, lineStart)
            var segEnd = minOf(end, lineEnd)
            while (segEnd > segStart && text[segEnd - 1] == ' ') segEnd--
            if (segStart >= segEnd) continue

            // Collect non-empty character boxes and merge touching visual boxes so BiDi reordering never paints over plain text.
            val boxes = ArrayList<GlyphSpan>(segEnd - segStart)
            for (offset in segStart until segEnd) {
                val box = layout.getBoundingBox(offset)
                if (box.right > box.left) boxes += GlyphSpan(box.left, box.right, offset, offset + 1)
            }
            if (boxes.isEmpty()) continue
            boxes.sortBy { it.left }

            val merged = ArrayList<GlyphSpan>(2)
            for (span in boxes) {
                val prev = merged.lastOrNull()
                if (prev != null && span.left <= prev.right + BidiMergeTolerancePx) {
                    merged[merged.lastIndex] = GlyphSpan(
                        left = prev.left,
                        right = maxOf(prev.right, span.right),
                        startOffset = minOf(prev.startOffset, span.startOffset),
                        endOffset = maxOf(prev.endOffset, span.endOffset),
                    )
                } else {
                    merged += span
                }
            }

            val lineTop = layout.getLineTop(line)
            val lineBottom = layout.getLineBottom(line)
            val lineHeight = lineBottom - lineTop
            val vInset = (lineHeight * PillVerticalInsetRatio).coerceAtMost(lineHeight * 0.2f)
            val top = lineTop + vInset
            val bottom = lineBottom - vInset
            if (bottom <= top) continue

            val wrapsBefore = segStart > start
            val wrapsAfter = segEnd < end
            val startRtl = layout.getBidiRunDirection(segStart) == ResolvedTextDirection.Rtl
            val endRtl = layout.getBidiRunDirection(segEnd - 1) == ResolvedTextDirection.Rtl
            for (run in merged) {
                val padLeft = if ((wrapsBefore && !startRtl && segStart in run.startOffset until run.endOffset) ||
                    (wrapsAfter && endRtl && (segEnd - 1) in run.startOffset until run.endOffset)
                ) wrapPadPx else 0f
                val padRight = if ((wrapsAfter && !endRtl && (segEnd - 1) in run.startOffset until run.endOffset) ||
                    (wrapsBefore && startRtl && segStart in run.startOffset until run.endOffset)
                ) wrapPadPx else 0f
                val clampedLeft = (run.left - padLeft).coerceAtLeast(0f)
                val clampedRight = (run.right + padRight).coerceAtMost(maxWidth)
                if (clampedRight > clampedLeft) {
                    rects += PillRect(clampedLeft, top, clampedRight, bottom, pill.color, outlined = pill.kind == PillKind.Code)
                }
            }
        }
    }
    return rects
}

private const val PillVerticalInsetRatio = 0.05f
private const val BidiMergeTolerancePx = 1.5f
/** A name up to this long never breaks across lines, as a pill doesn't on the Mac; a longer one breaks between its words. */
private const val MentionUnbroken = 20

/** What a message stacks: runs of lines that share a quote or code block, or neither, and cards. */
private sealed interface Part {
    /** Its first and last lines, for the [room] around it; null when it draws as a block of its own. */
    val first: Piece? get() = null
    val last: Piece? get() = null
    data class Rich(val block: MessageBlock, val pieces: List<Piece>) : Part {
        private val plain get() = block.quote == 0 && !block.code
        override val first get() = pieces.firstOrNull().takeIf { plain }
        override val last get() = pieces.lastOrNull().takeIf { plain }
    }
    data class Card(val segment: MessageSegment) : Part
}

/** A message's text as Slack shows it: formatting, links, mention pills, quotes, lists and code blocks. */
@Composable
fun MessageBody(message: ConversationMessage, color: Color, me: String?, names: Map<String, String>, onMention: ((String) -> Unit)? = null) {
    val colors = SlatrixTheme.colors
    val typeStyle = MaterialTheme.typography.message
    val textStyle = if (remember(message.runs) { MessageBodyRenderer.isLargeEmoji(message.runs) }) typeStyle.copy(
        fontSize = typeStyle.fontSize * UiMetrics.LargeEmojiScale, lineHeight = typeStyle.lineHeight * UiMetrics.LargeEmojiScale) else typeStyle
    when (message.kind) {
        MessageKind.Deleted -> return Text(buildAnnotatedString {
            withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append("This message was deleted.") }
        }, Modifier.endsLastLine { null }, style = textStyle, color = colors.textSecondary)
        MessageKind.Encrypted -> return Row(Modifier.endsLastLine { null }, verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny)) {
            val secondary = MaterialTheme.typography.bodyMedium
            Icon(Icons.Outlined.Lock, null, Modifier.size(with(LocalDensity.current) { secondary.fontSize.toDp() }), tint = colors.textSecondary)
            Text(buildAnnotatedString { withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(message.body) } },
                style = secondary, color = colors.textSecondary)
        }
        else -> {}
    }
    val hasMentions = remember(message.runs) { message.runs.any { it.mention != null } }
    val mentionNames = if (hasMentions) names else emptyMap()
    val parts = remember(message.runs, mentionNames) {
        MessageSegment.split(MessageBodyRenderer.named(message.runs, mentionNames)).flatMap { segment ->
            if (segment is MessageSegment.Rich) groups(segment.runs).map { (block, pieces) -> Part.Rich(block, pieces) }
            else listOf(Part.Card(segment))
        }
    }
    val em = with(LocalDensity.current) { textStyle.fontSize.toDp() }
    // Slack ends an edited message's last line with a quiet "(edited)", or puts it under a code block or table.
    val editedBelow = message.edited && when (val last = parts.lastOrNull()) {
        is Part.Card -> true
        is Part.Rich -> last.block.code
        null -> false
    }
    Column {
        parts.forEachIndexed { index, part ->
            val top = when {
                index > 0 -> Modifier.padding(top = em * room(parts[index - 1].last, part.first))
                // A card that opens a message stands as far from the bubble's top, or its sender's name, as from its sides.
                part is Part.Card -> Modifier.padding(top = UiMetrics.GapTiny)
                else -> Modifier
            }
            when (part) {
                is Part.Card -> when (val segment = part.segment) {
                    is MessageSegment.CodeBlock -> CodeBlockCard(
                        messageId = message.id,
                        revision = message.runs,
                        blockIndex = index,
                        code = segment.code,
                        language = segment.language,
                        links = segment.links,
                        baseStyle = textStyle,
                        modifier = top,
                    )
                    is MessageSegment.Table -> TableCard(segment.table, textStyle, color, me, onMention, top)
                    is MessageSegment.Rich -> {}
                }
                is Part.Rich -> {
                    val block = part.block
                    val groupColor = if (block.quote > 0 && color == colors.textBody) colors.quoteText else color
                    val content = @Composable { modifier: Modifier ->
                        MessagePieces(part.pieces, colors, groupColor, textStyle, em, me, message.kind == MessageKind.Emote,
                            message.edited && !editedBelow && index == parts.lastIndex, onMention,
                            endsMessage = index == parts.lastIndex && !block.code && block.quote == 0 && !editedBelow, modifier)
                    }
                    val text = @Composable { modifier: Modifier ->
                        if (block.code) Surface(modifier.indented(em * UiMetrics.ListIndentScale * block.list).fillMaxWidth(),
                            shape = MaterialTheme.shapes.small, color = colors.codeBlock, border = BorderStroke(UiMetrics.Divider, colors.codeBlockEdge)) {
                            content(Modifier.padding(UiMetrics.GapSmall))
                        } else content(modifier)
                    }
                    if (block.quote > 0) Row(top.height(IntrinsicSize.Min), horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapMedium)) {
                        Box(Modifier.width(UiMetrics.QuoteBar).fillMaxHeight().background(colors.quoteBar, MaterialTheme.shapes.extraSmall))
                        text(Modifier)
                    } else text(top)
                }
            }
        }
        if (editedBelow) Text("(edited)", Modifier.endsLastLine { null }, style = MaterialTheme.typography.bodySmall, color = colors.textSecondary)
    }
}

/** Where a message's last line of text ends, so its time can follow it on that line; not given after a quote, code or a table, which it goes under. */
internal val LastLineEnd = VerticalAlignmentLine { _, last -> last }

/** Gives [LastLineEnd] as where the laid out [text]'s last line ends, or this whole element without one. */
internal fun Modifier.endsLastLine(text: () -> TextLayoutResult?) = layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    val rtl = layoutDirection == LayoutDirection.Rtl
    val end = text()?.let { (if (rtl) it.getLineLeft(it.lineCount - 1) else it.getLineRight(it.lineCount - 1)).roundToInt() }
        ?: if (rtl) 0 else placeable.width
    layout(placeable.width, placeable.height, mapOf(LastLineEnd to end)) { placeable.place(0, 0) }
}

/**
 * As wide as the laid out [text]'s widest line, where text that wraps would take all the width it is given. A wrapped
 * link answers a tap to the end of that width, so it is cut off where the bubble ends.
 */
private fun Modifier.hugsLines(text: () -> TextLayoutResult?) = clip(WithinBubble).layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    val lines = text()?.takeIf { it.lineCount > 1 } ?: return@layout layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    val left = (0 until lines.lineCount).minOf(lines::getLineLeft).toInt().coerceAtLeast(0)
    val right = ceil((0 until lines.lineCount).maxOf(lines::getLineRight)).toInt().coerceAtMost(placeable.width)
    layout(right - left, placeable.height) { placeable.place(-left, 0) }
}

/** Starts [indent] in, or halfway if that is less, so a deep list's text always has room. */
private fun Modifier.indented(indent: Dp) = layout { measurable, constraints ->
    val start = minOf(indent.roundToPx(), constraints.maxWidth / 2)
    val placeable = measurable.measure(constraints.offset(horizontal = -start))
    layout(placeable.width + start, placeable.height) { placeable.placeRelative(start, 0) }
}

/** A line of text and the bubble's padding beside it, for letters and pills that reach past their line. */
private object WithinBubble : Shape {
    override fun createOutline(size: Size, layoutDirection: LayoutDirection, density: Density) = with(density) {
        Outline.Rectangle(Rect(0f, 0f, size.width, size.height).inflate(UiMetrics.GapSmall.toPx()))
    }
}

private fun Modifier.upToHalf() = layout { measurable, constraints ->
    val placeable = measurable.measure(if (constraints.hasBoundedWidth) constraints.copy(maxWidth = constraints.maxWidth / 2) else constraints)
    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
}

@Composable
private fun MessagePieces(pieces: List<Piece>, colors: AppColors, color: Color, style: TextStyle, em: Dp, me: String?,
    emote: Boolean, edited: Boolean, onMention: ((String) -> Unit)?, endsMessage: Boolean, modifier: Modifier) {
    val caption = MaterialTheme.typography.bodySmall
    val codeSize = style.fontSize * UiMetrics.CodeTextScale
    // Kept without state: read only while laying out, just after the text they hold was measured.
    val laidOut = remember(pieces) { arrayOfNulls<TextLayoutResult>(pieces.size) }
    // A list's marker fills its indent, as wide as its longest number needs, so every item's lines start under one another;
    // a number past a few digits takes the room from its own item.
    val indents = remember(pieces) {
        val markers = pieces.filterIsInstance<Piece.Item>()
        List(markers.maxOfOrNull { it.depth } ?: 0) { depth ->
            val longest = markers.filter { it.depth == depth + 1 }.maxOfOrNull { it.marker.length } ?: 0
            UiMetrics.ListIndentScale + UiMetrics.ListDigitScale * (longest - 2).coerceIn(0, UiMetrics.ListDigits - 1)
        }
    }
    Column(modifier) {
        pieces.forEachIndexed { index, piece ->
            val last = index == pieces.lastIndex
            val top = if (index == 0) Modifier else Modifier.padding(top = em * room(pieces[index - 1], piece))
            val ends = if (last && endsMessage) Modifier.endsLastLine { laidOut[index] } else Modifier
            val indent = em * indents.take((piece as? Piece.Item)?.depth ?: 0).sum()
            val letter = em * headingScale(piece.lines.first().block?.heading) * UiMetrics.LetterWidth
            val longest = ((UiMetrics.NarrowLine - indent) / letter).toInt()
            val styled = remember(piece.lines, colors, style.fontSize, codeSize, emote, edited, last, caption.fontSize, me, longest, onMention) {
                buildStyledText(piece.lines, colors, style.fontSize, codeSize, emote, edited && last, caption.fontSize, me, longest, onMention)
            }
            when (piece) {
                is Piece.Text -> PillText(styled, top.hugsLines { laidOut[index] }.then(ends), style, color) { laidOut[index] = it }
                is Piece.Item -> Row(top.indented(em * indents.take(piece.depth - 1).sum())) {
                    Text(piece.marker, Modifier.upToHalf().widthIn(min = em * indents[piece.depth - 1]), style = style, color = color)
                    PillText(styled, Modifier.hugsLines { laidOut[index] }.then(ends), style, color) { laidOut[index] = it }
                }
            }
        }
    }
}

/** A table cell's runs, styled and with their pills. */
@Composable
internal fun styledCell(runs: List<MessageRun>, style: TextStyle, me: String?, onMention: ((String) -> Unit)?): StyledMessageText {
    val colors = SlatrixTheme.colors
    return remember(runs, colors, style.fontSize, me, onMention) {
        buildStyledText(lines(runs), colors, style.fontSize, style.fontSize * UiMetrics.CodeTextScale, emote = false, edited = false,
            style.fontSize, me, longest = 0, onMention)
    }
}

@Composable
internal fun CellText(text: StyledMessageText, style: TextStyle, color: Color, modifier: Modifier) = PillText(text, modifier, style, color) {}

@Composable
private fun PillText(styled: StyledMessageText, modifier: Modifier, style: TextStyle, color: Color,
    onLayout: (TextLayoutResult) -> Unit) {
    val pillCorner = MaterialTheme.shapes.extraSmall
    val pillBorder = SlatrixTheme.colors.inlineCodeEdge
    var drawLayout by remember { mutableStateOf<TextLayoutResult?>(null) }
    val drawPills = if (styled.pills.isEmpty()) Modifier else Modifier.drawBehind {
        val layout = drawLayout ?: return@drawBehind
        // Compare plain text because TextLinkScope expands LinkAnnotation styles into a distinct AnnotatedString.
        if (layout.layoutInput.text.text != styled.text.text) return@drawBehind
        val radius = pillCorner.topStart.toPx(size, this)
        val cornerRadius = CornerRadius(radius, radius)
        val wrapPad = UiMetrics.LineGap.toPx()
        val strokePx = UiMetrics.Hairline.toPx()
        val halfStroke = strokePx / 2f
        for (rect in computePillRects(layout, styled.pills, wrapPad)) {
            val width = rect.right - rect.left
            val height = rect.bottom - rect.top
            drawRoundRect(
                color = rect.color,
                topLeft = Offset(rect.left, rect.top),
                size = Size(width, height),
                cornerRadius = cornerRadius,
            )
            if (rect.outlined && pillBorder.alpha > 0f && width > strokePx && height > strokePx) {
                val insetRadius = (radius - halfStroke).coerceAtLeast(0f)
                drawRoundRect(
                    color = pillBorder,
                    topLeft = Offset(rect.left + halfStroke, rect.top + halfStroke),
                    size = Size(width - strokePx, height - strokePx),
                    cornerRadius = CornerRadius(insetRadius, insetRadius),
                    style = Stroke(width = strokePx),
                )
            }
        }
    }
    Text(
        styled.text,
        modifier.then(drawPills),
        style = style,
        color = color,
        onTextLayout = { result ->
            if (styled.pills.isNotEmpty()) drawLayout = result
            onLayout(result)
        },
    )
}
