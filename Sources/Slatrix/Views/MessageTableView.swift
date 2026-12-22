import AppKit
import SwiftUI

/// A table in a message: as wide as its content and no wider than the message. Its columns wrap to fit, and once that
/// isn't enough it scrolls sideways in itself.
struct MessageTableView: View {
    /// Every run of its cells.
    let runs: [MessageBodyRun]
    var mentions: MentionPalette? = nil
    var menuCommands: () -> [MessageMenuCommand] = { [] }
    var onOpenURL: (URL) -> Void = { _ in }
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m(10))
        MessageTableText(
            runs: runs,
            look: TableLook(
                zoom: m.zoom, text: colors.nsTextBody, header: colors.nsTextSecondary, link: colors.nsAccent,
                line: NSColor(colors.border), headerFill: NSColor(colors.sunken.opacity(0.45)),
                edge: NSColor(colors.scrim.opacity(colors.dark ? 1 : 0.3)), mentions: mentions),
            menuCommands: menuCommands, onOpenURL: onOpenURL
        )
        .background(colors.rowHover, in: shape)
        .overlay(shape.strokeBorder(colors.border, lineWidth: 1).allowsHitTesting(false))
        .surfaceSheen(cornerRadius: m(10))
        .clipShape(shape)
    }
}

struct TableLook: Equatable {
    var zoom: CGFloat
    var text: NSColor
    var header: NSColor
    var link: NSColor
    var line: NSColor
    var headerFill: NSColor
    /// Shades the side where more of the table is.
    var edge: NSColor
    var mentions: MentionPalette?
}

/// How wide a table's columns are. Whole points, so its lines are sharp and a table that fits never scrolls by a
/// rounding error.
struct TableColumns {
    /// As wide as each would like.
    var wide: [CGFloat]
    /// As narrow as each can be with its words, and numbers, whole.
    var narrow: [CGFloat]
    /// The columns of numbers.
    var numeric: [Bool]
    /// A longer word breaks if that makes the table fit. A number never does.
    var longestWord: CGFloat

    func widths(room: CGFloat) -> [CGFloat] {
        guard wide.reduce(0, +) > room else { return wide }
        let broken = narrow.indices.map { numeric[$0] ? narrow[$0] : min(narrow[$0], longestWord) }
        for least in [narrow, broken] where least.reduce(0, +) <= room {
            // The widest give way first.
            func upTo(_ limit: Int) -> [CGFloat] {
                wide.indices.map { min(wide[$0], max(least[$0], CGFloat(limit))) }
            }
            var low = 0
            var high = Int(wide.max() ?? 0)
            while low < high {
                let middle = (low + high + 1) / 2
                if upTo(middle).reduce(0, +) <= room { low = middle } else { high = middle - 1 }
            }
            return upTo(low)
        }
        return wide
    }
}

/// A table's cells as one text, so a selection runs across them, each in its block of an `NSTextTable`.
@MainActor final class TableText {
    let table: MessageTable
    let text = NSMutableAttributedString()
    /// By row, the header's first.
    private(set) var blocks: [[NSTextTableBlock]] = []
    private(set) var cells: [[NSRange]] = []
    let look: TableLook
    private let sidePadding: CGFloat
    private var wide: [CGFloat]
    private var narrow: [CGFloat]?
    private var sizes: [CGFloat: CGSize] = [:]
    private(set) var widths: [CGFloat] = []

