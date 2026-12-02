import AppKit
import SwiftUI

/// Segments a rendered message body into inline prose runs and top-level fenced code blocks so code blocks render
/// as structured cards with a language header and Copy button while code nested in quotes or lists stays inline.
enum MessageBodySegment: Equatable {
    case text([MessageBodyRun])
    case codeBlock(code: String, language: String?)

    static func split(_ runs: [MessageBodyRun]) -> [MessageBodySegment] {
        guard runs.contains(where: isTopLevelCode) else { return runs.isEmpty ? [] : [.text(runs)] }
        var segments: [MessageBodySegment] = []
        var prose: [MessageBodyRun] = []
        var codeText = ""
        var codeLanguage: String?
        var inCode = false

        func flushProse() {
            var trimmed = prose
            prose = []
            // Drop a single boundary newline inserted between prose and an extracted code block card.
            if !segments.isEmpty, let first = trimmed.first, first.text.hasPrefix("\n") {
                trimmed[0].text.removeFirst()
                if trimmed[0].text.isEmpty { trimmed.removeFirst() }
            }
            if let lastIndex = trimmed.indices.last, trimmed[lastIndex].text.hasSuffix("\n") {
                trimmed[lastIndex].text.removeLast()
                if trimmed[lastIndex].text.isEmpty { trimmed.removeLast() }
            }
            if !trimmed.isEmpty { segments.append(.text(trimmed)) }
        }

        func flushCode() {
            guard inCode else { return }
            inCode = false
            var raw = codeText
            if raw.hasPrefix("\n") { raw.removeFirst() }
            if raw.hasSuffix("\n") { raw.removeLast() }
            let lang = codeLanguage
            codeText = ""
            codeLanguage = nil
            if !raw.isEmpty { segments.append(.codeBlock(code: raw, language: lang)) }
        }

        for run in runs {
            if isTopLevelCode(run) {
                if !inCode {
                    flushProse()
                    inCode = true
                    codeLanguage = run.block.codeLanguage
                } else if run.block.codeLanguage != codeLanguage, run.text != "\n" {
                    flushCode()
                    inCode = true
                    codeLanguage = run.block.codeLanguage
                }
                codeText += run.text
            } else {
                flushCode()
                prose.append(run)
            }
        }
        flushCode()
        if !prose.isEmpty {
            var trimmed = prose
            if !segments.isEmpty, let first = trimmed.first, first.text.hasPrefix("\n") {
                trimmed[0].text.removeFirst()
                if trimmed[0].text.isEmpty { trimmed.removeFirst() }
            }
            if !trimmed.isEmpty { segments.append(.text(trimmed)) }
        }
        return segments
    }

    private static func isTopLevelCode(_ run: MessageBodyRun) -> Bool {
        run.block.code && run.block.quote == 0 && run.block.list == 0
    }
}

