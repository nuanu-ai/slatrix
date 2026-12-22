package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.MessageTable
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import ai.nuanu.slatrix.ui.designsystem.scrollsSideways
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layout
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Constraints
import kotlin.math.ceil

/**
 * A table on a card of its own: columns as wide as what they hold, numbers against their end in figures of one width, a
 * quiet header and a rule between rows. One wider than its message wraps its text to fit, and only when that isn't
 * enough scrolls sideways inside the card.
 */
@Composable
internal fun TableCard(table: MessageTable, baseStyle: TextStyle, color: Color, me: String?, onMention: ((String) -> Unit)?,
    modifier: Modifier = Modifier) {
    val colors = SlatrixTheme.colors
    val text = baseStyle.copy(fontSize = baseStyle.fontSize * UiMetrics.TableTextScale, lineHeight = baseStyle.lineHeight * UiMetrics.TableTextScale)
    val figures = text.copy(fontFeatureSettings = "tnum")
    val title = baseStyle.copy(fontSize = baseStyle.fontSize * UiMetrics.TableHeaderScale,
        lineHeight = baseStyle.lineHeight * UiMetrics.TableHeaderScale, fontWeight = FontWeight.SemiBold)
    val cells = table.header.orEmpty().map { styledCell(it, title, me, onMention) to title } + table.rows.flatMap { row ->
        row.mapIndexed { column, runs ->
            val style = if (table.numeric[column]) figures else text
            styledCell(runs, style, me, onMention) to style
        }
    }
    val measurer = rememberTextMeasurer()
    // Where each row ends, for the header's fill and the rules, which stay put while the cells scroll over them.
    var ends by remember { mutableStateOf(emptyList<Int>()) }
    // How wide the message lets the card be, which the scroll keeps from what it holds.
    var room by remember { mutableIntStateOf(0) }
    val shape = MaterialTheme.shapes.medium
    Box(modifier.clip(shape).background(colors.codeCard).border(UiMetrics.Divider, colors.border, shape).drawBehind {
        val header = ends.firstOrNull()?.takeIf { table.header != null } ?: 0
        drawRect(colors.codeHeader, size = Size(size.width, header.toFloat()))
        val rule = UiMetrics.Divider.toPx()
        for (end in ends.dropLast(1)) drawRect(colors.border, Offset(0f, end - rule / 2), Size(size.width, rule))
    }) {
        Layout({
            val cell = Modifier.padding(horizontal = UiMetrics.TableCellHorizontal, vertical = UiMetrics.TableCellVertical)
            for ((words, style) in cells) CellText(words, style, if (style === title) colors.textSecondary else color, cell)
        }, Modifier.layout { measurable, constraints ->
            room = constraints.maxWidth
            measurable.measure(constraints).let { layout(it.width, it.height) { it.place(0, 0) } }
        }.scrollsSideways()) { measurables, _ ->
            val lines = measurables.chunked(table.numeric.size)
            val most = UiMetrics.TableColumnMax.roundToPx()
            val wide = table.numeric.indices.map { column -> lines.maxOf { it[column].maxIntrinsicWidth(Constraints.Infinity) }.coerceAtMost(most) }
            val widths = if (wide.sum() <= room) wide else {
                // A number never wraps, and text does between its words while they fit. Past that the longest ones break if the
                // table then fits, and stay whole if it has to scroll anyway.
                val inset = (UiMetrics.TableCellHorizontal * 2).roundToPx()
                val words = table.numeric.mapIndexed { column, numeric ->
                    lines.indices.maxOf { row ->
                        val (words, style) = cells[row * table.numeric.size + column]
                        if (numeric && style !== title) lines[row][column].maxIntrinsicWidth(Constraints.Infinity)
                        else measurer.longestWord(words.text, style) + inset
                    }.coerceAtMost(wide[column])
                }
                val least = words.mapIndexed { column, word -> if (table.numeric[column]) word else minOf(word, UiMetrics.TableWordMax.roundToPx()) }
                columnWidths(wide, if (least.sum() > room) words else columnWidths(words, least, room), room)
            }
            val rows = lines.map { line -> line.mapIndexed { column, cell -> cell.measure(Constraints(maxWidth = widths[column])) } }
            val heights = rows.map { row -> row.maxOf { it.height } }
            ends = heights.runningReduce(Int::plus)
            layout(widths.sum(), heights.sum()) {
                var y = 0
                rows.forEachIndexed { index, row ->
                    var x = 0
                    row.forEachIndexed { column, cell ->
                        cell.placeRelative(if (table.numeric[column]) x + widths[column] - cell.width else x, y)
                        x += widths[column]
                    }
                    y += heights[index]
                }
            }
        }
    }
}

/** Columns as [wide] as they'd like if they fit in [room]; else the widest give way first, none past how [narrow] it may be. */
private fun columnWidths(wide: List<Int>, narrow: List<Int>, room: Int): List<Int> {
    fun upTo(limit: Int) = wide.indices.map { minOf(wide[it], maxOf(narrow[it], limit)) }
    var low = 0
    var high = wide.max()
    while (low < high) {
        val limit = (low + high + 1) / 2
        if (upTo(limit).sum() <= room) low = limit else high = limit - 1
    }
    return upTo(low)
}

private val word = Regex("[^ \\n\\u2009]+")
private const val WORDS_MEASURED = 4
private const val LETTERS_MEASURED = 64

/**
 * The widest of [text]'s words, set in [style], going by its few longest and by how each starts, so a cell that holds a
 * whole message measures as fast as any. Its smallest intrinsic width won't do: that also breaks at hyphens, where a line may not.
 */
private fun TextMeasurer.longestWord(text: AnnotatedString, style: TextStyle): Int {
    val longest = word.findAll(text).map { it.range }.sortedByDescending { it.last - it.first }.take(WORDS_MEASURED)
    val lines = measure(buildAnnotatedString {
        for (range in longest) {
            append(text.subSequence(range.first, minOf(range.last + 1, range.first + LETTERS_MEASURED)))
            append('\n')
        }
    }, style, softWrap = false)
    return (0 until lines.lineCount).maxOf { ceil(lines.getLineRight(it) - lines.getLineLeft(it)).toInt() }
}
