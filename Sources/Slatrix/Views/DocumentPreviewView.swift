import AppKit
import SwiftUI

enum DocumentPreviewMode: Hashable {
    case preview
    case raw
}

extension NSAttributedString.Key {
    /// A horizontal divider line for Markdown thematic breaks, drawn by `DocumentLayoutManager`.
    static let documentRule = NSAttributedString.Key("SlatrixDocumentRule")
}

/// Extends `PillLayoutManager` with horizontal rules so Markdown previews reuse the timeline's code pills,
/// code blocks, and quote bars inside one continuously selectable `NSTextView`.
final class DocumentLayoutManager: PillLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawDocumentRules(forGlyphRange: glyphsToShow, at: origin)
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    private func drawDocumentRules(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(.documentRule, in: characters) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
                let y = floor(origin.y + fragment.midY) + 0.5
                let rect = NSRect(x: origin.x + fragment.minX, y: y, width: fragment.width, height: 1)
                color.setFill()
                rect.fill()
            }
        }
    }
}

/// Builds a continuously selectable `NSAttributedString` for Markdown, code, and plain-text file previews.
enum DocumentPreviewRenderer {
    static func attributed(
        for document: TextFilePreview, mode: DocumentPreviewMode, fontSize: CGFloat, colors: AppColors
    ) -> NSAttributedString {
        if case .markdown = document.kind, mode == .preview, let markdown = document.markdown {
            return renderMarkdown(markdown, fontSize: fontSize, colors: colors)
        }
        return renderSource(
            document.rawText, kind: document.kind, rawMarkdown: mode == .raw, fontSize: fontSize, colors: colors)
    }

