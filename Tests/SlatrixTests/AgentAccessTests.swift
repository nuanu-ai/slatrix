import Foundation
import Testing

@testable import Slatrix

struct AgentAccessTests {
    // capability: agents.access
    @Test("Settings counts only what the CLI can actually read and send to, direct messages apart from channels")
    func effectiveChannels() {
        let rooms = [
            ChatRoom(id: "!a:test", name: "general"),
            ChatRoom(id: "!b:test", name: "news", canPostMessages: false),
            ChatRoom(id: "!c:test", name: "later", membership: "invite"),
            ChatRoom(id: "!d:test", name: "Alex", isDirect: true),
        ]
        var access = AgentAccess(
            enabled: true, permissions: Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, .write) }))
        #expect(access.summary(in: rooms) == "2 channels · 1 DM · 2 can send")
        #expect(access.summary(in: Array(rooms.prefix(3))) == "2 channels · 1 can send")
        #expect(access.summary(in: Array(rooms.suffix(2))) == "1 DM · 1 can send")
        access.enabled = false
        #expect(access.channelCounts(in: rooms).allowed == 0)
    }

    // capability: agents.access
    @Test(
        "permission(for:) grants read/write on joined channels and direct messages and rejects disabled, non-joined and spaces"
    )
    func permissionPolicy() {
        let publicRead = ChatRoom(id: "!pub-r:example.org", name: "general")
        let privateWrite = ChatRoom(id: "!priv-w:example.org", name: "ops", isPrivate: true)
        let explicitOff = ChatRoom(id: "!off:example.org", name: "random")
        let unlisted = ChatRoom(id: "!unlisted:example.org", name: "watercooler")
        let space = ChatRoom(id: "!space:example.org", name: "Engineering", isSpace: true)
        let dm = ChatRoom(id: "!dm:example.org", name: "Alice", isDirect: true)
        let invited = ChatRoom(id: "!inv:example.org", name: "secret", membership: "invite")
        let left = ChatRoom(id: "!left:example.org", name: "archive", membership: "leave")
        let banned = ChatRoom(id: "!ban:example.org", name: "nope", membership: "ban")
        let knocked = ChatRoom(id: "!knock:example.org", name: "lobby", membership: "knock")

        #expect(AgentAccess().permission(for: privateWrite) == .off)
        let permissions: [String: AgentPermission] = [
            publicRead.id: .read,
            privateWrite.id: .write,
            explicitOff.id: .off,
            space.id: .write,
            dm.id: .write,
            invited.id: .write,
            left.id: .write,
            banned.id: .write,
            knocked.id: .write,
        ]

        let active = AgentAccess(enabled: true, permissions: permissions)
        #expect(active.permission(for: publicRead) == .read)
        #expect(active.permission(for: privateWrite) == .write)
        #expect(active.permission(for: explicitOff) == .off)
        #expect(active.permission(for: unlisted) == .off)
        #expect(active.permission(for: space) == .off)
        #expect(active.permission(for: dm) == .write)
        #expect(active.permission(for: invited) == .off)
        #expect(active.permission(for: left) == .off)
        #expect(active.permission(for: banned) == .off)
        #expect(active.permission(for: knocked) == .off)

        let disabled = AgentAccess(enabled: false, permissions: permissions)
        #expect(disabled.permission(for: publicRead) == .off)
        #expect(disabled.permission(for: privateWrite) == .off)
    }

    // capability: agents.direct.start
    @Test("Access saved before agents could start direct messages opens as it was, with starting them off")
    func savedBefore() throws {
        let saved = #"{"alias":"","enabled":true,"permissions":{"!dev:example.org":"write"}}"#
        let access = try JSONDecoder().decode(AgentAccess.self, from: Data(saved.utf8))
        #expect(access == AgentAccess(enabled: true, permissions: ["!dev:example.org": .write]))
        #expect(access.startsDirect != true)
    }
}
