import Foundation
import Testing

@testable import Slatrix

struct TextFilePreviewTests {
    @Test(
        "Classifies Markdown, code, and plain text by extension first and MIME type second, leaving rich/binary files to Quick Look",
        arguments: [
            ("notes.md", nil, TextFilePreviewKind.markdown),
            ("README.MARKDOWN", "application/octet-stream", .markdown),
            ("guide.mdx", nil, .markdown),
            ("README", "text/markdown; charset=utf-8", .markdown),
            ("App.swift", nil, .code(language: "swift")),
            ("config.yml", "application/octet-stream", .code(language: "yml")),
            ("Makefile", nil, .code(language: "makefile")),
            ("Dockerfile", nil, .code(language: "dockerfile")),
            ("payload", "application/json; charset=utf-8", .code(language: "json")),
            ("script", "text/x-python", .code(language: "python")),
            ("notes.txt", nil, .plainText),
            ("server.log", nil, .plainText),
            ("data.csv", "text/csv", .plainText),
            ("unnamed", "text/plain; charset=utf-8", .plainText),
            ("spec.pdf", "application/pdf", nil),
            ("spoofed.pdf", "text/plain", nil),
            ("formatted.rtf", "text/rtf", nil),
            ("unnamed", "application/rtf", nil),
            ("deck.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", nil),
            ("archive.zip", "application/zip", nil),
            ("photo.png", "image/png", nil),
        ] as [(String, String?, TextFilePreviewKind?)])
    func classification(name: String, mimeType: String?, expected: TextFilePreviewKind?) {
        #expect(TextFilePreview.kind(name: name, mimeType: mimeType) == expected)
    }

    @Test(
        "Loads UTF-8 and UTF-16 text safely, strips BOM, normalizes line endings, and rejects oversized or binary files"
    )
    func safeLoading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "slatrix-text-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // UTF-8 with BOM and mixed CRLF/CR line endings
        let mdURL = dir.appendingPathComponent("notes.md")
        var bomBytes = Data([0xEF, 0xBB, 0xBF])
        bomBytes.append(Data("# Title\r\nLine two\rLine three".utf8))
        try bomBytes.write(to: mdURL)
        let loaded = try #require(TextFilePreview.load(from: mdURL, name: "notes.md", mimeType: nil))
        #expect(loaded.kind == .markdown)
        #expect(loaded.rawText == "# Title\nLine two\nLine three")

        // UTF-16 LE with BOM
        let utf16URL = dir.appendingPathComponent("utf16.txt")
        var utf16 = Data([0xFF, 0xFE])
        utf16.append(try #require("Привет\r\nмир".data(using: .utf16LittleEndian)))
        try utf16.write(to: utf16URL)
        let loadedUTF16 = try #require(TextFilePreview.load(from: utf16URL, name: "utf16.txt", mimeType: nil))
        #expect(loadedUTF16.kind == .plainText)
        #expect(loadedUTF16.rawText == "Привет\nмир")

        // Oversized file rejected before reading into memory
        let hugeURL = dir.appendingPathComponent("huge.md")
        try Data(repeating: 0x61, count: 256).write(to: hugeURL)
        #expect(TextFilePreview.load(from: hugeURL, name: "huge.md", mimeType: nil, maxBytes: 128) == nil)

        // Binary payload with NUL byte rejected
        let binaryURL = dir.appendingPathComponent("fake.md")
        try Data([0x23, 0x20, 0x00, 0x41]).write(to: binaryURL)
        #expect(TextFilePreview.load(from: binaryURL, name: "fake.md", mimeType: nil) == nil)

        // Invalid UTF-8 rejected
        let invalidURL = dir.appendingPathComponent("invalid.txt")
        try Data([0xFF, 0xFE, 0x00]).write(to: invalidURL)
        #expect(TextFilePreview.load(from: invalidURL, name: "invalid.txt", mimeType: nil) == nil)

        // Non-text file ignored even when contents happen to be ASCII
        let pdfURL = dir.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.7\n".utf8).write(to: pdfURL)
        #expect(TextFilePreview.load(from: pdfURL, name: "doc.pdf", mimeType: "application/pdf") == nil)
    }

