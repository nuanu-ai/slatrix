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
