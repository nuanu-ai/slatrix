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
    private let inMenuBar: Bool

    @MainActor init(accounts: Accounts, inMenuBar: Bool = true) {
        let current = accounts.current
        self.inMenuBar = inMenuBar
        canAdd = current.user != nil && !current.isPreview
        let services = inMenuBar || accounts.switchable.count > 1 ? accounts.switchable : []
        let names = services.map { $0.user?.name ?? "Sign in" }
        let duplicates = Dictionary(grouping: names, by: { $0.localizedLowercase }).filter { $0.value.count > 1 }
        items = services.enumerated().map { index, account in
            var title = names[index]
            if let id = account.user?.id, duplicates[title.localizedLowercase] != nil, title != id {
                title += " (\(id))"
            }
            return Item(
                id: ObjectIdentifier(account), title: title, selected: account === current,
                available: account.canChangeAuthentication,
                shortcut: inMenuBar && index < 9
                    ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .control])
                    : nil,
                select: { Self.post("switch-account", account: account) })
        }
    }

    var body: some View {
        if !inMenuBar && !items.isEmpty { Text("Switch account") }
        ForEach(items) { item in
            Toggle(item.title, isOn: Binding(get: { item.selected }, set: { if $0 { item.select() } }))
                .keyboardShortcut(item.shortcut).disabled(!item.available)
        }
        if inMenuBar && !items.isEmpty { Divider() }
        Button("Add Account…") { Self.post("add-account") }.disabled(!canAdd)
    }

    static func post(_ action: String, account: MatrixService? = nil) {
        NotificationCenter.default.post(name: .menuAction, object: account, userInfo: ["action": action])
    }
}
