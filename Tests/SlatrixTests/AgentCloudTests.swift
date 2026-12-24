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

    private func root(of accounts: Accounts) throws -> TemporaryDirectory {
        try #require(opened.first { $0.accounts === accounts }).root
    }

    func credentials(of accounts: Accounts) throws -> SecureSessionStore {
        try SecureSessionStore(file: root(of: accounts).path("sessions"))
    }

    /// Opens another copy of Slatrix on the same Mac.
    func copy(of accounts: Accounts) async throws -> Accounts { try await mac(root: root(of: accounts)) }

    /// Quits Slatrix on a Mac, changes what it saved and opens it again.
    func reopen(_ accounts: Accounts, saving agents: ([SavedAgent]) -> [SavedAgent]) async throws -> Accounts {
        for service in accounts.services { await service.stopForChecks() }
        let credentials = try credentials(of: accounts)
        try credentials.saveAgents(agents(credentials.agents()))
        return try await copy(of: accounts)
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
        var rows = 0
        macs.server.onNextLogin { DispatchQueue.main.sync { rows = second.settingsAccounts.count } }
        // Launching and coming to the front both ask.
        async let launch: Void = second.syncAgents()
        await second.syncAgents()
        await launch
        #expect(rows == 1, "It shows once it's in")
        #expect(second.services.count == 2)
        let arrived = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        #expect(second.current === owner)
        #expect(second.isAgent(arrived))
        #expect(second.access(for: arrived) == access)
        #expect(await eventually { macs.server.signedDevices == ["TEST", "TEST2"] })
        #expect(macs.server.identityKey == identity)
        await macs.stop()
    }

    // As one made before agents were shared, or when Slatrix quit before it could save the key.
    @Test("An agent without a recovery key gets one, keeps its identity and reaches the other Macs")
    func withoutKey() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        let identity = try #require(macs.server.identityKey)
        #expect(await eventually { agent.verification.deviceStatus == .verified })
        try FileManager.default.removeItem(at: #require(macs.cloud.folder))
        _ = try await macs.reopen(first) {
            $0.map {
                var agent = $0
                agent.recoveryKey = nil
                return agent
            }
        }
        #expect(await eventually { (try? macs.cloud.load().isEmpty) == false })
        let second = try await macs.mac()
        await second.syncAgents()
        #expect(await eventually { macs.server.signedDevices == ["TEST", "TEST2"] })
        #expect(macs.server.identityKey == identity)
        await macs.stop()
    }

    @Test("An agent signed out on one Mac stays signed out there, and one forgotten never comes back")
    func leaves() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        let second = try await macs.mac()
        await second.syncAgents()
        try await agent.logoutLocally()
        first.signedOut(agent)
        await first.syncAgents()
        let pending = try #require(first.pendingAgents.first)
        let item = try #require(macs.cloud.load().first)

        try first.forgetAgent(pending.id)
        let kept = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        try second.save(AgentAccess(enabled: false), for: kept)
        await second.syncAgents()
        #expect(try macs.cloud.load().isEmpty)
        #expect(second.isAgent(kept))

        // A change made on the other Mac before it heard of this reaches iCloud last.
        let late = try #require(macs.cloud.folder).appendingPathComponent(pending.id.uuidString)
        try JSONEncoder().encode(item).write(to: late)
        await second.syncAgents()
        #expect(!FileManager.default.fileExists(atPath: late.path))
        try JSONEncoder().encode(item).write(to: late)
        let third = try await macs.mac()
        for mac in [first, third] {
            await mac.syncAgents()
            #expect(mac.services.allSatisfy { $0.user?.id != "@me:localhost" })
            #expect(mac.pendingAgents.isEmpty)
        }
        await macs.stop()
    }

    @Test("An arrival cut short is finished at the next launch, without the access its owner has since taken away")
    func cutShort() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        try first.save(AgentAccess(enabled: true, permissions: ["!dev:localhost": .write]), for: agent)
        var second = try await macs.mac()
        await second.syncAgents()
        second = try await macs.reopen(second) {
            $0.map {
                var agent = $0
                agent.arriving = .now
                return agent
            }
        }
        let arrived = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        try second.save(AgentAccess(), for: arrived)
        await second.syncAgents()
        #expect(second.services.contains { $0 === arrived })
        #expect(second.access(for: arrived) == AgentAccess())
        // It's over, so signing out is final.
        try await arrived.logoutLocally()
        second.signedOut(arrived)
        await second.syncAgents(now: .now + 3600)
        #expect(second.pendingAgents.count == 1)
        await macs.stop()
    }

    @Test("An agent forgotten on another Mac while it signs in leaves nothing behind")
    func forgottenOnTheWay() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let item = try #require(macs.cloud.load().first)
        let second = try await macs.mac()
        let cloud = macs.cloud
        macs.server.onNextLogin {
            try? cloud.forget(item.agent.id)
            // A third Mac's late change reaches iCloud last.
            let late = cloud.folder?.appendingPathComponent(item.agent.id.uuidString)
            try? JSONEncoder().encode(item).write(to: late!)
        }
        await second.syncAgents()
        #expect(second.services.count == 1)
        #expect(second.settingsAccounts.count == 1)
        await macs.stop()
    }

    @Test("An agent signed out in another running copy while it signs in here stays signed out")
    func signedOutOnTheWay() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        let credentials = try macs.credentials(of: second)
        macs.server.onNextLogin {
            // As the other copy leaves it once the agent has been in and out there.
            guard var agent = try? credentials.agents().first else { return }
            agent.arriving = nil
            try? credentials.saveAgents([agent])
        }
        await second.syncAgents()
        #expect(second.services.count == 1)
        #expect(second.pendingAgents.count == 1)
        await macs.stop()
    }

    @Test("An agent that couldn't sign in goes away once it's forgotten on another Mac")
    func forgottenBeforeItCame() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        macs.server.refuseLogins("M_FORBIDDEN")
        await second.syncAgents()
        try macs.cloud.forget(#require(second.pendingAgents.first).id)
        await second.syncAgents()
        #expect(second.pendingAgents.isEmpty)
        await macs.stop()
    }

    @Test("Two running copies of Slatrix sign an arriving agent in once")
    func twoCopies() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        let copy = try await macs.copy(of: second)
        async let one: Void = second.syncAgents()
        await copy.syncAgents()
        await one
        #expect([second, copy].count { $0.services.contains { $0.user?.id == "@me:localhost" } } == 1)
        await macs.stop()
    }

    @Test("An account its owner signed in to themselves isn't signed in a second time")
    func signedInByHand() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        second.add()
        second.current.user = ChatUser(id: "@me:localhost", name: "Me")
        await second.syncAgents()
        #expect(second.services.count { $0.user?.id == "@me:localhost" } == 1)
        await macs.stop()
    }

    @Test("Access taken away while an agent arrives stays taken away, here and in iCloud")
    func revokedOnTheWay() async throws {
        let macs = try await Macs()
        let (first, agent) = try await macs.macWithAgent()
        try first.save(AgentAccess(enabled: true, permissions: ["!dev:localhost": .write]), for: agent)
        let item = try #require(macs.cloud.load().first)
        let second = try await macs.mac()
        let revoked = AgentCloud.Item(agent: item.agent, access: AgentAccess(enabled: true))
        let cloud = macs.cloud
        macs.server.onNextLogin { try? cloud.update(revoked) }
        await second.syncAgents()
        let arrived = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        #expect(second.access(for: arrived) == revoked.access)
        #expect(try cloud.load().map(\.access) == [revoked.access])
        await macs.stop()
    }

    @Test("Another running copy of Slatrix doesn't sign an agent back in after its owner signed it out")
    func anotherCopy() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        let copy = try await macs.copy(of: second)
        await second.syncAgents()
        let arrived = try #require(second.services.first { $0.user?.id == "@me:localhost" })
        try await arrived.logoutLocally()
        second.signedOut(arrived)
        await copy.syncAgents()
        #expect(copy.services.allSatisfy { $0.user?.id != "@me:localhost" })
        #expect(copy.pendingAgents.count == 1)
        await macs.stop()
    }

    @Test("An agent the server didn't let in is tried again later, not each time its owner comes back")
    func refused() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac()
        let start = Date.now
        macs.server.refuseLogins("M_FORBIDDEN")
        await second.syncAgents(now: start)
        macs.server.refuseLogins(nil)
        await second.syncAgents(now: start + 60)
        #expect(second.services.count == 1)
        #expect(second.pendingAgents.count == 1)
        await second.syncAgents(now: start + 3600)
        #expect(second.services.contains { $0.user?.id == "@me:localhost" })
        await macs.stop()
    }

    @Test("On a Mac nobody has signed in to, sample workspace or not, an agent waits for its owner")
    func waitsForOwner() async throws {
        let macs = try await Macs()
        _ = try await macs.macWithAgent()
        let second = try await macs.mac(signedIn: false)
        await second.syncAgents()
        second.current.enterPreview()
        await second.syncAgents()
        #expect(second.services.count == 1)
        second.current.isPreview = false
        second.current.user = ChatUser(id: "@owner:localhost", name: "Owner")
        await second.syncAgents()
        #expect(second.services.contains { $0.user?.id == "@me:localhost" })
        await macs.stop()
    }
}