    init(_ table: MessageTable, look: TableLook) {
        self.table = table
        self.look = look
        let m = Metrics(zoom: look.zoom)
        sidePadding = m.sp12.rounded()
        // A line of prose is this long at most, and so is a cell's.
        let longestLine = m(320).rounded()
        let lineSpacing = m.sp2.rounded()
        let columns = table.numeric.count
        wide = Array(repeating: 0, count: columns)
        let grid = NSTextTable()
        grid.numberOfColumns = columns
        grid.layoutAlgorithm = .fixedLayoutAlgorithm
        for (row, line) in ((table.header.map { [$0] } ?? []) + table.rows).enumerated() {
            let isHeader = row == 0 && table.header != nil
            var rowBlocks: [NSTextTableBlock] = []
            var ranges: [NSRange] = []
            for (column, runs) in line.enumerated() {
                let size = m.size(isHeader ? .caption : .body)
                let cell = NSMutableAttributedString(
                    attributedString: NativeSelectableMessageText.attributed(
                        runs, fontSize: size, textColor: isHeader ? look.header : look.text, linkColor: look.link,
                        mentions: look.mentions))
                if isHeader { Self.restyle(cell, Self.semibold) }
                if table.numeric[column] { Self.restyle(cell, Self.tabular) }
                // Longer than this is surely wider than the longest line, and measuring it takes as long as it is.
                let width = cell.length > 1_000 ? longestLine : min(longestLine, ceil(cell.size().width) + 1)
                wide[column] = max(wide[column], width + 2 * sidePadding)

                let block = NSTextTableBlock(
                    table: grid, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
                block.verticalAlignment = .topAlignment
                for edge in [NSRectEdge.minX, .maxX] {
                    block.setWidth(sidePadding, type: .absoluteValueType, for: .padding, edge: edge)
                }
                block.setWidth(m(6).rounded(), type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(m(5).rounded(), type: .absoluteValueType, for: .padding, edge: .maxY)
                if row > 0 {
                    block.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
                    block.setBorderColor(look.line, for: .minY)
                }
                if isHeader { block.backgroundColor = look.headerFill }
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                paragraph.lineSpacing = lineSpacing
                // Code is set smaller, and stands on its neighbors' line.
                paragraph.minimumLineHeight = m.lineHeight(isHeader ? .caption : .body).rounded()
                paragraph.alignment = table.numeric[column] ? .right : .natural
                var end: [NSAttributedString.Key: Any] = [.font: m.nsFont(isHeader ? .caption : .body)]
                if column < columns - 1 { end[.cellEnd] = true }
                cell.append(NSAttributedString(string: "\n", attributes: end))
                cell.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: cell.length))
                ranges.append(NSRange(location: text.length, length: cell.length))
                rowBlocks.append(block)
                text.append(cell)
            }
            blocks.append(rowBlocks)
            cells.append(ranges)
        }
    }

    private static func restyle(_ cell: NSMutableAttributedString, _ change: (NSFont) -> NSFont) {
        cell.enumerateAttribute(.font, in: NSRange(location: 0, length: cell.length)) { font, range, _ in
            if let font = font as? NSFont { cell.addAttribute(.font, value: change(font), range: range) }
        }
    }

    private static func semibold(_ font: NSFont) -> NSFont {
        let traits = font.fontDescriptor.symbolicTraits
        return traits.contains(.italic) || traits.contains(.monoSpace)
            ? font : .systemFont(ofSize: font.pointSize, weight: .semibold)
    }

