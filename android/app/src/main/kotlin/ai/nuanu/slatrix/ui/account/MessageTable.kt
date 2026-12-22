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
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Constraints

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
            table.header?.forEach { CellText(it, title, colors.textSecondary, me, onMention, cell) }
            for (row in table.rows) row.forEachIndexed { column, runs ->
                CellText(runs, if (table.numeric[column]) figures else text, color, me, onMention, cell)
            }
        }, Modifier.layout { measurable, constraints ->
            room = constraints.maxWidth
            measurable.measure(constraints).let { layout(it.width, it.height) { it.place(0, 0) } }
        }.scrollsSideways()) { measurables, _ ->
            val lines = measurables.chunked(table.numeric.size)
            val most = UiMetrics.TableColumnMax.roundToPx()
            val wide = table.numeric.indices.map { column -> lines.maxOf { it[column].maxIntrinsicWidth(Constraints.Infinity) }.coerceAtMost(most) }
            // A number never wraps; text does down to its longest word, but not into a needlessly thin column.
            val narrow = table.numeric.mapIndexed { column, numeric ->
                lines.withIndex().maxOf { (row, line) ->
                    if (numeric && (row > 0 || table.header == null)) line[column].maxIntrinsicWidth(Constraints.Infinity)
                    else line[column].minIntrinsicWidth(Constraints.Infinity)
                }.coerceAtLeast(if (numeric) 0 else UiMetrics.TableColumnMin.roundToPx()).coerceAtMost(wide[column])
            }
            val widths = columnWidths(wide, narrow, room)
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
