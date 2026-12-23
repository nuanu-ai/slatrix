import Foundation
import Testing

@testable import Slatrix

/// Macs of one person, each with its own files, over a folder that stands in for their iCloud Keychain.
@MainActor private final class Macs {
    let server: FakeHomeserver
    let cloud: AgentCloud
    private let cloudRoot: TemporaryDirectory
    private var opened: [(root: TemporaryDirectory, accounts: Accounts)] = []

    init() async throws {
        server = try await FakeHomeserver(room: "!dev:localhost", messages: [], syncs: true)
        cloudRoot = try TemporaryDirectory()
        cloud = AgentCloud(folder: cloudRoot.path("cloud"))
    }

    /// Opens Slatrix on a new Mac, or again on the one whose files are in `root`.
    func mac(signedIn: Bool = true, root: TemporaryDirectory? = nil) async throws -> Accounts {
        let files = try root ?? TemporaryDirectory()
        let credentials = SecureSessionStore(file: files.path("sessions"))
        if signedIn, root == nil {
            try credentials.save(
                StoredSession(
                    accessToken: "owner", userId: "@owner:localhost", deviceId: "OWNER", homeserverUrl: server.url,
                    storeID: UUID().uuidString, storeKey: SecureSessionStore.generateStoreKey()))
        }
        let accounts = Accounts(
            credentials: credentials, roots: [files.path("data"), files.path("cache")], cloud: cloud)
        await accounts.restore()
        opened.append((files, accounts))
        return accounts
    }

    /// A Mac with an agent that has reached iCloud.
    func macWithAgent() async throws -> (Accounts, MatrixService) {
        let accounts = try await mac()
        let form = AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude")
        let agent = try #require(try await accounts.createAgent(form))
        let cloud = cloud
        try #require(await eventually { (try? cloud.load().isEmpty) == false })
        return (accounts, agent)
    }

    /// Leaves the first Mac as a version that didn't share agents left it.
    func forgetSharing() throws -> TemporaryDirectory {
        let root = try #require(opened.first).root
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let agents = try credentials.agents()
        for agent in agents { try cloud.remove(agent.id) }
        try credentials.saveAgents(
            agents.map {
                var agent = $0
                (agent.recoveryKey, agent.shared) = (nil, nil)
                return agent
            })
        return root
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

    @Test("An agent made before sharing reaches the other Macs with the identity it has")
    func olderAgent() async throws {
        let macs = try await Macs()
        let (_, agent) = try await macs.macWithAgent()
        let identity = try #require(macs.server.identityKey)
        #expect(await eventually { agent.verification.deviceStatus == .verified })
        await macs.stop()
        _ = try await macs.mac(root: macs.forgetSharing())
        let second = try await macs.mac()
        #expect(await eventually { (try? macs.cloud.load().isEmpty) == false })
        await second.syncAgents()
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
        second.current.user = ChatUser(id: "@owner:localhost", name: "Owner")
        await second.syncAgents()
        #expect(second.services.contains { $0.user?.id == "@me:localhost" })
        await macs.stop()
    }
}
