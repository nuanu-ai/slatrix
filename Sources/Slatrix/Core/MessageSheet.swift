import Foundation

/// The sheet a message from someone else lies on. A long one has a sheet and a short one stands on the ground, so a
/// report and a two-word answer look like the different things they are. Goes by the text alone: the same at every
/// width and zoom.
enum MessageSheet: Hashable {
    /// Read before the conversation opened.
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

    /// Eight lines, or four under a title. A reply of a paragraph or two is not long, however it wraps.
    static func isLong(_ runs: [MessageBodyRun]) -> Bool {
        var lines = 0
        var characters = 0
        // A heading, or a first line that is bold throughout: some agents write the title of a report that way.
        var titled = false
        var bold = true
        func endLine(code: Bool) {
            if lines == 0, characters > 0, bold { titled = true }
            // Blank lines only set paragraphs apart, except in code.
            if characters > 0 || code { lines += max(1, (characters + line - 1) / line) }
            characters = 0
        }
        for run in runs {
            titled = titled || run.block.heading > 0
            let isBold = run.style.contains(.bold)
            for unit in run.text.utf16 {
                if unit == 10 {
                    endLine(code: run.block.code)
                } else if !run.marker, unit != 13 {
                    characters += 1
                    bold = bold && (isBold || unit == 32)
                }
            }
            if lines >= 8 { return true }
        }
        endLine(code: false)
        return lines >= 8 || lines >= 4 && titled
    }
}
