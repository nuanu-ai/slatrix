import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
@Suite(.tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct AccountSettingsHostedTests {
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
        try accounts.save(AgentAccess(alias: "claude-agent", enabled: true), for: bot)
        accounts.select(owner)
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let view = PreferencesView(
            matrix: owner, onClose: {}, onLogout: {}, onRecovery: {}, onEditProfile: {}, tab: .accounts
        ).environmentObject(AppearanceStore()).environment(accounts)
        let host = NSHostingView(rootView: view)
        let window = offscreenWindow(NSSize(width: 1000, height: 820))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(
            await eventually {
                accessible("@claude:example.org", in: host).contains { $0.accessibilityPerformPress?() == true }
            })
        #expect(await eventually { !accessible("#review", in: host).isEmpty })
        #expect(accessible("Sign out", in: host).isEmpty)
        #expect(accounts.current === owner && owner.selectedRoomID == "!mine:example.org")
    }
}
