import Foundation

/// How a text-based file attachment is rendered inside the media viewer.
enum TextFilePreviewKind: Equatable, Sendable {
    case markdown
    case code(language: String?)
    case plainText

    var displayLabel: String {
        switch self {
        case .markdown: "Markdown"
        case .code(let language):
            language.flatMap(Self.languageLabel) ?? "Code"
        case .plainText: "Plain text"
        }
    }

    private static func languageLabel(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard !lower.isEmpty else { return nil }
        switch lower {
        case "js", "mjs", "cjs": return "JavaScript"
        case "jsx": return "JSX"
        case "ts": return "TypeScript"
        case "tsx": return "TSX"
        case "py", "python": return "Python"
        case "rb", "ruby": return "Ruby"
        case "rs": return "Rust"
        case "kt", "kts": return "Kotlin"
        case "cpp", "cc", "cxx", "hpp": return "C++"
        case "h": return "C / C++"
        case "m", "mm": return "Objective-C"
        case "sh", "bash", "zsh", "fish", "shell", "shellscript": return "Shell"
        case "yml", "yaml": return "YAML"
        case "json", "jsonc": return "JSON"
        case "xml": return "XML"
        case "html", "htm": return "HTML"
        case "css": return "CSS"
        case "scss": return "SCSS"
        case "sql": return "SQL"
        case "toml": return "TOML"
        case "ini", "conf", "cfg": return "Config"
        case "graphql": return "GraphQL"
        case "proto": return "Protobuf"
        default: return lower.prefix(1).uppercased() + lower.dropFirst()
        }
    }
}

/// Decoded text attachment ready for selectable rendering in the media viewer.
struct TextFilePreview: Equatable, Sendable {
    /// Files larger than 2 MB fall back to Quick Look to avoid unbounded layout work.
    static let maxFileBytes = 2_000_000

    let kind: TextFilePreviewKind
    let rawText: String
    let lineCount: Int
    /// Parsed Markdown blocks; nil for non-Markdown files or when Markdown exceeds rich-rendering budgets (e.g. huge tables).
    let markdown: MarkdownDocument?

    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdx"]

    private static let codeExtensions: Set<String> = [
        "swift", "js", "mjs", "cjs", "jsx", "ts", "tsx", "py", "rb", "go", "rs", "java", "kt", "kts",
        "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "json", "jsonc", "yaml", "yml", "toml", "xml",
        "html", "htm", "css", "scss", "sh", "bash", "zsh", "fish", "sql", "dockerfile", "makefile",
        "gradle", "ini", "conf", "cfg", "properties", "diff", "patch", "graphql", "proto", "php", "lua",
        "zig", "ex", "exs", "ps1", "nix", "r",
    ]

    private static let plainTextExtensions: Set<String> = ["txt", "text", "log", "csv", "tsv"]

    private static let namedFiles: [String: TextFilePreviewKind] = [
        "makefile": .code(language: "makefile"),
        "dockerfile": .code(language: "dockerfile"),
        "podfile": .code(language: "ruby"),
        "gemfile": .code(language: "ruby"),
        "rakefile": .code(language: "ruby"),
        "justfile": .code(language: "sh"),
        ".gitignore": .plainText,
        ".editorconfig": .code(language: "ini"),
        ".env": .code(language: "sh"),
    ]

    /// Classifies an attachment by extension/filename first and MIME type second; returns nil for files Quick Look
    /// should render instead (PDF, RTF, Office docs, archives, media, binaries).
    static func kind(name: String, mimeType: String?) -> TextFilePreviewKind? {
        let baseName = (name as NSString).lastPathComponent.lowercased()
        if let named = namedFiles[baseName] { return named }

        let ext = (baseName as NSString).pathExtension
        if markdownExtensions.contains(ext) { return .markdown }
        if codeExtensions.contains(ext) { return .code(language: ext) }
        if plainTextExtensions.contains(ext) { return .plainText }
        // A known non-text extension (e.g. pdf, rtf, docx, png, zip) must not be overridden by a mislabeled MIME type.
        if !ext.isEmpty, FileKind(name: baseName, mimeType: nil) != .generic { return nil }

        let mime =
            mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if mime == "text/markdown" || mime == "text/x-markdown" { return .markdown }
        if mime == "text/rtf" || mime == "application/rtf" { return nil }
        if mime == "application/json" || mime == "text/json" { return .code(language: "json") }
        if mime == "application/xml" || mime == "text/xml" { return .code(language: "xml") }
        if mime == "text/html" { return .code(language: "html") }
        if mime == "text/css" { return .code(language: "css") }
        if mime == "text/javascript" || mime == "application/javascript" { return .code(language: "js") }
        if mime.hasPrefix("text/x-") {
            let subtype = String(mime.dropFirst("text/x-".count))
            return .code(language: subtype.isEmpty ? nil : subtype)
        }
        if mime == "text/plain" || mime == "text/csv" || mime == "text/tab-separated-values" { return .plainText }
        return nil
    }

    /// Reads and validates a local file within `maxBytes`; returns nil when the file should fall back to Quick Look.
    static func load(
        from url: URL, name: String, mimeType: String?, maxBytes: Int = maxFileBytes
    ) -> TextFilePreview? {
        guard let previewKind = Self.kind(name: name, mimeType: mimeType) else { return nil }
        return load(from: url, kind: previewKind, maxBytes: maxBytes)
    }

    static func load(
        from url: URL, kind previewKind: TextFilePreviewKind, maxBytes: Int = maxFileBytes
    ) -> TextFilePreview? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true,
            let size = values.fileSize, size <= maxBytes
        else { return nil }
        guard let data = try? Data(contentsOf: url), data.count <= maxBytes else { return nil }
        return decode(data, kind: previewKind)
    }

    static func decode(_ data: Data, kind previewKind: TextFilePreviewKind) -> TextFilePreview? {
        guard let decoded = decodeString(data) else { return nil }
        let normalized =
            decoded.utf8.contains(0x0D)
            ? decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : decoded
        let markdown = previewKind == .markdown ? MarkdownDocument.parse(normalized) : nil
        return TextFilePreview(
            kind: previewKind, rawText: normalized, lineCount: countLines(in: normalized), markdown: markdown)
    }

    /// Counts lines in UTF-8 without allocating, treating a standard trailing POSIX newline as terminating the last line.
    private static func countLines(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let bytes = text.utf8
        var newlines = 0
        for byte in bytes where byte == 0x0A { newlines += 1 }
        return bytes.last == 0x0A ? newlines : newlines + 1
    }

    private static func decodeString(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        let bytes = [UInt8](data.prefix(3))
        if bytes.count >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF)) {
            let payload = data.dropFirst(2)
            guard payload.count.isMultiple(of: 2) else { return nil }
            let encoding: String.Encoding = bytes[0] == 0xFF ? .utf16LittleEndian : .utf16BigEndian
            guard let text = String(data: payload, encoding: encoding), !text.unicodeScalars.contains("\0") else {
                return nil
            }
            return text
        }
        if data.contains(0x00) { return nil }
        let utf8Payload =
            (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? data.dropFirst(3) : data
        return String(data: utf8Payload, encoding: .utf8)
    }
}
