import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
@Suite(.tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct AccountSettingsHostedTests {
    // capability: agents.create
    @Test("Create Agent opens a registration form in Settings without switching the active account")
    func openRegistration() async throws {
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("support"), root.path("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let view = PreferencesView(
            matrix: owner, onClose: {}, onLogout: {}, onRecovery: {}, onEditProfile: {},
            tab: .accounts
        ).environmentObject(AppearanceStore()).environment(accounts)
        let host = NSHostingView(rootView: view)
        let window = offscreenWindow(NSSize(width: 880, height: 720))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("Add Account", in: host).isEmpty })
        #expect(!accessible("Accounts & Agents", in: host).isEmpty)
        let create = try #require(accessible("Create Agent", in: host).first)
        try #require(create.accessibilityPerformPress?() == true)
        #expect(await eventually { !accessible("Username", in: host).isEmpty })
        #expect(accounts.current === owner && !accounts.isAdding)
    }

    @Test("An approved agent opens on the owner's channels in Settings without taking over the owner's chat")
    func completeRegistration() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        owner.rooms = [ChatRoom(id: "!dev:localhost", name: "dev")]
        _ = try await accounts.createAgent(
            AgentForm(homeserver: server.url, username: "waiting", displayName: "Owner · Claude"))
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let view = PreferencesView(
            matrix: owner, onClose: {}, onLogout: {}, onRecovery: {}, onEditProfile: {},
            tab: .accounts
        ).environmentObject(AppearanceStore()).environment(accounts)
        let host = NSHostingView(rootView: view)
        let window = offscreenWindow(NSSize(width: 880, height: 720))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("Awaiting approval", in: host).isEmpty })
        let pending = try #require(accessible("Awaiting approval", in: host).first)
        try #require(pending.accessibilityPerformPress?() == true)
        try #require(await eventually { !accessible("Check Again", in: host).isEmpty })
        #expect(!accessible("Copy Request for Admin", in: host).isEmpty)
        #expect(accessible("Copy ID", in: host).isEmpty)
        let check = try #require(accessible("Check Again", in: host).first)
        try #require(check.accessibilityPerformPress?() == true)
        try #require(await eventually { !accessible("#dev", in: host).isEmpty })
        #expect(accessible("Copy Setup Prompt", in: host).first?.isAccessibilityEnabled?() == false)
        #expect(accounts.current === owner)
        let bot = try #require(accounts.services.first { $0 !== owner })
        await bot.stopForChecks()
    }

    // capability: agents.access
    @Test("Opening a background account’s access in Settings leaves the owner in their chat")
    func manageAgent() async throws {
        let root = try TemporaryDirectory()
        let roots = [root.path("support"), root.path("cache")]
        let accounts = Accounts(credentials: SecureSessionStore(file: root.path("sessions")), roots: roots)
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        owner.selectedRoomID = "!mine:example.org"
        accounts.add()
        let bot = accounts.current
        let store = UUID().uuidString
        _ = try SessionStores.create(store, roots: roots)
        bot.configureRoomOpenForChecks(
            client: FakeClient(), roomList: FakeRoomListService(),
            user: ChatUser(id: "@claude:example.org", name: "Claude"), storeID: store)
        bot.rooms = [ChatRoom(id: "!review:example.org", name: "review")]
        try accounts.save(AgentAccess(enabled: true), for: bot)
        accounts.select(owner)
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        var switchTarget: MatrixService?
        let view = PreferencesView(
            matrix: owner, onClose: {}, onLogout: {}, onRecovery: {}, onEditProfile: {}, tab: .accounts,
            onSwitchAccount: { switchTarget = $0 }
        ).environmentObject(AppearanceStore()).environment(accounts)
        let host = NSHostingView(rootView: view)
        let window = offscreenWindow(NSSize(width: 1000, height: 820))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(await eventually { !accessible("@claude:example.org", in: host).isEmpty })
        let row = try #require(accessible("@claude:example.org", in: host).first)
        try #require(row.accessibilityPerformPress?() == true)
        #expect(await eventually { !accessible("#review", in: host).isEmpty })
        #expect(accessible("Sign out", in: host).isEmpty)
        let review = "!review:example.org"
        #expect(accessible("Copy Setup Prompt", in: host).first?.isAccessibilityEnabled?() == false)
        try await accounts.setPermission(.write, for: bot, in: review)
        try #require(
            await eventually { accessible("Copy Setup Prompt", in: host).first?.isAccessibilityEnabled?() == true })
        try accounts.save(AgentAccess(enabled: false, permissions: [review: .write]), for: bot)
        try #require(await eventually { accessible("Copy Setup Prompt", in: host).isEmpty })
        #expect(!accessible("#review", in: host).isEmpty)
        bot.rooms = []
        try #require(await eventually { !accessible("Remove access to \(review)", in: host).isEmpty })
        let remove = try #require(accessible("Remove access to \(review)", in: host).first)
        _ = remove.accessibilityPerformPress?()
        #expect(await eventually { accounts.access(for: bot) == AgentAccess() })
        #expect(switchTarget == nil)
        let switcher = try #require(accessible("Switch to This Account", in: host).first)
        try #require(switcher.accessibilityPerformPress?() == true)
        #expect(await eventually { switchTarget === bot })
        #expect(accounts.current === owner && owner.selectedRoomID == "!mine:example.org")
    }
}
