import Foundation
import Testing

@testable import Slatrix

/// Macs of one person, each with its own files, over a folder that stands in for their iCloud Keychain.
@MainActor private final class Macs {
    let server: FakeHomeserver
    let cloud: AgentCloud
    private var opened: [(root: TemporaryDirectory, accounts: Accounts)] = []

    init() async throws {
        server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        cloud = AgentCloud(folder: root.path("cloud"))
        opened = []
        cloudRoot = root
    }
    private let cloudRoot: TemporaryDirectory

    func mac(signedIn: Bool = true) async throws -> Accounts {
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")], cloud: cloud)
        await accounts.restore()
        if signedIn { accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner") }
        opened.append((root, accounts))
        return accounts
    }

    /// A Mac with an agent that has reached iCloud.
    func macWithAgent(_ username: String = "me") async throws -> (Accounts, MatrixService) {
        let accounts = try await mac()
        let form = AgentForm(homeserver: server.url, username: username, displayName: "Owner · Claude")
        let agent = try #require(try await accounts.createAgent(form))
        let cloud = cloud
        try #require(await eventually { (try? cloud.load().isEmpty) == false })
        return (accounts, agent)
    }

    func stop() async {
        for service in opened.flatMap(\.accounts.services) { await service.stopForChecks() }
    }
}

@MainActor struct AgentCloudTests {
    // capability: agents.sync
    @Test("An agent made on one Mac signs in on another by itself, as the same identity and with the same channels")
    func arrives() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        let identity = try #require(macs.server.identityKey)
        let access = AgentAccess(enabled: true, permissions: ["!dev:localhost": .write])
        try first.save(access, for: agent)

        let second = try await macs.mac()
        let owner = second.current
        await second.syncAgents()
        let arrived = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        #expect(second.current === owner)
        #expect(second.isAgent(arrived))
        #expect(second.access(for: arrived) == access)
        #expect(await eventually { macs.server.signedDevices == ["TEST", "TEST2"] })
        #expect(macs.server.identityKey == identity)
        await macs.stop()
    }

    @Test("An agent signed out on one Mac stays signed out there, and one forgotten doesn't come back")
    func leaves() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        let second = try await macs.mac()
        await second.syncAgents()
        try await agent.logoutLocally()
        first.signedOut(agent)
        await first.syncAgents()
        let pending = try #require(first.pendingAgents.first)

        try first.forgetAgent(pending.id)
        // The other Mac still has the agent, and what changes there must not bring it back here.
        let kept = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        try second.save(AgentAccess(enabled: false), for: kept)
        await second.syncAgents()
        await first.syncAgents()
        #expect(!first.services.contains { $0.user?.id == "@me:localhost" })
        #expect(first.pendingAgents.isEmpty)
        #expect(second.isAgent(kept))
        await macs.stop()
    }

    @Test(
        "An agent the server didn't let in is tried again, unless its password was wrong",
        arguments: [("M_UNKNOWN", true), ("M_FORBIDDEN", false)])
    func refused(error: String, triesAgain: Bool) async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        macs.server.refuseLogins(error)
        await second.syncAgents()
        macs.server.refuseLogins(nil)
        await second.syncAgents()
        #expect(second.services.contains { $0.user?.id == "@me:localhost" } == triesAgain)
        await macs.stop()
    }

    @Test("On a Mac nobody has signed in to, an agent waits for its owner")
    func waitsForOwner() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac(signedIn: false)
        await second.syncAgents()
        #expect(second.services.allSatisfy { $0.user == nil })
        second.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        await second.syncAgents()
        #expect(second.services.contains { $0.user?.id == "@me:localhost" })
        await macs.stop()
    }
}
