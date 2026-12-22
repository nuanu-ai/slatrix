import AppKit
import SwiftUI

/// Segments a rendered message body into inline prose runs, tables and top-level fenced code blocks, so code blocks
/// render as structured cards with a language header and Copy button while code nested in quotes or lists stays inline.
enum MessageBodySegment: Equatable {
    case text([MessageBodyRun])
    case codeBlock(code: String, language: String?)
    /// Every run of its cells.
    case table([MessageBodyRun])

    var isCard: Bool {
        if case .text = self { return false }
        return true
    }

    static func split(_ runs: [MessageBodyRun]) -> [MessageBodySegment] {
        guard runs.contains(where: { isTopLevelCode($0) || $0.block.cell != nil }) else {
            return runs.isEmpty ? [] : [.text(runs)]
        }
        var segments: [MessageBodySegment] = []
        var prose: [MessageBodyRun] = []
        var codeText = ""
        var codeLanguage: String?
        var currentBlockID: Int?
        var table: [MessageBodyRun] = []

        func flushTable() {
            if !table.isEmpty { segments.append(.table(table)) }
            table = []
        }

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
            if run.block.cell?.table != table.first?.block.cell?.table { flushTable() }
            if run.block.cell != nil {
                flushCode()
                flushProse()
                table.append(run)
            } else if isTopLevelCode(run) {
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
        flushTable()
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
    private enum TokenKind {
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
        let baseColor = colors.textBody
        let keywordColor = colors.fileGlyph(.video)
        let typeColor = colors.accent
        let functionColor = colors.fileGlyph(.image)
        let stringColor = colors.success
        let numberColor = colors.warning
        let commentColor = colors.textSecondary
        tokenize(code, language: language) { slice, kind in
            var chunk = AttributedString(slice)
            chunk.foregroundColor =
                switch kind {
                case .plain: baseColor
                case .keyword: keywordColor
                case .type: typeColor
                case .function: functionColor
                case .string: stringColor
                case .number: numberColor
                case .comment: commentColor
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
        var plainAttrs = baseAttributes
        plainAttrs[.font] = font
        plainAttrs[.foregroundColor] = colors.nsTextBody
        let result = NSMutableAttributedString(string: code, attributes: plainAttrs)

        let keywordColor = NSColor(colors.fileGlyph(.video))
        let typeColor = colors.nsAccent
        let functionColor = NSColor(colors.fileGlyph(.image))
        let stringColor = NSColor(colors.success)
        let numberColor = NSColor(colors.warning)
        let commentColor = colors.nsTextSecondary

        result.beginEditing()
        defer { result.endEditing() }
        var offset = 0
        tokenize(code, language: language) { slice, kind in
            let length = slice.utf16.count
            if kind != .plain, length > 0 {
                let color: NSColor =
                    switch kind {
                    case .plain: colors.nsTextBody
                    case .keyword: keywordColor
                    case .type: typeColor
                    case .function: functionColor
                    case .string: stringColor
                    case .number: numberColor
                    case .comment: commentColor
                    }
                result.addAttribute(.foregroundColor, value: color, range: NSRange(location: offset, length: length))
            }
            offset += length
        }
        return result
    }

    /// Whether a number's neighbors make it part of a word, version, file name or path: `300s`, `1.2.3`,
    /// `build-2026-11-18.log`.
    private static func isGlued(_ number: Range<String.Index>, in code: String) -> Bool {
        func touches(_ near: Character?, _ beyond: Character?) -> Bool {
            func isWord(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
            return isWord(near) || near.map { "-./\\".contains($0) } == true && isWord(beyond)
        }
        let before = code[..<number.lowerBound].suffix(2)
        let after = code[number.upperBound...].prefix(2)
        return touches(before.last, before.dropLast().last) || touches(after.first, after.dropFirst().first)
    }

    /// Without a language nothing says what the text is, so all of it is plain.
    private static func tokenize(
        _ code: String, language: String?, emit: (Substring, TokenKind) -> Void
    ) {
        guard let language else {
            if !code.isEmpty { emit(code[...], .plain) }
            return
        }
        let allowHashComments = hashCommentLanguages.contains(language.lowercased())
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
            if c.isASCII && c.isNumber {
                let start = cursor
                if c == "0" && next < end && (code[next] == "x" || code[next] == "X") {
                    cursor = code.index(after: next)
                    while cursor < end && (code[cursor].isHexDigit || code[cursor] == "_") {
                        cursor = code.index(after: cursor)
                    }
                } else {
                    func digits() {
                        while cursor < end && (code[cursor].isNumber || code[cursor] == "_") {
                            cursor = code.index(after: cursor)
                        }
                    }
                    digits()
                    // A fraction, never a dot that only ends the sentence.
                    let fraction = code[cursor...].prefix(2)
                    if fraction.first == ".", fraction.count == 2, fraction.last?.isNumber == true {
                        cursor = code.index(after: cursor)
                        digits()
                    }
                }
                guard !isGlued(start..<cursor, in: code) else {
                    // The rest of its word too, so `5in` holds no keyword.
                    while cursor < end && (code[cursor].isLetter || code[cursor].isNumber || code[cursor] == "_") {
                        cursor = code.index(after: cursor)
                    }
                    continue
                }
                flushPlain(upTo: start)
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

/// Structured fenced code block card with stable Copy → ✓ feedback. With a language it has a quiet header and syntax
/// tinting; without one it is only the code, and Copy shows over its corner on hover or keyboard focus.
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
    @FocusState private var copyFocused: Bool

    /// Visually drops a single POSIX line terminator at the end of the rendered card while `onCopy` always copies `code` verbatim.
    private var displayCode: String {
        code.hasSuffix("\n") ? String(code.dropLast()) : code
    }

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m(10))
        VStack(alignment: .leading, spacing: 0) {
            if let language {
                CodeBlockHeader(
                    code: code, language: language, messageID: messageID, cardHovered: hoveringCard, onCopy: onCopy)
                Rectangle().fill(colors.border).frame(height: 1)
            }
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
        .overlay(alignment: .topTrailing) {
            if language == nil {
                CodeCopyButton(code: code, messageID: messageID, cardHovered: true, alignment: .center, onCopy: onCopy)
                    .background(colors.overlay, in: RoundedRectangle(cornerRadius: m(6)))
                    .overlay(RoundedRectangle(cornerRadius: m(6)).strokeBorder(colors.border, lineWidth: 1))
                    .focused($copyFocused)
                    .padding(m(7)).opacity(hoveringCard || copyFocused ? 1 : 0)
                    // VoiceOver skips what is transparent.
                    .accessibilityHidden(false)
            }
        }
        .onHover { hoveringCard = $0 }
    }
}

private struct CodeCopyButton: View {
    let code: String
    let messageID: String?
    let cardHovered: Bool
    var alignment = Alignment.trailing
    let onCopy: (String) -> Void
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    var body: some View {
        CopyFeedbackButton(
            resetKey: "\(messageID ?? ""):\(code.hashValue)",
            textRole: .subheadline,
            cornerRadius: m(6),
            horizontalPadding: m(7),
            verticalPadding: m.sp2,
            restForeground: cardHovered ? appearance.colors.textSecondary : appearance.colors.textTertiary,
            alignment: alignment,
            helpText: "Copy code",
            copiedAccessibilityLabel: "Copied code",
            action: { onCopy(code) }
        )
    }
}

/// Isolated header so hover and Copy feedback never re-run syntax highlighting or alter the card's width/height.
private struct CodeBlockHeader: View {
    let code: String
    let language: String
    let messageID: String?
    let cardHovered: Bool
    let onCopy: (String) -> Void

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    var body: some View {
        let colors = appearance.colors
        HStack(spacing: m.sp8) {
            Text(language)
                .font(m.font(.subheadline, .medium, design: .monospaced))
                .foregroundStyle(colors.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            CodeCopyButton(code: code, messageID: messageID, cardHovered: cardHovered, onCopy: onCopy)
                .animation(Motion.overlay, value: cardHovered)
        }
        .padding(.leading, m.sp12).padding(.trailing, m.sp8).padding(.vertical, m(5))
        .background(colors.sunken.opacity(0.45))
    }
}

/// Stable-width Copy → ✓ Copied button whose hover and reset timer live in an isolated leaf view.
struct CopyFeedbackButton: View {
    let resetKey: String
    var textRole: TextRole = .caption
    var cornerRadius: CGFloat
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var restForeground: Color? = nil
    var disabled = false
    /// Where the shorter "Copy" sits in the room kept for "Copied".
    var alignment = Alignment.trailing
    let helpText: String
    let copiedAccessibilityLabel: String
    let action: () -> Void

    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var hovering = false
    @State private var copied = false
    @State private var copyGeneration = 0

    var body: some View {
        let colors = appearance.colors
        let buttonShape = RoundedRectangle(cornerRadius: cornerRadius)
        let resting = restForeground ?? colors.textSecondary
        Button {
            action()
            copied = true
            copyGeneration += 1
        } label: {
            // Keep both labels in one ZStack so Copy → Copied never widens the button or wraps the bar.
            ZStack(alignment: alignment) {
                label(symbol: "doc.on.doc", title: "Copy", semibold: false)
                    .foregroundStyle(hovering ? colors.textPrimary : resting)
                    .opacity(copied ? 0 : 1)
                label(symbol: "checkmark", title: "Copied", semibold: true)
                    .foregroundStyle(colors.success)
                    .opacity(copied ? 1 : 0)
            }
            .padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
            .background(hovering ? colors.hover : .clear, in: buttonShape)
            .overlay(buttonShape.strokeBorder(hovering ? colors.border : .clear, lineWidth: 1))
        }
        .buttonStyle(.row)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .onHover { hovering = $0 }
        .animation(Motion.overlay, value: copied)
        .animation(Motion.overlay, value: hovering)
        .help(helpText)
        .accessibilityLabel(copied ? copiedAccessibilityLabel : helpText)
        .onChange(of: resetKey) {
            copied = false
            hovering = false
        }
        .task(id: copyGeneration) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1300))
            if !Task.isCancelled { copied = false }
        }
    }

    private func label(symbol: String, title: String, semibold: Bool) -> some View {
        HStack(spacing: m.sp4) {
            Image(systemName: symbol).font(m.font(textRole, semibold ? .semibold : .regular))
            Text(title).font(m.font(textRole, .medium)).lineLimit(1).fixedSize()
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
