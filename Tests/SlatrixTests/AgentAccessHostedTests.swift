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

    // capability: agents.direct
    @Test("A direct message is listed under the person's name, with no # before it")
    func directMessage() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let rooms = [
            ChatRoom(id: "!dev:example.org", name: "dev"),
            ChatRoom(id: "!anna:example.org", name: "Anna", isDirect: true),
        ]
        let view = AgentAccessView(
            name: "bot", rooms: rooms, access: AgentAccess(enabled: true), error: .constant(nil),
            setEnabled: { _ in }, setPermission: { _, _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 600, height: 600))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("#dev", in: hosting).isEmpty })
        #expect(!accessible("Anna", in: hosting).isEmpty && accessible("#Anna", in: hosting).isEmpty)
    }

    // capability: agents.direct.start
    @Test("The switch that lets an agent start direct messages is on the page before the account has any")
    func startingDirectMessages() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let chosen = Recorder<Bool>()
        let view = AgentAccessView(
            name: "bot", rooms: [ChatRoom(id: "!dev:example.org", name: "dev")], access: AgentAccess(enabled: true),
            setStartsDirect: { chosen.append($0) }, error: .constant(nil), setEnabled: { _ in },
            setPermission: { _, _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 600, height: 600))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("Start direct messages", in: hosting).isEmpty })
        try #require(accessible("Start direct messages", in: hosting).first as? NSControl).performClick(nil)
        #expect(await eventually { chosen.all == [true] })
    }

    // capability: agents.access
    @Test("A search that finds nothing says so once, with no heading and nothing else under it")
    func searchFindsNothing() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let people = (1...8).map { ChatRoom(id: "!\($0):example.org", name: "Person \($0)", isDirect: true) }
        let view = AgentAccessView(
            name: "bot", rooms: people,
            access: AgentAccess(enabled: true, permissions: ["!gone:example.org": .read]), error: .constant(nil),
            setEnabled: { _ in }, setPermission: { _, _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 600, height: 900))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        let headings = ["Channels", "No channels", "Direct messages", "Saved access"]
        try #require(await eventually { lines(reading: "Person 8", in: hosting) == 1 })
        #expect(headings.map { lines(reading: $0, in: hosting) } == [1, 1, 1, 1])
        func fields(in view: NSView) -> [NSTextField] {
            [view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(fields)
        }
        let field = try #require(fields(in: hosting).first { $0.isEditable })
        try #require(window.makeFirstResponder(field))
        window.firstResponder?.insertText("zzz")
        try #require(await eventually { lines(reading: "No matches", in: hosting) == 1 })
        #expect(headings.map { lines(reading: $0, in: hosting) } == [0, 0, 0, 0])
    }
}

@MainActor
struct AgentAccessRowTests {
    // capability: agents.access
    @Test("A line parts one channel's name and permission from the next one's")
    func linesBetweenChannels() throws {
        #expect(try lines(in: ["design", "general", "releases"]) == lines(in: ["design"]) + 2)
    }

    /// How many lines cross the middle of the page, halfway between the names and the permissions.
    private func lines(in channels: [String]) throws -> Int {
        let view = AgentAccessView(
            name: "bot", rooms: channels.map { ChatRoom(id: "!\($0):example.org", name: $0) },
            access: AgentAccess(enabled: true), error: .constant(nil), setEnabled: { _ in },
            setPermission: { _, _ in })
        let hosting = NSHostingView(
            rootView: view.environmentObject(AppearanceStore()).environment(\.metrics, Metrics(zoom: 1)))
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: hosting.fittingSize.height)
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let drawn = (0..<image.pixelsHigh).map {
            (image.colorAt(x: image.pixelsWide / 2, y: $0)?.alphaComponent ?? 0) > 0
        }
        return zip([false] + drawn, drawn).count { !$0 && $1 }
    }
}
