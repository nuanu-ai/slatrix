import Foundation
import Testing

@testable import Slatrix

@MainActor struct AgentRegistrationTests {
    // capability: agents.create
    @Test("Approval survives a restart without exposing an identity or changing the sender")
    func approval() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let roots = [root.path("data"), root.path("cache")]
        let accounts = Accounts(credentials: credentials, roots: roots)
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: "waiting", displayName: "Owner · Claude")
        let result = try await accounts.createAgent(form)
        #expect(result == nil)
        #expect(accounts.current === owner)
        let restarted = Accounts(credentials: credentials, roots: roots)
        await restarted.restore()
        let pending = try #require(restarted.pendingAgents.first)
        #expect(pending.phase == .approval)
        #expect(try await restarted.execute(["identities"]) == "[]")
        await #expect(throws: (any Error).self) { try await restarted.createAgent(form) }
        #expect(restarted.pendingAgents.map(\.id) == [pending.id])
    }

    @Test("The server can require a second dummy authentication step and assign its own Matrix ID")
    func challenge() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let url = try #require(URL(string: server.url))
        let result = try await AgentRegistration.register(homeserver: url, username: "me", password: "fixture")
        #expect(result == .registered("@me:localhost"))
    }

    @Test(
        "A server that refused or never got the request leaves nothing behind, so the same agent can be created again",
        arguments: ["taken", "refused", "unreachable"])
    func refusal(username: String) async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        var form = AgentForm(
            homeserver: username == "unreachable" ? "http://127.0.0.1:1" : server.url, username: username,
            displayName: "Owner · Claude")
        await #expect(throws: (any Error).self) { try await accounts.createAgent(form) }
        #expect(accounts.pendingAgents.isEmpty)
        #expect(try credentials.agents().isEmpty)
        form.homeserver = server.url
        form.username = "me"
        let agent = try #require(try await accounts.createAgent(form))
        await agent.stopForChecks()
    }

    @Test(
        "After a lost reply the password is kept, and trying again finishes whenever the server made the account",
        arguments: ["lost", "interrupted", "late"])
    func lostReply(username: String) async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: username, displayName: "Owner · Claude")
        await #expect(throws: (any Error).self) { try await accounts.createAgent(form) }
        let pending = try #require(accounts.pendingAgents.first)
        #expect(pending.phase == .unconfirmed)
        let stored = try #require(credentials.agents().first)
        let preserved = stored.password == pending.password && !stored.password.isEmpty
        #expect(preserved)
        // The lost request can go through between the retry's sign-in and its registration, which is then refused.
        if username == "late" {
            await #expect(throws: (any Error).self) { try await accounts.resumeAgent(pending.id) }
        }
        let agent = try #require(try await accounts.resumeAgent(pending.id))
        #expect(agent.user?.id == "@\(username):localhost")
        #expect(accounts.pendingAgents.isEmpty)
        await agent.stopForChecks()
    }

    @Test("An account signed in separately stays an account beside an unfinished agent with its ID")
    func sameID() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: "lost", displayName: "Owner · Claude")
        await #expect(throws: (any Error).self) { try await accounts.createAgent(form) }
        let pending = try #require(accounts.pendingAgents.first)
        accounts.add()
        accounts.current.user = ChatUser(id: pending.userID, name: "Existing account")
        #expect(!accounts.isAgent(accounts.current))
        #expect(
            accounts.settingsAccounts.contains {
                if case .signedIn(let service) = $0.account { return service === accounts.current }
                return false
            })
        try accounts.forgetAgent(pending.id)
        #expect(try credentials.agents().isEmpty)
    }

    @Test("An agent that failed to open at launch signs in anew after a warning, without CLI access")
    func failedRestore() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let roots = [root.path("data"), root.path("cache")]
        try credentials.save(
            StoredSession(
                accessToken: "owner", userId: "@owner:localhost", deviceId: "OWNER", homeserverUrl: server.url,
                storeID: UUID().uuidString, storeKey: SecureSessionStore.generateStoreKey()))
        let first = Accounts(credentials: credentials, roots: roots)
        first.current.user = ChatUser(id: "@owner:localhost", name: "Owner")
        let created = try await first.createAgent(
            AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude"))
        let agent = try #require(created)
        let folder = root.path("data").appendingPathComponent("Sessions/\(try #require(agent.agentStoreID))")
        await agent.stopForChecks()
        // A file in the folder's place stands in for a store the app can't open.
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)

        let restarted = Accounts(credentials: credentials, roots: roots)
        await restarted.restore()
        let pending = try #require(restarted.pendingAgents.first)
        #expect(restarted.replacesSession(pending))
        #expect(restarted.switchable.map(\.user?.id) == ["@owner:localhost"])
        let returned = try #require(try await restarted.resumeAgent(pending.id))
        #expect(returned.user?.id == "@me:localhost")
        #expect(restarted.pendingAgents.isEmpty)
        #expect(!restarted.access(for: returned).enabled)
        for service in restarted.services { await service.stopForChecks() }
    }

    @Test("An agent the server signed out asks to sign in again, and comes back without CLI access")
    func expiredSession() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let created = try await accounts.createAgent(
            AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude"))
        let agent = try #require(created)
        agent.expireSessionForChecks(isSoftLogout: true)
        let pending = try #require(accounts.pendingAgents.first)
        #expect(accounts.replacesSession(pending))
        #expect(
            accounts.settingsAccounts.contains {
                if case .pending(let row) = $0.account { return row.id == pending.id }
                return false
            })
        let returned = try #require(try await accounts.resumeAgent(pending.id))
        #expect(returned.user?.id == "@me:localhost" && !returned.sessionExpired)
        #expect(accounts.pendingAgents.isEmpty)
        #expect(!accounts.access(for: returned).enabled)
        #expect(accounts.current === owner)
        await returned.stopForChecks()
    }

    @Test("Signing in again to an agent open in the window uses its saved password")
    func expiredCurrentAgent() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let created = try await accounts.createAgent(
            AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude"))
        let agent = try #require(created)
        accounts.select(agent)
        agent.expireSessionForChecks()
        let expired = try #require(accounts.agent(for: agent))
        try await agent.logout()
        accounts.signedOut(agent, signingInAgain: true, agent: expired)
        #expect(await eventually { accounts.current.user?.id == "@me:localhost" && accounts.pendingAgents.isEmpty })
        #expect(accounts.current === agent && !agent.sessionExpired)
        await agent.stopForChecks()
    }

    @Test("A new agent signs its own device, so people on Element can exchange encrypted messages with it")
    func signedDevice() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let created = try await accounts.createAgent(
            AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude"))
        let agent = try #require(created)
        let password = try #require(credentials.agents().first?.password)
        #expect(await eventually { server.crossSigningPassword == password })
        await agent.stopForChecks()
    }

    @Test("Signed in on a second Mac, an agent keeps the identity it has on the first")
    func secondDevice() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let created = try await accounts.createAgent(
            AgentForm(homeserver: server.url, username: "me", displayName: "Owner · Claude"))
        let first = try #require(created)
        #expect(await eventually { (try? credentials.agents().first?.recoveryKey) != nil })
        let identity = try #require(server.identityKey)

        let otherRoot = try TemporaryDirectory()
        let otherCredentials = SecureSessionStore(file: otherRoot.path("sessions"))
        try otherCredentials.saveAgents(credentials.agents())
        let other = Accounts(credentials: otherCredentials, roots: [otherRoot.path("data"), otherRoot.path("cache")])
        await other.restore()
        let arrived = try #require(other.pendingAgents.first)
        let second = try #require(try await other.resumeAgent(arrived.id))
        #expect(await eventually { server.signedDevices == ["TEST", "TEST2"] })
        #expect(server.identityKey == identity)
        await first.stopForChecks()
        await second.stopForChecks()
    }

    @Test("A generated account can sign back in after logout without regaining any CLI access")
    func signInAgain() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: "me", displayName: "Owner · Claude")
        let result = try await accounts.createAgent(form)
        let agent = try #require(result)
        #expect(accounts.current === owner)
        #expect(agent.user?.name == form.displayName)
        #expect(accounts.pendingAgents.isEmpty)
        #expect(accounts.access(for: agent).enabled)
        #expect(accounts.access(for: agent).permissions.isEmpty)
        accounts.select(agent)
        try await agent.logoutLocally()
        accounts.signedOut(agent)
        let pending = try #require(accounts.pendingAgents.first)
        // A normal login can reuse the last signed-out account's slot.
        try agent.credentials.save(
            StoredSession(
                accessToken: "other", userId: "@someone:localhost", deviceId: "OTHER", homeserverUrl: server.url,
                storeID: UUID().uuidString, storeKey: SecureSessionStore.generateStoreKey()))
        #expect(!accounts.replacesSession(pending))
        let next = try await accounts.resumeAgent(pending.id)
        let returned = try #require(next)
        #expect(returned.user?.id == "@me:localhost")
        #expect(try agent.credentials.load()?.userId == "@someone:localhost")
        #expect(!accounts.access(for: returned).enabled)
        #expect(accounts.current === owner)
        await returned.stopForChecks()
    }

    @Test("A login for another user never becomes the configured agent")
    func wrongUser() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: "other", displayName: "Owner · Claude")
        do {
            _ = try await accounts.createAgent(form)
            Issue.record("Unexpected sign-in")
        } catch {
            #expect(error.localizedDescription == "The server signed in a different account.")
        }
        #expect(try credentials.savedStores().active.isEmpty)
        #expect(try await accounts.execute(["identities"]) == "[]")
    }

    @Test("Approval at a delegated homeserver uses the canonical ID returned by login")
    func delegatedApproval() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        let form = AgentForm(
            homeserver: server.url, username: "waiting", displayName: "Owner · Claude")
        _ = try await accounts.createAgent(form)
        let pending = try #require(accounts.pendingAgents.first)
        #expect(accounts.knownID(for: form) == nil)
        #expect(pending.approvalRequest.contains(form.username))
        #expect(pending.approvalRequest.contains(form.homeserver))
        #expect(!pending.approvalRequest.contains(pending.userID))
        var second = form
        second.username = "waiting2"
        _ = try await accounts.createAgent(second)
        let order = accounts.settingsAccounts.map(\.id)
        let result = try await accounts.resumeAgent(pending.id)
        let agent = try #require(result)
        #expect(accounts.settingsAccounts.map(\.id) == order)
        #expect(agent.user?.id == "@waiting:localhost")
        #expect(accounts.isAgent(agent))
        #expect(accounts.pendingAgents.map { $0.form.username } == ["waiting2"])
        await agent.stopForChecks()
    }

    @Test("Forgetting an agent never overwrites a newer registration in another app window")
    func staleWindow() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let roots = [root.path("data"), root.path("cache")]
        let first = Accounts(credentials: credentials, roots: roots)
        first.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        var form = AgentForm(
            homeserver: server.url, username: "waiting", displayName: "Owner · Claude")
        _ = try await first.createAgent(form)
        let pending = try #require(first.pendingAgents.first)
        let other = Accounts(credentials: SecureSessionStore(file: root.path("sessions")), roots: roots)
        other.current.user = first.current.user
        form.username = "waiting2"
        _ = try await other.createAgent(form)
        try first.forgetAgent(pending.id)
        #expect(try credentials.agents().map { $0.form.username } == ["waiting2"])
    }
}
