import Foundation

/// Which cell of which of a message's tables a run sits in. A cell opens with a marker, the tab or line break that sets
/// it apart in plain text, so an empty one still has its place.
struct TableCell: Hashable, Sendable {
    var table: Int
    var row: Int
    var column: Int
    var header = false
}

/// A table as it shows, by the rule in spec/message-tables.json: every row has a cell per column, and a cell is its
/// runs, none when it is empty.
struct MessageTable: Equatable {
    static let maximumColumns = 20
    /// In all of a message's tables, the empty cells that short rows get included.
    static let maximumCells = 300

    var header: [[MessageBodyRun]]?
    var rows: [[[MessageBodyRun]]]
    /// The columns of numbers, which stand against their end.
    var numeric: [Bool]

    /// `runs`: every run of one table's cells.
    init(_ runs: [MessageBodyRun]) {
        let cells = runs.compactMap(\.block.cell)
        let columns = (cells.map(\.column).max() ?? -1) + 1
        var grid = Array(
            repeating: Array(repeating: [MessageBodyRun](), count: columns), count: (cells.last?.row ?? -1) + 1)
        for run in runs where !run.marker {
            if let cell = run.block.cell { grid[cell.row][cell.column].append(run) }
        }
        header = cells.first?.header == true ? grid.removeFirst() : nil
        rows = grid
        numeric = (0..<columns).map { column in
            let values = grid.map { $0[column].map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !["", "-", "–", "—"].contains($0) }
            return !values.isEmpty && values.allSatisfy(Self.isNumber)
        }
    }

    private static let number = {
        let space = #"[ \u00A0\u2009\u202F]"#
        return try? NSRegularExpression(
            pattern: #"^[+\-−–~≈<>≤≥]?\#(space)?\p{Sc}?\#(space)?\d(?:[\d.,:'’]|\#(space))*"#
                + #"(?:[%‰°]|\p{Sc}|\p{L}{1,3})?$"#)
    }()

    private static func isNumber(_ text: String) -> Bool {
        text.utf16.count <= 32
            && number?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// `runs` for anywhere but a message's row: each table as a line of text per row.
    static func asLines(_ runs: [MessageBodyRun]) -> [MessageBodyRun] {
        runs.compactMap { run in
            guard run.block.cell != nil else { return run }
            var line = run
            line.block = MessageBlock()
            line.marker = false
            line.text =
                run.marker
                ? run.text.replacingOccurrences(of: "\t", with: " · ")
                : run.text.replacingOccurrences(of: "\n", with: " ")
            return line.text.isEmpty ? nil : line
        }
    }
}
