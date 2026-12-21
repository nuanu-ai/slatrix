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
            homeserver: server.url, username: "waiting", displayName: "Owner · Claude", alias: "claude-agent")
        let result = try await accounts.createAgent(form)
        #expect(result == nil)
        #expect(accounts.current === owner)
        let restarted = Accounts(credentials: credentials, roots: roots)
        await restarted.restore()
        let pending = try #require(restarted.pendingAgents.first)
        #expect(pending.phase == .approval)
        #expect(pending.form.alias == "claude-agent")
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

    @Test("A definite refusal frees the identity, a lost response preserves the password for retry")
    func recovery() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let credentials = SecureSessionStore(file: root.path("sessions"))
        let accounts = Accounts(credentials: credentials, roots: [root.path("data"), root.path("cache")])
        accounts.current.user = ChatUser(id: "@owner:example.org", name: "Owner")
        var form = AgentForm(
            homeserver: server.url, username: "taken", displayName: "Owner · Claude", alias: "claude-agent")
        await #expect(throws: (any Error).self) { try await accounts.createAgent(form) }
        #expect(try credentials.agents().isEmpty)
        form.username = "interrupted"
        await #expect(throws: (any Error).self) { try await accounts.createAgent(form) }
        let pending = try #require(accounts.pendingAgents.first)
        #expect(pending.phase == .unconfirmed)
        await #expect(throws: (any Error).self) { try await accounts.resumeAgent(pending.id, retryRegistration: true) }
        let stored = try #require(credentials.agents().first)
        let preserved = stored.password == pending.password && !stored.password.isEmpty
        #expect(preserved)
        try accounts.forgetAgent(pending.id)
        #expect(try credentials.agents().isEmpty)
    }
}
