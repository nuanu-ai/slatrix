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
        var currentBlockID: Int?

        func flushProse() {
            var trimmed = prose
            prose = []
            // Drop a single parser-inserted boundary newline between prose and an extracted code block card.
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
            guard currentBlockID != nil else { return }
            let raw = codeText
            let lang = codeLanguage
            currentBlockID = nil
            codeText = ""
            codeLanguage = nil
            if !raw.isEmpty { segments.append(.codeBlock(code: raw, language: lang)) }
        }

        for run in runs {
            if isTopLevelCode(run) {
                // Synthetic block-end newlines emitted by `Builder.newline()` carry `style == []` rather than `.code`.
                if !run.style.contains(.code) && run.text == "\n" {
                    flushCode()
                    continue
                }
                let blockID = run.block.codeBlockID
                if currentBlockID == nil {
                    flushProse()
                    currentBlockID = blockID
                    codeLanguage = run.block.codeLanguage
                } else if blockID != currentBlockID || (blockID == 0 && run.block.codeLanguage != codeLanguage) {
                    flushCode()
                    currentBlockID = blockID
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

/// Linear-time, theme-aware syntax tinting for code block cards and document previews using only semantic `AppColors` roles.
enum CodeSyntaxHighlighter {
    enum TokenKind {
        case plain, keyword, type, function, string, number, comment
    }

    private static let keywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "def", "default",
        "defer", "do", "elif", "else", "enum", "export", "extends", "extension", "false", "fileprivate", "final",
        "fn", "for", "from", "func", "function", "guard", "if", "impl", "import", "in", "init", "interface",
        "internal", "is", "let", "match", "mut", "nil", "none", "null", "override", "package", "private",
        "protocol", "pub", "public", "return", "self", "Self", "static", "struct", "super", "switch", "throw",
        "throws", "trait", "true", "try", "type", "typealias", "undefined", "val", "var", "where", "while",
    ]

    private static let hashCommentLanguages: Set<String> = [
        "bash", "conf", "crystal", "dockerfile", "elixir", "fish", "ini", "makefile", "nix", "perl", "powershell",
        "ps1", "py", "python", "r", "rb", "ruby", "sh", "shell", "toml", "yaml", "yml", "zsh",
    ]

    static func attributed(
        _ code: String, language: String? = nil, colors: AppColors, font: Font
    ) -> AttributedString {
        var result = AttributedString()
        let palette: (Color, Color, Color, Color, Color, Color, Color) = (
            colors.textBody, colors.fileGlyph(.video), colors.accent, colors.fileGlyph(.image),
            colors.success, colors.warning, colors.textSecondary
        )
        tokenize(code, language: language) { slice, kind in
            var chunk = AttributedString(slice)
            chunk.foregroundColor =
                switch kind {
                case .plain: palette.0
                case .keyword: palette.1
                case .type: palette.2
                case .function: palette.3
                case .string: palette.4
                case .number: palette.5
                case .comment: palette.6
                }
            result.append(chunk)
        }
        result.font = font
        return result
    }

    static func nsAttributed(
        _ code: String, language: String? = nil, colors: AppColors, font: NSFont,
        baseAttributes: [NSAttributedString.Key: Any] = [:]
    ) -> NSMutableAttributedString {
        let result = NSMutableAttributedString()
        let baseColor = colors.nsTextBody
        let keywordColor = NSColor(colors.fileGlyph(.video))
        let typeColor = colors.nsAccent
        let functionColor = NSColor(colors.fileGlyph(.image))
        let stringColor = NSColor(colors.success)
        let numberColor = NSColor(colors.warning)
        let commentColor = colors.nsTextSecondary

        var attrs = baseAttributes
        attrs[.font] = font
        tokenize(code, language: language) { slice, kind in
            attrs[.foregroundColor] =
                switch kind {
                case .plain: baseColor
                case .keyword: keywordColor
                case .type: typeColor
                case .function: functionColor
                case .string: stringColor
                case .number: numberColor
                case .comment: commentColor
                }
            result.append(NSAttributedString(string: String(slice), attributes: attrs))
        }
        return result
    }

    private static func tokenize(
        _ code: String, language: String?, emit: (Substring, TokenKind) -> Void
    ) {
        let allowHashComments = language.map { hashCommentLanguages.contains($0.lowercased()) } ?? false
        let end = code.endIndex
        var cursor = code.startIndex
        var plainStart = cursor

        func flushPlain(upTo index: String.Index) {
            if plainStart < index {
                emit(code[plainStart..<index], .plain)
            }
        }

        while cursor < end {
            let c = code[cursor]
            let next = code.index(after: cursor)

            // Line comments: // ... or language-scoped # ...
            let isSlashComment = c == "/" && next < end && code[next] == "/"
            let isHashComment =
                allowHashComments && c == "#"
                && (cursor == code.startIndex
                    || {
                        let prev = code[code.index(before: cursor)]
                        return prev == "\n" || prev == " " || prev == "\t"
                    }())
            if isSlashComment || isHashComment {
                flushPlain(upTo: cursor)
                let start = cursor
                cursor = next
                while cursor < end && code[cursor] != "\n" { cursor = code.index(after: cursor) }
                emit(code[start..<cursor], .comment)
                plainStart = cursor
                continue
            }

            // Block comments: /* ... */
            if c == "/" && next < end && code[next] == "*" {
                flushPlain(upTo: cursor)
                let start = cursor
                cursor = code.index(after: next)
                while cursor < end {
                    let after = code.index(after: cursor)
                    if code[cursor] == "*" && after < end && code[after] == "/" {
                        cursor = code.index(after: after)
                        break
                    }
                    cursor = after
                }
                emit(code[start..<cursor], .comment)
                plainStart = cursor
                continue
            }

            // String literals: "..." or '...'
            if c == "\"" || c == "'" {
                flushPlain(upTo: cursor)
                let quote = c
                let start = cursor
                cursor = next
                while cursor < end && code[cursor] != quote && code[cursor] != "\n" {
                    if code[cursor] == "\\" {
                        let escaped = code.index(after: cursor)
                        cursor = escaped < end ? code.index(after: escaped) : end
                    } else {
                        cursor = code.index(after: cursor)
                    }
                }
                if cursor < end && code[cursor] == quote { cursor = code.index(after: cursor) }
                emit(code[start..<cursor], .string)
                plainStart = cursor
                continue
            }

            // Numbers
            if c.isASCII && c.isNumber
                && (cursor == code.startIndex
                    || {
                        let prev = code[code.index(before: cursor)]
                        return !prev.isLetter && prev != "_"
                    }())
            {
                flushPlain(upTo: cursor)
                let start = cursor
                if c == "0" && next < end && (code[next] == "x" || code[next] == "X") {
                    cursor = code.index(after: next)
                    while cursor < end && (code[cursor].isHexDigit || code[cursor] == "_") {
                        cursor = code.index(after: cursor)
                    }
                } else {
                    cursor = next
                    while cursor < end && (code[cursor].isNumber || code[cursor] == "." || code[cursor] == "_") {
                        cursor = code.index(after: cursor)
                    }
                }
                emit(code[start..<cursor], .number)
                plainStart = cursor
                continue
            }

            // Identifiers, keywords, and Capitalized types
            if c.isLetter || c == "_" {
                let start = cursor
                cursor = next
                while cursor < end && (code[cursor].isLetter || code[cursor].isNumber || code[cursor] == "_") {
                    cursor = code.index(after: cursor)
                }
                let slice = code[start..<cursor]
                let word = String(slice)
                if keywords.contains(word) {
                    flushPlain(upTo: start)
                    emit(slice, .keyword)
                    plainStart = cursor
                } else if let first = word.first, first.isUppercase, word.count > 1,
                    word.contains(where: \.isLowercase)
                {
                    flushPlain(upTo: start)
                    emit(slice, .type)
                    plainStart = cursor
                } else if cursor < end && code[cursor] == "(" {
                    flushPlain(upTo: start)
                    emit(slice, .function)
                    plainStart = cursor
                }
                continue
            }

            cursor = next
        }

        flushPlain(upTo: end)
    }
}

/// Structured fenced code block card with a quiet language header, linear-time syntax tinting, and stable Copy → ✓ feedback.
struct CodeBlockView: View {
    let code: String
    let language: String?
    /// Identifies the owning message so recycled cells never carry Copy feedback onto another message with identical code.
    var messageID: String? = nil
    var onCopy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var hoveringCard = false

    /// Visually drops a single POSIX line terminator at the end of the rendered card while `onCopy` always copies `code` verbatim.
    private var displayCode: String {
        code.hasSuffix("\n") ? String(code.dropLast()) : code
    }

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m(10))
        VStack(alignment: .leading, spacing: 0) {
            CodeBlockHeader(
                code: code, language: language, messageID: messageID, cardHovered: hoveringCard, onCopy: onCopy)
            Rectangle().fill(colors.border).frame(height: 1)
            CodeBlockContent(
                code: displayCode, language: language, dark: colors.dark, theme: colors.theme,
                highContrast: colors.highContrast, zoom: m.zoom
            )
            .equatable()
        }
        .background(colors.rowHover, in: shape)
        .overlay(shape.strokeBorder(colors.border, lineWidth: 1))
        .surfaceSheen(cornerRadius: m(10))
        .clipShape(shape)
        .onHover { hoveringCard = $0 }
    }
}

