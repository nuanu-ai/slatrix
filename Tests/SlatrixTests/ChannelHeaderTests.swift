import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
struct ChannelHeaderTests {
    private let you = ChatUser(id: "@you:example.org", name: "You")
    private let alex = ChatUser(id: "@alex:example.org", name: "Alex")
    private let julia = ChatUser(id: "@julia:example.org", name: "Julia")
    private let sam = ChatUser(id: "@sam:example.org", name: "Sam")
    private let kim = ChatUser(id: "@kim:example.org", name: "Kim")

    @Test("A direct message with one other person shows that person; a channel or group DM shows a facepile")
    func oneToOne() {
        #expect(ConversationHeader.isOneToOne(ChatRoom(id: "!dm", name: "Alex", isDirect: true, memberCount: 2)))
        #expect(
            !ConversationHeader.isOneToOne(ChatRoom(id: "!group", name: "Alex, Sam", isDirect: true, memberCount: 3)))
        #expect(!ConversationHeader.isOneToOne(ChatRoom(id: "!pair", name: "Pair", memberCount: 2)))
    }

    @Test("The facepile puts other people before you and stops at three")
    func faces() {
        #expect(ConversationHeader.faces([you, alex, julia, sam, kim], me: you.id) == [alex, julia, sam])
        #expect(ConversationHeader.faces([you, alex], me: you.id) == [alex, you])
    }

    private func menu(
        _ room: ChatRoom, isPreview: Bool = false, run: @escaping (ChannelHeader.Action) -> Void = { _ in }
    )
        -> [MessageMenuCommand]
    {
        ChannelHeader.menu(for: room, isPreview: isPreview, perform: run)
    }

    // capability: home.star-toggle
    @Test("⋮ stars and unstars the channel")
    func star() throws {
        var ran: [ChannelHeader.Action] = []
        let room = ChatRoom(id: "!team", name: "Team")
        try #require(menu(room) { ran.append($0) }.first { $0.title == "Star channel" }).perform()
        #expect(ran == [.star])
        var starred = room
        starred.favorite = true
        let titles = menu(starred).map(\.title)
        #expect(titles.contains("Unstar channel") && !titles.contains("Star channel"))
    }

    // capability: channel.leave
    @Test("Every ⋮ item does something of its own, and Leave comes last behind a separator")
    func items() {
        var ran: [ChannelHeader.Action] = []
        let items = menu(ChatRoom(id: "!team", name: "Team")) { ran.append($0) }
        let actions = items.filter { !$0.isSeparator }
        for item in actions { item.perform() }
        #expect(Set(ran).count == actions.count)
        #expect(items.last?.title == "Leave channel" && items.last?.isDestructive == true)
        #expect(items.dropLast().last?.isSeparator == true)
    }

    // capability: agents.access
    @Test("Joined channels and direct messages open agent access from More")
    func agentAccess() throws {
        for room in [
            ChatRoom(id: "!team", name: "Team"),
            ChatRoom(id: "!ops", name: "Ops", isPrivate: true),
            ChatRoom(id: "!dm", name: "Alex", isDirect: true),
        ] {
            var ran: [ChannelHeader.Action] = []
            let items = menu(room) { ran.append($0) }
            let item = try #require(items.first { $0.title == "Agent Access…" })
            #expect(item.isEnabled)
            item.perform()
            #expect(ran == [.agentAccess])
        }
    }

    @Test("⋮ omits Agent Access… in previews and for spaces or non-joined rooms")
    func agentAccessOmitted() {
        let ineligible: [(ChatRoom, Bool)] = [
            (ChatRoom(id: "!team", name: "Team"), true),
            (ChatRoom(id: "!space", name: "Engineering", isSpace: true), false),
            (ChatRoom(id: "!invite", name: "Secret", membership: "invite"), false),
            (ChatRoom(id: "!left", name: "Archive", membership: "leave"), false),
            (ChatRoom(id: "!banned", name: "Nope", membership: "ban"), false),
            (ChatRoom(id: "!knock", name: "Lobby", membership: "knock"), false),
        ]
        for (room, isPreview) in ineligible {
            #expect(!menu(room, isPreview: isPreview).contains { $0.title == "Agent Access…" })
        }
    }

    /// How many pixels of the toolbar's conversation buttons carry colour; the rest of the capsule is grey.
    private func accentPixels(open panel: ChannelPanel) throws -> Int {
        let room = ChatRoom(id: "!design:example.org", name: "Design")
        let header = ChannelHeader(matrix: .scratch(), room: room, panel: .constant(panel)) { _ in }
        let renderer = ImageRenderer(content: header.environmentObject(AppearanceStore()))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        var count = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5
                else { continue }
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                if channels.max()! - channels.min()! > 0.25 { count += 1 }
            }
        }
        return count
    }

    @Test("An open pane's button keeps its glyph, in the accent", arguments: [ChannelPanel.files, .pins])
    func openPaneGlyph(panel: ChannelPanel) throws {
        let colored = try accentPixels(open: panel)
        #expect(colored > 20)
    }
}
