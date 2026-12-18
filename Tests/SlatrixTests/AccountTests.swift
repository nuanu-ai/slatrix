import Foundation
import Testing

@testable import Slatrix

@MainActor
struct AccountTests {
    // capability: accounts.switch
    @Test("Adding an account keeps the first one available, switching returns to its conversation")
    func independentSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.appendingPathComponent("sessions")),
            roots: [root, root.appendingPathComponent("cache")])
        let first = accounts.current
        first.user = ChatUser(id: "@owner:example.org", name: "Owner")
        first.selectedRoomID = "!original:example.org"
        accounts.add()
        let second = accounts.current
        #expect(second !== first)
        #expect(second.selectedRoomID == nil)
        second.user = ChatUser(id: "@bot:example.org", name: "Agent")
        accounts.select(first)
        #expect(accounts.current.selectedRoomID == "!original:example.org")
        #expect(accounts.services.contains { $0 === second })
    }

    // capability: agents.cli
    @Test("Only an enabled account can post to its selected channel while the owner is in another conversation")
    func agentRouting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.appendingPathComponent("sessions")),
            roots: [root, root.appendingPathComponent("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:localhost", name: "Owner")
        accounts.add()
        let bot = accounts.current
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        _ = try await client.joinRoomById(roomId: server.room)
        let storeID = UUID().uuidString
        _ = try SessionStores.create(storeID, roots: [root, root.appendingPathComponent("cache")])
        bot.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: "@me:localhost", name: "Bot"),
            storeID: storeID)
        bot.rooms = [ChatRoom(id: server.room, name: "dev")]
        bot.selectedRoomID = "!elsewhere:localhost"
        var access = AgentAccess(alias: "claude-agent", enabled: true, permissions: [server.room: .read])
        try accounts.save(access, for: bot)
        accounts.select(owner)
        let args = ["send", "--as", "claude-agent", "#dev", "hello"]
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        access.permissions[server.room] = .write
        try accounts.save(access, for: bot)
        let names = try await accounts.execute(["identities"])
        #expect(
            try JSONDecoder().decode([[String: String]].self, from: Data(names.utf8)).map { $0["id"] } == [
                "claude-agent"
            ])
        bot.rooms[0].canPostMessages = false
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        let rooms = try await accounts.execute(["rooms", "--as", "claude-agent"])
        #expect(try JSONDecoder().decode([[String: String]].self, from: Data(rooms.utf8)).first?["access"] == "read")
        bot.rooms[0].canPostMessages = true
        let other = ChatRoom(id: "!other:localhost", name: "dev")
        bot.rooms.append(other)
        access.permissions[other.id] = .write
        try accounts.save(access, for: bot)
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        _ = try await accounts.execute(["send", "--as", "claude-agent", server.room, "hello"])
        bot.rooms.removeLast()
        #expect(accounts.current === owner)
        #expect(bot.selectedRoomID == "!elsewhere:localhost")
        let history = try await accounts.execute(["read", "--as", "claude-agent", "#dev", "--limit", "1"])
        #expect(try JSONDecoder().decode([AgentMessage].self, from: Data(history.utf8)).map(\.body) == ["hello"])
        accounts.select(bot)
        #expect(accounts.senderName == "claude-agent")
        access.enabled = false
        try accounts.save(access, for: bot)
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        #expect(accounts.senderName == "@me:localhost")
        #expect(server.bodies == ["hello"])
    }

    // capability: accounts.switch
    @Test("Cancelling Add Account returns to the previous account and discards only the unfinished sign-in")
    func cancel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.appendingPathComponent("credentials")),
            roots: [root, root.appendingPathComponent("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        accounts.add()
        let agent = accounts.current
        agent.user = ChatUser(id: "@bot:example.org", name: "Bot")
        accounts.add()
        let unfinished = accounts.current
        accounts.cancelAdding()
        #expect(accounts.current === agent)
        #expect(!accounts.services.contains { $0 === unfinished })
    }

    // capability: agents.access
    @Test("A channel grants access to its own joined agent account, even with a different local room name")
    func channelAccess() throws {
        let root = try TemporaryDirectory()
        let roots = [root.path("support"), root.path("cache")]
        let accounts = Accounts(credentials: SecureSessionStore(file: root.path("sessions")), roots: roots)
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let room = ChatRoom(id: "!project:example.org", name: "project")
        owner.rooms = [room]
        accounts.add()
        let bot = accounts.current
        let store = UUID().uuidString
        _ = try SessionStores.create(store, roots: roots)
        bot.configureRoomOpenForChecks(
            client: FakeClient(), roomList: FakeRoomListService(),
            user: ChatUser(id: "@bot:example.org", name: "Bot"), storeID: store)
        accounts.select(owner)
        let other = ChatRoom(id: "!other:example.org", name: room.name)
        bot.rooms = [other]
        try accounts.save(AgentAccess(alias: "bot", enabled: true, permissions: [other.id: .read]), for: bot)
        #expect(accounts.channelAgents(in: room.id).isEmpty)
        bot.rooms.append(ChatRoom(id: room.id, name: "internal"))
        let agent = try #require(accounts.channelAgents(in: room.id).first)
        try accounts.setPermission(.write, for: agent, in: room.id)
        #expect(accounts.access(for: bot).permissions == [other.id: .read, room.id: .write])
        #expect(accounts.current === owner && accounts.access(for: owner).permissions.isEmpty)
        bot.rooms[1].canPostMessages = false
        let restricted = try #require(accounts.channelAgents(in: room.id).first)
        #expect(restricted.permission == .write && !restricted.canPost)
        #expect(accounts.access(for: bot).permission(for: bot.rooms[1]) == .read)
        try accounts.setPermission(.read, for: restricted, in: room.id)
        bot.rooms[1].canPostMessages = true
        #expect(accounts.access(for: bot).permission(for: bot.rooms[1]) == .read)
        bot.rooms[1].canPostMessages = false
        #expect(throws: MatrixServiceError.self) { try accounts.setPermission(.write, for: agent, in: room.id) }
        try accounts.setPermission(.off, for: agent, in: room.id)
        #expect(accounts.access(for: bot).permissions[room.id] == nil)
        bot.rooms[1].isDirect = true
        #expect(accounts.channelAgents(in: room.id).isEmpty)
        #expect(throws: MatrixServiceError.self) { try accounts.setPermission(.read, for: agent, in: room.id) }
    }
}
