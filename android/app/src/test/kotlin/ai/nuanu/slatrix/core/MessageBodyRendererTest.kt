package ai.nuanu.slatrix.core

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

class MessageBodyRendererTest {
    // capability: message.rich-text
    @Test fun `a message's text shows as every shared case says`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/message-format.json").readText()).asJsonObject
        for (item in spec["cases"].asJsonArray) {
            val case = item.asJsonObject
            val expected = case["runs"].asJsonArray.map { expectedRun(it.asJsonObject) }
            val html = case["html"].takeUnless { it.isJsonNull }?.asString
            val actual = MessageBodyRenderer.render(case["body"].asString, html).map { run ->
                run.copy(block = run.block.copy(codeBlockId = 0, codeLanguage = null, heading = 0))
            }
            assertEquals(case["name"].asString, expected, actual)
        }
    }

    // capability: message.rich-text
    @Test fun `code blocks extract sanitized languages distinct ids and heading levels`() {
        val html = "<h1>Release</h1><h2>Notes</h2>" +
            "<pre><code class=\"language-kotlin\">fun main() {}</code></pre>" +
            "<pre class=\"lang-python\"><code class=\"extra\"># hi\nx = 1</code></pre>" +
            "<pre><code class=\"language-c#\">var x = 1;</code></pre>" +
            "<pre><code class=\"language-bad!@\$lang\">a</code></pre>"
        val runs = MessageBodyRenderer.render("Release", html)
        val h1 = runs.first { it.text == "Release" }
        val h2 = runs.first { it.text == "Notes" }
        assertEquals(1, h1.block.heading)
        assertEquals(2, h2.block.heading)

        val codeRuns = runs.filter { MessageTextStyle.Code in it.styles && it.block.code }
        assertEquals(listOf("kotlin", "python", "c#", "badlang"), codeRuns.map { it.block.codeLanguage })
        assertEquals(4, codeRuns.map { it.block.codeBlockId }.toSet().size)
    }

    private fun expectedRun(run: JsonObject) = MessageRun(
        text = run["text"].asString,
        styles = run["style"]?.asJsonArray?.map { MessageTextStyle.valueOf(it.asString.replaceFirstChar(Char::uppercaseChar)) }?.toSet().orEmpty(),
        link = run["link"]?.asString,
        mention = run["mention"]?.asString,
        block = MessageBlock(quote = run["quote"]?.asInt ?: 0, list = run["list"]?.asInt ?: 0, code = run["code"]?.asBoolean ?: false),
        marker = run["marker"]?.asBoolean ?: false,
    )
}