    private static func renderSource(
        _ text: String, kind: TextFilePreviewKind, rawMarkdown: Bool, fontSize: CGFloat, colors: AppColors
    ) -> NSAttributedString {
        let monoFont = NSFont.monospacedSystemFont(ofSize: max(10, fontSize * 0.92), weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = fontSize * 0.3
        let spaceWidth = ("    " as NSString).size(withAttributes: [.font: monoFont]).width
        if spaceWidth > 0 { style.defaultTabInterval = ceil(spaceWidth) }
        if !rawMarkdown, case .code(let language) = kind {
            return CodeSyntaxHighlighter.nsAttributed(
                text, language: language, colors: colors, font: monoFont, baseAttributes: [.paragraphStyle: style])
        }
        return NSAttributedString(
            string: text,
            attributes: [.font: monoFont, .foregroundColor: colors.nsTextBody, .paragraphStyle: style])
    }

    private static func renderMarkdown(
        _ markdown: MarkdownDocument, fontSize: CGFloat, colors: AppColors
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let lineSpacing = MessageBlocks.readingLineSpacing(fontSize)
        var hasCodeBlock = false

        for (index, block) in markdown.blocks.enumerated() {
            let isFirst = index == 0
            let isLast = index == markdown.blocks.count - 1
            let previousWasCode: Bool =
                if index > 0, case .codeBlock = markdown.blocks[index - 1] { true } else { false }

            switch block {
            case .heading(let level, let spans):
                let size = headingSize(level: level, base: fontSize)
                let weight: NSFont.Weight = level <= 2 ? .bold : .semibold
                let style = NSMutableParagraphStyle()
                style.lineSpacing = size * 0.18
                style.paragraphSpacingBefore = isFirst ? 0 : fontSize * (level <= 2 ? 1.15 : 0.85)
                style.paragraphSpacing = fontSize * (level <= 2 ? 0.55 : 0.35)
                let headingColor = level == 6 ? colors.nsTextSecondary : colors.nsTextPrimary
                let headingText = renderSpans(
                    spans, baseSize: size, baseWeight: weight, baseColor: headingColor, colors: colors,
                    paragraphStyle: style, kern: -size * 0.02)
                result.append(headingText)
                if !isLast {
                    result.append(
                        NSAttributedString(
                            string: "\n",
                            attributes: [
                                .font: NSFont.systemFont(ofSize: size, weight: weight), .paragraphStyle: style,
                            ]))
                }

            case .paragraph(let spans, let quoteDepth, let listDepth, let listMarker):
                let cappedQuote = min(quoteDepth, 6)
                let cappedList = min(listDepth, 6)
                let isQuoted = cappedQuote > 0
                let baseColor: NSColor =
                    isQuoted
                    ? (colors.nsTextBody.blended(withFraction: 0.45, of: colors.nsTextSecondary)
                        ?? colors.nsTextSecondary)
                    : colors.nsTextBody
                let bodyFont = NSFont.systemFont(ofSize: fontSize)
                var markerAttributed: NSMutableAttributedString?
                var markerWidth: CGFloat = 0
                if let marker = listMarker {
                    var markerAttrs: [NSAttributedString.Key: Any] = [
                        .font: marker.first?.isNumber == true
                            ? NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular) : bodyFont,
                        .foregroundColor: markerColor(marker, base: baseColor, colors: colors),
                    ]
                    if isQuoted { markerAttrs[.quoteBar] = colors.nsTextSecondary.withAlphaComponent(0.32) }
                    let built = MessageBlocks.marker(marker, attributes: markerAttrs)
                    markerWidth = built.size().width
                    markerAttributed = built
                }

                let style = paragraphStyle(
                    quoteDepth: cappedQuote, listDepth: cappedList, code: false, markerWidth: markerWidth,
                    fontSize: fontSize, lineSpacing: lineSpacing)
                if let markerAttributed {
                    markerAttributed.addAttribute(
                        .paragraphStyle, value: style, range: NSRange(location: 0, length: markerAttributed.length))
                    result.append(markerAttributed)
                }
                let quoteBar = isQuoted ? colors.nsTextSecondary.withAlphaComponent(0.32) : nil
                let bodyText = renderSpans(
                    spans, baseSize: fontSize, baseWeight: .regular, baseColor: baseColor, colors: colors,
                    paragraphStyle: style, quoteBar: quoteBar)
                result.append(bodyText)
                if !isLast {
                    var breakAttrs: [NSAttributedString.Key: Any] = [.font: bodyFont, .paragraphStyle: style]
                    if let quoteBar { breakAttrs[.quoteBar] = quoteBar }
                    result.append(NSAttributedString(string: "\n", attributes: breakAttrs))
                }

            case .codeBlock(let language, let code, let quoteDepth, let listDepth):
                // Keep back-to-back code blocks visually separated so `PillLayoutManager` draws distinct cards.
                if previousWasCode {
                    let gap = NSMutableParagraphStyle()
                    gap.minimumLineHeight = fontSize * 0.4
                    gap.maximumLineHeight = fontSize * 0.4
                    result.append(
                        NSAttributedString(
                            string: "\n",
                            attributes: [.font: NSFont.systemFont(ofSize: fontSize * 0.4), .paragraphStyle: gap]))
                }
                hasCodeBlock = true
                let cappedQuote = min(quoteDepth, 6)
                let cappedList = min(listDepth, 6)
                let monoFont = NSFont.monospacedSystemFont(ofSize: max(10, fontSize * 0.89), weight: .regular)
                let style = paragraphStyle(
                    quoteDepth: cappedQuote, listDepth: cappedList, code: true, markerWidth: 0, fontSize: fontSize,
                    lineSpacing: fontSize * 0.28)
                var baseAttrs: [NSAttributedString.Key: Any] = [
                    .paragraphStyle: style,
                    .codeBlock: colors.nsTextBody.withAlphaComponent(colors.dark ? 0.06 : 0.04),
                ]
                if cappedQuote > 0 { baseAttrs[.quoteBar] = colors.nsTextSecondary.withAlphaComponent(0.32) }
                let highlighted = CodeSyntaxHighlighter.nsAttributed(
                    code.isEmpty ? " " : code, language: language, colors: colors, font: monoFont,
                    baseAttributes: baseAttrs)
                result.append(highlighted)
                if !isLast {
                    result.append(
                        NSAttributedString(string: "\n", attributes: baseAttrs.merging([.font: monoFont]) { $1 }))
                }

            case .thematicBreak:
                let ruleStyle = NSMutableParagraphStyle()
                ruleStyle.paragraphSpacingBefore = fontSize * 0.55
                ruleStyle.paragraphSpacing = fontSize * 0.55
                let ruleAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize * 0.65),
                    .foregroundColor: NSColor.clear,
                    .documentRule: NSColor(colors.border),
                    .paragraphStyle: ruleStyle,
                ]
                result.append(NSAttributedString(string: isLast ? " " : " \n", attributes: ruleAttrs))

            case .table(let alignments, let rows):
                result.append(renderTable(alignments: alignments, rows: rows, fontSize: fontSize, colors: colors))
                if !isLast {
                    let afterTable = NSMutableParagraphStyle()
                    afterTable.minimumLineHeight = fontSize * 0.45
                    afterTable.maximumLineHeight = fontSize * 0.45
                    result.append(
                        NSAttributedString(
                            string: "\n",
                            attributes: [
                                .font: NSFont.systemFont(ofSize: fontSize * 0.45), .paragraphStyle: afterTable,
                            ]
                        ))
                }
            }
        }

        if hasCodeBlock {
            MessageBlocks.padCodeBlocks(result, in: NSRange(location: 0, length: result.length), fontSize: fontSize)
        }
        return result
    }

    private static func renderTable(
        alignments: [MarkdownDocument.TableAlignment], rows: [MarkdownDocument.TableRow],
        fontSize: CGFloat, colors: AppColors
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let table = NSTextTable()
        table.numberOfColumns = max(1, alignments.count)
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.layoutAlgorithm = .automaticLayoutAlgorithm

        let borderColor = NSColor(colors.border)
        let headerFill = NSColor(colors.rowHover)
        let bodyFill = NSColor(colors.canvas)
        let vPad = fontSize * 0.45
        let hPad = fontSize * 0.7

        for (rowIndex, row) in rows.enumerated() {
            let weight: NSFont.Weight = row.isHeader ? .semibold : .regular
            let textColor = row.isHeader ? colors.nsTextPrimary : colors.nsTextBody
            let cellFill = row.isHeader ? headerFill : bodyFill

            for colIndex in 0..<table.numberOfColumns {
                let block = NSTextTableBlock(
                    table: table, startingRow: rowIndex, rowSpan: 1, startingColumn: colIndex, columnSpan: 1)
                block.setBorderColor(borderColor)
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setWidth(vPad, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(vPad, type: .absoluteValueType, for: .padding, edge: .maxY)
                block.setWidth(hPad, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(hPad, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.backgroundColor = cellFill

                let style = NSMutableParagraphStyle()
                style.textBlocks = [block]
                style.lineSpacing = fontSize * 0.2
                let alignment = colIndex < alignments.count ? alignments[colIndex] : .left
                style.alignment =
                    switch alignment {
                    case .left: .left
                    case .center: .center
                    case .right: .right
                    }

                let cellSpans = colIndex < row.cells.count ? row.cells[colIndex] : []
                if !cellSpans.isEmpty {
                    output.append(
                        renderSpans(
                            cellSpans, baseSize: fontSize, baseWeight: weight, baseColor: textColor, colors: colors,
                            paragraphStyle: style))
                }
                output.append(
                    NSAttributedString(
                        string: "\n",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: fontSize, weight: weight), .paragraphStyle: style,
                        ]
                    ))
            }
        }
        return output
    }

    private static func renderSpans(
        _ spans: [MarkdownDocument.Span], baseSize: CGFloat, baseWeight: NSFont.Weight, baseColor: NSColor,
        colors: AppColors, paragraphStyle: NSParagraphStyle, kern: CGFloat? = nil, quoteBar: NSColor? = nil
    ) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for span in spans {
            let isBold = span.style.contains(.bold) || baseWeight == .bold || baseWeight == .semibold
            let isItalic = span.style.contains(.italic)
            let isCode = span.style.contains(.code)
            let size = isCode ? max(10, baseSize * 0.89) : baseSize
            let weight: NSFont.Weight = span.style.contains(.bold) ? .bold : baseWeight
            var font =
                isCode
                ? NSFont.monospacedSystemFont(ofSize: size, weight: isBold && !isItalic ? .semibold : .regular)
                : NSFont.systemFont(ofSize: size, weight: isItalic ? .regular : weight)
            if isItalic {
                var traits = font.fontDescriptor.symbolicTraits
                if isBold { traits.insert(.bold) }
                traits.insert(.italic)
                font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: size) ?? font
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle,
            ]
            if let kern, !isCode { attrs[.kern] = kern }
            if let quoteBar { attrs[.quoteBar] = quoteBar }
            if span.style.contains(.strike) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if isCode { attrs[.codeSpan] = colors.nsTextBody.withAlphaComponent(colors.dark ? 0.08 : 0.055) }
            if let link = span.link.flatMap({ MessageBodyRenderer.safeLink($0.absoluteString) }) {
                attrs[.link] = link
                attrs[.foregroundColor] = colors.nsAccent
            }
            output.append(NSAttributedString(string: span.text, attributes: attrs))
        }
        return output
    }

    private static func headingSize(level: Int, base: CGFloat) -> CGFloat {
        switch level {
        case 1: base * 1.75
        case 2: base * 1.4
        case 3: base * 1.18
        case 4, 5: base * 1.05
        default: base
        }
    }

    private static func markerColor(_ marker: String, base: NSColor, colors: AppColors) -> NSColor {
        if marker.hasPrefix("☑") { return colors.nsAccent }
        if marker.hasPrefix("☐") || marker.first?.isNumber == true { return colors.nsTextSecondary }
        return base
    }

    private static func paragraphStyle(
        quoteDepth: Int, listDepth: Int, code: Bool, markerWidth: CGFloat, fontSize: CGFloat, lineSpacing: CGFloat
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        if !code {
            style.paragraphSpacing = fontSize * (listDepth > 0 ? 0.35 : 0.65)
            style.lineBreakStrategy = .pushOut
        }
        let quoteIndent = CGFloat(quoteDepth) * MessageBlocks.quoteIndent(fontSize)
        let listIndent = CGFloat(listDepth) * MessageBlocks.listIndent(fontSize)
        let codePad = code ? MessageBlocks.codePadding(fontSize) : 0
        let indent = quoteIndent + listIndent + codePad
        style.firstLineHeadIndent = indent - min(markerWidth, MessageBlocks.listIndent(fontSize))
        style.headIndent = max(indent, style.firstLineHeadIndent + markerWidth)
        if code { style.tailIndent = -codePad }
        return style
    }
}

