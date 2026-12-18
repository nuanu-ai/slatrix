import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
@Suite(.tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct AgentAccessHostedTests {
    // capability: agents.access
    @Test("VoiceOver can distinguish identically named channels when granting access")
    func duplicateChannels() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let rooms = ["!one:example.org", "!two:example.org"].map { ChatRoom(id: $0, name: "general") }
        let access = AgentAccess(alias: "bot", enabled: true, permissions: [rooms[0].id: .read])
        let view = AgentAccessView(
            accountID: "@bot:example.org", rooms: rooms, access: access, identityError: { _ in nil },
            error: .constant(nil), save: { _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1.5)))
        let window = offscreenWindow(NSSize(width: 850, height: 920))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("Copy Setup Prompt", in: hosting).isEmpty })
        for room in rooms {
            #expect(!accessible("#general, \(room.id)", in: hosting).isEmpty)
        }
    }
}
