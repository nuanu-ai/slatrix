import AppKit
import SwiftUI

@main enum SlatrixEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == "--cli" {
            runCLI(Array(args.dropFirst(2)))
            return
        }
        if args.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == "slatrix" {
            runCLI(Array(args.dropFirst()))
            return
        }
        registerDefaults(.standard)
        Performance.startLaunch()
        Performance.watchMainThread()
        SDKLogging.start()
        SlatrixApp.main()
    }

    static var socketURL: URL { AppPaths.temporary.appendingPathComponent("Agent/agent.sock") }

    private static func runCLI(_ arguments: [String]) {
        if arguments.isEmpty || arguments == ["--help"] {
            print(AgentCommand.usage)
            return
        }
        do {
            _ = try AgentCommand(arguments)
            print(try AgentSocket.request(arguments, url: socketURL))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    /// macOS guesses what a field is for and offers AutoFill under it, such as contacts under Find members. Only the
    /// sign-in fields want AutoFill, and their content types still ask for it.
    static func registerDefaults(_ defaults: UserDefaults) {
        defaults.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
    }
}

struct SlatrixApp: App {
    @NSApplicationDelegateAdaptor(SlatrixAppDelegate.self) private var appDelegate
    @FocusedValue(\.accountActionsEnabled) private var accountActionsEnabled
    @State private var accounts = Accounts()
    @State private var socket = AgentSocket(url: SlatrixEntry.socketURL)
    private var matrix: MatrixService { accounts.current }
    @StateObject private var appearance = AppearanceStore()
    var body: some Scene {
        Window("Slatrix", id: "main") {
            Group {
                if accounts.restored {
                    RootView(matrix: matrix, localStore: .shared, attachmentDrafts: .shared, accounts: accounts)
                        .id(ObjectIdentifier(matrix))
                        .environment(accounts)
                } else {
                    DelayedProgress(interval: .appLoading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task {
                guard !accounts.restored else { return }
                await accounts.restore()
                do {
                    try socket.start { [accounts] args in try await accounts.execute(args) }
                } catch {
                    matrix.errorMessage = "Couldn’t start agent access. " + error.localizedDescription
                }
            }
            .environmentObject(appearance)
            .environment(\.metrics, metrics)
            .preferredColorScheme(appearance.preferredColorScheme)
            .background(WindowConfiguration(background: NSColor(appearance.colors.canvas).withAlphaComponent(1)))
            .frame(
                minWidth: minimumSize.width, minHeight: minimumSize.height)
        }
        .windowStyle(.hiddenTitleBar).defaultSize(width: 1440, height: 940)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }.disabled(
                    !AppUpdater.shared.canCheckForUpdates)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Preferences…") { menuAction("preferences") }.keyboardShortcut(",")
            }
            CommandGroup(after: .newItem) {
                Button("New Message…") { menuAction("new-message") }.keyboardShortcut("n")
                Button("New Channel…") { menuAction("new-channel") }.keyboardShortcut(
                    "n", modifiers: [.command, .shift])
                Divider()
                Button("Attach File…") { menuAction("attach") }.keyboardShortcut("u")
            }
            CommandGroup(before: .toolbar) {
                SidebarMenuItem { menuAction("toggle-sidebar") }
                RightPaneMenuItem { menuAction("toggle-pane") }
                Divider()
                Button("Actual Size") { appearance.zoom = 1 }.keyboardShortcut("0")
                Button("Zoom In") { appearance.zoom = AppearanceStore.zoomedIn(appearance.zoom) }
                    .keyboardShortcut("+").disabled(!appearance.canZoomIn)
                Button("Zoom Out") { appearance.zoom = AppearanceStore.zoomedOut(appearance.zoom) }
                    .keyboardShortcut("-").disabled(!appearance.canZoomOut)
                Divider()
            }
            CommandMenu("Accounts") {
                AccountMenuItems(accounts: accounts).disabled(accountActionsEnabled != true)
            }
            CommandMenu("Go") {
                Button("Jump to…") { menuAction("search") }.keyboardShortcut("k")
                Button("Search…") { menuAction("search-messages") }.keyboardShortcut("g")
                Button("Search in Conversation…") { menuAction("search-conversation") }.keyboardShortcut("f")
                Divider()
                Button("Back") { menuAction("back") }.keyboardShortcut("[")
                Button("Forward") { menuAction("forward") }.keyboardShortcut("]")
                Divider()
                Button("Previous Conversation") { menuAction("previous-conversation") }.keyboardShortcut(
                    .upArrow, modifiers: [.option])
                Button("Next Conversation") { menuAction("next-conversation") }.keyboardShortcut(
                    .downArrow, modifiers: [.option])
                Button("Previous Unread Conversation") { menuAction("previous-unread") }.keyboardShortcut(
                    .upArrow, modifiers: [.option, .shift])
                Button("Next Unread Conversation") { menuAction("next-unread") }.keyboardShortcut(
                    .downArrow, modifiers: [.option, .shift])
                Divider()
                Button("Threads") { menuAction("threads") }.keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Direct Messages") { menuAction("dms") }.keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Activity") { menuAction("activity") }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Later") { menuAction("later") }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("People") { menuAction("people") }.keyboardShortcut("e", modifiers: [.command, .shift])
                Button("Files") { menuAction("files") }
                Button("Browse Channels") { menuAction("browse-channels") }.keyboardShortcut(
                    "l", modifiers: [.command, .shift])
                Divider()
                // ⌘1–⌘9 switch workspaces in rail order, as in Slack.
                ForEach(
                    Array(
                        WorkspaceRail.entries(workspaces: matrix.workspaces, rooms: matrix.rooms).prefix(9).enumerated()
                    ),
                    id: \.offset
                ) { index, space in
                    Button(space?.name ?? "All Conversations") { menuAction("workspace-\(index + 1)") }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
            CommandMenu("Conversation") {
                // Esc and ⇧Esc are routed in SlatrixAppDelegate, so the composer can use Esc first.
                Button("Mark as Read") { menuAction("mark-read") }
                Button("Mark All as Read") { menuAction("mark-all-read") }
                Divider()
                Button("React to Last Message…") { menuAction("react-last") }.keyboardShortcut(
                    "\\", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts…") { menuAction("shortcuts") }.keyboardShortcut("/")
            }
        }
        #if DEBUG
        Window("Component Gallery", id: "gallery") {
            ComponentGalleryHost(source: appearance)
        }
        #endif
    }
    private var metrics: Metrics { Metrics(zoom: appearance.zoom) }
    /// Scales with zoom but never past the screen, so 200% still fits a laptop. The narrowest is a readable
    /// conversation alone, the sidebar folded away.
    private var minimumSize: CGSize {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: CGFloat.infinity, height: .infinity)
        return CGSize(
            width: min(metrics(SidebarLayout.readableWidth), screen.width), height: min(metrics(680), screen.height))
    }
    private func menuAction(_ action: String) {
        NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": action])
    }
}

struct AccountMenuItems: View {
    let accounts: Accounts
    private var matrix: MatrixService { accounts.current }
    var body: some View {
        ForEach(Array(accounts.services.enumerated()), id: \.offset) { _, account in
            let alias = accounts.access(for: account).alias
            let name = account.user?.id ?? "Sign in"
            let label = alias.isEmpty ? name : "\(alias) — \(name)"
            Toggle(
                label,
                isOn: Binding(
                    get: { account === matrix },
                    set: { if $0 { post("switch-account", account: account) } })
            ).disabled(!account.canChangeAuthentication)
        }
        Divider()
        Button("Add Account…") { post("add-account") }
            .disabled(matrix.user == nil || matrix.isPreview)
        Button("Agent Access…") { post("agent-access") }
            .disabled(matrix.agentStoreID == nil)
        let access = accounts.access(for: matrix)
        if access.enabled, access.validAlias, let executable = Bundle.main.executableURL {
            Button("Copy Agent Prompt") {
                let prompt = AgentCommand.prompt(alias: access.alias, executable: executable.path)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
            }
        }
    }

    private func post(_ action: String, account: MatrixService? = nil) {
        NotificationCenter.default.post(name: .menuAction, object: account, userInfo: ["action": action])
    }
}

/// Says what ⇧⌘D will do: the window reports whether its sidebar, inline or as the drawer, is showing.
private struct SidebarMenuItem: View {
    let action: () -> Void
    @FocusedValue(\.sidebarShown) private var shown
    var body: some View {
        Button(shown == false ? "Show Sidebar" : "Hide Sidebar", action: action)
            .keyboardShortcut("d", modifiers: [.command, .shift])
    }
}

/// ⌘. closes the thread, list or profile beside the conversation; there is nothing for it to open.
private struct RightPaneMenuItem: View {
    let action: () -> Void
    @FocusedValue(\.rightPaneShown) private var shown
    var body: some View {
        Button("Hide Right Pane", action: action).keyboardShortcut(".").disabled(shown != true)
    }
}

@MainActor enum SlatrixTermination {
    static var flush: (() async throws -> Void)?
}

@MainActor final class SlatrixAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        _ = PlatformIntegration.shared
        _ = AppUpdater.shared
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { Self.route($0) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    /// Keys a menu item cannot hold. Returns nil for a key it handled.
    private static func route(_ event: NSEvent) -> NSEvent? {
        // The media viewer handles in-document Find, Find-bar Esc, and zoom before window-wide shortcuts.
        if DocumentPreviewKeyRouter.handle(event, in: NSApp.keyWindow) { return nil }
        if let stage = NSApp.keyWindow?.firstResponder as? MediaStageView, stage.zoom(event) { return nil }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // A menu item holds one shortcut, so unshifted ⌘= reaches Zoom In (⌘+) here, as in Slack.
        if modifiers == .command, event.charactersIgnoringModifiers == "=",
            let menu = NSApp.mainMenu?.item(withTitle: "View")?.submenu
        {
            let index = menu.indexOfItem(withTitle: "Zoom In")
            guard index >= 0, menu.items[index].isEnabled else { return event }
            menu.performActionForItem(at: index)
            return nil
        }
        // ⇧⌘\ arrives as ⌘| on most layouts, which the menu item would not match; ⌘F and ⌘G belong to the text
        // system's Find items, which a Slack user expects to search instead.
        let action: String? =
            switch (modifiers, event.charactersIgnoringModifiers) {
            case ([.command, .shift], _) where event.keyCode == 42: "react-last"
            case (.command, "f"): "search-conversation"
            case (.command, "g"): "search-messages"
            default: nil
            }
        if let action, NSApp.keyWindow?.frameAutosaveName == "SlatrixMainWindow" {
            post(action)
            return nil
        }
        // Esc and ⇧Esc mark read from anywhere in the conversation window. Text fields keep Esc (the composer
        // routes it itself once it has nothing to cancel), and so do sheets, popovers and menus.
        guard event.keyCode == 53, modifiers.subtracting(.shift).isEmpty, let window = NSApp.keyWindow,
            window.frameAutosaveName == "SlatrixMainWindow", window.attachedSheet == nil,
            !((window.firstResponder as? NSTextView)?.isEditable ?? false)
        else { return event }
        post(modifiers.contains(.shift) ? "mark-all-read" : "mark-read")
        return nil
    }
    private static func post(_ action: String) {
        NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": action])
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let flush = SlatrixTermination.flush else { return .terminateNow }
        Task {
            do {
                try await flush()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t save your drafts"
                alert.informativeText = "Copy your draft or quit again. " + MatrixService.safeError(error)
                alert.addButton(withTitle: "OK")
                alert.runModal()
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { sender.windows.first?.makeKeyAndOrderFront(nil) }
        return true
    }
}