    /// Figures all as wide, so digits stand under digits.
    private static func tabular(_ font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                ]
            ]
        ])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    private func widths(room: CGFloat) -> [CGFloat] {
        guard wide.reduce(0, +) > room else { return wide }
        let least = narrow ?? wide.indices.map { table.numeric[$0] ? wide[$0] : min(wide[$0], longestWord(in: $0)) }
        narrow = least
        return TableColumns(
            wide: wide, narrow: least, numeric: table.numeric, longestWord: Metrics(zoom: look.zoom)(120).rounded()
        )
        .widths(room: room)
    }

    /// The widest of a column's words, going by its few longest and how each starts: measuring them all would take as
    /// long as the text is.
    private func longestWord(in column: Int) -> CGFloat {
        let string = text.string as NSString
        var words: [NSRange] = []
        for row in cells {
            let cell = row[column]
            var start = cell.location
            for index in cell.location..<NSMaxRange(cell) {
                guard [0x20, 0x09, 0x0A, 0x2028].contains(string.character(at: index)),
                    text.attribute(.mentionPill, at: index, effectiveRange: nil) == nil
                else { continue }
                if index > start { words.append(NSRange(location: start, length: index - start)) }
                start = index + 1
            }
        }
        return words.sorted { $0.length > $1.length }.prefix(8).map { word in
            let start = NSRange(location: word.location, length: min(word.length, 64))
            let letters = NSMutableAttributedString(attributedString: text.attributedSubstring(from: start))
            letters.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: letters.length))
            return ceil(letters.size().width) + 1 + 2 * sidePadding
        }.max() ?? 0
    }

    /// Lays the table out in `room`, and says how large it is.
    func fit(room: CGFloat, in view: NSTextView) -> CGSize {
        let next = widths(room: room)
        if next != widths {
            widths = next
            for row in blocks {
                for (column, block) in row.enumerated() {
                    block.setContentWidth(next[column] - 2 * sidePadding, type: .absoluteValueType)
                }
            }
            view.textContainer?.containerSize = NSSize(
                width: next.reduce(0, +), height: CGFloat.greatestFiniteMagnitude)
            view.layoutManager?.invalidateLayout(
                forCharacterRange: NSRange(location: 0, length: text.length), actualCharacterRange: nil)
            view.needsDisplay = true
        }
        let width = next.reduce(0, +)
        if let size = sizes[width] { return size }
        let size = CGSize(width: width, height: ceil(rect(ofRow: blocks.count - 1, in: view).maxY))
        sizes[width] = size
        return size
    }

    func rect(ofRow row: Int, in view: NSTextView) -> NSRect {
        guard let layout = view.layoutManager, let container = view.textContainer else { return .zero }
        layout.ensureLayout(for: container)
        return zip(blocks[row], cells[row]).reduce(.null) { rect, cell in
            let glyphs = layout.glyphRange(forCharacterRange: cell.1, actualCharacterRange: nil)
            return rect.union(layout.boundsRect(for: cell.0, glyphRange: glyphs))
        }
    }

    /// A row as VoiceOver reads it, each cell after the name of its column.
    func spoken(row: Int) -> String {
        let string = text.string as NSString
        let said = { (row: Int, column: Int) in
            string.substring(with: self.cells[row][column]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cells[row].indices.compactMap { column in
            let value = said(row, column)
            guard !value.isEmpty else { return nil }
            let name = table.header != nil && row > 0 ? said(0, column) : ""
            return name.isEmpty ? value : "\(name): \(value)"
        }.joined(separator: ", ")
    }
}

extension NSAttributedString.Key {
    /// On the line break that ends a cell with another beside it, `true`.
    static let cellEnd = NSAttributedString.Key("SlatrixCellEnd")
}

struct MessageTableText: NSViewRepresentable {
    var runs: [MessageBodyRun]
    var look: TableLook
    var menuCommands: () -> [MessageMenuCommand]
    var onOpenURL: (URL) -> Void

    func makeCoordinator() -> NativeSelectableMessageText.Coordinator { .init(onOpenURL: onOpenURL) }

    func makeNSView(context: Context) -> TableScrollView {
        let view = TableScrollView()
        view.table.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: TableScrollView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        view.table.menuCommands = menuCommands
        view.table.isCovered = context.environment.isCovered
        guard context.coordinator.runs != runs || view.table.content?.look != look else { return }
        context.coordinator.runs = runs
        view.show(TableText(MessageTable(runs), look: look))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TableScrollView, context: Context) -> CGSize? {
        guard let content = nsView.table.content else { return nil }
        let room = floor(proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 10_000)
        // Stacks probe with a zero width.
        guard room >= content.look.zoom * 28 else { return CGSize(width: max(0, room), height: 1) }
        let size = content.fit(room: room, in: nsView.table)
        // A probe leaves the text laid out for its width.
        nsView.needsLayout = true
        return CGSize(width: min(size.width, room), height: size.height)
    }
}

final class TableTextView: MessageTextView {
    fileprivate(set) var content: TableText?

    /// Tabs between the cells of a row.
    override func copyableText(for range: NSRange) -> String {
        guard let storage = textStorage else { return "" }
        let all = NSRange(location: 0, length: storage.length)
        let range = range.length == 0 ? all : NSIntersectionRange(range, all)
        let copied = NSMutableString(string: storage.mutableString.substring(with: range))
        storage.enumerateAttribute(.cellEnd, in: range) { end, place, _ in
            guard end != nil else { return }
            copied.replaceCharacters(
                in: NSRange(location: place.location - range.location, length: place.length),
                // Empty cells' ends touch.
                with: String(repeating: "\t", count: place.length))
        }
        // Nothing follows the last cell.
        let last = NSRange(location: max(0, copied.length - 1), length: min(1, copied.length))
        if ["\t", "\n"].contains(copied.substring(with: last)) { copied.deleteCharacters(in: last) }
        return copied as String
    }

    // Only as that text: as rich text every cell would paste on a line of its own.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return false }
        return pboard.setString(copyableText(for: selectedRange()), forType: .string)
    }

    // VoiceOver reads it row by row.
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        guard let content else { return nil }
        return "Table, \(content.table.numeric.count) columns, \(content.table.rows.count) rows"
    }
    override func accessibilityValue() -> String? { nil }
    override func accessibilityChildren() -> [Any]? {
        guard let content else { return nil }
        return content.cells.indices.flatMap { row -> [NSAccessibilityElement] in
            let rect = content.rect(ofRow: row, in: self)
            var elements = [TableElement(.staticText, content.spoken(row: row), rect, in: self)]
            for cell in content.cells[row] {
                textStorage?.enumerateAttribute(.link, in: cell) { link, range, _ in
                    guard let link, let layout = layoutManager, let container = textContainer else { return }
                    let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    let element = TableElement(
                        .link, (string as NSString).substring(with: range),
                        layout.boundingRect(forGlyphRange: glyphs, in: container), in: self)
                    element.press = { [weak self] in self?.clicked(onLink: link, at: range.location) }
                    elements.append(element)
                }
            }
            return elements
        }
    }
}

