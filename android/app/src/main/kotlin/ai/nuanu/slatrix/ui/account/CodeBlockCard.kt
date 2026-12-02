package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.MessageRun
import ai.nuanu.slatrix.core.MessageTextStyle
import ai.nuanu.slatrix.ui.designsystem.AppColors
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import android.content.ClipData
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Segments rendered runs into inline rich content and top-level fenced code blocks so code cards stay distinct. */
internal sealed interface MessageSegment {
    data class Rich(val runs: List<MessageRun>) : MessageSegment
    data class CodeBlock(val code: String, val language: String?) : MessageSegment

    companion object {
        fun split(runs: List<MessageRun>): List<MessageSegment> {
            if (runs.none(::isTopLevelCode)) return if (runs.isEmpty()) emptyList() else listOf(Rich(runs))
            val segments = mutableListOf<MessageSegment>()
            val prose = mutableListOf<MessageRun>()
            val codeText = StringBuilder()
            var codeLanguage: String? = null
            var currentBlockId: Int? = null

            fun flushProse(stripTrailing: Boolean) {
                if (prose.isEmpty()) return
                val trimmed = prose.toMutableList()
                prose.clear()
                if (segments.isNotEmpty() && trimmed.first().text.startsWith("\n")) {
                    val rest = trimmed.first().text.substring(1)
                    if (rest.isEmpty()) trimmed.removeAt(0) else trimmed[0] = trimmed[0].copy(text = rest)
                }
                if (stripTrailing && trimmed.isNotEmpty() && trimmed.last().text.endsWith("\n")) {
                    val lastIndex = trimmed.lastIndex
                    val rest = trimmed[lastIndex].text.dropLast(1)
                    if (rest.isEmpty()) trimmed.removeAt(lastIndex) else trimmed[lastIndex] = trimmed[lastIndex].copy(text = rest)
                }
                if (trimmed.isNotEmpty()) segments += Rich(trimmed)
            }

            fun flushCode() {
                if (currentBlockId == null) return
                val raw = codeText.toString()
                val lang = codeLanguage
                currentBlockId = null
                codeText.setLength(0)
                codeLanguage = null
                if (raw.isNotEmpty()) segments += CodeBlock(raw, lang)
            }

            for (run in runs) {
                if (isTopLevelCode(run)) {
                    // Synthetic block-end newlines emitted by MessageBodyRenderer carry no Code style.
                    if (MessageTextStyle.Code !in run.styles && run.text == "\n") {
                        flushCode()
                        continue
                    }
                    val id = run.block.codeBlockId
                    if (currentBlockId == null) {
                        flushProse(stripTrailing = true)
                        currentBlockId = id
                        codeLanguage = run.block.codeLanguage
                    } else if (id != currentBlockId || (id == 0 && run.block.codeLanguage != codeLanguage)) {
                        flushCode()
                        currentBlockId = id
                        codeLanguage = run.block.codeLanguage
                    }
                    codeText.append(run.text)
                } else {
                    flushCode()
                    prose += run
                }
            }
            flushCode()
            flushProse(stripTrailing = false)
            return segments
        }

        private fun isTopLevelCode(run: MessageRun): Boolean =
            run.block.code && run.block.quote == 0 && run.block.list == 0
    }
}

/** Single-pass linear-time syntax tinting for code cards using only semantic [AppColors] roles. */
internal object CodeSyntaxHighlighter {
    private val keywords = setOf(
        "actor", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "data", "def",
        "default", "defer", "do", "elif", "else", "enum", "export", "extends", "extension", "false", "fileprivate",
        "final", "fn", "for", "from", "fun", "func", "function", "guard", "if", "impl", "import", "in", "init",
        "interface", "internal", "is", "let", "match", "mut", "nil", "none", "null", "object", "override", "package",
        "private", "protocol", "pub", "public", "return", "sealed", "self", "Self", "static", "struct", "super",
        "suspend", "switch", "throw", "throws", "trait", "true", "try", "type", "typealias", "undefined", "val",
        "var", "when", "where", "while",
    )