    @Test("Parses headings, paragraphs, code blocks, quotes, nested/task lists, rules, and GFM tables")
    func parsesMarkdownBlocks() throws {
        let source = """
            # Release Plan #

            Intro line one
            line two.

            ```swift
            // # Not a heading
            let answer = 42
            ```

            > Quoted note
            > > Nested quote

            - [x] Ship preview
            - [ ] Follow up
              - Nested bullet

            3. Third step
            4. Fourth step

            ---

            | Name | Score | Status |
            | :--- | :---: | ---: |
            | `a\\|b` | | OK \\| Ready |
            """

        let doc = MarkdownDocument.parse(source)
        #expect(
            doc.blocks == [
                .heading(level: 1, spans: [MarkdownDocument.Span(text: "Release Plan")]),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Intro line one line two.")],
                    quoteDepth: 0, listDepth: 0, listMarker: nil),
                .codeBlock(
                    language: "swift", code: "// # Not a heading\nlet answer = 42", quoteDepth: 0, listDepth: 0),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Quoted note")],
                    quoteDepth: 1, listDepth: 0, listMarker: nil),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Nested quote")],
                    quoteDepth: 2, listDepth: 0, listMarker: nil),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Ship preview")],
                    quoteDepth: 0, listDepth: 1, listMarker: "☑ "),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Follow up")],
                    quoteDepth: 0, listDepth: 1, listMarker: "☐ "),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Nested bullet")],
                    quoteDepth: 0, listDepth: 2, listMarker: "• "),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Third step")],
                    quoteDepth: 0, listDepth: 1, listMarker: "3. "),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Fourth step")],
                    quoteDepth: 0, listDepth: 1, listMarker: "4. "),
                .thematicBreak,
                .table(
                    alignments: [.left, .center, .right],
                    rows: [
                        MarkdownDocument.TableRow(
                            isHeader: true,
                            cells: [
                                [MarkdownDocument.Span(text: "Name")],
                                [MarkdownDocument.Span(text: "Score")],
                                [MarkdownDocument.Span(text: "Status")],
                            ]),
                        MarkdownDocument.TableRow(
                            isHeader: false,
                            cells: [
                                [MarkdownDocument.Span(text: "a|b", style: .code)],
                                [],
                                [MarkdownDocument.Span(text: "OK | Ready")],
                            ]),
                    ]),
            ])

        let preview = try #require(TextFilePreview.decode(Data(source.utf8), kind: .markdown))
        #expect(preview.markdown == doc)
        let plain = try #require(TextFilePreview.decode(Data(source.utf8), kind: .plainText))
        #expect(plain.markdown == nil)
    }

    @Test("Parses inline styles, keeps snake_case literal, and strips unsafe link schemes")
    func parsesMarkdownInlinesAndSecurityBoundaries() throws {
        let source =
            "**Bold**, *italic*, ~~old~~, ``a ` b``, snake_case_name, \\*raw\\*, "
            + "[Wiki](https://example.org/Swift_(lang)), [bad](javascript:alert(1)), "
            + "[local](file:///etc/passwd), ![Diagram](https://example.org/arch.png), "
            + "![Relative](./local.png), visit https://example.org/docs."
        let doc = MarkdownDocument.parse(source)
        guard case .paragraph(let spans, _, _, _) = try #require(doc.blocks.first) else {
            Issue.record("Expected paragraph")
            return
        }
        #expect(spans.contains(MarkdownDocument.Span(text: "Bold", style: .bold)))
        #expect(spans.contains(MarkdownDocument.Span(text: "italic", style: .italic)))
        #expect(spans.contains(MarkdownDocument.Span(text: "old", style: .strike)))
        #expect(spans.contains(MarkdownDocument.Span(text: "a ` b", style: .code)))
        #expect(
            spans.contains(MarkdownDocument.Span(text: "Wiki", link: URL(string: "https://example.org/Swift_(lang)"))))
        #expect(
            spans.contains(MarkdownDocument.Span(text: "Diagram", link: URL(string: "https://example.org/arch.png"))))
        #expect(
            spans.contains(
                MarkdownDocument.Span(text: "https://example.org/docs", link: URL(string: "https://example.org/docs"))))

        let plainCombined = spans.map(\.text).joined()
        #expect(plainCombined.contains("snake_case_name"))
        #expect(plainCombined.contains("*raw*"))
        #expect(plainCombined.contains("bad"))
        #expect(plainCombined.contains("local"))
        #expect(plainCombined.contains("Relative"))

        // Unsafe URLs must never become clickable links.
        let linkSchemes = spans.compactMap { $0.link?.scheme?.lowercased() }
        #expect(linkSchemes == ["https", "https", "https"])
    }

    @Test("Deeply nested Markdown stays bounded without overflowing the stack")
    func handlesDeepNestingSafely() {
        let deepQuotes = String(repeating: "> ", count: 80) + "leaf"
        let doc = MarkdownDocument.parse(deepQuotes)
        #expect(!doc.blocks.isEmpty)
    }
}
