import SwiftUI

struct AccountMenuItems: View {
    private struct Item: Identifiable {
        let id: ObjectIdentifier
        let title: String
        let selected: Bool
        let available: Bool
        let shortcut: KeyboardShortcut?
        let select: () -> Void
    }

    private let items: [Item]
    private let canAdd: Bool
    private let canConfigure: Bool
    private let prompt: String?

    @MainActor init(accounts: Accounts) {
        let current = accounts.current
        canAdd = current.user != nil && !current.isPreview
        canConfigure = current.agentStoreID != nil
        items = accounts.services.enumerated().map { index, account in
            let name = account.user?.id ?? "Sign in"
            let title = accounts.activeAlias(for: account).map { "\($0) — \(name)" } ?? name
            return Item(
                id: ObjectIdentifier(account), title: title, selected: account === current,
                available: account.canChangeAuthentication,
                shortcut: index < 9
                    ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .control]) : nil,
                select: { Self.post("switch-account", account: account) })
        }
        if let alias = accounts.activeAlias(for: current), let executable = Bundle.main.executableURL {
            prompt = AgentCommand.prompt(alias: alias, executable: executable.path)
        } else {
            prompt = nil
        }
    }

    var body: some View {
        ForEach(items) { item in
            Toggle(item.title, isOn: Binding(get: { item.selected }, set: { if $0 { item.select() } }))
                .keyboardShortcut(item.shortcut).disabled(!item.available)
        }
        Divider()
        Button("Add Account…") { Self.post("add-account") }.disabled(!canAdd)
        Button("Agent Access…") { Self.post("agent-access") }.disabled(!canConfigure)
        if let prompt {
            Button("Copy Agent Prompt") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
            }
        }
    }

    private static func post(_ action: String, account: MatrixService? = nil) {
        NotificationCenter.default.post(name: .menuAction, object: account, userInfo: ["action": action])
    }
}