private final class TableElement: NSAccessibilityElement {
    private weak var view: NSView?
    private let rect: NSRect
    var press: (() -> Void)?

    init(_ role: NSAccessibility.Role, _ text: String, _ rect: NSRect, in view: NSView) {
        self.view = view
        self.rect = rect
        super.init()
        setAccessibilityRole(role)
        setAccessibilityLabel(text)
        setAccessibilityParent(view)
    }
    override func accessibilityFrame() -> NSRect {
        guard let view, let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(rect, to: nil))
    }
    override func accessibilityPerformPress() -> Bool {
        press?()
        return press != nil
    }
}

/// Scrolls a table sideways, and leaves every other scroll to the timeline.
final class TableScrollView: NSScrollView {
    let table: TableTextView
    private let edges = TableEdges()
    private var sideways = false

    init() {
        table = NativeSelectableMessageText.textView { TableTextView(frame: .zero, textContainer: $0) }
        // Its columns say how wide the text is. Its frame is the last size's, and would wrap the next one while it's measured.
        table.isMeasuring = true
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        automaticallyAdjustsContentInsets = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        // One that takes its own room would change the row's height.
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        documentView = table
        addSubview(edges)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    fileprivate func show(_ content: TableText) {
        let selection = table.selectedRanges
        let same = table.string == content.text.string
        table.content = content
        table.textStorage?.setAttributedString(content.text)
        table.selectedRanges = same ? selection : [NSValue(range: NSRange(location: 0, length: 0))]
        if !same { contentView.scroll(to: .zero) }
        edges.shade = content.look.edge
        edges.width = Metrics(zoom: content.look.zoom).sp12
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let content = table.content, bounds.width > 0 else { return }
        table.setFrameSize(content.fit(room: bounds.width.rounded(), in: table))
        edges.frame = bounds
        shadeEdges()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        shadeEdges()
    }

    private var overflow: CGFloat { table.frame.width - contentView.bounds.width }

    private func shadeEdges() {
        let shown = contentView.bounds.minX
        edges.more = (before: overflow > 0 && shown > 0.5, after: overflow > 0 && shown < overflow - 0.5)
    }

    override func scrollWheel(with event: NSEvent) {
        // A gesture keeps to the way it started, its momentum too. A wheel's clicks have no phase.
        if event.phase == .began || event.phase == .mayBegin || event.phase.isEmpty && event.momentumPhase.isEmpty {
            sideways = overflow > 0 && abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        }
        if sideways { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
}

/// The quiet shade at a side where more of the table is.
private final class TableEdges: NSView {
    var shade = NSColor.clear { didSet { needsDisplay = true } }
    var width: CGFloat = 0
    var more = (before: false, after: false) {
        didSet { if more != oldValue { needsDisplay = true } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let gradient = NSGradient(starting: shade.withAlphaComponent(0), ending: shade)
        if more.after {
            gradient?.draw(in: NSRect(x: bounds.maxX - width, y: 0, width: width, height: bounds.height), angle: 0)
        }
        if more.before { gradient?.draw(in: NSRect(x: 0, y: 0, width: width, height: bounds.height), angle: 180) }
    }
}