    private val hashCommentLanguages = setOf(
        "bash", "conf", "crystal", "dockerfile", "elixir", "fish", "ini", "makefile", "nix", "perl", "powershell",
        "ps1", "py", "python", "r", "rb", "ruby", "sh", "shell", "toml", "yaml", "yml", "zsh",
    )

    fun highlight(code: String, language: String?, colors: AppColors): AnnotatedString {
        if (code.isEmpty()) return AnnotatedString("")
        val allowHashComments = language?.lowercase() in hashCommentLanguages
        val keywordWeight = if (colors.underlineLinks) FontWeight.SemiBold else null
        return buildAnnotatedString {
            val length = code.length
            var cursor = 0
            var plainStart = 0

            fun flushPlain(end: Int) {
                if (plainStart < end) append(code, plainStart, end)
            }

            fun appendStyled(start: Int, end: Int, color: Color, weight: FontWeight? = null) {
                if (start < end) withStyle(SpanStyle(color = color, fontWeight = weight)) { append(code, start, end) }
            }

            while (cursor < length) {
                val c = code[cursor]
                val next = cursor + 1

                // Line comments: // ... or language-scoped # ...
                val isSlashComment = c == '/' && next < length && code[next] == '/'
                val isHashComment = allowHashComments && c == '#' &&
                    (cursor == 0 || code[cursor - 1].let { it == '\n' || it == ' ' || it == '\t' })
                if (isSlashComment || isHashComment) {
                    flushPlain(cursor)
                    val start = cursor
                    cursor = next
                    while (cursor < length && code[cursor] != '\n') cursor++
                    appendStyled(start, cursor, colors.syntaxComment)
                    plainStart = cursor
                    continue
                }

                // Block comments: /* ... */
                if (c == '/' && next < length && code[next] == '*') {
                    flushPlain(cursor)
                    val start = cursor
                    cursor = next + 1
                    while (cursor < length) {
                        if (code[cursor] == '*' && cursor + 1 < length && code[cursor + 1] == '/') {
                            cursor += 2
                            break
                        }
                        cursor++
                    }
                    appendStyled(start, cursor, colors.syntaxComment)
                    plainStart = cursor
                    continue
                }

                // String literals: "..." or '...'
                if (c == '"' || c == '\'') {
                    flushPlain(cursor)
                    val quote = c
                    val start = cursor
                    cursor = next
                    while (cursor < length && code[cursor] != quote && code[cursor] != '\n') {
                        cursor += if (code[cursor] == '\\' && cursor + 1 < length) 2 else 1
                    }
                    if (cursor < length && code[cursor] == quote) cursor++
                    appendStyled(start, cursor, colors.syntaxString)
                    plainStart = cursor
                    continue
                }

                // Numbers
                if (c in '0'..'9' && (cursor == 0 || code[cursor - 1].let { !it.isLetter() && it != '_' })) {
                    flushPlain(cursor)
                    val start = cursor
                    if (c == '0' && next < length && (code[next] == 'x' || code[next] == 'X')) {
                        cursor = next + 1
                        while (cursor < length && (code[cursor].isHexDigit() || code[cursor] == '_')) cursor++
                    } else {
                        cursor = next
                        while (cursor < length && (code[cursor].isDigit() || code[cursor] == '.' || code[cursor] == '_')) cursor++
                    }
                    appendStyled(start, cursor, colors.syntaxNumber)
                    plainStart = cursor
                    continue
                }

                // Identifiers, keywords, and Capitalized types
                if (c.isLetter() || c == '_') {
                    val start = cursor
                    cursor = next
                    while (cursor < length && (code[cursor].isLetterOrDigit() || code[cursor] == '_')) cursor++
                    val word = code.substring(start, cursor)
                    when {
                        word in keywords -> {
                            flushPlain(start)
                            appendStyled(start, cursor, colors.syntaxKeyword, keywordWeight)
                            plainStart = cursor
                        }
                        word.length > 1 && word[0].isUpperCase() && word.any { it.isLowerCase() } -> {
                            flushPlain(start)
                            appendStyled(start, cursor, colors.syntaxType)
                            plainStart = cursor
                        }
                    }
                    continue
                }

                cursor = next
            }
            flushPlain(length)
        }
    }

