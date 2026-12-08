import Foundation

/// Rendered block structure of a Markdown file, projected from Foundation's CommonMark/GFM parser with all links
/// filtered through `MessageBodyRenderer.safeLink` and remote image references kept text-only.
struct MarkdownDocument: Equatable, Sendable {
    /// Caps expanded table cells so a small Markdown file with a huge table cannot exhaust memory in TextKit.
    static let maxTableColumns = 32
    static let maxTableCells = 2_000

    var blocks: [Block]

    struct Span: Equatable, Sendable {
        var text: String
        var style: MessageTextStyle = []
        var link: URL? = nil
    }

    enum TableAlignment: Equatable, Sendable {
        case left, center, right
    }

    struct TableRow: Equatable, Sendable {
        var isHeader: Bool
        var cells: [[Span]]
    }

    enum Block: Equatable, Sendable {
        case heading(level: Int, spans: [Span], quoteDepth: Int, listDepth: Int, listMarker: String?)
        case paragraph(spans: [Span], quoteDepth: Int, listDepth: Int, listMarker: String?)
        case codeBlock(language: String?, code: String, quoteDepth: Int, listDepth: Int)
        case thematicBreak
        case table(alignments: [TableAlignment], rows: [TableRow])
    }

    /// Parses Markdown into structured blocks; returns nil when expanded tables exceed the rendering cell budget,
    /// allowing the viewer to fall back to selectable raw Markdown text.
    static func parse(_ source: String) -> MarkdownDocument? {
        let normalized =
            source.utf8.contains(0x0D)
            ? source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : source
        guard !normalized.isEmpty else { return MarkdownDocument(blocks: []) }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        let parsed = (try? AttributedString(markdown: normalized, options: options)) ?? AttributedString(normalized)

        var blocks: [Block] = []
        var seenListItemIDs: Set<Int> = []
        var totalTableCells = 0
        let runs = Array(parsed.runs)
        var idx = 0

        while idx < runs.count {
            let intent = runs[idx].presentationIntent
            let components = intent?.components ?? []

            // Group all runs belonging to the same table into one `.table` block.
            if let tableComponent = components.first(where: {
                if case .table = $0.kind { return true }
                return false
            }) {
                let tableID = tableComponent.identity
                var tableEnd = idx + 1
                while tableEnd < runs.count,
                    runs[tableEnd].presentationIntent?.components.contains(where: { $0.identity == tableID }) == true
                {
                    tableEnd += 1
                }
                if case .table(let columns) = tableComponent.kind {
                    guard
                        let built = buildTable(
                            runs: runs[idx..<tableEnd], in: parsed, columns: columns,
                            remainingCells: maxTableCells - totalTableCells)
                    else { return nil }
                    totalTableCells += built.cellCount
                    blocks.append(built.block)
                }
                idx = tableEnd
                continue
            }

            // Group consecutive runs that share the same leaf block identity.
            let leaf = components.first
            let leafID = leaf?.identity
            var groupEnd = idx + 1
            while groupEnd < runs.count, runs[groupEnd].presentationIntent?.components.first?.identity == leafID {
                groupEnd += 1
            }

            let group = runs[idx..<groupEnd]
            let quoteDepth = components.filter { $0.kind == .blockQuote }.count
            let listDepth = components.filter {
                $0.kind == .unorderedList || $0.kind == .orderedList
            }.count

            switch leaf?.kind {
            case .header(let level):
                let marker = listItemMarker(from: components, seen: &seenListItemIDs)?.marker
                blocks.append(
                    .heading(
                        level: max(1, min(6, level)), spans: spans(from: group, in: parsed),
                        quoteDepth: quoteDepth, listDepth: listDepth, listMarker: marker))

            case .codeBlock(let languageHint):
                _ = listItemMarker(from: components, seen: &seenListItemIDs)
                var code = group.map { String(parsed[$0.range].characters) }.joined()
                if code.hasSuffix("\n") { code.removeLast() }
                let language = languageHint.flatMap { hint -> String? in
                    let cleaned = hint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return cleaned.isEmpty ? nil : cleaned
                }
                blocks.append(.codeBlock(language: language, code: code, quoteDepth: quoteDepth, listDepth: listDepth))

            case .thematicBreak:
                blocks.append(.thematicBreak)

            default:
                var runSpans = spans(from: group, in: parsed)
                var marker: String? = nil
                if let listInfo = listItemMarker(from: components, seen: &seenListItemIDs) {
                    if !listInfo.ordered, let task = extractTaskCheckbox(from: &runSpans) {
                        marker = task ? "☑ " : "☐ "
                    } else {
                        marker = listInfo.marker
                    }
                }
                blocks.append(
                    .paragraph(spans: runSpans, quoteDepth: quoteDepth, listDepth: listDepth, listMarker: marker))
            }

            idx = groupEnd
        }

        return MarkdownDocument(blocks: blocks)
    }