/// Isolated header so hover and Copy feedback never re-run syntax highlighting or alter the card's width/height.
private struct CodeBlockHeader: View {
    let code: String
    let language: String?
    let messageID: String?
    let cardHovered: Bool
    let onCopy: (String) -> Void

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var hoveringCopy = false
    @State private var copied = false
    @State private var copyGeneration = 0

    var body: some View {
        let colors = appearance.colors
        let buttonShape = RoundedRectangle(cornerRadius: m(6))
        HStack(spacing: m.sp8) {
            Text(language ?? "code")
                .font(m.font(.subheadline, .medium, design: .monospaced))
                .foregroundStyle(colors.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Button {
                onCopy(code)
                copied = true
                copyGeneration += 1
            } label: {
                // Keep both labels in one ZStack so Copy → Copied never widens the button or wraps the header.
                ZStack(alignment: .trailing) {
                    label(symbol: "doc.on.doc", title: "Copy", semibold: false)
                        .foregroundStyle(
                            hoveringCopy
                                ? colors.textPrimary : (cardHovered ? colors.textSecondary : colors.textTertiary)
                        )
                        .opacity(copied ? 0 : 1)
                    label(symbol: "checkmark", title: "Copied", semibold: true)
                        .foregroundStyle(colors.success)
                        .opacity(copied ? 1 : 0)
                }
                .padding(.horizontal, m(7)).padding(.vertical, m.sp2)
                .background(hoveringCopy ? colors.hover : .clear, in: buttonShape)
                .overlay(buttonShape.strokeBorder(hoveringCopy ? colors.border : .clear, lineWidth: 1))
            }
            .buttonStyle(.row)
            .onHover { hoveringCopy = $0 }
            .animation(Motion.overlay, value: cardHovered)
            .animation(Motion.overlay, value: copied)
            .animation(Motion.overlay, value: hoveringCopy)
            .help("Copy code")
            .accessibilityLabel(copied ? "Copied code" : "Copy code")
        }
        .padding(.leading, m.sp12).padding(.trailing, m.sp8).padding(.vertical, m(5))
        .background(colors.sunken.opacity(0.45))
        .onChange(of: messageID) { resetFeedback() }
        .onChange(of: code) { resetFeedback() }
        .task(id: copyGeneration) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1300))
            if !Task.isCancelled { copied = false }
        }
    }

    private func resetFeedback() {
        copied = false
        hoveringCopy = false
    }

    private func label(symbol: String, title: String, semibold: Bool) -> some View {
        HStack(spacing: m.sp4) {
            Image(systemName: symbol).font(m.font(.subheadline, semibold ? .semibold : .regular))
            Text(title).font(m.font(.subheadline, .medium)).lineLimit(1).fixedSize()
        }
    }
}

