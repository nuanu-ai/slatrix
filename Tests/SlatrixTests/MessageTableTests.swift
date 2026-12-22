import AppKit
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

struct MessageTableTests {
    struct Spec: Decodable {
        var cases: [Case]
        var limits: [Limit]
    }
    struct Case: Decodable, CustomTestStringConvertible {
        var name: String
        var html: String
        var shown: [Shown]
        var testDescription: String { name }
    }
    struct Shown: Decodable, Equatable {
        var text: String?
        var header: [Cell]?
        var rows: [[Cell]]?
        var numeric: [Bool]?
    }
    struct Cell: Decodable, Equatable {
        var runs: [MessageBodyRendererTests.FormatCase.Run]

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) {
                runs = text.isEmpty ? [] : [.init(text: text)]
            } else {
                runs = try value.decode([MessageBodyRendererTests.FormatCase.Run].self)
            }
        }
        init(_ shown: [MessageBodyRun]) { runs = MessageBodyRendererTests.shared(shown) }
    }
    struct Limit: Decodable, CustomTestStringConvertible {
        var name: String
        var columns: Int
        var rows: Int
        var tables: Int?
        var short: Bool?
        var table: Bool
        var testDescription: String { name }
    }

    private func segments(_ html: String) -> [MessageBodySegment] {
        MessageBodySegment.split(MessageBodyRenderer().render(body: "plain body", formattedBody: html).runs)
    }

    // capability: message.tables
    @Test(
        "A table in a message shows as spec/message-tables.json says",
        arguments: try SharedSpec.decode("spec/message-tables.json", as: Spec.self).cases)
    func shared(spec: Case) {
        let shown = segments(spec.html).map { segment in
            switch segment {
            case .text(let runs): return Shown(text: runs.map(\.text).joined())
            case .codeBlock(let code, _): return Shown(text: code)
            case .table(let runs):
                let table = MessageTable(runs)
                return Shown(
                    header: table.header?.map(Cell.init), rows: table.rows.map { $0.map(Cell.init) },
                    numeric: table.numeric)
            }
        }
        #expect(shown == spec.shown)
    }

    @Test(
        "A table past the limits is lines of text",
        arguments: try SharedSpec.decode("spec/message-tables.json", as: Spec.self).limits)
    func limits(limit: Limit) throws {
        let rows = (0..<limit.rows).map { row in
            "<tr>" + String(repeating: "<td>1</td>", count: limit.short == true && row > 0 ? 1 : limit.columns)
                + "</tr>"
        }
        let table = "<table>" + rows.joined() + "</table>"
        let last = try #require(segments(String(repeating: table, count: limit.tables ?? 1)).last)
        if case .table = last { #expect(limit.table) } else { #expect(!limit.table) }
    }

    @Test("A sender can't name an element as part of a table")
    func forgedPart() {
        func shown(_ html: String) -> String {
            MessageBodyRenderer().render(body: "plain body", formattedBody: html).plainText
        }
        #expect(shown("<p>a <span data-slatrix-part=\"header\">b</span></p>") == "a b")
        #expect(shown("<p>a <button data-slatrix-part=\"b\">hidden</button></p>") == "a")
    }

    @Test("A body of nothing but broken tags is read in a moment", arguments: ["<!--", "<a ", "<a \"", "<tr ", "<tr>"])
    func brokenTags(tag: String) {
        let html = "<table>" + String(repeating: tag, count: 60_000 / tag.count)
        let start = ContinuousClock.now
        _ = MessageBodyRenderer().render(body: "", formattedBody: html)
        #expect(.now - start < .seconds(3))
    }

    @Test("Columns are as wide as they'd like, then the widest give way, then words break, and then the table scrolls")
    func columnWidths() {
        let columns = TableColumns(
            wide: [60, 300, 200], narrow: [60, 150, 90], numeric: [false, false, false], longestWord: 120)
        #expect(columns.widths(room: 560) == [60, 300, 200])
        #expect(columns.widths(room: 520) == [60, 260, 200])
        #expect(columns.widths(room: 400) == [60, 170, 170])
        #expect(columns.widths(room: 300) == [60, 150, 90])
        #expect(columns.widths(room: 280) == [60, 120, 100])
        #expect(columns.widths(room: 269) == [60, 300, 200])
        let numbers = TableColumns(wide: [200, 150], narrow: [180, 150], numeric: [false, true], longestWord: 120)
        #expect(numbers.widths(room: 270) == [120, 150])
        #expect(numbers.widths(room: 260) == [200, 150])
    }

    @Test("A table opens for editing, or pastes, as lines that keep its cells apart when they're sent")
    func composer() {
        let head = "<tr><th>Service</th><th>p95</th></tr>"
        let table = "<table>\(head)<tr><td>billing</td><td></td></tr><tr><td>web</td><td>95 ms</td></tr></table>"
        #expect(
            ComposerFormat.message(draft: ComposerFormat.draft(body: "", html: table)).body
                == "Service · p95\nbilling ·\nweb · 95 ms")
        let sheet = "<table>" + String(repeating: "<tr><td>1</td><td>1</td></tr>", count: 200) + "</table>"
        let pasted = ComposerFormat.paragraphs(html: sheet)
        #expect(pasted.count == 200)
        #expect(pasted.allSatisfy { $0.runs.map(\.text).joined() == "1 · 1" })
    }

    @Test("Search results and other previews show a table as lines of text")
    func preview() {
        let html =
            "<table><tr><td>billing</td><td><p>180 ms</p><p>slow</p></td></tr>"
            + "<tr><td>web</td><td>95 ms</td></tr></table>"
        #expect(
            MatrixMapping.previewText("", formatted: FormattedBody(format: .html, body: html))
                == "billing · 180 ms slow\nweb · 95 ms")
    }
}

