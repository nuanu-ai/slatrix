import Foundation

/// An agent's Markdown as the HTML other Matrix apps show, and the people it mentions. HTML typed in the text stays
/// text, so `Vec<String>` arrives whole.
struct AgentMarkdown {
    /// Nil when nothing is formatted, so the message carries only its text.
    let html: String?
    let mentions: [String]

    init(_ source: String) {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        let text = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        var html = ""
        var people: Set<String> = []
        var formatted = false
        var open: [(id: Int, close: String)] = []
        var cell = (tag: "td", count: 0)
        for run in text.runs {
            // Outermost first. The blocks this run shares with the one before it stay open.
            let blocks = Array((run.presentationIntent?.components ?? []).reversed())
            let shared = zip(open, blocks).prefix { $0.id == $1.identity }.count
            html += open[shared...].reversed().map(\.close).joined()
            open.removeSubrange(shared...)
            for block in blocks[shared...] {
                var tag = ""
                switch block.kind {
                case .paragraph: tag = html.hasSuffix("<li>") ? "" : "p"
                case .header(let level): tag = "h\(level)"
                case .blockQuote: tag = "blockquote"
                case .unorderedList: tag = "ul"
                case .orderedList: tag = "ol"
                case .listItem(let number):
                    if number != 1, html.hasSuffix("<ol>") { html = html.dropLast() + " start=\"\(number)\">" }
                    tag = "li"
                case .codeBlock(let hint):
                    let language = hint?.split(separator: " ").first.map { ComposerFormat.escape(String($0)) }
                    html += "<pre><code" + (language.map { " class=\"language-\($0)\"" } ?? "") + ">"
                    open.append((block.identity, "</code></pre>"))
                    continue
                case .thematicBreak: html += "<hr>"
                case .table: tag = "table"
                case .tableHeaderRow, .tableRow:
                    tag = "tr"
                    cell = (block.kind == .tableHeaderRow ? "th" : "td", 0)
                case .tableCell(let column):
                    // The parser leaves empty cells out.
                    html += String(repeating: "<\(cell.tag)></\(cell.tag)>", count: max(0, column - cell.count))
                    cell.count = column + 1
                    tag = cell.tag
                @unknown default: break
                }
                html += tag.isEmpty ? "" : "<\(tag)>"
                open.append((block.identity, tag.isEmpty ? "" : "</\(tag)>"))
            }
            formatted = formatted || blocks.contains { $0.kind != .paragraph }

            let words = String(text[run.range].characters)
            let style = run.inlinePresentationIntent ?? []
            if blocks.last?.kind == .thematicBreak { continue }
            if style.contains(.softBreak) || style.contains(.lineBreak) {
                html += "<br>"
                continue
            }
            var markup = ComposerFormat.escape(words)
            if let link = run.link ?? run.imageURL {
                if let id = MessageBodyRenderer.mentionedUser(link) {
                    people.insert(id)
                    markup = Self.link(MatrixID.permalink(id), markup)
                } else if let url = MessageBodyRenderer.safeLink(link.absoluteString)?.absoluteString {
                    markup = Self.link(url, markup)
                    // A bare address is a link as it is.
                    formatted = formatted || url != words || source.contains("](")
                } else {
                    // Such as a file's path and line, which no one else can open but everyone should see.
                    markup += " (\(ComposerFormat.escape(link.absoluteString)))"
                    formatted = true
                }
            } else if case .codeBlock? = blocks.last?.kind {
            } else if !style.contains(.code) {
                markup = Self.mentioning(words, &people).replacingOccurrences(of: "\n", with: "<br>")
            }
            for (intent, tag) in [
                (InlinePresentationIntent.code, "code"), (.strikethrough, "del"), (.emphasized, "em"),
                (.stronglyEmphasized, "strong"),
            ] where style.contains(intent) {
                markup = "<\(tag)>\(markup)</\(tag)>"
                formatted = true
            }
            html += markup
        }
        html += open.reversed().map(\.close).joined()
        self.html = formatted || !people.isEmpty ? html : nil
        mentions = people.sorted()
    }

    /// IDs where the app shows a mention, so none inside an address like `git@host:path`.
    private static let people = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_])" + MatrixID.userPattern)

    /// Escapes `text` and links the people it names by their full ID.
    private static func mentioning(_ text: String, _ mentioned: inout Set<String>) -> String {
        var markup = ""
        var end = text.startIndex
        for match in people?.matches(in: text, range: NSRange(end..., in: text)) ?? [] {
            guard let range = Range(match.range, in: text) else { continue }
            let id = String(text[range])
            mentioned.insert(id)
            markup += ComposerFormat.escape(String(text[end..<range.lowerBound])) + link(MatrixID.permalink(id), id)
            end = range.upperBound
        }
        return markup + ComposerFormat.escape(String(text[end...]))
    }

    private static func link(_ target: String, _ label: String) -> String {
        "<a href=\"\(ComposerFormat.escape(target))\">\(label)</a>"
    }
}