/// Equatable leaf so syntax highlighting runs only when source, language, theme, contrast, or zoom changes.
private struct CodeBlockContent: View, Equatable {
    let code: String
    let language: String?
    let dark: Bool
    let theme: ColorTheme
    let highContrast: Bool
    let zoom: CGFloat

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    static func == (a: Self, b: Self) -> Bool {
        a.code == b.code && a.language == b.language && a.dark == b.dark && a.theme == b.theme
            && a.highContrast == b.highContrast && a.zoom == b.zoom
    }

    private struct HighlightKey: Hashable {
        var code: String
        var language: String?
        var dark: Bool
        var theme: ColorTheme
        var highContrast: Bool
        var zoom: CGFloat
        var accent: NSColor
    }
    @MainActor private static var highlightCache: [HighlightKey: AttributedString] = [:]
    @MainActor private static var clearObserverInstalled = false

    @MainActor static func clearHighlightCache() {
        highlightCache.removeAll()
    }

    private func highlighted(colors: AppColors) -> AttributedString {
        guard code.utf8.count <= 16_384 else {
            return CodeSyntaxHighlighter.attributed(code, language: language, colors: colors, font: m.codeFont)
        }
        if !Self.clearObserverInstalled {
            Self.clearObserverInstalled = true
            NotificationCenter.default.addObserver(
                forName: MessageBodyRenderer.didClearCacheNotification, object: nil, queue: nil
            ) { _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { Self.highlightCache.removeAll() }
                } else {
                    DispatchQueue.main.async { Self.highlightCache.removeAll() }
                }
            }
        }
        let key = HighlightKey(
            code: code, language: language, dark: dark, theme: theme, highContrast: highContrast, zoom: zoom,
            accent: colors.nsAccent)
        if let cached = Self.highlightCache[key] { return cached }
        let rendered = CodeSyntaxHighlighter.attributed(code, language: language, colors: colors, font: m.codeFont)
        if Self.highlightCache.count >= 128 { Self.highlightCache.removeAll(keepingCapacity: true) }
        Self.highlightCache[key] = rendered
        return rendered
    }

    var body: some View {
        Text(highlighted(colors: appearance.colors))
            .lineSpacing(m(4))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, m.sp12).padding(.vertical, m(10))
    }
}
