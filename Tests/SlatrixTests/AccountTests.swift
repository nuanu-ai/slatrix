import Foundation
import MatrixRustSDK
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
        var access = AgentAccess(enabled: true, permissions: [server.room: .read])
        try accounts.save(access, for: bot)
        accounts.select(owner)
        let args = ["send", "--as", "me", "#dev", "hello"]
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        access.permissions[server.room] = .write
        try accounts.save(access, for: bot)
        let names = try await accounts.execute(["identities"])
        #expect(
            try JSONDecoder().decode([[String: String]].self, from: Data(names.utf8)).map { $0["id"] } == [
                "@me:localhost"
            ])
        bot.rooms[0].canPostMessages = false
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        let rooms = try await accounts.execute(["rooms", "--as", "me"])
        #expect(try JSONDecoder().decode([[String: String]].self, from: Data(rooms.utf8)).first?["access"] == "read")
        bot.rooms[0].canPostMessages = true
        let other = ChatRoom(id: "!other:localhost", name: "dev")
        bot.rooms.append(other)
        access.permissions[other.id] = .write
        try accounts.save(access, for: bot)
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        _ = try await accounts.execute(["send", "--as", "me", server.room, "hello"])
        bot.rooms.removeLast()
        #expect(accounts.current === owner)
        #expect(bot.selectedRoomID == "!elsewhere:localhost")
        let history = try await accounts.execute(["read", "--as", "me", "#dev", "--limit", "1"])
        #expect(try JSONDecoder().decode([AgentMessage].self, from: Data(history.utf8)).map(\.body) == ["hello"])
        accounts.select(bot)
        access.enabled = false
        try accounts.save(access, for: bot)
        await #expect(throws: (any Error).self) { try await accounts.execute(args) }
        #expect(server.bodies == ["hello"])
    }

    // capability: accounts.switch
    @Test("Your own name says who is writing, and the full ID follows only when two accounts share the name")
    func senderName() throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let owner = accounts.current
        owner.user = ChatUser(id: "@sam:example.org", name: "Sam Okafor")
        #expect(accounts.senderName == nil)
        let bot = try accounts.signIn("@bot:example.org", client: FakeClient(), in: root, access: AgentAccess())
        accounts.select(owner)
        #expect(accounts.senderName == "Sam Okafor")
        bot.user?.name = "Sam Okafor"
        #expect(accounts.senderName == "Sam Okafor (@sam:example.org)")
    }

    // capability: agents.cli
    @Test("A channel goes by the name rooms prints, with or without #, and a wrong one is answered with the right ones")
    func channelNames() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let server = try await FakeHomeserver(room: "!agents:localhost", messages: [])
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        _ = try await client.joinRoomById(roomId: server.room)
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: root,
            access: AgentAccess(enabled: true, permissions: [server.room: .write, "!second:localhost": .read]))
        bot.rooms = [ChatRoom(id: server.room, name: "Lab · агенты")]
        bot.rooms.append(ChatRoom(id: "!second:localhost", name: "!closed:localhost"))
        bot.rooms.append(ChatRoom(id: "!hidden:localhost", name: "hidden"))
        for name in ["Lab · агенты", "#Lab · агенты", server.room] {
            _ = try await accounts.execute(["send", "--as", "bot", name, name])
        }
        #expect(server.bodies == ["Lab · агенты", "#Lab · агенты", server.room])

        func refusal(_ args: [String]) async -> String {
            do { return try await accounts.execute(args) } catch { return error.localizedDescription }
        }
        // A channel named like another's ID never gets the messages meant for that one.
        #expect(await refusal(["send", "--as", "bot", "!closed:localhost", "x"]).contains("no channel"))
        let channel = await refusal(["read", "--as", "bot", "Lab"])
        #expect(channel.contains("“Lab”") && channel.contains("Lab · агенты") && !channel.contains("hidden"))
        let account = await refusal(["read", "--as", "nobody", "Lab · агенты"])
        #expect(account.contains("“nobody”") && account.contains("@bot:example.org") && !account.contains("Lab"))
    }

    // capability: agents.access
    @Test("A refusal names the place where the person can change it, and only when they can")
    func wayToAccess() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(), in: root,
            access: AgentAccess(enabled: true, permissions: ["!news:test": .read, "!all:test": .write]))
        bot.rooms = [
            ChatRoom(id: "!news:test", name: "news"), ChatRoom(id: "!all:test", name: "all", canPostMessages: false),
        ]
        func refusal(_ args: [String]) async -> String {
            do { return try await accounts.execute(args) } catch { return error.localizedDescription }
        }
        let place = "Accounts & Agents"
        #expect(await refusal(["read", "--as", "bot", "design"]).contains(place))
        #expect(await refusal(["send", "--as", "bot", "news", "x"]).contains(place))
        #expect(await refusal(["rooms", "--as", "codex"]).contains(place))
        // The server decides who posts here, so no setting in Slatrix would help.
        #expect(await !refusal(["send", "--as", "bot", "all", "x"]).contains(place))
    }

    // capability: agents.react
    @Test("An agent sees who is in a channel and what it is for, and reacts only where it may send")
    func channelPeople() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let room = FakeOpenRoom("!dev:example.org", cached: [])
        room.eventTimestamps = ["$hi": 1_000]
        room.memberList = [
            roomMember("@nikita:example.org", name: "Nikita"), roomMember("@alex:example.org", name: "Alex"),
            roomMember("@left:example.org", membership: .leave),
        ]
        var access = AgentAccess(enabled: true, permissions: [room.id(): .read])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [room]), in: scratch, access: access)
        bot.rooms = [ChatRoom(id: room.id(), name: "dev", topic: "One thread per release")]
        func run(_ args: [String]) async throws -> [[String: String]] {
            try JSONDecoder().decode([[String: String]].self, from: Data(try await accounts.execute(args).utf8))
        }
        #expect(try await run(["rooms", "--as", "bot"]).first?["topic"] == "One thread per release")
        #expect(
            try await run(["members", "--as", "bot", "dev"]) == [
                ["id": "@alex:example.org", "name": "Alex"], ["id": "@nikita:example.org", "name": "Nikita"],
            ])
        let react = ["react", "--as", "bot", "dev", "$hi", "👀"]
        await #expect(throws: (any Error).self) { try await accounts.execute(react) }
        #expect(room.raw.all.isEmpty)
        access.permissions[room.id()] = .write
        try accounts.save(access, for: bot)
        _ = try await accounts.execute(react)
        #expect(room.raw.all.count == 1)
    }

    // capability: agents.files
    @Test("An agent saves the file of a message it can read, and sends one only where it may")
    func files() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let source = try encryptedSource()
        let room = FakeOpenRoom(
            "!dev:example.org",
            cached: [FakeTimelineItem(fileEvent("$file", source: source, filename: "../report.txt"))])
        room.eventTimestamps = ["$text": 1_000]
        room.eventFiles = [
            "$file": FileMessageContent(
                filename: "../report.txt", caption: nil, formattedCaption: nil, source: source, info: nil)
        ]
        let client = FakeClient(rooms: [room])
        client.file = Data("p95".utf8)
        var access = AgentAccess(enabled: true, permissions: [room.id(): .read])
        let bot = try accounts.signIn("@bot:example.org", client: client, in: scratch, access: access)
        bot.rooms = [ChatRoom(id: room.id(), name: "dev")]

        let listed = try JSONDecoder().decode(
            [AgentMessage].self,
            from: Data(try await accounts.execute(["read", "--as", "bot", "dev", "--limit", "1"]).utf8))
        #expect(listed.first?.file?.name == "../report.txt")

        let folder = scratch.path("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let download = ["download", "--as", "bot", "dev", "$file", folder.path]
        _ = try await accounts.execute(download)
        #expect(try String(contentsOf: folder.appendingPathComponent("report.txt"), encoding: .utf8) == "p95")
        await #expect(throws: (any Error).self) {
            try await accounts.execute(["download", "--as", "bot", "dev", "$text", folder.path])
        }

        let mine = scratch.path("mine.txt")
        try Data("mine".utf8).write(to: mine)
        let refusal = await #expect(throws: MatrixServiceError.self) {
            try await accounts.execute(["upload", "--as", "bot", "dev", mine.path])
        }
        #expect(refusal?.localizedDescription.contains("read") == true)

        // Closed to the agent while the file is on its way, the channel gives it nothing.
        client.downloading.arm()
        let late = scratch.path("late")
        try FileManager.default.createDirectory(at: late, withIntermediateDirectories: false)
        let closed = Task { try await accounts.execute(download.dropLast() + [late.path]) }
        #expect(await eventually { client.downloading.isWaiting })
        access.permissions[room.id()] = .off
        try accounts.save(access, for: bot)
        client.downloading.release()
        await #expect(throws: (any Error).self) { try await closed.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: late.path).isEmpty)
    }

    // capability: agents.search
    @Test("An agent finds messages only in channels open to it")
    func search() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let rooms = ["!dev:example.org", "!ops:example.org"].map { FakeOpenRoom($0, cached: []) }
        let client = SearchClient(rooms: rooms)
        client.hits = [("!ops:example.org", "secret launch"), ("!dev:example.org", "launch")]
        let access = AgentAccess(enabled: true, permissions: ["!dev:example.org": .read])
        let bot = try accounts.signIn("@bot:example.org", client: client, in: scratch, access: access)
        bot.rooms = [ChatRoom(id: "!dev:example.org", name: "dev"), ChatRoom(id: "!ops:example.org", name: "ops")]
        func found(_ channels: String...) async throws -> [AgentMessage] {
            try JSONDecoder().decode(
                [AgentMessage].self,
                from: Data(try await accounts.execute(["search", "--as", "bot", "launch"] + channels).utf8))
        }
        let hits = try await found()
        #expect(hits.map(\.body) == ["launch"] && hits.first?.channelName == "dev")
        await #expect(throws: (any Error).self) { try await found("ops") }
    }

    /// Runs a wait as its client does, hearing the answer unless it is gone by then.
    private func hear(
        _ accounts: Accounts, _ args: [String], timeout: String = "60", isGone: Bool = false
    ) async throws -> [AgentMessage] {
        let delivery = AgentDelivery()
        let reply = try await accounts.execute(
            ["wait", "--as", "bot"] + args + ["--timeout", timeout], delivery: delivery)
        if !isGone { try delivery.confirm?() }
        return try JSONDecoder().decode([AgentMessage].self, from: Data(reply.utf8))
    }

    // capability: agents.wait
    @Test("An agent hears each message from others once, and again only if its command was gone by then")
    func wait() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let room = FakeOpenRoom("!dev:example.org", cached: [FakeTimelineItem(textEvent("$old", body: "old"))])
        let access = AgentAccess(enabled: true, permissions: [room.id(): .read])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [room]), in: scratch, access: access)
        bot.rooms = [ChatRoom(id: room.id(), name: "dev")]

        let gone = Task { try await hear(accounts, ["dev", "--after", "$old"], isGone: true) }
        #expect(await eventually { !room.timelines.all.isEmpty })
        room.say("mine", by: "@bot:example.org")
        room.say("hi")
        #expect(try await gone.value.map(\.body) == ["hi"])
        let messages = try await hear(accounts, ["dev"])
        #expect(messages.map(\.body) == ["hi"])
        #expect(messages.first?.channel == room.id() && messages.first?.channelName == "dev")
        #expect(try await accounts.execute(["wait", "--as", "bot", "dev", "--timeout", "1"]) == "[]")

        // A thread is the same one by any of its messages.
        room.eventTimestamps = ["$first": 1_000]
        room.threadRoots = ["$first": "$old"]
        room.say("first", in: "$old")
        #expect(try await hear(accounts, ["dev", "--thread", "$first", "--after", "$hi"]).map(\.body) == ["first"])
        room.say("second", in: "$old")
        room.eventTimestamps["$old"] = 1_000
        #expect(try await hear(accounts, ["dev", "--thread", "$old"]).map(\.body) == ["second"])
        #expect(try await hear(accounts, ["dev"]).map(\.body) == ["first", "second"])

        // A wrong ID moves nothing, and a restarted app goes on from the same place.
        room.say("later")
        await #expect(throws: (any Error).self) { try await hear(accounts, ["dev", "--after", "$nowhere"]) }
        let store = try #require(bot.agentStoreID)
        func restarted() throws -> Accounts {
            let accounts = agents(in: scratch)
            accounts.current.configureRoomOpenForChecks(
                client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
                user: ChatUser(id: "@bot:example.org", name: "Bot"), storeID: store)
            accounts.current.rooms = bot.rooms
            try accounts.save(access, for: accounts.current)
            return accounts
        }
        #expect(try await hear(restarted(), ["dev"]).map(\.body) == ["later"])

        // Starting over would skip what came meanwhile without a word.
        try Data("{".utf8).write(to: scratch.path("data/Sessions/\(store)/agent-places.json"))
        await #expect(throws: (any Error).self) { try await hear(restarted(), ["dev"]) }
    }

    // capability: agents.wait
    @Test("One look brings what is new in every channel, and neither a broken nor a busy one hides the others")
    func lookEverywhere() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let old = { (id: String) in FakeOpenRoom(id, cached: [FakeTimelineItem(textEvent("$old", body: "old"))]) }
        let (dev, ops) = (old("!dev:example.org"), old("!ops:example.org"))
        let access = AgentAccess(enabled: true, permissions: [dev.id(): .read, ops.id(): .read])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [dev, ops]), in: scratch, access: access)
        bot.rooms = [ChatRoom(id: dev.id(), name: "dev"), ChatRoom(id: ops.id(), name: "ops")]

        // What comes to a channel that has no place to go on from would never be told, so its failure is, at once.
        #expect(try await hear(accounts, ["dev"], timeout: "0").isEmpty)
        dev.say("zero")
        ops.buildError = URLError(.notConnectedToInternet)
        await #expect(throws: (any Error).self) { try await hear(accounts, [], timeout: "0") }
        ops.buildError = nil
        #expect(try await hear(accounts, [], timeout: "0").map(\.body) == ["zero"])

        // All of it comes again if the command was gone.
        dev.say("three")
        ops.say("four")
        #expect(try await hear(accounts, [], timeout: "0", isGone: true).map(\.body) == ["three", "four"])
        let both = try await hear(accounts, [], timeout: "0")
        #expect(both.map(\.body) == ["three", "four"] && both.map(\.channelName) == ["dev", "ops"])
        #expect(try await hear(accounts, [], timeout: "0").isEmpty)

        ops.say("once")
        #expect(try await hear(accounts, ["ops", ops.id()], timeout: "0").map(\.body) == ["once"])

        // A channel that can't tell what is new hides nothing of the others, and says so once they are quiet.
        dev.cached = [FakeTimelineItem(textEvent("$far", body: "far"))]
        ops.say("five")
        #expect(try await hear(accounts, [], timeout: "0").map(\.body) == ["five"])
        await #expect(throws: (any Error).self) { try await hear(accounts, [], timeout: "0") }
        #expect(try await hear(accounts, [], timeout: "0").isEmpty)

        // The same goes for a channel that doesn't open any more.
        ops.buildError = URLError(.notConnectedToInternet)
        dev.say("six")
        #expect(try await hear(accounts, [], timeout: "0").map(\.body) == ["six"])
        await #expect(throws: (any Error).self) { try await hear(accounts, [], timeout: "0") }
        ops.buildError = nil

        // A long absence comes in parts, and a busy channel leaves room for a quiet one.
        for number in 0..<120 { dev.say("d\(number)") }
        ops.say("quiet")
        let part = try await hear(accounts, [], timeout: "0").map(\.body)
        #expect(part.count == 100 && part.contains("quiet"))
        let rest = try await hear(accounts, [], timeout: "0").map(\.body)
        #expect((part + rest).filter { $0 != "quiet" } == (0..<120).map { "d\($0)" })

        // Long messages make an answer shorter, or it would be more than the app can send.
        let long = String(repeating: "\\", count: 245_000)
        let lines = (0..<4).map { "line \($0)" }
        for body in [long, "short"] { dev.say(body) }
        for body in lines { ops.say(body) }
        #expect(try await hear(accounts, [], timeout: "0").map(\.body) == lines + [long])
        #expect(try await hear(accounts, [], timeout: "0").map(\.body) == ["short"])
    }

    // capability: agents.wait
    @Test("A wait listens to every channel from its start, and tells nothing of one closed to the agent meanwhile")
    func waitInChannels() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let old = { (id: String) in FakeOpenRoom(id, cached: [FakeTimelineItem(textEvent("$old", body: "old"))]) }
        let (dev, ops) = (old("!dev:example.org"), old("!ops:example.org"))
        var access = AgentAccess(enabled: true, permissions: [dev.id(): .read, ops.id(): .read])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [dev, ops]), in: scratch, access: access)
        bot.rooms = [ChatRoom(id: dev.id(), name: "dev"), ChatRoom(id: ops.id(), name: "ops")]

        let first = Task { try await hear(accounts, []) }
        #expect(await eventually { !ops.timelines.all.isEmpty })
        dev.say("one")
        #expect(try await first.value.map(\.channelName) == ["dev"])
        ops.say("two")
        #expect(try await hear(accounts, []).map(\.body) == ["two"])

        let opened = ops.timelines.all.count
        let last = Task { () -> String in
            do { return String(describing: try await hear(accounts, [])) } catch { return error.localizedDescription }
        }
        #expect(await eventually { ops.timelines.all.count > opened })
        access.permissions[ops.id()] = .off
        try accounts.save(access, for: bot)
        ops.say("secret")
        let answer = await last.value
        #expect(answer.contains("access changed") && !answer.contains("ops") && !answer.contains("secret"))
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

    // capability: agents.cli
    @Test("A username two accounts share picks neither, and an old prompt's name only the account it was made for")
    func sameUsername() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        func add(_ id: String, alias: String = "") throws -> MatrixService {
            try accounts.signIn(id, client: FakeClient(), in: root, access: AgentAccess(alias: alias, enabled: true))
        }
        _ = try add("@claude:one.example")
        let second = try add("@claude:two.example", alias: "helper")
        _ = try add("@helper:example.org")
        await #expect(throws: (any Error).self) { try await accounts.execute(["rooms", "--as", "claude"]) }
        second.rooms = [ChatRoom(id: "!two:example.org", name: "two")]
        try await accounts.setPermission(.read, for: second, in: "!two:example.org")
        for name in ["helper", "@claude:two.example"] {
            #expect(try await accounts.execute(["rooms", "--as", name]).contains("!two:example.org"))
        }
        // A closed session doesn't pass its name on to the account with that username.
        try await second.logoutLocally()
        await #expect(throws: (any Error).self) { try await accounts.execute(["rooms", "--as", "helper"]) }
        #expect(try await accounts.execute(["rooms", "--as", "@helper:example.org"]) == "[]")
    }

    // capability: agents.access
    @Test(
        "Giving an agent a channel it isn't in brings it in: you invite it if you may, and otherwise it joins an open one",
        arguments: [(true, true), (false, true), (false, false)])
    func addToChannel(isPrivate: Bool, canInvite: Bool) async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let client = FakeClient()
        let channel = InvitingRoom("!project:example.org", letsIn: client)
        let owner = try accounts.signIn("@owner:example.org", client: FakeClient(rooms: [channel]), in: root)
        accounts.select(owner)
        owner.rooms = [
            ChatRoom(id: channel.id(), name: "project", isPrivate: isPrivate, canInvite: canInvite),
            ChatRoom(id: "!locked:example.org", name: "locked", isPrivate: true, canInvite: false),
        ]
        if !canInvite { client.joinable[channel.id()] = channel }
        let bot = try accounts.signIn("@bot:example.org", client: client, in: root, access: AgentAccess(enabled: true))
        #expect(accounts.conversationsToAdd(for: bot).map(\.id) == [channel.id()])
        #expect(accounts.channelAgents(in: channel.id()).map(\.user.id) == ["@bot:example.org"])
        try await accounts.setPermission(.write, for: bot, in: channel.id())
        #expect(client.joined == [channel.id()])
        #expect(channel.invited == (canInvite ? ["@bot:example.org"] : []))
        #expect(accounts.access(for: bot).permissions == [channel.id(): .write])
        #expect(accounts.current === owner)
        await #expect(throws: (any Error).self) {
            try await accounts.setPermission(.read, for: bot, in: "!locked:example.org")
        }
        #expect(accounts.access(for: bot).permissions == [channel.id(): .write])
        bot.rooms = [ChatRoom(id: "!locked:example.org", name: "locked", membership: "invite")]
        #expect(accounts.conversationsToAdd(for: bot).map(\.id).contains("!locked:example.org"))
    }

    // capability: agents.access
    @Test("While an agent joins, its permission can't change elsewhere, and a failed join gives it no access")
    func interruptedJoin() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let client = FakeClient()
        let channel = InvitingRoom("!project:example.org", letsIn: client)
        let owner = try accounts.signIn("@owner:example.org", client: FakeClient(rooms: [channel]), in: root)
        owner.rooms = [ChatRoom(id: channel.id(), name: "project", isPrivate: true, canInvite: true)]
        let bot = try accounts.signIn("@bot:example.org", client: client, in: root, access: AgentAccess(enabled: true))
        client.joinGate.arm()
        let adding = Task { try await accounts.setPermission(.write, for: bot, in: channel.id()) }
        try #require(await eventually { client.joinGate.isWaiting })
        let row = try #require(accounts.channelAgents(in: channel.id()).first)
        #expect(row.busy && row.permission == .write)
        await #expect(throws: (any Error).self) {
            try await accounts.setPermission(.off, for: bot, in: channel.id())
        }
        client.joinable = [:]
        client.joinGate.release()
        await #expect(throws: (any Error).self) { try await adding.value }
        #expect(accounts.access(for: bot).permissions.isEmpty)
        #expect(accounts.changing.values.allSatisfy { $0.isEmpty })
    }

    // capability: agents.access
    @Test("Turning off sending while a reply's thread is looked up keeps the reply from going out")
    func revokedReply() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let room = SlowThreadRoom(noHandle: .init())
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [room]), in: root,
            access: AgentAccess(enabled: true, permissions: [room.id(): .write]))
        bot.rooms = [ChatRoom(id: room.id(), name: "dev")]
        room.lookup.arm()
        let reply = Task { try await accounts.execute(["send", "--as", "bot", "#dev", "--thread", "$root", "late"]) }
        try #require(await eventually { room.lookup.isWaiting })
        try await accounts.setPermission(.read, for: bot, in: room.id())
        room.lookup.release()
        await #expect(throws: (any Error).self) { try await reply.value }
        #expect(room.sent.all.isEmpty)
    }

    // capability: agents.access
    @Test("A channel grants access to its own agent, even with a different local room name")
    func channelAccess() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let room = ChatRoom(id: "!project:example.org", name: "project")
        owner.rooms = [room]
        let other = ChatRoom(id: "!other:example.org", name: room.name)
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(), in: root,
            access: AgentAccess(enabled: true, permissions: [other.id: .read]))
        bot.rooms = [other, ChatRoom(id: room.id, name: "internal")]
        try await accounts.setPermission(.write, for: bot, in: room.id)
        #expect(accounts.access(for: bot).permissions == [other.id: .read, room.id: .write])
        #expect(accounts.current === owner && accounts.access(for: owner).permissions.isEmpty)
        bot.rooms[1].canPostMessages = false
        let restricted = try #require(accounts.channelAgents(in: room.id).first)
        #expect(restricted.permission == .write && !restricted.canPost)
        #expect(accounts.access(for: bot).permission(for: bot.rooms[1]) == .read)
        try await accounts.setPermission(.read, for: bot, in: room.id)
        bot.rooms[1].canPostMessages = true
        #expect(accounts.access(for: bot).permission(for: bot.rooms[1]) == .read)
        bot.rooms[1].canPostMessages = false
        await #expect(throws: MatrixServiceError.self) {
            try await accounts.setPermission(.write, for: bot, in: room.id)
        }
        try await accounts.setPermission(.off, for: bot, in: room.id)
        #expect(accounts.access(for: bot).permissions[room.id] == nil)
    }

    // capability: agents.direct
    @Test("A direct message opens to an agent like a channel: listed with its person, and answered by its ID alone")
    func directMessage() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let room = FakeOpenRoom("!anna:example.org", cached: [])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [room]), in: scratch, access: AgentAccess(enabled: true))
        bot.rooms = [ChatRoom(id: room.id(), name: "Anna", isDirect: true, partnerID: "@anna:example.org")]
        let send = ["send", "--as", "bot", room.id(), "hi"]
        await #expect(throws: (any Error).self) { try await accounts.execute(send) }
        try await accounts.setPermission(.write, for: bot, in: room.id())
        let listed = try await accounts.execute(["rooms", "--as", "bot"])
        #expect(
            try JSONDecoder().decode([[String: String]].self, from: Data(listed.utf8)) == [
                ["id": room.id(), "name": "Anna", "access": "write", "kind": "dm", "user": "@anna:example.org"]
            ])
        _ = try await accounts.execute(send)
        // A person chooses their own name, so it is no address: it could be a channel's.
        for name in ["Anna", "#Anna"] {
            do {
                _ = try await accounts.execute(["send", "--as", "bot", name, "x"])
                Issue.record("\(name) reached the direct message")
            } catch { #expect(error.localizedDescription.contains("goes by its id")) }
        }
        #expect(room.raw.all.count == 1)
    }

    // capability: agents.direct
    @Test("Waiting for mentions brings every message of a direct message, where each one is for the account")
    func waitInDirectMessage() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let direct = FakeOpenRoom("!anna:example.org", cached: [FakeTimelineItem(textEvent("$a", body: "a"))])
        let channel = FakeOpenRoom("!dev:example.org", cached: [FakeTimelineItem(textEvent("$b", body: "b"))])
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [direct, channel]), in: scratch,
            access: AgentAccess(enabled: true, permissions: [direct.id(): .read, channel.id(): .read]))
        bot.rooms = [ChatRoom(id: direct.id(), name: "Anna", isDirect: true), ChatRoom(id: channel.id(), name: "dev")]
        #expect(try await hear(accounts, ["--mentions"], timeout: "0").isEmpty)
        channel.say("to all")
        direct.say("to you")
        #expect(try await hear(accounts, ["--mentions"], timeout: "0").map(\.body) == ["to you"])

        // A conversation just joined is marked direct a moment later, which can be after the wait began.
        let opened = channel.timelines.all.count
        let waiting = Task { try await hear(accounts, ["--mentions"], timeout: "20") }
        try #require(await eventually { channel.timelines.all.count > opened })
        bot.rooms[1].isDirect = true
        channel.say("now for you")
        #expect(try await waiting.value.map(\.body) == ["now for you"])
    }

    // capability: agents.direct
    @Test("Opening a direct message the agent is invited to accepts the invitation, and nobody else is added to it")
    func invitedToDirectMessage() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let room = FakeOpenRoom("!owner-bot:example.org", cached: [])
        room.joined = false
        // The owner may invite, and an invitation would let the other agent in.
        let outsider = FakeClient()
        let owners = InvitingRoom(room.id(), letsIn: outsider)
        let owner = try accounts.signIn("@owner:example.org", client: FakeClient(rooms: [owners]), in: root)
        accounts.select(owner)
        owner.rooms = [ChatRoom(id: room.id(), name: "Bot", isDirect: true, canInvite: true)]
        let bot = try accounts.signIn(
            "@bot:example.org", client: FakeClient(rooms: [room]), in: root, access: AgentAccess(enabled: true))
        let other = try accounts.signIn(
            "@other:example.org", client: outsider, in: root, access: AgentAccess(enabled: true))
        bot.rooms = [
            ChatRoom(id: room.id(), name: "Owner", isDirect: true, membership: "invite"),
            // Whoever invites sets the mark, and a workspace is no conversation.
            ChatRoom(id: "!space:example.org", name: "Owner", isDirect: true, membership: "invite", isSpace: true),
        ]
        #expect(accounts.conversationsToAdd(for: bot).map(\.id) == [room.id()])
        #expect(accounts.channelAgents(in: room.id()).map(\.user.id) == ["@bot:example.org"])
        try await accounts.setPermission(.write, for: bot, in: room.id())
        #expect(room.joined)
        #expect(accounts.access(for: bot).permissions == [room.id(): .write])
        // The list still shows the invitation for a moment, and a second choice then must not cost the first.
        await #expect(throws: (any Error).self) { try await accounts.setPermission(.read, for: bot, in: room.id()) }
        #expect(accounts.access(for: bot).permissions == [room.id(): .read])
        await #expect(throws: (any Error).self) {
            try await accounts.setPermission(.read, for: other, in: room.id())
        }
        #expect(owners.invited.isEmpty && outsider.joined.isEmpty)
        #expect(accounts.access(for: other).permissions.isEmpty)
    }

    // capability: agents.direct.start
    @Test("An agent starts a direct message only once a person lets its account, and can write there at once")
    func startDirectMessage() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        // Someone else's invitation is no reason to wait.
        let others = FakeOpenRoom("!eve:example.org", cached: [])
        (others.joined, others.invitedBy) = (false, "@eve:example.org")
        let client = FakeClient(rooms: [others])
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true))
        bot.people.attach(client)
        let invitation = ChatRoom(id: others.id(), name: "Eve", isDirect: true, membership: "invite")
        bot.rooms = [invitation]
        let start = ["dm", "--as", "bot", "@anna:example.org"]
        for off in [nil, false] {
            try accounts.save(AgentAccess(enabled: true, startsDirect: off), for: bot)
            do {
                _ = try await accounts.execute(start)
                Issue.record("Started with no person's word")
            } catch { #expect(error.localizedDescription.contains("Start direct messages")) }
        }
        #expect(client.created.isEmpty)

        try accounts.save(AgentAccess(enabled: true, startsDirect: true), for: bot)
        var answer: String?
        let starting = Task { answer = try await accounts.execute(start) }
        try #require(await eventually { client.created.count == 1 })
        let made = "!made1:example.org"
        #expect(client.created.map(\.invite) == [["@anna:example.org"]] && client.created.first?.isDirect == true)
        // The account's list has it a moment later, and knows it as a direct message later still. The answer and
        // the access wait for both: the next command looks in the list, a reply in what looks like a channel is not
        // heard, and a channel answers to its name.
        let room = FakeOpenRoom(made, cached: [])
        client.roomList.append(room)
        bot.rooms = [invitation, ChatRoom(id: made, name: "Anna")]
        await drainMainActor()
        #expect(answer == nil && accounts.access(for: bot).permissions.isEmpty)
        bot.rooms = [invitation, ChatRoom(id: made, name: "Anna", isDirect: true, partnerID: "@anna:example.org")]
        try await starting.value
        #expect(accounts.access(for: bot).permissions == [made: .write])
        #expect(
            try JSONDecoder().decode([String: String].self, from: Data(try #require(answer).utf8)) == [
                "id": made, "access": "write", "kind": "dm", "user": "@anna:example.org",
            ])
        _ = try await accounts.execute(["send", "--as", "bot", made, "hi"])
        #expect(room.raw.all.count == 1 && !others.joined)
    }

    // capability: agents.direct.start
    @Test("Starting a direct message that exists gives it back if it is open, and leaves a closed one as it was")
    func startExistingDirectMessage() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let client = FakeClient()
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true, startsDirect: true))
        bot.people.attach(client)
        // The account is in it, but its list hasn't filled in yet: a conversation missing there is no new one.
        let theirs = DirectRoom(
            "!anna:example.org", members: [roomMember("@me:example.org"), roomMember("@anna:example.org")],
            encrypted: false)
        client.directRooms = { _ in [theirs] }
        let start = ["dm", "--as", "bot", "@anna:example.org"]
        let refused = await ContinuousClock().measure {
            do {
                _ = try await accounts.execute(start)
                Issue.record("Opened what a person kept closed")
            } catch { #expect(error.localizedDescription.contains("closed")) }
        }
        // At once: there is nothing in the account's list to wait ten seconds for.
        #expect(refused < .seconds(5))
        #expect(accounts.access(for: bot).permissions.isEmpty && client.created.isEmpty && !theirs.encryptionEnabled)

        bot.rooms = [ChatRoom(id: theirs.id(), name: "Anna", isDirect: true, partnerID: "@anna:example.org")]
        try await accounts.setPermission(.read, for: bot, in: theirs.id())
        #expect(
            try JSONDecoder().decode([String: String].self, from: Data(await accounts.execute(start).utf8)) == [
                "id": theirs.id(), "access": "read", "kind": "dm", "user": "@anna:example.org",
            ])
        // Where no one may write any more, the answer says what the agent can do now, not what was once chosen.
        try await accounts.setPermission(.write, for: bot, in: theirs.id())
        bot.rooms[0].canPostMessages = false
        let limited = try JSONDecoder().decode([String: String].self, from: Data(await accounts.execute(start).utf8))
        #expect(limited["access"] == "read")
        // Closed again, with Off kept in what is saved.
        try accounts.save(
            AgentAccess(enabled: true, permissions: [theirs.id(): .off], startsDirect: true), for: bot)
        do {
            _ = try await accounts.execute(start)
            Issue.record("Opened what a person closed")
        } catch { #expect(error.localizedDescription.contains("closed")) }
        #expect(client.created.isEmpty && !theirs.encryptionEnabled)
    }

    // capability: agents.direct.start
    @Test("A direct message a person started a moment ago is theirs: the agent makes no second and has no access to it")
    func startBesideAnother() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let client = FakeClient()
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true, startsDirect: true))
        bot.people.attach(client)
        // The person's own click. The account doesn't know the new room yet, so no look finds it.
        _ = try await bot.createDM(userID: "@anna:example.org")
        do {
            _ = try await accounts.execute(["dm", "--as", "bot", "@anna:example.org"])
            Issue.record("Opened what a person started")
        } catch { #expect(error.localizedDescription.contains("closed")) }
        #expect(accounts.access(for: bot).permissions.isEmpty && client.created.count == 1)
    }

    // capability: agents.direct.start
    @Test("Access taken away while an agent is starting a direct message stops it at the next step")
    func startWhileTakenAway() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let client = FakeClient()
        let allowed = AgentAccess(enabled: true, startsDirect: true)
        let bot = try accounts.signIn("@bot:example.org", client: client, in: scratch, access: allowed)
        bot.people.attach(client)
        func start(_ user: String) -> Task<String, Error> {
            Task { try await accounts.execute(["dm", "--as", "bot", user]) }
        }

        // While it looks, on the main actor, where a person's click lands too: no one is invited.
        client.directRooms = { _ in
            MainActor.assumeIsolated {
                try? accounts.save(AgentAccess(enabled: false, startsDirect: true), for: bot)
            }
            return []
        }
        await #expect(throws: MatrixServiceError.self) { _ = try await start("@anna:example.org").value }
        #expect(client.created.isEmpty)

        // While the room is being made, or while the account's list catches up: it is made, and closed to the agent.
        client.directRooms = { _ in [] }
        for (step, user) in ["@anna:example.org", "@boris:example.org"].enumerated() {
            try accounts.save(allowed, for: bot)
            if step == 0 { client.createGate.arm() }
            let made = "!made\(step + 1):example.org"
            let starting = start(user)
            if step == 0 {
                try #require(await eventually { client.createGate.isWaiting })
            } else {
                try #require(await eventually { client.created.count == 2 })
                await drainMainActor()
            }
            try accounts.save(AgentAccess(enabled: true, startsDirect: false), for: bot)
            client.createGate.release()
            bot.rooms = [ChatRoom(id: made, name: "New", isDirect: true, partnerID: user)]
            await #expect(throws: MatrixServiceError.self) { _ = try await starting.value }
            #expect(client.created.count == step + 1 && accounts.access(for: bot).permissions.isEmpty)
        }
    }

    // capability: agents.direct.start
    @Test("An agent that hangs up while its direct message is being made still has it, and is not waited for")
    func startAndHangUp() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let client = FakeClient()
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true, startsDirect: true))
        bot.people.attach(client)
        client.createGate.arm()
        let starting = Task { try await accounts.execute(["dm", "--as", "bot", "@anna:example.org"]) }
        try #require(await eventually { client.createGate.isWaiting })
        starting.cancel()
        // The list never gets the room. Left alone the command gives it ten seconds, and with no one there, none.
        let waited = await ContinuousClock().measure {
            client.createGate.release()
            _ = await starting.result
        }
        // The person was invited, so asking again must find a conversation the agent can use.
        #expect(waited < .seconds(5) && accounts.access(for: bot).permissions == ["!made1:example.org": .write])
    }

    // capability: agents.direct.start
    @Test("A direct message that turns up while one is being started is left as it is")
    func startBesidePlain() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let client = FakeClient()
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true, startsDirect: true))
        bot.people.attach(client)
        let theirs = DirectRoom(
            "!anna:example.org", members: [roomMember("@me:example.org"), roomMember("@anna:example.org")],
            encrypted: false)
        // Not there when the agent looks. A person's click would look again, find it and turn encryption on in it.
        client.directRooms = { $0 == 0 ? [] : [theirs] }
        let starting = Task { try await accounts.execute(["dm", "--as", "bot", "@anna:example.org"]) }
        try #require(await eventually { client.created.count == 1 })
        bot.rooms = [ChatRoom(id: "!made1:example.org", name: "Anna", isDirect: true, partnerID: "@anna:example.org")]
        _ = try await starting.value
        #expect(!theirs.encryptionEnabled && accounts.access(for: bot).permissions == ["!made1:example.org": .write])
    }

    // capability: agents.direct.start
    @Test("An agent joins nothing by itself: with an invitation from the person, it is told where a person accepts it")
    func startInvitedDirectMessage() async throws {
        let scratch = try TemporaryDirectory()
        let accounts = agents(in: scratch)
        let theirs = FakeOpenRoom("!anna:example.org", cached: [])
        (theirs.joined, theirs.invitedBy) = (false, "@anna:example.org")
        let client = FakeClient(rooms: [theirs])
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: scratch, access: AgentAccess(enabled: true, startsDirect: true))
        bot.people.attach(client)
        bot.rooms = [ChatRoom(id: theirs.id(), name: "Anna", isDirect: true, membership: "invite")]
        do {
            // Typed with a space after it, the ID is still theirs.
            _ = try await accounts.execute(["dm", "--as", "bot", "@anna:example.org "])
            Issue.record("Started a second conversation beside the invitation")
        } catch { #expect(error.localizedDescription.contains("invited this account")) }
        #expect(!theirs.joined && client.created.isEmpty && accounts.access(for: bot).permissions.isEmpty)
    }

    // capability: agents.access
    @Test("An agent that comes back to a conversation has the access just chosen from the start, never its old one")
    func comingBack() async throws {
        let root = try TemporaryDirectory()
        let accounts = agents(in: root)
        let client = FakeClient()
        let channel = InvitingRoom("!project:example.org", letsIn: client)
        let owner = try accounts.signIn("@owner:example.org", client: FakeClient(rooms: [channel]), in: root)
        owner.rooms = [ChatRoom(id: channel.id(), name: "project", isPrivate: true, canInvite: true)]
        let bot = try accounts.signIn(
            "@bot:example.org", client: client, in: root,
            access: AgentAccess(enabled: true, permissions: [channel.id(): .write]))
        client.joinGate.arm()
        let adding = Task { try await accounts.setPermission(.read, for: bot, in: channel.id()) }
        try #require(await eventually { client.joinGate.isWaiting })
        // The room list can show it joined before the join itself answers.
        bot.rooms = [ChatRoom(id: channel.id(), name: "project")]
        #expect(accounts.access(for: bot).permission(for: bot.rooms[0]) == .read)
        client.joinGate.release()
        try await adding.value
        #expect(accounts.access(for: bot).permission(for: bot.rooms[0]) == .read)
    }

    private func agents(in root: TemporaryDirectory) -> Accounts {
        Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
    }
}

