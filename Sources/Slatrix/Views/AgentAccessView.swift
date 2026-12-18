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
    @FocusState private var naming: Bool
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
            title: "Agent Access", height: 560, onClose: onClose, secondary: ModalAction("Cancel", action: onClose),
            primary: ModalAction("Save", disabled: draft.enabled && !draft.validAlias, action: apply)
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: m.sp12) {
                    Text(accountID).font(m.font(.body)).foregroundStyle(colors.textSecondary).textSelection(.enabled)
                    Toggle("Allow local agents to use this account", isOn: $draft.enabled)
                        .toggleStyle(.switch).controlSize(m.zoom > 1.2 ? .large : .regular)
                        .onChange(of: draft.enabled) { _, enabled in naming = enabled }
                    VStack(alignment: .leading, spacing: m.sp12) {
                        LabeledContent("Identity") {
                            TextField("Identity", text: $draft.alias).labelsHidden().textFieldStyle(.field)
                                .focused($naming)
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
                                    permissionMenu(room)
                                }
                            }
                        }
                    }.disabled(!draft.enabled)
                }.font(m.font(.body)).padding(m.sp4)
            }
            .onChange(of: draft) { error = nil }
            .overlay(alignment: .bottom) {
                if draft.enabled && !draft.validAlias {
                    Banner(text: "Start with a–z or 0–9. Use up to 32 characters including . _ -")
                } else if let error {
                    Banner(text: error, onDismiss: { self.error = nil })
                }
            }
        }
    }

    private func permissionMenu(_ room: ChatRoom) -> some View {
        let access = Binding<AgentPermission>(
            get: { draft.permissions[room.id] ?? .off },
            set: { draft.permissions[room.id] = $0 == .off ? nil : $0 })
        let label = duplicateNames.contains(room.name) ? "\(room.writtenName), \(room.id)" : room.writtenName
        return Menu {
            Picker(label, selection: access) {
                ForEach(AgentPermission.allCases, id: \.self) { permission in
                    Text(permission.title).tag(permission)
                        .disabled(permission == .write && room.canPostMessages == false)
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: m.sp8) {
                Text(access.wrappedValue.title)
                Image(systemName: "chevron.up.chevron.down").font(m.font(.caption, .medium))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.secondary).controlSize(.small).fixedSize()
        .accessibilityLabel(label).accessibilityValue(access.wrappedValue.title)
    }

    private func apply() {
        do {
            try save(draft)
            onClose()
        } catch { self.error = error.localizedDescription }
    }
}

extension AgentPermission {
    fileprivate var title: String {
        switch self {
        case .off: "Off"
        case .read: "Read only"
        case .write: "Read & send"
        }
    }
}