    private static func buildTable(
        runs: ArraySlice<AttributedString.Runs.Element>, in source: AttributedString,
        columns: [PresentationIntent.TableColumn], remainingCells: Int
    ) -> (block: Block, cellCount: Int)? {
        guard columns.count <= maxTableColumns else { return nil }
        let alignments: [TableAlignment] = columns.map { col in
            switch col.alignment {
            case .left: .left
            case .center: .center
            case .right: .right
            @unknown default: .left
            }
        }
        let colCount = max(1, alignments.count)
        var rows: [TableRow] = []
        var allocatedCells = 0
        var idx = runs.startIndex

        while idx < runs.endIndex {
            let comps = runs[idx].presentationIntent?.components ?? []
            guard
                let rowComp = comps.first(where: {
                    if case .tableHeaderRow = $0.kind { return true }
                    if case .tableRow = $0.kind { return true }
                    return false
                })
            else {
                idx += 1
                continue
            }
            let rowID = rowComp.identity
            let isHeader = rowComp.kind == .tableHeaderRow
            var rowEnd = idx + 1
            while rowEnd < runs.endIndex,
                runs[rowEnd].presentationIntent?.components.contains(where: { $0.identity == rowID }) == true
            {
                rowEnd += 1
            }

            allocatedCells += colCount
            guard allocatedCells <= remainingCells else { return nil }

            var cells = Array(repeating: [Span](), count: colCount)
            var cellIdx = idx
            while cellIdx < rowEnd {
                let cellComps = runs[cellIdx].presentationIntent?.components ?? []
                guard let cellComp = cellComps.first, case .tableCell(let column) = cellComp.kind else {
                    cellIdx += 1
                    continue
                }
                let cellID = cellComp.identity
                var cellEnd = cellIdx + 1
                while cellEnd < rowEnd,
                    runs[cellEnd].presentationIntent?.components.first?.identity == cellID
                {
                    cellEnd += 1
                }
                if column >= 0, column < colCount {
                    cells[column] = spans(from: runs[cellIdx..<cellEnd], in: source)
                }
                cellIdx = cellEnd
            }

            rows.append(TableRow(isHeader: isHeader, cells: cells))
            idx = rowEnd
        }

        return (.table(alignments: alignments, rows: rows), allocatedCells)
    }

    private static func listItemMarker(
        from components: [PresentationIntent.IntentType], seen: inout Set<Int>
    ) -> (ordered: Bool, marker: String)? {
        guard
            let itemIndex = components.firstIndex(where: {
                if case .listItem = $0.kind { return true }
                return false
            })
        else { return nil }
        let item = components[itemIndex]
        guard seen.insert(item.identity).inserted else { return nil }
        let ordered =
            components.dropFirst(itemIndex + 1).first(where: {
                $0.kind == .orderedList || $0.kind == .unorderedList
            })?.kind == .orderedList
        if ordered, case .listItem(let ordinal) = item.kind {
            return (true, "\(ordinal). ")
        }
        return (false, "• ")
    }

    private static func extractTaskCheckbox(from spans: inout [Span]) -> Bool? {
        guard var first = spans.first, first.style.isEmpty, first.link == nil else { return nil }
        let checked: Bool
        let prefixLen: Int
        if first.text.hasPrefix("[x] ") || first.text.hasPrefix("[X] ") {
            checked = true
            prefixLen = 4
        } else if first.text.hasPrefix("[ ] ") {
            checked = false
            prefixLen = 4
        } else if first.text == "[x]" || first.text == "[X]" {
            checked = true
            prefixLen = 3
        } else if first.text == "[ ]" {
            checked = false
            prefixLen = 3
        } else {
            return nil
        }
        first.text = String(first.text.dropFirst(prefixLen))
        if first.text.isEmpty {
            spans.removeFirst()
        } else {
            spans[0] = first
        }
        return checked
    }

    private static func spans(
        from runs: ArraySlice<AttributedString.Runs.Element>, in source: AttributedString
    ) -> [Span] {
        var result: [Span] = []
        for run in runs {
            let text = String(source[run.range].characters)
            guard !text.isEmpty else { continue }
            var style: MessageTextStyle = []
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.stronglyEmphasized) { style.insert(.bold) }
                if inline.contains(.emphasized) { style.insert(.italic) }
                if inline.contains(.strikethrough) { style.insert(.strike) }
                if inline.contains(.code) { style.insert(.code) }
            }
            // Only safe schemes become clickable links; remote images degrade to safe text links without auto-fetching.
            let rawLink = run.link ?? run.imageURL
            let safeURL = rawLink.flatMap { MessageBodyRenderer.safeLink($0.absoluteString) }
            if let last = result.last, last.style == style, last.link == safeURL {
                result[result.count - 1].text += text
            } else {
                result.append(Span(text: text, style: style, link: safeURL))
            }
        }
        return result
    }
}
