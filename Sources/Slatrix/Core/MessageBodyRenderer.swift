import Foundation

struct MessageTextStyle: OptionSet, Hashable, Sendable {
    let rawValue: UInt8
    static let bold = Self(rawValue: 1 << 0)
    static let italic = Self(rawValue: 1 << 1)
    static let strike = Self(rawValue: 1 << 2)
    static let code = Self(rawValue: 1 << 3)
    static let underline = Self(rawValue: 1 << 4)
}

/// Where a run sits among a message's blocks, which rows indent and decorate.
struct MessageBlock: Hashable, Sendable {
    var quote = 0
    var list = 0
    /// Inside `<pre>`.
    var code = false
    /// Distinct non-zero identifier per `<pre>` element so adjacent code blocks stay separate.
    var codeBlockID = 0
    /// Language hint from `<pre><code class="language-...">`, sanitized and lowercased.
    var codeLanguage: String? = nil
    /// 1 to 6 inside `<h1>` to `<h6>`. Only the Mac draws it, so the shared cases leave it out.
    var heading = 0
    /// The cell of a table that shows as one; see `MessageTable`.
    var cell: TableCell? = nil
}

struct MessageBodyRun: Hashable, Sendable {
    var text: String
    var style: MessageTextStyle = []
    var link: URL? = nil
    /// The user ID a mention names, or "@room".
    var mention: String? = nil
    var block = MessageBlock()
    /// A list item's "• " or "3. ", or what sets a table's cell apart from the one before it.
    var marker = false
    /// The line break at a `<p>`'s edge, which leaves the room a blank line does. Only the Mac draws it, so the
    /// shared cases leave it out.
    var endsParagraph = false
}

struct RenderedMessageBody: Sendable {
    var runs: [MessageBodyRun]
    var containsSpoilers: Bool
    var usedPlainTextFallback: Bool
    var plainText: String { runs.map(\.text).joined() }

    /// Slack shows a message of nothing but emoji, up to 23 of them in plain paragraphs, large.
    var isJumbomoji: Bool {
        var count = 0
        for run in runs {
            guard run.link == nil, run.mention == nil, !run.style.contains(.code), run.block == MessageBlock() else {
                return false
            }
            for character in run.text where !character.isWhitespace {
                guard count < 23, character.isEmoji else { return false }
                count += 1
            }
        }
        return count > 0
    }
}

extension Character {
    /// Drawn as an emoji, as by default or by a variation selector or keycap, unlike a digit or ©.
    fileprivate var isEmoji: Bool {
        unicodeScalars.contains { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" || $0 == "\u{20E3}" }
            && unicodeScalars.first?.properties.isEmoji == true
    }
}

/// Renders Matrix HTML bodies into styled runs. The cache is shared by every thread, so a timeline renders its
/// bodies when its items arrive and rows read the result synchronously on their first frame.
final class MessageBodyRenderer: @unchecked Sendable {
    static let shared = MessageBodyRenderer()
    private static let maximumInputBytes = 65_536
    private static let maximumOutputUnits = 65_536
    private static let maximumNodes = 4_096
    // 100 levels of walk() overflow a 512 KiB concurrency-thread stack in debug builds; 50 leaves a wide margin.
    private static let maximumDepth = 50
    // Several thousand messages: a few busy rooms visited in one session.
    private static let maximumCacheEntries = 8_192
    private static let maximumCacheBytes = 24 * 1_024 * 1_024

    private struct Key: Hashable {
        var body: String
        var html: String?
        var revealSpoilers: Bool
    }
    private struct Entry {
        var result: RenderedMessageBody
        var cost: Int
    }
    private let lock = NSLock()
    private var cache: [Key: Entry] = [:]
    private var insertionOrder: [Key] = []
    private var cacheBytes = 0

    /// Posted when `clearCache()` runs (such as on sign-out) so view-layer text caches drop session text immediately.
    static let didClearCacheNotification = Notification.Name("SlatrixMessageBodyRendererDidClearCache")

