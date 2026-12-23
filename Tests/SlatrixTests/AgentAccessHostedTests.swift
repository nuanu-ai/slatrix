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
        let access = AgentAccess(enabled: true, permissions: [rooms[0].id: .read])
        let view = AgentAccessView(
            name: "bot", rooms: rooms, access: access, error: .constant(nil), setEnabled: { _ in },
            setPermission: { _, _ in })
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

    // capability: agents.access
    @Test("A line parts one channel's name and permission from the next one's")
    func linesBetweenChannels() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let rooms = ["general", "releases"].map { ChatRoom(id: "!\($0):example.org", name: $0) }
        let view = AgentAccessView(
            name: "bot", rooms: rooms, access: AgentAccess(enabled: true), error: .constant(nil),
            setEnabled: { _ in }, setPermission: { _, _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 640, height: 420))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("#releases", in: hosting).isEmpty })
        let heights = try rooms.map { room in
            let frame = try #require(accessible("#\(room.name)", in: hosting).first?.accessibilityFrame?())
            return hosting.bounds.height - window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY)).y
        }
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / hosting.bounds.width
        // Halfway between the names and the permissions, from the first channel's middle down to the second's.
        let drawn = (Int(heights[0] * scale)...Int(heights[1] * scale)).map {
            image.colorAt(x: image.pixelsWide / 2, y: $0)
        }
        #expect(drawn.first == drawn.last && drawn.contains { $0 != drawn.first })
    }
}
