import AppKit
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
        "Loads UTF-8 and UTF-16 text safely, strips BOM, normalizes line endings, counts lines accurately, and rejects oversized, binary, or malformed files"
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
        #expect(loaded.lineCount == 3)

        // POSIX trailing newline does not over-count lines; empty file has 0 lines.
        #expect(TextFilePreview.decode(Data("let x = 1\n".utf8), kind: .code(language: "swift"))?.lineCount == 1)
        #expect(TextFilePreview.decode(Data("a\nb\n".utf8), kind: .plainText)?.lineCount == 2)
        #expect(TextFilePreview.decode(Data(), kind: .plainText)?.lineCount == 0)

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

        // Invalid UTF-8 (no BOM, no NUL) rejected strictly without lossy replacement
        let invalidUTF8URL = dir.appendingPathComponent("invalid-utf8.txt")
        try Data([0x41, 0x80, 0xC0, 0xFE]).write(to: invalidUTF8URL)
        #expect(TextFilePreview.load(from: invalidUTF8URL, name: "invalid-utf8.txt", mimeType: nil) == nil)

        // Truncated odd-length UTF-16 BOM payload rejected
        let oddUTF16URL = dir.appendingPathComponent("odd-utf16.txt")
        try Data([0xFF, 0xFE, 0x41]).write(to: oddUTF16URL)
        #expect(TextFilePreview.load(from: oddUTF16URL, name: "odd-utf16.txt", mimeType: nil) == nil)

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

        let doc = try #require(MarkdownDocument.parse(source))
        #expect(
            doc.blocks == [
                .heading(
                    level: 1, spans: [MarkdownDocument.Span(text: "Release Plan")], quoteDepth: 0, listDepth: 0,
                    listMarker: nil),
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

    @Test("Preserves enclosing quote and list markers for headings, and rejects oversized Markdown tables cleanly")
    func headingsInContainersAndTableBudget() throws {
        let nested = """
            > # Quoted Heading

            - # List Heading

              Continuation body
            """
        let doc = try #require(MarkdownDocument.parse(nested))
        #expect(
            doc.blocks == [
                .heading(
                    level: 1, spans: [MarkdownDocument.Span(text: "Quoted Heading")],
                    quoteDepth: 1, listDepth: 0, listMarker: nil),
                .heading(
                    level: 1, spans: [MarkdownDocument.Span(text: "List Heading")],
                    quoteDepth: 0, listDepth: 1, listMarker: "• "),
                .paragraph(
                    spans: [MarkdownDocument.Span(text: "Continuation body")],
                    quoteDepth: 0, listDepth: 1, listMarker: nil),
            ])

        // A small file whose expanded table cell count exceeds `maxTableCells` falls back to nil (raw text mode).
        let cols = 25
        let header = "| " + (0..<cols).map { "c\($0)" }.joined(separator: " | ") + " |"
        let sep = "| " + Array(repeating: "---", count: cols).joined(separator: " | ") + " |"
        let row = "| x |"
        let hugeTable = ([header, sep] + Array(repeating: row, count: 90)).joined(separator: "\n")
        #expect(MarkdownDocument.parse(hugeTable) == nil)
        let preview = try #require(TextFilePreview.decode(Data(hugeTable.utf8), kind: .markdown))
        #expect(preview.markdown == nil)
        let fallback = DocumentPreviewRenderer.attributed(
            for: preview, mode: .preview, fontSize: 14, colors: AppColors(dark: false))
        #expect(fallback.string == preview.rawText)
    }

    @Test("Parses inline styles, keeps snake_case literal, and strips unsafe link schemes")
    func parsesMarkdownInlinesAndSecurityBoundaries() throws {
        let source =
            "**Bold**, *italic*, ~~old~~, ``a ` b``, snake_case_name, \\*raw\\*, "
            + "[Wiki](https://example.org/Swift_(lang)), [bad](javascript:alert(1)), "
            + "[local](file:///etc/passwd), ![Diagram](https://example.org/arch.png), "
            + "![Relative](./local.png), visit https://example.org/docs."
        let doc = try #require(MarkdownDocument.parse(source))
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

    @Test("Deeply nested Markdown renders with bounded indentation and list hard breaks stay aligned")
    func deepNestingAndListHardBreaks() throws {
        let deepQuotes = String(repeating: "> ", count: 80) + "leaf"
        let preview = try #require(TextFilePreview.decode(Data(deepQuotes.utf8), kind: .markdown))
        let rendered = DocumentPreviewRenderer.attributed(
            for: preview, mode: .preview, fontSize: 14, colors: AppColors(dark: false))
        let style = try #require(rendered.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.headIndent <= 4 * MessageBlocks.quoteIndent(14) + 0.5)

        let hardBreakList = "- First line\\\n  Second line"
        let listPreview = try #require(TextFilePreview.decode(Data(hardBreakList.utf8), kind: .markdown))
        let listRendered = DocumentPreviewRenderer.attributed(
            for: listPreview, mode: .preview, fontSize: 14, colors: AppColors(dark: false))
        let ns = listRendered.string as NSString
        let firstLoc = ns.range(of: "First line").location
        let secondLoc = ns.range(of: "Second line").location
        try #require(firstLoc != NSNotFound && secondLoc != NSNotFound)
        let firstStyle = try #require(
            listRendered.attribute(.paragraphStyle, at: firstLoc, effectiveRange: nil) as? NSParagraphStyle)
        let secondStyle = try #require(
            listRendered.attribute(.paragraphStyle, at: secondLoc, effectiveRange: nil) as? NSParagraphStyle)
        #expect(secondStyle.firstLineHeadIndent == firstStyle.headIndent)
    }

    @Test(
        "DocumentPreviewRenderer builds rich selectable NSAttributedString for Markdown preview and verbatim source for Raw/Code"
    )
    func rendersDocumentAttributedText() throws {
        let source = """
            # Architecture

            Read **this** and `inline()` at [Docs](https://example.org/docs).

            ```swift
            // note
            let title = "Slatrix"
            ```

            > Important quote

            - [x] Done

            ---

            | Col A | Col B |
            | :--- | ---: |
            | `code` | right |
            """
        let preview = try #require(TextFilePreview.decode(Data(source.utf8), kind: .markdown))
        let colors = AppColors(dark: false)

        let rendered = DocumentPreviewRenderer.attributed(for: preview, mode: .preview, fontSize: 14, colors: colors)
        let nsRendered = rendered.string as NSString

        // Heading uses larger bold font in primary text color
        let headingLoc = nsRendered.range(of: "Architecture").location
        try #require(headingLoc != NSNotFound)
        let headingFont = try #require(rendered.attribute(.font, at: headingLoc, effectiveRange: nil) as? NSFont)
        #expect(headingFont.pointSize > 18)

        // Inline code gets monospace + .codeSpan pill attribute; safe link gets .link
        let codeLoc = nsRendered.range(of: "inline()").location
        try #require(codeLoc != NSNotFound)
        #expect(rendered.attribute(.codeSpan, at: codeLoc, effectiveRange: nil) != nil)

        let linkLoc = nsRendered.range(of: "Docs").location
        try #require(linkLoc != NSNotFound)
        #expect(
            (rendered.attribute(.link, at: linkLoc, effectiveRange: nil) as? URL)?.absoluteString
                == "https://example.org/docs")

        // Fenced code block gets .codeBlock fill and syntax highlighting colors
        let kwLoc = nsRendered.range(of: "let").location
        let strLoc = nsRendered.range(of: "\"Slatrix\"").location
        try #require(kwLoc != NSNotFound && strLoc != NSNotFound)
        #expect(rendered.attribute(.codeBlock, at: kwLoc, effectiveRange: nil) != nil)
        let kwColor = rendered.attribute(.foregroundColor, at: kwLoc, effectiveRange: nil) as? NSColor
        let strColor = rendered.attribute(.foregroundColor, at: strLoc, effectiveRange: nil) as? NSColor
        #expect(kwColor != nil && strColor != nil && kwColor != strColor)

        // Blockquote carries .quoteBar; task item keeps checkbox
        let quoteLoc = nsRendered.range(of: "Important quote").location
        try #require(quoteLoc != NSNotFound)
        #expect(rendered.attribute(.quoteBar, at: quoteLoc, effectiveRange: nil) != nil)
        #expect(rendered.string.contains("☑ Done"))

        // GFM table renders with native NSTextTable, column alignment, and clear body cell background so pills show
        let rightCellLoc = nsRendered.range(of: "right").location
        try #require(rightCellLoc != NSNotFound)
        let rightStyle = try #require(
            rendered.attribute(.paragraphStyle, at: rightCellLoc, effectiveRange: nil) as? NSParagraphStyle)
        let rightBlock = try #require(rightStyle.textBlocks.first as? NSTextTableBlock)
        #expect(rightStyle.alignment == .right)
        #expect(rightBlock.backgroundColor == nil)

        // Raw mode preserves the exact Markdown source verbatim without rich links/tables
        let raw = DocumentPreviewRenderer.attributed(for: preview, mode: .raw, fontSize: 14, colors: colors)
        #expect(raw.string == preview.rawText)
        let rawLinkLoc = (raw.string as NSString).range(of: "https://example.org/docs").location
        #expect(raw.attribute(.link, at: rawLinkLoc, effectiveRange: nil) == nil)

        // Code files preserve verbatim text with syntax highlighting
        let swiftFile = try #require(
            TextFilePreview.decode(Data("let value = 42\n".utf8), kind: .code(language: "swift")))
        let codeRendered = DocumentPreviewRenderer.attributed(
            for: swiftFile, mode: .preview, fontSize: 14, colors: colors)
        #expect(codeRendered.string == "let value = 42\n")
        let codeKw = codeRendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let codeNum = codeRendered.attribute(.foregroundColor, at: 12, effectiveRange: nil) as? NSColor
        #expect(codeKw != nil && codeNum != nil && codeKw != codeNum)
    }
}
