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
            val actual = MessageBodyRenderer.render(case["body"].asString, html).fold(listOf<MessageRun>()) { runs, next ->
                // The shared cases leave out what ends a paragraph, so there its line break merges into the text around it.
                val run = next.copy(block = next.block.copy(codeBlockId = 0), endsParagraph = false)
                val last = runs.lastOrNull()?.takeIf { !it.marker }
                if (last?.copy(text = "") == run.copy(text = "")) runs.dropLast(1) + run.copy(text = last.text + run.text) else runs + run
            }
            assertEquals(case["name"].asString, expected, actual)
        }
    }

    // capability: message.rich-text
    @Test fun `a paragraph's end is told from a line break`() {
        fun ends(html: String) = MessageBodyRenderer.render("x", html).filter { it.endsParagraph }.map { it.text }
        assertEquals("One between each two paragraphs", listOf("\n", "\n"), ends("<p>one</p><p>two<br>three</p><p>four</p>"))
        assertEquals("A paragraph sets off the text around it", listOf("\n", "\n"), ends("one<p>two</p>three"))
        assertEquals(emptyList<String>(), ends("one<br>two<div>three</div><h2>four</h2>five"))
        assertEquals("A paragraph that opens a list item stays on its line", listOf("\n"), ends("<ul><li><p>one</p><p>two</p></li></ul>"))
    }

    // capability: message.rich-text
    @Test fun `code blocks keep distinct ids literal trailing whitespace and br boundaries`() {
        val html = "<pre><code class=\"language-kotlin\">fun main() {}</code></pre>" +
            "<pre class=\"lang-python\"><code class=\"extra\"># hi\nx = 1</code></pre>" +
            "<pre><code class=\"language-bad!tag\">a</code></pre>"
        val runs = MessageBodyRenderer.render("fallback", html)
        val codeRuns = runs.filter { MessageTextStyle.Code in it.styles && it.block.code }
        assertEquals(listOf("kotlin", "python", null), codeRuns.map { it.block.codeLanguage })
        assertEquals(3, codeRuns.map { it.block.codeBlockId }.toSet().size)

        val trailingAlone = MessageBodyRenderer.render("x", "<pre><code>x  \n\n</code></pre>")
        assertEquals("x  \n\n", trailingAlone.single().text)

        val trailingBeforeProse = MessageBodyRenderer.render("x", "<pre><code>x  \n\n</code></pre><p>after</p>")
        assertEquals("x  \n\n", trailingBeforeProse.first().text)
    }

    private fun expectedRun(run: JsonObject) = MessageRun(
        text = run["text"].asString,
        styles = run["style"]?.asJsonArray?.map { MessageTextStyle.valueOf(it.asString.replaceFirstChar(Char::uppercaseChar)) }?.toSet().orEmpty(),
        link = run["link"]?.asString,
        mention = run["mention"]?.asString,
        block = MessageBlock(
            quote = run["quote"]?.asInt ?: 0,
            list = run["list"]?.asInt ?: 0,
            code = run["code"]?.asBoolean ?: false,
            codeLanguage = run["language"]?.asString,
            heading = run["heading"]?.asInt ?: 0,
        ),
        marker = run["marker"]?.asBoolean ?: false,
    )
}