/// Interactive, selectable reading sheet for Markdown, code, and plain-text attachments inside `MediaViewer`.
struct DocumentPreviewSheet: View {
    private static let markdownMaxWidth: CGFloat = 820
    private static let sourceMaxWidth: CGFloat = 1_040

    let document: TextFilePreview
    let documentID: String
    @Binding var mode: DocumentPreviewMode
    @Binding var zoomScale: CGFloat
    let onStep: (Int) -> Void
    let onClose: () -> Void
    let onCopyText: (String, Bool) -> Void

    @Environment(\.metrics) private var m
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var findTrigger = 0
    @State private var copied = false
    @State private var copyGeneration = 0
    @State private var hoveringCopy = false
    @State private var hoveringFind = false

    private var maxWidth: CGFloat {
        let base = (document.kind == .markdown && mode == .preview) ? Self.markdownMaxWidth : Self.sourceMaxWidth
        return m(base)
    }

    private var lineCountLabel: String {
        let lineCount =
            document.rawText.isEmpty
            ? 0 : document.rawText.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(document.kind.displayLabel) · \(lineCount) \(lineCount == 1 ? "line" : "lines")"
    }

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m.radiusLarge)
        VStack(spacing: 0) {
            toolbar(colors: colors)
            Rectangle().fill(colors.border).frame(height: 1)
            DocumentTextCanvas(
                document: document, documentID: documentID, mode: mode,
                fontSize: m.size(.reading) * zoomScale, colors: colors,
                horizontalInset: m.sp32, verticalInset: m.sp24,
                findTrigger: findTrigger,
                onAdjustZoom: adjustZoom,
                onStep: onStep,
                onClose: onClose,
                onCopyAll: {
                    onCopyText(document.rawText, true)
                },
                onOpenURL: { openURL($0) }
            )
        }
        .background(colors.canvas, in: shape)
        .overlay(shape.strokeBorder(colors.border, lineWidth: 1))
        .clipShape(shape)
        .frame(maxWidth: maxWidth, maxHeight: .infinity)
        .onChange(of: documentID) {
            copied = false
        }
        .task(id: copyGeneration) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1300))
            if !Task.isCancelled { copied = false }
        }
    }

    private func toolbar(colors: AppColors) -> some View {
        HStack(spacing: m.sp12) {
            if document.kind == .markdown {
                TabBar(
                    tabs: [
                        .init(value: DocumentPreviewMode.preview, title: "Preview"),
                        .init(value: DocumentPreviewMode.raw, title: "Raw"),
                    ],
                    selection: $mode
                )
            } else {
                Text(lineCountLabel)
                    .font(m.font(.caption, .medium))
                    .foregroundStyle(colors.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                findTrigger += 1
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(m.font(.body))
                    .foregroundStyle(hoveringFind ? colors.textPrimary : colors.textSecondary)
                    .frame(width: m.iconButton, height: m.iconButton)
                    .background(hoveringFind ? colors.hover : .clear, in: RoundedRectangle(cornerRadius: m.radius))
            }
            .buttonStyle(.row)
            .onHover { hoveringFind = $0 }
            .help("Find in file (⌘F)")
            .accessibilityLabel("Find in file")

            let copyShape = RoundedRectangle(cornerRadius: m.radius)
            Button {
                onCopyText(document.rawText, false)
                copied = true
                copyGeneration += 1
            } label: {
                ZStack(alignment: .trailing) {
                    copyLabel(symbol: "doc.on.doc", title: "Copy", semibold: false)
                        .foregroundStyle(hoveringCopy ? colors.textPrimary : colors.textSecondary)
                        .opacity(copied ? 0 : 1)
                    copyLabel(symbol: "checkmark", title: "Copied", semibold: true)
                        .foregroundStyle(colors.success)
                        .opacity(copied ? 1 : 0)
                }
                .padding(.horizontal, m.sp8).padding(.vertical, m.sp4)
                .background(hoveringCopy ? colors.hover : .clear, in: copyShape)
                .overlay(copyShape.strokeBorder(hoveringCopy ? colors.border : .clear, lineWidth: 1))
            }
            .buttonStyle(.row)
            .disabled(document.rawText.isEmpty)
            .opacity(document.rawText.isEmpty ? 0.4 : 1)
            .onHover { hoveringCopy = $0 }
            .animation(Motion.overlay, value: copied)
            .animation(Motion.overlay, value: hoveringCopy)
            .help("Copy text")
            .accessibilityLabel(copied ? "Copied text" : "Copy text")
        }
        .padding(.horizontal, m.sp20)
        .frame(height: m.tabBar)
        .background(colors.rowHover)
    }

    private func copyLabel(symbol: String, title: String, semibold: Bool) -> some View {
        HStack(spacing: m.sp4) {
            Image(systemName: symbol).font(m.font(.caption, semibold ? .semibold : .regular))
            Text(title).font(m.font(.caption, .medium)).lineLimit(1).fixedSize()
        }
    }

    private func adjustZoom(_ delta: DocumentZoomAction) {
        switch delta {
        case .in: zoomScale = min(2.0, zoomScale + 0.125)
        case .out: zoomScale = max(0.75, zoomScale - 0.125)
        case .reset: zoomScale = 1.0
        }
    }
}

