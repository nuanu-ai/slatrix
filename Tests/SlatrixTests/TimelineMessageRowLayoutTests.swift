import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
struct TimelineMessageRowLayoutTests {
    private func body(in view: NSView) -> MessageTextView? {
        (view as? MessageTextView) ?? view.subviews.lazy.compactMap { body(in: $0) }.first
    }

    private func geometry<Content: View>(of host: NSHostingView<Content>) throws -> (height: CGFloat, body: CGRect) {
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let text = try #require(body(in: host))
        return (host.frame.height, text.convert(text.bounds, to: host))
    }

    private func drawing<Content: View>(of host: NSHostingView<Content>) throws -> NSBitmapImageRep {
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// The box around the pixels that differ between two drawings of a row `width` points wide, in points.
    private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, width: CGFloat) throws -> CGRect? {
        try #require(a.pixelsWide == b.pixelsWide && a.pixelsHigh == b.pixelsHigh)
        let scale = CGFloat(a.pixelsWide) / width
        var box = CGRect.null
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) {
                box = box.union(
                    CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1 / scale, height: 1 / scale))
            }
        }
        return box.isNull ? nil : box
    }

    private func message(
        _ body: String = "The staging deploy is green", at time: Date = Date(timeIntervalSince1970: 1_800_000_000)
    ) -> ChatMessage {
        ChatMessage(
            id: "$row", roomID: "!room:example.org", senderID: "@sam:example.org", senderName: "Sam", body: body,
            timestamp: time)
    }

    private func withAppearance(_ density: MessageDensity, _ body: @MainActor (AppearanceStore) throws -> Void) throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = density
        try body(appearance)
    }

    @Test(
        "Each break is wider than the last: a wrapped line, a line break, a paragraph, a message, another sender",
        arguments: MessageDensity.allCases, [CGFloat(1), 1.1])
    func readingRhythm(density: MessageDensity, zoom: CGFloat) throws {
        try withAppearance(density) { appearance in
            let first = """
                Invoices for March are generated on the new pipeline and match the old totals to the very last cent.
                Second line.

                Third paragraph.
                """
            // Compact never groups.
            let grouped = density == .comfortable
            let host = NSHostingView(
                rootView: VStack(spacing: 0) {
                    MessageRow(message: message(first))
                    MessageRow(message: message("Fourth, a message."), grouped: grouped)
                    MessageRow(message: message("Fifth, from someone else."))
                }.frame(width: 480 * zoom).environmentObject(appearance).environment(\.metrics, Metrics(zoom: zoom)))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            @MainActor func texts(_ view: NSView) -> [MessageTextView] {
                (view as? MessageTextView).map { [$0] } ?? view.subviews.flatMap(texts)
            }
            @MainActor func baseline(_ word: String) throws -> CGFloat {
                let view = try #require(texts(host).first { $0.string.contains(word) })
                let layout = try #require(view.layoutManager)
                let glyph = layout.glyphIndexForCharacter(at: (view.string as NSString).range(of: word).location)
                let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                return view.convert(NSPoint(x: 0, y: line.minY + layout.location(forGlyphAt: glyph).y), to: host).y
            }
            let lines = try ["Invoices", "cent", "Second", "Third", "Fourth", "Fifth"].map(baseline)
            let gaps = zip(lines.dropFirst(), lines).map { ($0 - $1) / zoom }
            let (wrapped, lineBreak, paragraph, next, sender) = (gaps[0], gaps[1], gaps[2], gaps[3], gaps[4])
            // Told apart at a glance: bots send lists of facts with nothing but line breaks between them.
            #expect(lineBreak >= wrapped + 2.5, "\(gaps)")
            #expect(paragraph >= lineBreak + 3, "\(gaps)")
            // Every compact message starts with a name, which sets it apart at a tighter gap.
            #expect(next >= paragraph + (grouped ? 1.5 : 0), "\(gaps)")
            // The name takes a line of its own, with more air above it than between messages.
            if grouped { #expect(sender >= next + wrapped + 4, "\(gaps)") }
        }
    }

    // capability: message.pin
    @Test(
        "Pin and saved marks sit after the time on a header, and otherwise in the gutter, where a hovered time replaces them",
        arguments: MessageDensity.allCases, [false, true])
    func marks(density: MessageDensity, grouped: Bool) throws {
        try withAppearance(density) { appearance in
            @MainActor func row(pinned: Bool = false, saved: Bool = false, hovered: Bool = false) -> some View {
                MessageRow(
                    message: message(), grouped: grouped, isSaved: saved, isPinned: pinned, hovered: hovered,
                    timeLabel: "10:00 AM"
                ).frame(width: 420).environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
            }
            let host = NSHostingView(rootView: row())
            let text = try geometry(of: host).body
            let plain = try drawing(of: host)
            for (pinned, saved) in [(true, false), (false, true)] {
                host.rootView = row(pinned: pinned, saved: saved)
                let mark = try #require(try difference(plain, try drawing(of: host), width: 420))
                if density == .comfortable && !grouped {
                    #expect(mark.minX > text.minX && mark.maxY <= text.minY)
                } else {
                    #expect(mark.maxX <= text.minX - 8)
                }
            }
            guard density == .comfortable, grouped else { return }
            // Rows made hovered, past the fade.
            let hovered = try drawing(of: NSHostingView(rootView: row(hovered: true)))
            let marked = try drawing(of: NSHostingView(rootView: row(pinned: true, saved: true, hovered: true)))
            #expect(try difference(hovered, marked, width: 420) == nil)
        }
    }

    @Test(
        "A message just sent, edited or deleted draws at once as it will once confirmed",
        arguments: MessageDensity.allCases)
    func pendingDrawsAtFullStrength(density: MessageDensity) throws {
        try withAppearance(density) { appearance in
            @MainActor func row(_ message: ChatMessage) -> some View {
                MessageRow(message: message, own: true, timeLabel: "10:00 AM").frame(width: 420)
                    .environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
            }
            let now = Date()
            var sending = message(at: now)
            sending.sendState = "sending"
            var editing = message()
            editing.pendingChange = .editing
            var deleting = message()
            deleting.isRedacted = true
            var deleted = deleting
            deleting.pendingChange = .deleting
            deleted.pendingChange = nil
            for (pending, settled) in [(sending, message(at: now)), (editing, message()), (deleting, deleted)] {
                let before = try drawing(of: NSHostingView(rootView: row(pending)))
                let after = try drawing(of: NSHostingView(rootView: row(settled)))
                #expect(try difference(before, after, width: 420) == nil)
            }
        }
    }

    @Test("The clock of an edit still going is back as soon as the pointer leaves the row")
    func hoverKeepsSendingClock() async throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = .comfortable
        func row(editing: Bool = true, hovered: Bool = false) -> some View {
            var message = message()
            if editing { message.pendingChange = .editing }
            return MessageRow(message: message, grouped: true, own: true, hovered: hovered, timeLabel: "10:00 AM")
                .frame(width: 420).environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
        }
        let host = NSHostingView(rootView: row(editing: false))
        let window = offscreenWindow(NSSize(width: 420, height: 60))
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        let settled = try drawing(of: host)
        func showsClock() throws -> Bool { try difference(settled, try drawing(of: host), width: 420) != nil }
        host.rootView = row()
        try #require(try !showsClock())
        try #require(await eventually { (try? showsClock()) == true })
        host.rootView = row(hovered: true)
        _ = try drawing(of: host)
        host.rootView = row()
        #expect(try showsClock())
    }

    // capability: message.pin
    @Test(
        "A pin or saved mark arriving late does not resize the row or move its message",
        arguments: MessageDensity.allCases, [false, true])
    func lateMarksKeepMessageInPlace(density: MessageDensity, grouped: Bool) throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = density
        let message = ChatMessage(
            id: "$row", roomID: "!room:example.org", senderID: "@sam:example.org", senderName: "Sam",
            body: "The staging deploy is green", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        func row(pinned: Bool) -> some View {
            MessageRow(message: message, grouped: grouped, isSaved: pinned, isPinned: pinned, timeLabel: "10:00 AM")
                .frame(width: 420).environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
        }
        let host = NSHostingView(rootView: row(pinned: false))
        let before = try geometry(of: host)
        host.rootView = row(pinned: true)
        let after = try geometry(of: host)
        #expect(after.height == before.height)
        #expect(after.body == before.body)
    }

    // capability: message.pin
    @Test("The pin on a compact reply shows beside the reply itself")
    func compactReplyPinBesideBody() throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = .compact
        let message = ChatMessage(
            id: "$reply", roomID: "!room:example.org", senderID: "@sam:example.org", senderName: "Sam",
            body: "The staging deploy is green", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let preview = ChatReplyPreview(
            state: .ready, eventID: "$quoted", senderID: "@bo:example.org", senderName: "Bo", body: "How did it go?")
        let quote = ReplyPreviewView(matrix: MatrixService.scratch(), message: message, preview: preview, origin: nil)
        func row(pinned: Bool) -> some View {
            MessageRow(message: message, isPinned: pinned, replyPreview: quote)
                .frame(width: 420).environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
        }
        let host = NSHostingView(rootView: row(pinned: false))
        func bitmap() throws -> NSBitmapImageRep {
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }
        _ = try geometry(of: host)
        let unpinned = try bitmap()
        host.rootView = row(pinned: true)
        let reply = try geometry(of: host).body
        let pinned = try bitmap()
        try #require(pinned.pixelsWide == unpinned.pixelsWide && pinned.pixelsHigh == unpinned.pixelsHigh)
        let scale = CGFloat(pinned.pixelsWide) / host.bounds.width
        let gutter = 0..<Int(reply.minX * scale)
        let changedRows = (0..<pinned.pixelsHigh).filter { y in
            gutter.contains { x in pinned.colorAt(x: x, y: y) != unpinned.colorAt(x: x, y: y) }
        }
        let top = CGFloat(try #require(changedRows.first)) / scale
        let bottom = CGFloat(try #require(changedRows.last)) / scale
        #expect(top >= reply.minY)
        #expect(bottom < reply.maxY)
    }

    // capability: people.names
    @Test("Learning a sender's name does not resize the row or move its message")
    func senderNameKeepsMessageInPlace() throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = .comfortable
        let id = "@someone-with-a-long-name:a-homeserver-with-a-long-name.example.org"
        var message = ChatMessage(
            id: "$row", roomID: "!room:example.org", senderID: id, senderName: id,
            body: "The staging deploy is green", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        func row(_ message: ChatMessage) -> some View {
            MessageRow(message: message, timeLabel: "10:00 AM")
                .frame(width: 420).environmentObject(appearance).environment(\.metrics, Metrics(zoom: 1))
        }
        let host = NSHostingView(rootView: row(message))
        let before = try geometry(of: host)
        message.senderName = "Sam"
        host.rootView = row(message)
        let after = try geometry(of: host)
        #expect(after.height == before.height)
        #expect(after.body == before.body)
    }
}
