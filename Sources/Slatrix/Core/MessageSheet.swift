import Foundation

/// The sheet a message lies on. A long one has a sheet and a short one stands on the ground, so a report and a two-word
/// answer look like the different things they are. Goes by the text alone: the same at every width and zoom, whoever
/// sent it.
enum MessageSheet: Hashable {
    /// Read before the conversation opened, or the reader's own.
    case read
    case new
    /// New, and names the reader: at any length.
    case mention

    /// Characters to a line.
    private static let line = 100

    /// `runs` as `MessageBodyRenderer` gives them.
    static func of(_ runs: [MessageBodyRun], isNew: Bool, me: String?) -> Self? {
        if isNew, runs.contains(where: { $0.mention != nil && ($0.mention == me || $0.mention == "@room") }) {
            return .mention
        }
        return isLong(runs) ? (isNew ? .new : .read) : nil
    }

    /// Eight lines, or four that are something to read: a heading, code or 150 characters. Four names in a column are
    /// not.
    static func isLong(_ runs: [MessageBodyRun]) -> Bool {
        var lines = 0
        var characters = 0
        var total = 0
        var reads = false
        func endLine(code: Bool) {
            // Blank lines only set paragraphs apart, except in code.
            if characters > 0 || code { lines += max(1, (characters + line - 1) / line) }
            characters = 0
        }
        for run in runs {
            reads = reads || run.block.heading > 0 || run.block.code
            for unit in run.text.utf16 {
                if unit == 10 {
                    endLine(code: run.block.code)
                } else if !run.marker, unit != 13 {
                    characters += 1
                    total += 1
                }
            }
            if lines >= 8 { return true }
        }
        endLine(code: false)
        return lines >= 8 || lines >= 4 && (reads || total >= 150)
    }
}
