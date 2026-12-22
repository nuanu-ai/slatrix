package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.MessageBlock
import ai.nuanu.slatrix.core.MessageBodyRenderer
import ai.nuanu.slatrix.core.MessageRun
import ai.nuanu.slatrix.core.MessageTextStyle
import com.google.gson.JsonElement
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MessageTableTest {
    private val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/message-tables.json").readText()).asJsonObject

    /** What a message shows from top to bottom, in the spec's terms: text, or a table's header, rows and numeric columns. */
    private fun shown(html: String): List<Any?> = MessageSegment.split(MessageBodyRenderer.render("plain body", html)).map { segment ->
        when (segment) {
            is MessageSegment.Rich -> segment.runs.joinToString("") { it.text }
            is MessageSegment.CodeBlock -> segment.code
            is MessageSegment.Table -> segment.table.run { listOf(header?.map(::cell), rows.map { it.map(::cell) }, numeric) }
        }
    }

    /** A cell's runs, merged where only a paragraph's end tells them apart, which the shared cases leave out. */
    private fun cell(runs: List<MessageRun>) = runs.fold(listOf<MessageRun>()) { cell, run ->
        val next = run.copy(block = MessageBlock(), endsParagraph = false)
        val last = cell.lastOrNull()
        if (last?.copy(text = "") == next.copy(text = "")) cell.dropLast(1) + next.copy(text = last.text + next.text) else cell + next
    }

    private fun expectedCell(cell: JsonElement) = if (cell.isJsonPrimitive) listOf(MessageRun(cell.asString)).filter { it.text.isNotEmpty() }
        else cell.asJsonArray.map { it.asJsonObject }.map { run ->
            MessageRun(run["text"].asString, run["style"]?.asJsonArray
                ?.map { style -> MessageTextStyle.valueOf(style.asString.replaceFirstChar(Char::uppercaseChar)) }?.toSet().orEmpty(),
                run["link"]?.asString, run["mention"]?.asString)
        }

    // capability: message.tables
    @Test fun `tables show as every shared case says`() {
        for (item in spec["cases"].asJsonArray.map { it.asJsonObject }) {
            val expected = item["shown"].asJsonArray.map { it.asJsonObject }.map { part ->
                part["text"]?.asString ?: listOf(part["header"].takeUnless { it.isJsonNull }?.asJsonArray?.map(::expectedCell),
                    part["rows"].asJsonArray.map { row -> row.asJsonArray.map(::expectedCell) },
                    part["numeric"].asJsonArray.map { it.asBoolean })
            }
            assertEquals(item["name"].asString, expected, shown(item["html"].asString))
        }
    }

    // capability: message.tables
    @Test fun `a table past the shared limits is lines of text`() {
        for (limit in spec["limits"].asJsonArray.map { it.asJsonObject }) {
            val rows = List(limit["rows"].asInt) { if (it > 0 && limit["short"]?.asBoolean == true) 1 else limit["columns"].asInt }
            val table = "<table>" + rows.joinToString("") { "<tr>" + "<td>1</td>".repeat(it) + "</tr>" } + "</table>"
            val last = shown(table.repeat(limit["tables"]?.asInt ?: 1)).last()
            if (limit["table"].asBoolean) assertTrue(limit["name"].asString, last is List<*>)
            else assertEquals(limit["name"].asString, rows.joinToString("\n") { List(it) { "1" }.joinToString(" · ") }, last)
        }
    }
}
