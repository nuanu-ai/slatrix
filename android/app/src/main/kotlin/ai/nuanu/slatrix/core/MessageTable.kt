package ai.nuanu.slatrix.core

/** Which cell of which of a message's tables a run sits in. A cell opens with a marker, so an empty one still has its place. */
data class TableCell(val table: Int, val row: Int, val column: Int, val header: Boolean = false)

/**
 * A table as it shows, by the rule in spec/message-tables.json: [header] is null without one, every row has a cell per
 * column, and a cell is its runs, none when it is empty.
 */
data class MessageTable(val header: List<List<MessageRun>>?, val rows: List<List<List<MessageRun>>>, val numeric: List<Boolean>) {
    companion object {
        const val MAX_COLUMNS = 20
        /** In all of a message's tables, the empty cells that short rows get included. */
        const val MAX_CELLS = 300
        private const val MAX_NUMBER = 32
        private const val SPACE = "[ \\u00A0\\u2009\\u202F]"
        private val number = Regex("[+\\-−–~≈<>≤≥]?$SPACE?\\p{Sc}?$SPACE?\\d(?:[\\d.,:'’]|$SPACE)*(?:[%‰°]|\\p{Sc}|\\p{L}{1,3})?")
        private val blanks = setOf("", "-", "–", "—")

        /** The table that [runs], every run of one table's cells, make up. */
        fun of(runs: List<MessageRun>): MessageTable {
            val places = runs.mapNotNull { it.block.cell }
            val text = runs.filterNot { it.marker }.groupBy { it.block.cell?.row to it.block.cell?.column }
            val rows = List(places.maxOf { it.row } + 1) { row ->
                List(places.maxOf { it.column } + 1) { column -> text[row to column].orEmpty() }
            }
            val header = rows.first().takeIf { places.first().header }
            val body = if (header == null) rows else rows.drop(1)
            return MessageTable(header, body, header.orEmpty().ifEmpty { body.first() }.indices.map { column ->
                val values = body.map { row -> row[column].joinToString("") { it.text }.trim() }.filter { it !in blanks }
                values.isNotEmpty() && values.all { it.length <= MAX_NUMBER && number.matches(it) }
            })
        }
    }
}
