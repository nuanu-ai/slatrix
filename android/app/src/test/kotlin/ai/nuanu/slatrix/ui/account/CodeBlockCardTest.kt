package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.MessageBodyRenderer
import ai.nuanu.slatrix.ui.designsystem.AppColors
import ai.nuanu.slatrix.ui.designsystem.DesignTokens
import androidx.compose.ui.text.LinkAnnotation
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
    @Test fun brInsidePreStaysOneCardAndBrAfterPreStaysOutsideClipboardPayload() {
        val inside = MessageSegment.split(MessageBodyRenderer.render("one", "<pre>one<br>two</pre>"))
        assertEquals(1, inside.size)
        val card = inside.single() as MessageSegment.CodeBlock
        assertEquals("one\ntwo", card.code)

        val after = MessageSegment.split(MessageBodyRenderer.render("one", "<pre>one</pre><br><p>after</p>"))
        assertEquals(2, after.size)
        assertEquals("one", (after[0] as MessageSegment.CodeBlock).code)
        val prose = after[1] as MessageSegment.Rich
        assertTrue("Post-pre break must not carry code block flag", prose.runs.none { it.block.code })
        assertTrue(prose.runs.joinToString("") { it.text }.endsWith("after"))
    }

    // capability: message.rich-text
    @Test fun trailingWhitespaceInsideCodePreservesVerbatimWhetherFollowedByProseOrNot() {
        val alone = MessageSegment.split(MessageBodyRenderer.render("x", "<pre><code>x  \n\n</code></pre>"))
        assertEquals("x  \n\n", (alone.single() as MessageSegment.CodeBlock).code)

        val beforeProse = MessageSegment.split(MessageBodyRenderer.render("x", "<pre><code>x  \n\n</code></pre><p>after</p>"))
        assertEquals(2, beforeProse.size)
        assertEquals("x  \n\n", (beforeProse[0] as MessageSegment.CodeBlock).code)
    }

    // capability: message.rich-text
    @Test fun explicitLinksInsideCodeBlocksRemainClickable() {
        val html = "<pre><code class=\"language-sh\">open <a href=\"https://example.org/docs\">docs</a></code></pre>"
        val segment = MessageSegment.split(MessageBodyRenderer.render("open docs", html)).single() as MessageSegment.CodeBlock
        assertEquals(listOf(CodeLink(5, 9, "https://example.org/docs")), segment.links)

        val highlighted = CodeSyntaxHighlighter.highlight(segment.code, segment.language, colors, segment.links)
        val urls = highlighted.getLinkAnnotations(0, highlighted.length)
        assertEquals(1, urls.size)
        assertEquals("https://example.org/docs", (urls.single().item as LinkAnnotation.Url).url)
        assertEquals("docs", highlighted.substring(urls.single().start, urls.single().end))
    }

    // capability: message.rich-text
    @Test fun codeInsideQuoteOrListStaysInlineInsteadOfBecomingATopLevelCard() {
        val html = "<blockquote><pre><code>quoted()</code></pre></blockquote><ul><li><pre><code>listed()</code></pre></li></ul>"
        val segments = MessageSegment.split(MessageBodyRenderer.render("quoted()", html))
        assertEquals(1, segments.size)
        assertTrue(segments.single() is MessageSegment.Rich)
    }

    // capability: message.rich-text
    @Test fun commentsRespectLanguageSyntaxForSwiftPythonAndBash() {
        val swift = CodeSyntaxHighlighter.highlight("#if DEBUG\nlet x = 1\n#endif", "swift", colors)
        assertFalse("Swift preprocessor directive must not tint as a comment",
            swift.spanStyles.any { it.item.color == colors.syntaxComment })

        val python = CodeSyntaxHighlighter.highlight("q = 9 // 2 # note", "python", colors)
        val pythonComments = python.spanStyles.filter { it.item.color == colors.syntaxComment }
            .map { python.substring(it.start, it.end) }
        assertEquals(listOf("# note"), pythonComments)

        val bash = CodeSyntaxHighlighter.highlight("ls /mnt/*/logs\necho ok", "bash", colors)
        val bashComments = bash.spanStyles.filter { it.item.color == colors.syntaxComment }
        assertTrue("Bash glob /* must not start a block comment", bashComments.isEmpty())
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
