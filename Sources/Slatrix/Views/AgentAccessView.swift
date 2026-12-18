import SwiftUI

struct AgentAccessView: View {
    let accountID: String
    let rooms: [ChatRoom]
    private let duplicateNames: Set<String>
    @State private var draft: AgentAccess
    let save: (AgentAccess) throws -> Void
    let onClose: () -> Void
    @State private var search = ""
    @State private var error: String?
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    init(
        accountID: String, rooms: [ChatRoom], access: AgentAccess, save: @escaping (AgentAccess) throws -> Void,
        onClose: @escaping () -> Void
    ) {
        self.accountID = accountID
        self.rooms = rooms.filter(AgentAccess.isEligibleChannel).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        duplicateNames = Set(Dictionary(grouping: self.rooms, by: \.name).filter { $0.value.count > 1 }.keys)
        self.save = save
        self.onClose = onClose
        var value = access
        if value.alias.isEmpty { value.alias = MatrixID.localpart(accountID) }
        _draft = State(initialValue: value)
    }

    var body: some View {
        Modal(
            title: "Agent access", height: 560, onClose: onClose, secondary: ModalAction("Cancel", action: onClose),
            primary: ModalAction("Save", disabled: draft.enabled && !draft.validAlias, action: apply)
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: m.sp12) {
                    Text(accountID).font(m.font(.body)).foregroundStyle(colors.textSecondary).textSelection(.enabled)
                    Toggle("Allow local agents to use this account", isOn: $draft.enabled).toggleStyle(.switch)
                    VStack(alignment: .leading, spacing: m.sp12) {
                        LabeledContent("Identity") {
                            TextField("Identity", text: $draft.alias).labelsHidden().textFieldStyle(.field)
                        }
                        if !draft.validAlias {
                            Text(
                                "Use up to 32 lowercase letters, numbers, dots, underscores or hyphens. Start with a letter or number."
                            ).font(m.font(.subheadline)).foregroundStyle(colors.textSecondary)
                        }
                        SearchField(prompt: "Search channels", text: $search)
                        let results = rooms.filter {
                            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.contains(search)
                        }
                        if results.isEmpty {
                            Text(rooms.isEmpty ? "No joined channels" : "No matching channels").foregroundStyle(
                                colors.textSecondary)
                        }
                        LazyVStack(spacing: m.sp8) {
                            ForEach(results) { room in
                                HStack(spacing: m.sp12) {
                                    VStack(alignment: .leading, spacing: m.sp2) {
                                        Text(room.writtenName).lineLimit(1).truncationMode(.tail)
                                        if duplicateNames.contains(room.name) {
                                            Text(room.id).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                        }
                                    }.help(room.id)
                                    Spacer(minLength: 0)
                                    Picker(
                                        room.writtenName,
                                        selection: Binding(
                                            get: {
                                                draft.enabled
                                                    ? draft.permission(for: room) : draft.permissions[room.id] ?? .off
                                            },
                                            set: { draft.permissions[room.id] = $0 == .off ? nil : $0 }
                                        )
                                    ) {
                                        Text("Off").tag(AgentPermission.off)
                                        Text("Read only").tag(AgentPermission.read)
                                        Text("Read & send").tag(AgentPermission.write).disabled(
                                            room.canPostMessages == false)
                                    }.labelsHidden().fixedSize().accessibilityLabel(room.writtenName)
                                }
                            }
                        }
                    }.disabled(!draft.enabled)
                }.font(m.font(.body)).padding(m.sp4)
            }
            if let error { InlineErrorView(message: error) }
        }
    }

    private func apply() {
        do {
            try save(draft)
            onClose()
        } catch { self.error = error.localizedDescription }
    }
}