/// Lightweight, theme-aware syntax tinting for code block cards using only semantic `AppColors` roles.
enum CodeSyntaxHighlighter {
    private static let keywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "def", "default",
        "defer", "do", "elif", "else", "enum", "export", "extends", "extension", "false", "fileprivate", "final",
        "fn", "for", "from", "func", "function", "guard", "if", "impl", "import", "in", "init", "interface",
        "internal", "is", "let", "match", "mut", "nil", "none", "null", "override", "package", "private",
        "protocol", "pub", "public", "return", "self", "Self", "static", "struct", "super", "switch", "throw",
        "throws", "trait", "true", "try", "type", "typealias", "undefined", "val", "var", "where", "while",
    ]

    static func attributed(_ code: String, colors: AppColors, font: Font) -> AttributedString {
        var result = AttributedString(code)
        result.font = font
        result.foregroundColor = colors.textBody

        let keywordColor = colors.fileGlyph(.video)
        let typeColor = colors.accent
        let stringColor = colors.success
        let numberColor = colors.warning
        let commentColor = colors.textSecondary

        let chars = Array(code)
        let count = chars.count
        var i = 0

        func paint(_ start: Int, _ end: Int, color: Color) {
            guard start < end else { return }
            let lo = code.index(code.startIndex, offsetBy: start)
            let hi = code.index(code.startIndex, offsetBy: end)
            if let attrLo = AttributedString.Index(lo, within: result),
                let attrHi = AttributedString.Index(hi, within: result)
            {
                result[attrLo..<attrHi].foregroundColor = color
            }
        }

        while i < count {
            let c = chars[i]
            // Line comments: // ... or # ... (when preceded by line start or whitespace)
            if (c == "/" && i + 1 < count && chars[i + 1] == "/")
                || (c == "#" && (i == 0 || chars[i - 1] == "\n" || chars[i - 1] == " " || chars[i - 1] == "\t"))
            {
                let start = i
                while i < count && chars[i] != "\n" { i += 1 }
                paint(start, i, color: commentColor)
                continue
            }
            // Block comments: /* ... */
            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                let start = i
                i += 2
                while i + 1 < count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(count, i + 2)
                paint(start, i, color: commentColor)
                continue
            }
            // String literals: "..." or '...'
            if c == "\"" || c == "'" {
                let quote = c
                let start = i
                i += 1
                while i < count && chars[i] != quote && chars[i] != "\n" {
                    if chars[i] == "\\" && i + 1 < count { i += 2 } else { i += 1 }
                }
                if i < count && chars[i] == quote { i += 1 }
                paint(start, i, color: stringColor)
                continue
            }
            // Numbers
            if c.isASCII && c.isNumber && (i == 0 || (!chars[i - 1].isLetter && chars[i - 1] != "_")) {
                let start = i
                if c == "0" && i + 1 < count && (chars[i + 1] == "x" || chars[i + 1] == "X") {
                    i += 2
                    while i < count && (chars[i].isHexDigit || chars[i] == "_") { i += 1 }
                } else {
                    while i < count && (chars[i].isNumber || chars[i] == "." || chars[i] == "_") { i += 1 }
                }
                paint(start, i, color: numberColor)
                continue
            }
            // Identifiers, keywords, and Capitalized types
            if c.isLetter || c == "_" {
                let start = i
                while i < count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") { i += 1 }
                let word = String(chars[start..<i])
                if keywords.contains(word) {
                    paint(start, i, color: keywordColor)
                } else if let first = word.first, first.isUppercase, word.count > 1,
                    word.contains(where: \.isLowercase)
                {
                    paint(start, i, color: typeColor)
                }
                continue
            }
            i += 1
        }
        return result
    }
}

/// Structured fenced code block card with a quiet language header, subtle syntax tinting, and Copy → ✓ feedback.
struct CodeBlockView: View {
    let code: String
    let language: String?
    var onCopy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var hoveringCard = false
    @State private var hoveringCopy = false
    @State private var copied = false
    @State private var copyGeneration = 0

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m(10))
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: m.sp8) {
                Text(language ?? "code")
                    .font(m.font(.subheadline, .medium, design: .monospaced))
                    .foregroundStyle(colors.textSecondary)
                Spacer(minLength: 0)
                Button {
                    onCopy(code)
                    copied = true
                    copyGeneration += 1
                } label: {
                    HStack(spacing: m.sp4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(m.font(.subheadline, copied ? .semibold : .regular))
                        Text(copied ? "Copied" : "Copy")
                            .font(m.font(.subheadline, .medium))
                    }
                    .foregroundStyle(
                        copied ? colors.success : (hoveringCopy ? colors.textPrimary : colors.textSecondary)
                    )
                    .padding(.horizontal, m(7)).padding(.vertical, m.sp2)
                    .background(
                        hoveringCopy ? colors.hover : .clear,
                        in: RoundedRectangle(cornerRadius: m(6)))
                }
                .buttonStyle(.row)
                .opacity(hoveringCard || hoveringCopy || copied ? 1 : 0.72)
                .onHover { hoveringCopy = $0 }
                .animation(Motion.overlay, value: copied)
                .animation(Motion.overlay, value: hoveringCard || hoveringCopy)
                .help("Copy code")
                .accessibilityLabel(copied ? "Copied code" : "Copy code")
            }
            .padding(.leading, m.sp12).padding(.trailing, m.sp8).padding(.vertical, m(5))
            .background(colors.sunken.opacity(0.45))

            Rectangle().fill(colors.border).frame(height: 1)

            Text(CodeSyntaxHighlighter.attributed(code, colors: colors, font: m.codeFont))
                .lineSpacing(m(4))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, m.sp12).padding(.vertical, m(10))
        }
        .background(colors.raised, in: shape)
        .overlay(shape.strokeBorder(colors.border, lineWidth: 1))
        .clipShape(shape)
        .onHover { hoveringCard = $0 }
        .onChange(of: code) {
            copied = false
            hoveringCard = false
            hoveringCopy = false
        }
        .task(id: copyGeneration) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1300))
            if !Task.isCancelled { copied = false }
        }
    }
}