enum DocumentZoomAction {
    case `in`, out, reset
}

/// Routes viewer-scoped keyboard shortcuts (⌘F, ⌘G, ⌘+/⌘−/⌘0, and Find-bar Esc) when a document preview is open.
@MainActor enum DocumentPreviewKeyRouter {
    private static weak var activeTextView: DocumentPreviewTextView?

    static func register(_ textView: DocumentPreviewTextView) {
        activeTextView = textView
    }

    static func unregister(_ textView: DocumentPreviewTextView) {
        if activeTextView === textView { activeTextView = nil }
    }

    static func handle(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard let window, let textView = activeTextView, textView.window === window else { return false }
        return textView.handleViewerKey(event)
    }

    static func ownsResponder(in window: NSWindow) -> Bool {
        guard let textView = activeTextView, textView.window === window else { return false }
        if window.firstResponder === textView { return true }
        guard let responderView = window.firstResponder as? NSView else { return false }
        return responderView.isDescendant(of: textView.enclosingScrollView ?? textView)
    }
}

private struct DocumentTextCanvas: NSViewRepresentable {
    let document: TextFilePreview
    let documentID: String
    let mode: DocumentPreviewMode
    let fontSize: CGFloat
    let colors: AppColors
    let horizontalInset: CGFloat
    let verticalInset: CGFloat
    let findTrigger: Int
    let onAdjustZoom: (DocumentZoomAction) -> Void
    let onStep: (Int) -> Void
    let onClose: () -> Void
    let onCopyAll: () -> Void
    let onOpenURL: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOpenURL: onOpenURL) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = true
        scroll.findBarPosition = .aboveContent

        let storage = NSTextStorage()
        let layout = DocumentLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)

        let textView = DocumentPreviewTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Document preview")

        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? DocumentPreviewTextView else { return }
        context.coordinator.onOpenURL = onOpenURL
        textView.rawText = document.rawText
        textView.onAdjustZoom = onAdjustZoom
        textView.onStep = onStep
        textView.onClose = onClose
        textView.onCopyAll = onCopyAll

        let bg = NSColor(colors.canvas)
        scroll.backgroundColor = bg
        scroll.appearance = NSAppearance(named: colors.dark ? .darkAqua : .aqua)
        textView.backgroundColor = bg
        textView.linkTextAttributes = [.foregroundColor: colors.nsAccent, .cursor: NSCursor.pointingHand]
        textView.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)

        let styleKey = Coordinator.RenderKey(
            documentID: documentID, rawText: document.rawText, mode: mode, fontSize: fontSize,
            dark: colors.dark, theme: colors.theme, highContrast: colors.highContrast, accent: colors.nsAccent)
        if context.coordinator.lastRender != styleKey {
            let documentChanged = context.coordinator.lastRender?.documentID != documentID
            let modeChanged = context.coordinator.lastRender?.mode != mode
            let attributed = DocumentPreviewRenderer.attributed(
                for: document, mode: mode, fontSize: fontSize, colors: colors)
            textView.textStorage?.setAttributedString(attributed)
            if documentChanged || modeChanged {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            context.coordinator.lastRender = styleKey
        }

        if context.coordinator.lastFindTrigger != findTrigger {
            context.coordinator.lastFindTrigger = findTrigger
            if findTrigger > 0 {
                textView.showFindBar()
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let textView = scroll.documentView as? DocumentPreviewTextView {
            DocumentPreviewKeyRouter.unregister(textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        struct RenderKey: Equatable {
            var documentID: String
            var rawText: String
            var mode: DocumentPreviewMode
            var fontSize: CGFloat
            var dark: Bool
            var theme: ColorTheme
            var highContrast: Bool
            var accent: NSColor
        }
        var lastRender: RenderKey?
        var lastFindTrigger = 0
        var onOpenURL: (URL) -> Void

        init(onOpenURL: @escaping (URL) -> Void) { self.onOpenURL = onOpenURL }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let source = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
            if let url = MessageBodyRenderer.safeLink(source) { onOpenURL(url) }
            return true
        }
    }
}

final class DocumentPreviewTextView: NSTextView {
    var rawText = ""
    var onAdjustZoom: (DocumentZoomAction) -> Void = { _ in }
    var onStep: (Int) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onCopyAll: () -> Void = {}

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DocumentPreviewKeyRouter.register(self)
            window?.makeFirstResponder(self)
        } else {
            DocumentPreviewKeyRouter.unregister(self)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            DocumentPreviewKeyRouter.unregister(self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func showFindBar() {
        window?.makeFirstResponder(self)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performFindPanelAction(item)
    }

    func hideFindBar() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.hideFindInterface.rawValue
        performFindPanelAction(item)
        window?.makeFirstResponder(self)
    }

    private func stepFind(forward: Bool) {
        let item = NSMenuItem()
        item.tag = (forward ? NSTextFinder.Action.nextMatch : .previousMatch).rawValue
        performFindPanelAction(item)
    }

    /// Handles viewer-scoped shortcuts even while focus sits on the sheet's toolbar or the Find bar.
    func handleViewerKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let lower = event.charactersIgnoringModifiers?.lowercased()

        // Esc dismisses the Find bar first before letting a second Esc close the media viewer.
        if event.keyCode == 53, modifiers.subtracting(.shift).isEmpty {
            if enclosingScrollView?.isFindBarVisible == true {
                hideFindBar()
                return true
            }
            return false
        }

        if modifiers == .command, lower == "f" {
            showFindBar()
            return true
        }

        if modifiers == .command || modifiers == [.command, .shift], lower == "g",
            enclosingScrollView?.isFindBarVisible == true
        {
            stepFind(forward: !modifiers.contains(.shift))
            return true
        }

        if modifiers.subtracting(.shift) == .command {
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                onAdjustZoom(.in)
                return true
            case "-":
                onAdjustZoom(.out)
                return true
            case "0":
                onAdjustZoom(.reset)
                return true
            default: break
            }
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        if handleViewerKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleViewerKey(event) { return }
        if event.keyCode == 53 {
            onClose()
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.isEmpty, selectedRange().length == 0 {
            if event.keyCode == 123 {
                onStep(-1)
                return
            }
            if event.keyCode == 124 {
                onStep(1)
                return
            }
        }
        super.keyDown(with: event)
    }

    override func copy(_ sender: Any?) {
        if selectedRange().length > 0 {
            super.copy(sender)
            return
        }
        guard !rawText.isEmpty else { return }
        onCopyAll()
    }
}