/// Rows with a table, measured and used without the timeline.
@MainActor struct MessageTableViewTests {
    private static let services =
        "<table><tr><th>Service</th><th>Owner</th><th>p95</th></tr>"
        + "<tr><td>billing</td><td><a href=\"https://matrix.to/#/@maya:example.org\">Maya</a></td><td>180 ms</td></tr>"
        + "<tr><td><a href=\"https://example.org/web\">web</a></td><td></td><td>95 ms</td></tr></table>"
    private static let wide =
        "<table><tr>" + (1...12).map { "<td>Quarter-\($0)</td>" }.joined() + "</tr></table>"

    private func body(
        _ html: String, messageID: String? = "$1", open: @escaping (URL) -> Void = { _ in }
    ) -> some View {
        NativeMessageBody(messageID: messageID, body: "", formattedBody: html)
            .environment(
                \.openURL,
                OpenURLAction { url in
                    open(url)
                    return .handled
                }
            )
            .environmentObject(AppearanceStore())
    }

    private func content(_ html: String, width: CGFloat) -> some View {
        body(html).frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }

    private func host(_ html: String, width: CGFloat) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: content(html, width: width))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func tables(in view: NSView) -> [TableScrollView] {
        view.subviews.flatMap { ($0 as? TableScrollView).map { [$0] } ?? tables(in: $0) }
    }

    @Test("A table is as wide as its content, wraps to fit, and scrolls in itself only when it can't")
    func size() throws {
        let roomy = try #require(tables(in: host(Self.services, width: 700)).first)
        #expect(roomy.frame.width > 150 && roomy.frame.width < 350)
        #expect(roomy.table.frame.size == roomy.frame.size)
        let words =
            "<table><tr><td>One of these is a whole sentence that is long enough to wrap</td><td>1</td></tr></table>"
        let unwrapped = try #require(tables(in: host(words, width: 700)).first)
        let wrapped = try #require(tables(in: host(words, width: 220)).first)
        #expect(wrapped.frame.width <= 220 && wrapped.table.frame.width == wrapped.frame.width)
        #expect(wrapped.frame.height > unwrapped.frame.height)
        let scrolled = try #require(tables(in: host(Self.wide, width: 320)).first)
        #expect(scrolled.frame.width == 320 && scrolled.table.frame.width > 700)
        #expect(scrolled.frame.height == scrolled.table.frame.height)
    }

    @Test("An edited or widened table is as tall as it would be opened afresh")
    func heightAfterChange() {
        func table(_ rows: [(String, String)]) -> String {
            "<table><tr><th>Service</th><th>p95</th></tr>"
                + rows.map { "<tr><td>\($0)</td><td>\($1)</td></tr>" }.joined() + "</table>"
        }
        let short = table([("Search", "95 ms")])
        let edited = table([("Search", "410 ms, was 95"), ("Sync", "120 ms")])
        let wrapping = table([("Search over every room at once, in all of its history", "95 ms")])
        for (before, after) in [((short, 400.0), (edited, 400.0)), ((wrapping, 220), (wrapping, 700))] {
            let row = NSHostingView(rootView: content(before.0, width: before.1))
            let window = offscreenWindow(row.fittingSize)
            defer { window.close() }
            window.contentView = row
            row.layoutSubtreeIfNeeded()
            row.rootView = content(after.0, width: after.1)
            row.layoutSubtreeIfNeeded()
            #expect(row.fittingSize == host(after.0, width: after.1).fittingSize)
        }
    }

    @Test("Numbers end where their column does, digits under digits, and text starts where its column does")
    func alignment() throws {
        let html =
            "<table><tr><th>Name</th><th>Total</th></tr><tr><td>zz</td><td>1111</td></tr>"
            + "<tr><td>bbb</td><td>8888</td></tr></table>"
        let table = try #require(tables(in: host(html, width: 500)).first?.table)
        let layout = try #require(table.layoutManager)
        let text = table.string as NSString
        func box(_ word: String) -> NSRect {
            layout.boundingRect(
                forGlyphRange: layout.glyphRange(
                    forCharacterRange: text.range(of: word), actualCharacterRange: nil),
                in: table.textContainer!)
        }
        #expect(box("1111").width > 0 && abs(box("1111").width - box("8888").width) < 0.01)
        #expect(abs(box("1111").maxX - box("8888").maxX) < 0.01 && abs(box("1111").maxX - box("Total").maxX) < 0.01)
        #expect(box("zz").minX == box("bbb").minX && box("zz").minX == box("Name").minX)
    }

    @Test("A message with a table keeps its first height, and the table stands as far from the text as a code block")
    func rowHeight() {
        func height(_ html: String) -> CGFloat { host(html, width: 400).frame.height }
        let row = host("<p>Before</p>\(Self.services)<p>After</p>", width: 400)
        let window = offscreenWindow(row.frame.size)
        defer { window.close() }
        window.contentView = row
        row.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(row.fittingSize.height == row.frame.height)
        let table = tables(in: row).first
        #expect(table?.frame.height ?? 0 > 60)
        let code = "<pre><code>let a = 1</code></pre>"
        #expect(
            row.frame.height - height(Self.services) == height("<p>Before</p>\(code)<p>After</p>") - height(code))
    }

    @Test("A selection across cells copies with tabs between them, and a table copies whole as lines")
    func copying() throws {
        let table = try #require(tables(in: host(Self.services, width: 500)).first?.table)
        #expect(table.copyableText(for: NSRange()) == "Service\tOwner\tp95\nbilling\t@Maya\t180 ms\nweb\t\t95 ms")
        let text = table.string as NSString
        let start = text.range(of: "ling").location
        table.setSelectedRange(NSRange(location: start, length: NSMaxRange(text.range(of: "web")) - start))
        #expect(NativeMessageMenu.selectedText(in: table) == "ling\t@Maya\t180 ms\nweb")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(table.writeSelection(to: pasteboard, types: table.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == "ling\t@Maya\t180 ms\nweb")
        #expect(pasteboard.types?.contains(.rtf) == false)
    }

    @Test("Only a message's own row draws a table")
    func previews() {
        for view in [AnyView(body(Self.services, messageID: nil)), AnyView(body(Self.services).lineLimit(8))] {
            let host = NSHostingView(rootView: view.frame(width: 500))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            #expect(tables(in: host).isEmpty)
        }
    }

    @Test("VoiceOver reads a table row by row with its columns' names, and its links open")
    func voiceOver() throws {
        var opened: [URL] = []
        let host = NSHostingView(rootView: body(Self.services) { opened.append($0) }.frame(width: 500))
        let window = offscreenWindow(host.fittingSize)
        defer { window.close() }
        window.contentView = host
        VoiceOver.listen()
        defer { VoiceOver.done() }
        #expect(!accessible("Service, Owner, p95", in: host).isEmpty)
        #expect(!accessible("Service: billing, Owner: @Maya, p95: 180 ms", in: host).isEmpty)
        #expect(!accessible("Service: web, p95: 95 ms", in: host).isEmpty)
        let link = accessible("web", in: host).first { $0.accessibilityRole?() == .link }
        #expect(link?.accessibilityPerformPress?() == true)
        #expect(opened == [URL(string: "https://example.org/web")!])
    }

    private final class Wheel: NSView {
        var turned: [CGFloat] = []
        override func scrollWheel(with event: NSEvent) { turned.append(event.scrollingDeltaY) }
    }

    private func turn(_ view: NSView, x: Int32, y: Int32, phase: Int64 = 0, momentum: Int64 = 0) throws {
        let event = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        view.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
    }

    @Test("The timeline keeps every scroll that isn't sideways, over a table as anywhere")
    func scrolling() throws {
        let row = host(Self.wide, width: 320)
        let timeline = Wheel(frame: row.frame)
        timeline.addSubview(row)
        let scroll = try #require(tables(in: row).first)
        try turn(scroll.table, x: 0, y: -20)
        // One gesture, up and slightly aside, then its momentum.
        try turn(scroll.table, x: -2, y: -30, phase: 1)
        try turn(scroll.table, x: -9, y: -3, phase: 2)
        try turn(scroll.table, x: -9, y: -1, momentum: 2)
        #expect(timeline.turned == [-20, -30, -3, -1])
        #expect(scroll.contentView.bounds.minX == 0)
        try turn(scroll.table, x: -40, y: -3)
        #expect(timeline.turned.count == 4)
        let fits = host(Self.services, width: 500)
        timeline.addSubview(fits)
        try turn(try #require(tables(in: fits).first).table, x: -40, y: -3)
        #expect(timeline.turned.last == -3 && timeline.turned.count == 5)
    }

    @Test("What covers the timeline covers the tables in it")
    func covered() throws {
        let row = host(Self.services, width: 500)
        let timeline = TimelineScrollView(frame: row.frame)
        timeline.documentView = row
        let table = try #require(tables(in: row).first?.table)
        #expect(!table.effectivelyCovered)
        timeline.isCovered = true
        #expect(table.effectivelyCovered)
    }
}
