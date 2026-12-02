package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.MessageBodyRenderer
import ai.nuanu.slatrix.ui.designsystem.AppColors
import ai.nuanu.slatrix.ui.designsystem.DesignTokens
import kotlin.system.measureTimeMillis
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CodeBlockCardTest {
    private val colors = AppColors(DesignTokens.colors(dark = true), dark = true)

    // capability: message.rich-text
    @Test fun adjacentCodeBlocksStaySeparateAndKeepLiteralBlankLines() {
        val html = "<p>Before</p>" +
            "<pre><code class=\"language-kotlin\">val a = 1\n\nval b = 2</code></pre>" +
            "<pre><code class=\"language-swift\">let c = 3</code></pre>" +
            "<p>After</p>"
        val segments = MessageSegment.split(MessageBodyRenderer.render("Before", html))
        assertEquals(4, segments.size)
        val first = segments[1] as MessageSegment.CodeBlock
        val second = segments[2] as MessageSegment.CodeBlock
        assertEquals("kotlin", first.language)
        assertEquals("val a = 1\n\nval b = 2", first.code)
        assertEquals("swift", second.language)
        assertEquals("let c = 3", second.code)
    }

    // capability: message.rich-text
    @Test fun codeInsideQuoteOrListStaysInlineInsteadOfBecomingATopLevelCard() {
        val html = "<blockquote><pre><code>quoted()</code></pre></blockquote><ul><li><pre><code>listed()</code></pre></li></ul>"
        val segments = MessageSegment.split(MessageBodyRenderer.render("quoted()", html))
        assertEquals(1, segments.size)
        assertTrue(segments.single() is MessageSegment.Rich)
    }

    // capability: message.rich-text
    @Test fun hashCommentsOnlyApplyToHashCommentLanguages() {
        val swift = CodeSyntaxHighlighter.highlight("#if DEBUG\nlet x = 1\n#endif", "swift", colors)
        assertFalse("Swift preprocessor directive must not tint as a comment",
            swift.spanStyles.any { it.item.color == colors.syntaxComment })

        val python = CodeSyntaxHighlighter.highlight("# keep calm\nx = 1", "python", colors)
        assertTrue("Python hash line tints as a comment",
            python.spanStyles.any { it.item.color == colors.syntaxComment && python.substring(it.start, it.end) == "# keep calm" })
    }

    @Test fun highlightingScalesLinearlyOnLargeNonAsciiCodeBlocks() {
        val big = buildString {
            repeat(6_000) { i ->
                append("val пример_$i: String = \"строка_$i\" // коммент $i\n")
            }
        }
        val elapsedMs = measureTimeMillis {
            val result = CodeSyntaxHighlighter.highlight(big, "kotlin", colors)
            assertEquals(big.length, result.length)
        }
        assertTrue("Expected linear-time highlighting under 500ms, took ${elapsedMs}ms", elapsedMs < 500)
    }
}