extension Accounts {
    /// Another signed-in account in the background, with a store its access is saved beside.
    fileprivate func signIn(
        _ id: String, client: Client, in root: TemporaryDirectory, access: AgentAccess? = nil
    ) throws -> MatrixService {
        let open = current
        if open.user != nil { add() }
        let service = current
        let store = UUID().uuidString
        _ = try SessionStores.create(store, roots: [root.path("data"), root.path("cache")])
        service.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: id, name: id), storeID: store)
        if let access { try save(access, for: service) }
        if open.user != nil { select(open) }
        return service
    }
}

extension FakeOpenRoom {
    /// A new message, in the timelines already open too.
    fileprivate func say(_ body: String, by sender: String = "@alice:example.org", in thread: String? = nil) {
        let item = FakeTimelineItem(textEvent("$" + body, body: body, sender: sender, thread: thread))
        cached.append(item)
        for timeline in timelines.all { timeline.emit([.pushBack(value: item)]) }
    }
}

private final class SlowThreadRoom: Room, @unchecked Sendable {
    private final class Root: TimelineEvent, @unchecked Sendable {
        override func threadRootEventId() -> String? { nil }
    }
    let lookup = Gate()
    let sent = Recorder<String>()
    override func id() -> String { "!dev:example.org" }
    override func membership() -> Membership { .joined }
    override func loadOrFetchEvent(eventId: String) async throws -> TimelineEvent {
        await lookup.wait()
        return Root(noHandle: .init())
    }
    override func sendRaw(eventType: String, content: String) async throws -> String {
        sent.append(content)
        return "$sent"
    }
}

