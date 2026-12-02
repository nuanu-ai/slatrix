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
                run.copy(block = run.block.copy(codeBlockId = 0))
            }
            assertEquals(case["name"].asString, expected, actual)
        }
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
