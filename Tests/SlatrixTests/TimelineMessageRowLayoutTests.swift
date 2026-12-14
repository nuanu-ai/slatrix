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

    // capability: message.pin
    @Test(
        "A pin arriving late does not resize the row or move its message", arguments: MessageDensity.allCases,
        [false, true])
    func latePinKeepsMessageInPlace(density: MessageDensity, grouped: Bool) throws {
        let suiteName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appearance = AppearanceStore(defaults: defaults)
        appearance.density = density
        let message = ChatMessage(
            id: "$row", roomID: "!room:example.org", senderID: "@sam:example.org", senderName: "Sam",
            body: "The staging deploy is green", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        func row(pinned: Bool) -> some View {
            MessageRow(message: message, grouped: grouped, isPinned: pinned, timeLabel: "10:00 AM")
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