/// A channel whose owner may invite people. An invitation lets the invited account's client join.
private final class InvitingRoom: Room, @unchecked Sendable {
    private let identifier: String
    private let guest: FakeClient
    private let invitations = Recorder<String>()
    var invited: [String] { invitations.all }

    init(_ id: String, letsIn guest: FakeClient) {
        identifier = id
        self.guest = guest
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func id() -> String { identifier }
    override func membership() -> Membership { .joined }
    override func roomInfo() async throws -> RoomInfo { SlatrixTests.roomInfo(id: identifier) }
    override func getPowerLevels() async throws -> RoomPowerLevels { InvitingPowers(noHandle: .init()) }
    override func inviteUserById(userId: String) async throws {
        invitations.append(userId)
        guest.joinable[identifier] = self
    }
}

private final class InvitingPowers: RoomPowerLevels, @unchecked Sendable {
    override func canOwnUserInvite() -> Bool { true }
}

/// Finds `hits` for any query, with nothing left to index.
private final class SearchClient: Client, @unchecked Sendable {
    private let list: [Room]
    var hits: [(room: String, body: String)] = []
    init(rooms: [Room]) {
        list = rooms
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func rooms() -> [Room] { list }
    override func getRoom(roomId: String) throws -> Room? { list.first { $0.id() == roomId } }
    override func runSearchBackfill(strategy: SearchBackfillStrategy) -> TaskHandle { Indexed(noHandle: .init()) }
    override func searchService() -> SearchService { Service(hits) }

    private final class Indexed: TaskHandle, @unchecked Sendable {
        override func isFinished() -> Bool { true }
        override func cancel() {}
    }
    private final class Service: SearchService, @unchecked Sendable {
        private let hits: [(room: String, body: String)]
        init(_ hits: [(room: String, body: String)]) {
            self.hits = hits
            super.init(noHandle: .init())
        }
        required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
        override func setQuery(query: String) async throws {}
        override func paginationState() -> SearchServicePaginationState { .idle(endReached: true) }
        override func subscribeToResults(listener: SearchServiceResultsListener) async -> TaskHandle {
            listener.onUpdate(updates: [
                .reset(
                    values: hits.map {
                        let event = textEvent("$" + $0.body, body: $0.body)
                        return .message(
                            roomId: $0.room,
                            result: MessageSearchResult(
                                eventId: "$" + $0.body, sender: event.sender, senderProfile: event.senderProfile,
                                content: event.content, timestamp: event.timestamp))
                    })
            ])
            return FakeCancellableHandle(noHandle: .init())
        }
    }
}