    func clearCache() {
        lock.withLock {
            cache.removeAll()
            insertionOrder.removeAll()
            cacheBytes = 0
        }
        if Thread.isMainThread {
            NotificationCenter.default.post(name: Self.didClearCacheNotification, object: self)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didClearCacheNotification, object: self)
            }
        }
    }

    /// Safe on any thread. Parses outside the lock, so two threads may render the same body once each.
    func render(body: String, formattedBody: String?, revealSpoilers: Bool = false) -> RenderedMessageBody {
        let key = Key(body: body, html: formattedBody, revealSpoilers: revealSpoilers)
        if let entry = lock.withLock({ cache[key] }) { return entry.result }
        var result = Self.parse(body: body, html: formattedBody, revealSpoilers: revealSpoilers)
        result.runs = Self.linkified(Self.mentioned(result.runs, markdownMentions: result.usedPlainTextFallback))
        let cost =
            body.utf8.count + (formattedBody?.utf8.count ?? 0) + result.runs.reduce(0) { $0 + $1.text.utf8.count + 128 }
        guard cost <= Self.maximumCacheBytes / 4 else { return result }
        lock.withLock {
            guard cache[key] == nil else { return }
            while !insertionOrder.isEmpty
                && (cache.count >= Self.maximumCacheEntries || cacheBytes + cost > Self.maximumCacheBytes)
            {
                let oldest = insertionOrder.removeFirst()
                if let removed = cache.removeValue(forKey: oldest) { cacheBytes -= removed.cost }
            }
            cache[key] = Entry(result: result, cost: cost)
            insertionOrder.append(key)
            cacheBytes += cost
        }
        return result
    }

    /// For the composer: spoilers shown, typed IDs as mentions, addresses left as typed, tables as lines, and
    /// nothing cached.
    static func editable(body: String, html: String) -> RenderedMessageBody {
        var result = parse(body: body, html: html, revealSpoilers: true)
        result.runs = MessageTable.asLines(mentioned(result.runs, markdownMentions: false))
        return result
    }

    static func safeLink(_ source: String) -> URL? {
        guard source.count <= 4_096,
            !source.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            let components = URLComponents(string: source.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = components.scheme?.lowercased(), ["https", "http", "mailto", "matrix"].contains(scheme),
            components.user == nil, components.password == nil
        else { return nil }
        if scheme == "http" || scheme == "https" {
            guard let host = components.host, !host.isEmpty else { return nil }
        } else if components.path.isEmpty {
            return nil
        }
        return components.url
    }

    private static let addresses = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Where an address found in plain text leads. macOS 27 takes a domain typed without a scheme for https, earlier ones
    /// for http; a link's card is matched by its address, which has to be the same wherever the message is read.
    static func address(of match: NSTextCheckingResult, typed text: String) -> String? {
        guard let found = match.url?.absoluteString else { return nil }
        guard found.hasPrefix("https:"), !text.lowercased().hasPrefix("https:") else { return found }
        return "http" + found.dropFirst("https".count)
    }

    private static let mentions = try? NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_])(?:" + MatrixID.userPattern + "|@room(?![A-Za-z0-9_:]))")

    /// Web and mail addresses typed as plain text become links, as in Slack. Code and existing links keep their text.
    private static func linkified(_ runs: [MessageBodyRun]) -> [MessageBodyRun] {
        split(runs, by: addresses, containing: ".") { match, source, style in
            let text = source.substring(with: match.range)
            return address(of: match, typed: text).flatMap(safeLink).map {
                MessageBodyRun(text: text, style: style, link: $0)
            }
        }
    }

    /// Element-style Markdown Matrix person links (in plain-text fallbacks), bare user IDs and @room become mentions.
    private static func mentioned(_ runs: [MessageBodyRun], markdownMentions: Bool) -> [MessageBodyRun] {
        let links = markdownMentions ? splitMarkdownMentions(runs) : runs
        return split(links, by: mentions, containing: "@") { match, source, style in
            let id = source.substring(with: match.range)
            return id == "@room"
                ? MessageBodyRun(text: id, style: style, mention: id)
                : MessageBodyRun(
                    text: "@" + MatrixID.localpart(id), style: style, link: URL(string: MatrixID.permalink(id)),
                    mention: id)
        }
    }

    /// Replaces `[Name](https://matrix.to/#/@...)` and `[Name](matrix:u/...)` links with `@Name` for plain previews.
    static func replacingMarkdownMentions(in value: String) -> String {
        let matches = scanMarkdownMentions(in: value, style: [])
        guard !matches.isEmpty else { return value }
        var result = ""
        var cursor = value.startIndex
        for (range, run) in matches {
            if range.lowerBound > cursor { result += value[cursor..<range.lowerBound] }
            result += run.text
            cursor = range.upperBound
        }
        if cursor < value.endIndex { result += value[cursor...] }
        return result
    }

    private static func splitMarkdownMentions(_ runs: [MessageBodyRun]) -> [MessageBodyRun] {
        var result: [MessageBodyRun] = []
        for run in runs {
            guard run.link == nil, run.mention == nil, !run.marker, !run.style.contains(.code) else {
                result.append(run)
                continue
            }
            let matches = scanMarkdownMentions(in: run.text, style: run.style)
            guard !matches.isEmpty else {
                result.append(run)
                continue
            }
            var cursor = run.text.startIndex
            for (range, var replaced) in matches {
                if range.lowerBound > cursor {
                    result.append(
                        MessageBodyRun(
                            text: String(run.text[cursor..<range.lowerBound]), style: run.style, block: run.block))
                }
                replaced.block = run.block
                result.append(replaced)
                cursor = range.upperBound
            }
            if cursor < run.text.endIndex {
                result.append(MessageBodyRun(text: String(run.text[cursor...]), style: run.style, block: run.block))
            }
        }
        return result
    }

    /// Single-pass O(n) scan for Element-style `[Name](https://matrix.to/#/@...)` and `[Name](matrix:u/...)` links.
    /// Honors `\[` escapes and skips inline `` `...` `` spans on the same line without backtracking.
    private static func scanMarkdownMentions(
        in text: String, style: MessageTextStyle
    ) -> [(range: Range<String.Index>, run: MessageBodyRun)] {
        guard text.contains("["), text.contains(")") else { return [] }
        var results: [(Range<String.Index>, MessageBodyRun)] = []
        var i = text.startIndex
        var noClosingTickUntil: String.Index?
        while i < text.endIndex {
            let ch = text[i]
            if ch == "`" {
                let afterTick = text.index(after: i)
                if noClosingTickUntil.map({ i < $0 }) == true {
                    i = afterTick
                    continue
                }
                var scan = afterTick
                var foundClose: String.Index?
                while scan < text.endIndex && text[scan] != "\n" && text[scan] != "\r" {
                    if text[scan] == "`" {
                        foundClose = scan
                        break
                    }
                    scan = text.index(after: scan)
                }
                if let close = foundClose {
                    i = text.index(after: close)
                } else {
                    noClosingTickUntil = scan
                    i = afterTick
                }
                continue
            }
            guard ch == "[" else {
                i = text.index(after: i)
                continue
            }
            var backslashes = 0
            var back = i
            while back > text.startIndex {
                let prev = text.index(before: back)
                if text[prev] == "\\" {
                    backslashes += 1
                    back = prev
                } else {
                    break
                }
            }
            if backslashes % 2 == 1 {
                i = text.index(after: i)
                continue
            }
            let openBracket = i
            var cursor = text.index(after: openBracket)
            var closeBracket: String.Index?
            var restarted = false
            var labelUnits = 0
            while cursor < text.endIndex && labelUnits < 512 {
                let current = text[cursor]
                if current == "\\" {
                    let next = text.index(after: cursor)
                    guard next < text.endIndex else { break }
                    cursor = text.index(after: next)
                    labelUnits += 2
                    continue
                }
                if current == "[" {
                    i = cursor
                    restarted = true
                    break
                }
                if current == "]" {
                    closeBracket = cursor
                    break
                }
                if current == "\n" || current == "\r" { break }
                cursor = text.index(after: cursor)
                labelUnits += 1
            }
            if restarted { continue }
            guard let close = closeBracket else {
                i = cursor
                continue
            }
            let openParen = text.index(after: close)
            guard openParen < text.endIndex, text[openParen] == "(" else {
                i = openParen
                continue
            }
            var urlCursor = text.index(after: openParen)
            var closeParen: String.Index?
            var urlUnits = 0
            while urlCursor < text.endIndex && urlUnits < 4_096 {
                let current = text[urlCursor]
                if current == ")" {
                    closeParen = urlCursor
                    break
                }
                if current.isWhitespace || current == "[" || current == "(" { break }
                urlCursor = text.index(after: urlCursor)
                urlUnits += 1
            }
            guard let endParen = closeParen else {
                if urlCursor == text.endIndex { break }
                i = text[urlCursor] == "[" ? urlCursor : text.index(after: urlCursor)
                continue
            }
            let rawLabel = String(text[text.index(after: openBracket)..<close])
            let rawURL = String(text[text.index(after: openParen)..<endParen])
            let after = text.index(after: endParen)
            if let url = safeLink(rawURL), let id = mentionedUser(url) {
                let unescaped = unescapeMarkdownLabel(rawLabel).trimmingCharacters(in: .whitespacesAndNewlines)
                let shown =
                    unescaped.isEmpty || unescaped == id
                    ? MatrixID.localpart(id) : String(unescaped.drop { $0 == "@" })
                results.append(
                    (openBracket..<after, MessageBodyRun(text: "@" + shown, style: style, link: url, mention: id)))
            }
            i = after
        }
        return results
    }

    private static func unescapeMarkdownLabel(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        var result = ""
        result.reserveCapacity(raw.count)
        var escaped = false
        for ch in raw {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    private static func split(
        _ runs: [MessageBodyRun], by expression: NSRegularExpression?, containing marker: Character,
        replace: (NSTextCheckingResult, NSString, MessageTextStyle) -> MessageBodyRun?
    ) -> [MessageBodyRun] {
        guard let expression else { return runs }
        var result: [MessageBodyRun] = []
        for run in runs {
            guard run.link == nil, run.mention == nil, !run.marker, !run.style.contains(.code),
                run.text.contains(marker)
            else {
                result.append(run)
                continue
            }
            let text = run.text as NSString
            var cursor = 0
            for match in expression.matches(in: run.text, range: NSRange(location: 0, length: text.length)) {
                guard var replaced = replace(match, text, run.style) else { continue }
                if match.range.location > cursor {
                    let before = NSRange(location: cursor, length: match.range.location - cursor)
                    result.append(
                        MessageBodyRun(text: text.substring(with: before), style: run.style, block: run.block))
                }
                replaced.block = run.block
                result.append(replaced)
                cursor = NSMaxRange(match.range)
            }
            if cursor < text.length {
                result.append(MessageBodyRun(text: text.substring(from: cursor), style: run.style, block: run.block))
            }
        }
        return result
    }

    /// The person a matrix.to or matrix: link points at, when it points at a person.
    static func mentionedUser(_ link: URL?) -> String? {
        guard let link, let parts = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }
        let id: String
        if parts.scheme == "https", parts.host?.lowercased() == "matrix.to", let fragment = parts.fragment,
            fragment.hasPrefix("/@")
        {
            id = String(fragment.dropFirst().prefix { $0 != "?" })
        } else if parts.scheme == "matrix", parts.path.hasPrefix("u/") {
            id = "@" + parts.path.dropFirst(2)
        } else {
            return nil
        }
        return MatrixID.isUser(id) ? id : nil
    }

    /// A mention shows the name the conversation knows its person by now, whatever label the sender's app gave it.
    static func named(_ runs: [MessageBodyRun], name: (String) -> String?) -> [MessageBodyRun] {
        runs.indices.map { index in
            let run = runs[index]
            guard let id = run.mention, let name = name(id), !name.isEmpty else { return run }
            var named = run
            // An older app's mention split in two links is one mention.
            named.text = index > 0 && runs[index - 1].mention == id ? "" : "@" + name
            return named
        }
    }

    private enum ParseFailure: Error { case limit, unsupported }
    private struct Context {
        var style: MessageTextStyle = []
        var link: URL? = nil
        var mention: String? = nil
        var block = MessageBlock()
        var marker = false
    }

    private struct Builder {
        var runs: [MessageBodyRun] = []
        var outputUnits = 0
        var visitedNodes = 0
        var nextCodeBlockID = 0
        var nextTableID = 0
        var tableCells = 0
        var containsSpoilers = false
        var lastCharacter: Character? { runs.last?.text.last }

        mutating func append(
            _ value: String, context: Context, literal: Bool = false, endsParagraph: Bool = false
        ) throws {
            var normalized = ""
            var previous = lastCharacter
            for character in value {
                if !literal && !context.block.code && [" ", "\n", "\r", "\t", "\u{000C}"].contains(character) {
                    if let last = previous, ![" ", "\n", "\t"].contains(last) {
                        normalized.append(" ")
                        previous = " "
                    }
                } else {
                    normalized.append(character)
                    previous = character
                }
            }
            guard !normalized.isEmpty else { return }
            outputUnits += normalized.utf16.count
            guard outputUnits <= MessageBodyRenderer.maximumOutputUnits else { throw ParseFailure.limit }
            let run = MessageBodyRun(
                text: normalized, style: context.style, link: context.link, mention: context.mention,
                block: context.block, marker: context.marker, endsParagraph: endsParagraph)
            if let last = runs.indices.last, !run.marker, !runs[last].marker, runs[last].style == run.style,
                runs[last].link == run.link, runs[last].mention == run.mention, runs[last].block == run.block,
                runs[last].endsParagraph == run.endsParagraph
            {
                runs[last].text += normalized
            } else {
                runs.append(run)
            }
        }

        /// A line break belongs to the line it ends, so a quote's or code block's lines stay one block.
        mutating func newline(force: Bool = false, endsParagraph: Bool = false) throws {
            // A paragraph that opens a list item stays on its bullet's line.
            guard runs.last?.marker != true else { return }
            trimEnd(spacesOnly: true)
            if !runs.isEmpty && (force || lastCharacter != "\n") {
                var block = runs.last?.block ?? MessageBlock()
                // A heading ends at its text, so its line break merges into the plain text after it.
                block.heading = 0
                try append("\n", context: Context(block: block), literal: true, endsParagraph: endsParagraph)
            }
        }

        mutating func trimEnd(spacesOnly: Bool = false) {
            while let last = runs.indices.last {
                // An empty cell keeps its place in its table.
                if runs[last].marker, runs[last].block.cell != nil { break }
                while let tail = runs[last].text.last, tail == " " || (!spacesOnly && (tail == "\n" || tail == "\r")) {
                    runs[last].text.removeLast()
                }
                if runs[last].text.isEmpty { runs.removeLast() } else { break }
            }
        }
    }

    private static func fallback(_ body: String, html: String?, revealSpoilers: Bool) -> RenderedMessageBody {
        let spoiler = html?.localizedCaseInsensitiveContains("data-mx-spoiler") == true
        let text = spoiler && !revealSpoilers ? "[Spoiler hidden]" : boundedLiteral(body)
        return RenderedMessageBody(
            runs: [MessageBodyRun(text: text)], containsSpoilers: spoiler, usedPlainTextFallback: true)
    }

    static func boundedLiteral(_ body: String) -> String {
        guard body.utf16.count > maximumOutputUnits else { return body }
        let notice = "\n[Message exceeds the display limit]"
        let available = maximumOutputUnits - notice.utf16.count
        var result = ""
        var used = 0
        for character in body {
            let size = String(character).utf16.count
            guard used + size <= available else { break }
            result.append(character)
            used += size
        }
        return result + notice
    }

    private static func parse(body: String, html: String?, revealSpoilers: Bool) -> RenderedMessageBody {
        guard let html, !html.isEmpty else { return fallback(body, html: html, revealSpoilers: revealSpoilers) }
        guard html.utf8.count <= maximumInputBytes,
            !html.localizedCaseInsensitiveContains("<!doctype"), !html.localizedCaseInsensitiveContains("<!entity")
        else {
            return fallback(body, html: html, revealSpoilers: revealSpoilers)
        }
        // Foundation's HTML tidier drops unknown mx-reply wrappers while retaining their contents.
        let prepared = html.replacingOccurrences(
            of: "<mx-reply>", with: "<div data-slatrix-reply-fallback=\"true\">", options: .caseInsensitive
        )
        .replacingOccurrences(of: "</mx-reply>", with: "</div>", options: .caseInsensitive)
        // It also takes <del> for a block and eats the space after it; <s> means the same and stays inline.
        .replacingOccurrences(of: #"(?i)<(/?)del(?=[\s>])"#, with: "<$1s", options: .regularExpression)
        // And it gives a table's row without cells an empty one.
        .replacingOccurrences(of: #"(?i)<tr(\s[^<>]*)?>\s*</tr\s*>"#, with: "", options: .regularExpression)
        guard !prepared.localizedCaseInsensitiveContains("<mx-reply"),
            !prepared.localizedCaseInsensitiveContains("</mx-reply")
        else {
            return fallback(body, html: html, revealSpoilers: revealSpoilers)
        }
        do {
            let document = try XMLDocument(
                xmlString: "<html><body>" + withTextBetweenCells(prepared) + "</body></html>",
                options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
            guard let root = document.rootElement(), let element = root.elements(forName: "body").first else {
                return fallback(body, html: html, revealSpoilers: revealSpoilers)
            }
            var builder = Builder()
            for child in element.children ?? [] {
                try walk(child, context: Context(), depth: 0, revealSpoilers: revealSpoilers, builder: &builder)
            }
            builder.trimEnd()
            if builder.runs.isEmpty && !body.isEmpty {
                return fallback(body, html: html, revealSpoilers: revealSpoilers)
            }
            return RenderedMessageBody(
                runs: builder.runs, containsSpoilers: builder.containsSpoilers, usedPlainTextFallback: false)
        } catch { return fallback(body, html: html, revealSpoilers: revealSpoilers) }
    }

    // Matches however a tag or comment ends, so a body of nothing but starts is still read once.
    private static let tags = try? NSRegularExpression(
        pattern: #"<!--.*?(?:-->|\z)|<(/?)([a-z][^\s/<>]*)(?:"[^"]*"|'[^']*'|[^<>"'])*+>?"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// Names the part of a table a div is. Never the same in two runs of the app, so a sender can't write it.
    private static let partAttribute = "data-part-" + UUID().uuidString.lowercased()

    /// Tidy lifts text that sits between a table's cells above the table. A table with such text goes in as divs, each
    /// naming the part it is, so everything stays in the order it was written.
    private static func withTextBetweenCells(_ html: String) -> String {
        guard html.range(of: "<table", options: .caseInsensitive) != nil, let tags else { return html }
        let source = html as NSString
        var open: [(names: [NSRange], inCell: Bool, hasText: Bool)] = []
        var renamed: [NSRange] = []
        var cursor = 0
        for tag in tags.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            if let table = open.indices.last, !open[table].inCell {
                let between = source.substring(with: NSRange(location: cursor, length: tag.range.location - cursor))
                if !between.allSatisfy(\.isWhitespace) { open[table].hasText = true }
            }
            cursor = NSMaxRange(tag.range)
            guard tag.range(at: 2).location != NSNotFound else { continue }
            let name = source.substring(with: tag.range(at: 2)).lowercased()
            let closes = tag.range(at: 1).length > 0
            if name == "table", !closes { open.append(([], false, false)) }
            guard let table = open.indices.last,
                ["table", "thead", "tbody", "tfoot", "tr", "td", "th"].contains(name)
            else { continue }
            open[table].names.append(tag.range(at: 2))
            open[table].inCell = !closes && (name == "td" || name == "th")
            if name == "table", closes {
                let table = open.removeLast()
                if table.hasText { renamed += table.names }
            }
        }
        // Text after the last tag, in a table that is never closed.
        if let table = open.indices.last, !open[table].inCell,
            !source.substring(from: cursor).allSatisfy(\.isWhitespace)
        {
            open[table].hasText = true
        }
        for table in open where table.hasText { renamed += table.names }
        let result = NSMutableString(string: html)
        for name in renamed.sorted(by: { $0.location > $1.location }) {
            let closes = source.character(at: name.location - 1) == 0x2F
            let part = source.substring(with: name).lowercased()
            result.replaceCharacters(in: name, with: closes ? "div" : #"div \#(partAttribute)="\#(part)""#)
        }
        return result as String
    }

    private static func name(of element: XMLElement) -> String {
        element.attribute(forName: partAttribute)?.stringValue
            ?? (element.localName ?? element.name ?? "").lowercased()
    }

    /// A paragraph that opens a table's cell stays on its row's line.
    private static func opensCell(_ element: XMLElement) -> Bool {
        guard ["p", "div"].contains(name(of: element)), let cell = element.parent as? XMLElement,
            ["td", "th"].contains(name(of: cell))
        else { return false }
        guard let before = element.previousSibling else { return true }
        return before.previousSibling == nil && before.kind == .text
            && before.stringValue?.allSatisfy(\.isWhitespace) == true
    }

    private static func elements(in node: XMLNode?) -> [XMLElement] {
        (node?.children ?? []).compactMap { $0 as? XMLElement }
    }

    /// A table's cells, each opened by its marker, or false for one that shows as lines of text by the rule in
    /// spec/message-tables.json.
    private static func table(
        _ element: XMLElement, context: Context, depth: Int, revealSpoilers: Bool, builder: inout Builder
    ) throws -> Bool {
        let sections = elements(in: element)
        let lines = sections.flatMap { name(of: $0) == "tr" ? [$0] : elements(in: $0) }
        let rows = lines.map { (line: $0, cells: elements(in: $0)) }.filter { !$0.cells.isEmpty }
        let columns = rows.map(\.cells.count).max() ?? 0
        guard let first = rows.first, context.block == MessageBlock(),
            (2...MessageTable.maximumColumns).contains(columns),
            builder.tableCells + columns * rows.count <= MessageTable.maximumCells
        else { return false }
        let headed =
            (first.line.parent as? XMLElement).map(name(of:)) == "thead"
            || first.cells.allSatisfy { name(of: $0) == "th" }
        let merged = { (cell: XMLElement) in
            ["colspan", "rowspan"].contains {
                cell.attribute(forName: $0).map { $0.stringValue?.trimmingCharacters(in: .whitespaces) != "1" } ?? false
            }
        }
        let hasText = { (part: XMLElement) in
            (part.children ?? []).contains { $0.kind == .text && $0.stringValue?.allSatisfy(\.isWhitespace) == false }
        }
        guard !headed || rows.count > 1,
            sections.allSatisfy({ ["tr", "thead", "tbody", "tfoot"].contains(name(of: $0)) }),
            lines.allSatisfy({ name(of: $0) == "tr" }),
            rows.allSatisfy({ $0.cells.allSatisfy { ["td", "th"].contains(name(of: $0)) && !merged($0) } }),
            // Hidden whole, or not to be shown at all.
            !(sections + lines).contains(where: {
                $0.attribute(forName: "data-mx-spoiler") != nil || $0.attribute(forName: "data-mx-maths") != nil
            }),
            // Text outside the cells has no place in the table, and nothing a sender wrote may go missing.
            !([element] + sections + lines).contains(where: hasText)
        else { return false }
        var inside = sections
        while let next = inside.popLast() {
            if [
                "table", "ul", "ol", "blockquote", "pre", "hr", "h1", "h2", "h3", "h4", "h5", "h6",
            ].contains(name(of: next)) {
                return false
            }
            inside += elements(in: next)
        }
        try builder.newline()
        let start = builder.runs.count
        builder.nextTableID += 1
        builder.tableCells += columns * rows.count
        for (row, line) in rows.enumerated() {
            for (column, cell) in line.cells.enumerated() {
                var place = context
                place.block.cell = TableCell(
                    table: builder.nextTableID, row: row, column: column, header: headed && row == 0)
                builder.runs.append(
                    MessageBodyRun(
                        text: column > 0 ? "\t" : row > 0 ? "\n" : "", block: place.block, marker: true))
                try walk(cell, context: place, depth: depth + 3, revealSpoilers: revealSpoilers, builder: &builder)
                builder.trimEnd()
            }
        }
        // With nothing in it it shows nothing, and a message of only that shows its plain body.
        if builder.runs[start...].allSatisfy({ $0.marker || $0.text.allSatisfy(\.isWhitespace) }) {
            builder.runs.removeSubrange(start...)
        } else {
            try builder.append("\n", context: Context(), literal: true)
        }
        return true
    }

    private static func walk(
        _ node: XMLNode, context: Context, depth: Int, revealSpoilers: Bool, builder: inout Builder
    ) throws {
        builder.visitedNodes += 1
        guard depth <= maximumDepth, builder.visitedNodes <= maximumNodes else { throw ParseFailure.limit }
        if node.kind == .text {
            try builder.append(node.stringValue ?? "", context: context)
            return
        }
        guard let element = node as? XMLElement else { return }
        let name = name(of: element)
        if element.attribute(forName: "data-slatrix-reply-fallback") != nil { return }
        if [
            "script", "style", "iframe", "object", "embed", "link", "meta", "base", "head", "title", "form", "input",
            "button", "textarea", "select", "option", "svg", "video", "audio", "source",
        ].contains(name) {
            return
        }
        if element.attribute(forName: "data-mx-maths") != nil || name == "math" { throw ParseFailure.unsupported }
        // A table that shows as text is a line per row.
        if name == "td" || name == "th", context.block.cell == nil,
            let previous = sequence(first: element as XMLNode, next: \.previousSibling).dropFirst()
                .first(where: { $0 is XMLElement })
        {
            // The end of the last cell's paragraph doesn't end the row. The line break before empty cells does.
            let endsParagraph = elements(in: previous).last.map { ["p", "div"].contains(Self.name(of: $0)) } == true
            builder.trimEnd(
                spacesOnly: !endsParagraph || previous.stringValue?.allSatisfy(\.isWhitespace) != false)
            try builder.append(" · ", context: Context(block: context.block), literal: true)
        }
        if element.attribute(forName: "data-mx-spoiler") != nil {
            builder.containsSpoilers = true
            if !revealSpoilers {
                try builder.append("[Spoiler hidden]", context: context)
                return
            }
        }
        var next = context
        switch name {
        case "b", "strong":
            // Google Docs wraps everything it copies in <b style="font-weight:normal">.
            if element.attribute(forName: "style")?.stringValue?.contains("font-weight:normal") != true {
                next.style.insert(.bold)
            }
        case "i", "em": next.style.insert(.italic)
        case "s", "strike", "del": next.style.insert(.strike)
        case "u": next.style.insert(.underline)
        case "code", "tt":
            next.style.insert(.code)
            if next.block.code, next.block.codeLanguage == nil, let lang = codeLanguage(from: element) {
                next.block.codeLanguage = lang
            }
        case "pre":
            next.style.insert(.code)
            next.block.code = true
            if next.block.codeBlockID == 0 {
                builder.nextCodeBlockID += 1
                next.block.codeBlockID = builder.nextCodeBlockID
            }
            if let lang = codeLanguage(from: element) { next.block.codeLanguage = lang }
        case "a":
            next.link = element.attribute(forName: "href").flatMap { safeLink($0.stringValue ?? "") }
            if let id = mentionedUser(next.link) {
                // The label is read as text, so a spoiler in it has to be found here.
                if (try? element.nodes(forXPath: ".//*[@data-mx-spoiler]").isEmpty) != true {
                    builder.containsSpoilers = true
                    if !revealSpoilers {
                        try builder.append("[Spoiler hidden]", context: context)
                        return
                    }
                }
                next.mention = id
                let name = (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let shown = name.isEmpty || name == id ? MatrixID.localpart(id) : String(name.drop { $0 == "@" })
                // 0.2.8 and 0.2.9 split each mention into two links before its last letter; the second continues it.
                try builder.append((builder.runs.last?.mention == id ? "" : "@") + shown, context: next)
                return
            }
        case "blockquote": next.block.quote += 1
        case "br":
            try builder.newline(force: true)
            return
        case "hr":
            try builder.newline()
            try builder.append("—", context: context)
            try builder.newline()
            return
        case "img":
            if let alt = element.attribute(forName: "alt")?.stringValue, !alt.isEmpty {
                try builder.append(alt, context: context)
            }
            return
        case "ul", "ol":
            try builder.newline()
            var number = Int(element.attribute(forName: "start")?.stringValue ?? "1") ?? 1
            guard (-1_000_000...1_000_000).contains(number) else { throw ParseFailure.limit }
            for child in element.children ?? [] {
                guard let item = child as? XMLElement,
                    item.localName?.lowercased() == "li" || item.name?.lowercased() == "li"
                else { continue }
                builder.visitedNodes += 1
                guard builder.visitedNodes <= maximumNodes, depth + 1 <= maximumDepth else { throw ParseFailure.limit }
                try builder.newline()
                var nested = next
                nested.block.list += 1
                try builder.append(
                    name == "ol" ? "\(number). " : "• ", context: Context(block: nested.block, marker: true),
                    literal: true)
                for child in item.children ?? [] {
                    try walk(
                        child, context: nested, depth: depth + 2, revealSpoilers: revealSpoilers, builder: &builder)
                }
                number += 1
            }
            try builder.newline()
            return
        case "table":
            if try table(
                element, context: context, depth: depth, revealSpoilers: revealSpoilers, builder: &builder)
            {
                return
            }
        case "p", "div", "span", "li", "html", "body", "h1", "h2", "h3", "h4", "h5", "h6", "thead", "tbody",
            "tfoot", "tr", "td", "th", "font":
            break
        default: throw ParseFailure.unsupported
        }
        let block = ["p", "div", "pre", "blockquote", "li", "h1", "h2", "h3", "h4", "h5", "h6", "table", "tr"].contains(
            name)
        if block, !opensCell(element) { try builder.newline(endsParagraph: name == "p") }
        // A header row says it's one by how the table draws it.
        if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(name) || name == "th" && context.block.cell?.header != true {
            next.style.insert(.bold)
        }
        if name.count == 2, name.first == "h", let level = name.last?.wholeNumberValue { next.block.heading = level }
        for child in element.children ?? [] {
            try walk(child, context: next, depth: depth + 1, revealSpoilers: revealSpoilers, builder: &builder)
        }
        if block { try builder.newline(endsParagraph: name == "p") }
    }

    private static func codeLanguage(from element: XMLElement) -> String? {
        guard let raw = element.attribute(forName: "class")?.stringValue else { return nil }
        for token in raw.split(whereSeparator: \.isWhitespace) {
            let lower = token.lowercased()
            let prefix = lower.hasPrefix("language-") ? "language-" : lower.hasPrefix("lang-") ? "lang-" : nil
            guard let prefix else { continue }
            let name = String(lower.dropFirst(prefix.count))
            guard !name.isEmpty, name.count <= 24,
                name.unicodeScalars.allSatisfy({
                    ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || "+#-._".unicodeScalars.contains($0)
                })
            else { continue }
            return name
        }
        return nil
    }
}
