import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
@Suite(.tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct AccountSettingsHostedTests {
    private func shows(_ text: String, in view: NSView) -> Bool {
        view.layoutSubtreeIfNeeded()
        func containsText(_ element: AnyObject) -> Bool {
            if element.accessibilityRole?() == .staticText,
                let object = element as? NSObject,
                let value = object.perform(#selector(NSAccessibilityProtocol.accessibilityValue))?.takeUnretainedValue()
                    as? String, value.contains(text)
            {
                return true
            }
            return (element.accessibilityChildren?() ?? []).contains { containsText($0 as AnyObject) }
        }
        return containsText(view)
    }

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
        #expect(
            await eventually {
                !accessible("Username", in: host).isEmpty && !accessible("CLI identity", in: host).isEmpty
            })
        #expect(accounts.current === owner)
        let edit = try #require(accessible("Edit CLI identity", in: host).first)
        try #require(edit.accessibilityPerformPress?() == true)
        #expect(await eventually { !accessible("Cancel editing identity", in: host).isEmpty })
        #expect(!accounts.isAdding)
    }

    @Test("An approved agent can join channels in Settings without taking over the owner's chat")
    func completeRegistration() async throws {
        let server = try await FakeHomeserver(room: "!dev:localhost", messages: [])
        let root = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: root.path("sessions")),
            roots: [root.path("data"), root.path("cache")])
        let owner = accounts.current
        owner.user = ChatUser(id: "@owner:example.org", name: "Owner")
        _ = try await accounts.createAgent(
            AgentForm(
                homeserver: server.url, username: "waiting",
                displayName: "Owner · Claude", alias: "claude-agent"))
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
        try #require(await eventually { shows("Awaiting invitation", in: host) })
        #expect(accessible("Copy Setup Prompt", in: host).isEmpty)
        #expect(accessible("Search channels", in: host).isEmpty)
        #expect(!accessible("Join Channel", in: host).isEmpty)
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
        try accounts.save(AgentAccess(alias: "claude-agent", enabled: true), for: bot)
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
        func identity(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue == "claude-agent" { return field }
            return view.subviews.lazy.compactMap { identity(in: $0) }.first
        }
        #expect(accessible("Search channels", in: host).isEmpty)
        #expect(accessible("Copy Setup Prompt", in: host).isEmpty)
        let edit = try #require(accessible("Edit CLI identity", in: host).first)
        try #require(edit.accessibilityPerformPress?() == true)
        try #require(await eventually { identity(in: host) != nil })
        let field = try #require(identity(in: host))
        field.selectText(nil)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("Bad Name", replacementRange: editor.selectedRange())
        try #require(await eventually { field.stringValue == "Bad Name" })
        #expect(await eventually { !accessible("Start with", in: host).isEmpty })
        let menu = try #require(accessible("#review", in: host).first)
        #expect(menu.isAccessibilityEnabled?() == false)
        editor.selectAll(nil)
        editor.insertText("new-name", replacementRange: editor.selectedRange())
        #expect(
            await eventually { accessible("Save Identity", in: host).contains { $0.isAccessibilityEnabled?() == true } }
        )
        let save = try #require(accessible("Save Identity", in: host).first)
        _ = save.accessibilityPerformPress?()
        #expect(await eventually { accounts.activeAlias(for: bot) == "new-name" })
        try accounts.save(
            AgentAccess(alias: "new-name", enabled: true, permissions: ["!review:example.org": .write]), for: bot)
        try #require(await eventually { !accessible("Copy Setup Prompt", in: host).isEmpty })
        #expect(shows("1 of 1 allowed", in: host))
        bot.rooms.append(ChatRoom(id: "!other:example.org", name: "review"))
        let check = try #require(accessible("Check Access", in: host).first)
        try #require(check.accessibilityPerformPress?() == true)
        try #require(await eventually { shows("can read and send", in: host) })
        #expect(shows("Use the channel ID", in: host))
        #expect(shows("!review:example.org", in: host))
        bot.rooms.removeLast()
        bot.rooms[0].canPostMessages = false
        try #require(await eventually { shows("can’t send", in: host) })
        let done = try #require(accessible("Done", in: host).first)
        try #require(done.accessibilityPerformPress?() == true)
        #expect(await eventually { shows("0 can send", in: host) })
        try accounts.save(
            AgentAccess(alias: "new-name", enabled: false, permissions: ["!review:example.org": .write]), for: bot)
        try #require(await eventually { accessible("Copy Setup Prompt", in: host).isEmpty })
        #expect(accessible("#review", in: host).first?.isAccessibilityEnabled?() == false)
        #expect(accounts.activeAlias(for: bot) == nil)
        let revoke = try #require(accessible("Remove access to !review:example.org", in: host).first)
        try #require(revoke.accessibilityPerformPress?() == true)
        try #require(await eventually { accounts.access(for: bot).permissions.isEmpty })
        #expect(accounts.activeAlias(for: bot) == nil)
        try accounts.save(
            AgentAccess(alias: "new-name", enabled: false, permissions: ["!review:example.org": .write]), for: bot)
        bot.rooms = []
        try #require(await eventually { !accessible("Remove access to !review:example.org", in: host).isEmpty })
        let remove = try #require(accessible("Remove access to !review:example.org", in: host).first)
        _ = remove.accessibilityPerformPress?()
        #expect(
            await eventually { accounts.access(for: bot).permissions.isEmpty && accounts.activeAlias(for: bot) == nil })
        #expect(switchTarget == nil)
        let switcher = try #require(accessible("Switch to This Account", in: host).first)
        try #require(switcher.accessibilityPerformPress?() == true)
        #expect(await eventually { switchTarget === bot })
        #expect(accounts.current === owner && owner.selectedRoomID == "!mine:example.org")
    }
}