    private fun Char.isHexDigit(): Boolean = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'
}

/** Structured fenced code card with a single-line language header, linear-time syntax tinting, and width-stable Copy. */
@Composable
internal fun CodeBlockCard(
    messageId: String,
    code: String,
    language: String?,
    baseStyle: TextStyle,
    modifier: Modifier = Modifier,
) {
    val colors = SlatrixTheme.colors
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copied by remember(messageId, code) { mutableStateOf(false) }

    LaunchedEffect(copied, messageId, code) {
        if (copied) {
            delay(UiMetrics.CodeCopyResetMillis)
            copied = false
        }
    }

    val displayCode = remember(code) { if (code.endsWith('\n')) code.dropLast(1) else code }
    val highlighted = remember(displayCode, language, colors) {
        CodeSyntaxHighlighter.highlight(displayCode, language, colors)
    }
    val codeStyle = baseStyle.copy(
        fontFamily = FontFamily.Monospace,
        fontSize = baseStyle.fontSize * UiMetrics.CodeTextScale,
    )
    val label = language?.takeIf { it.isNotBlank() }?.lowercase() ?: "code"

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.medium,
        color = colors.codeCard,
        border = BorderStroke(UiMetrics.Divider, colors.border),
    ) {
        Column {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(colors.codeHeader)
                    .padding(horizontal = UiMetrics.CodeBodyHorizontal, vertical = UiMetrics.CodeHeaderVertical),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall),
            ) {
                Text(
                    text = label,
                    modifier = Modifier.weight(1f),
                    style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                    color = colors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Box(
                    modifier = Modifier
                        .clip(MaterialTheme.shapes.small)
                        .clickable(
                            role = Role.Button,
                            onClickLabel = if (copied) "Copied code" else "Copy code",
                        ) {
                            scope.launch {
                                clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Code", code)))
                            }
                            copied = true
                        }
                        .padding(horizontal = UiMetrics.CodeCopyPadH, vertical = UiMetrics.CodeCopyPadV)
                        .semantics { contentDescription = if (copied) "Copied code" else "Copy code" },
                    contentAlignment = Alignment.CenterEnd,
                ) {
                    // Reserve the wider state's width inside one Box so tapping Copy never wraps or shifts row height.
                    CopyActionLabel(
                        copied = false,
                        visible = !copied,
                        color = colors.textSecondary,
                    )
                    CopyActionLabel(
                        copied = true,
                        visible = copied,
                        color = if (colors.underlineLinks) colors.textPrimary else colors.accent,
                    )
                }
            }
            HorizontalDivider(thickness = UiMetrics.Divider, color = colors.border)
            Text(
                text = highlighted,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = UiMetrics.CodeBodyHorizontal, vertical = UiMetrics.CodeBodyVertical),
                style = codeStyle,
                color = colors.textBody,
            )
        }
    }
}

@Composable
private fun CopyActionLabel(copied: Boolean, visible: Boolean, color: Color) {
    Row(
        modifier = Modifier
            .alpha(if (visible) 1f else 0f)
            .let { if (visible) it else it.clearAndSetSemantics {} },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny),
    ) {
        Icon(
            imageVector = if (copied) Icons.Outlined.Check else Icons.Outlined.ContentCopy,
            contentDescription = null,
            modifier = Modifier.size(UiMetrics.SmallIcon),
            tint = color,
        )
        Text(
            text = if (copied) "Copied" else "Copy",
            style = MaterialTheme.typography.labelSmall,
            color = color,
            maxLines = 1,
            softWrap = false,
        )
    }
}
