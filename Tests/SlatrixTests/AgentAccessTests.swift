import Foundation
import Testing

@testable import Slatrix

struct AgentAccessTests {
    // capability: agents.access
    @Test("Settings counts only the channels the CLI can actually read and send to")
    func effectiveChannels() {
        let rooms = [
            ChatRoom(id: "!a:test", name: "general"),
            ChatRoom(id: "!b:test", name: "news", canPostMessages: false),
            ChatRoom(id: "!c:test", name: "later", membership: "invite"),
            ChatRoom(id: "!d:test", name: "Alex", isDirect: true),
        ]
        var access = AgentAccess(
            alias: "bot", enabled: true,
            permissions: Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, .write) }))
        let counts = access.channelCounts(in: rooms)
        #expect(counts.allowed == 2)
        #expect(counts.writable == 1)
        access.enabled = false
        #expect(access.channelCounts(in: rooms).allowed == 0)
    }

    // capability: agents.access
    @Test("validAlias accepts short lowercase ASCII slugs and rejects invalid characters, prefixes, or lengths")
    func aliasValidation() {
        let valid = [
            "a",
            "0",
            "work",
            "team_ops",
            "corp-eu.2",
            "a1._-z9",
            String(repeating: "a", count: 32),
        ]
        for alias in valid {
            #expect(AgentAccess(alias: alias).validAlias, "expected valid alias: \(alias)")
        }

        let invalid = [
            "",
            "Work",
            "WORK",
            "my work",
            " work",
            "work ",
            "work\n",
            "work/sub",
            "work:1",
            "@alice:example.org",
            "café",
            "абв",
            ".",
            "..",
            ".hidden",
            "-flag",
            "_lead",
            String(repeating: "a", count: 33),
        ]
        for alias in invalid {
            #expect(!AgentAccess(alias: alias).validAlias, "expected invalid alias: \(alias)")
        }
    }

    // capability: agents.access
    @Test(
        "permission(for:) grants read/write on joined channels and rejects disabled, invalid alias, non-joined, spaces, and DMs"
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

        let active = AgentAccess(alias: "work", enabled: true, permissions: permissions)
        #expect(active.permission(for: publicRead) == .read)
        #expect(active.permission(for: privateWrite) == .write)
        #expect(active.permission(for: explicitOff) == .off)
        #expect(active.permission(for: unlisted) == .off)
        #expect(active.permission(for: space) == .off)
        #expect(active.permission(for: dm) == .off)
        #expect(active.permission(for: invited) == .off)
        #expect(active.permission(for: left) == .off)
        #expect(active.permission(for: banned) == .off)
        #expect(active.permission(for: knocked) == .off)

        let disabled = AgentAccess(alias: "work", enabled: false, permissions: permissions)
        #expect(disabled.permission(for: publicRead) == .off)
        #expect(disabled.permission(for: privateWrite) == .off)

        for badAlias in ["", "Bad", "a/b", ".."] {
            let invalid = AgentAccess(alias: badAlias, enabled: true, permissions: permissions)
            #expect(invalid.permission(for: publicRead) == .off)
            #expect(invalid.permission(for: privateWrite) == .off)
        }
    }
}
