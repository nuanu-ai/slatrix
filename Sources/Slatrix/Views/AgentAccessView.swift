import SwiftUI

struct AgentAccessView: View {
    let accountID: String
    let rooms: [ChatRoom]
    let access: AgentAccess
    let identityError: (String) -> String?
    @Binding var error: String?
    let save: (AgentAccess) throws -> Void
    @State private var edited: String?
    @State private var pendingEnable = false
    @State private var search = ""
    @State private var copied: UUID?
    @FocusState private var naming: Bool
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    private var alias: String {
        edited ?? (access.alias.isEmpty ? MatrixID.localpart(accountID).lowercased() : access.alias)
    }
    private var expanded: Bool { access.enabled || pendingEnable }

    var body: some View {
        let channels = rooms.filter(AgentAccess.isEligibleChannel)
        let granted = Set(access.permissions.filter { $0.value != .off }.keys)
        let unavailable = granted.subtracting(channels.map(\.id))
        let count = granted.count - unavailable.count
        VStack(alignment: .leading, spacing: m.sp16) {
            VStack(spacing: m.sp12) {
                let title = "Allow agents to act as \(MatrixID.localpart(accountID))"
                Toggle(isOn: Binding(get: { expanded }, set: toggle)) {
                    Text(title).frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel(title)
                .font(m.font(.body, .semibold)).toggleStyle(.switch)
                .controlSize(m.zoom > 1.2 ? .large : .regular)
                if expanded {
                    Divider().overlay(colors.border)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: m.sp12) {
                            identity.frame(minWidth: m(180))
                            identityButton(count).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: m.sp8) {
                            identity
                            identityButton(count)
                        }
                    }
                }
            }.padding(m.sp16)
                .background(colors.surfaceCard, in: RoundedRectangle(cornerRadius: m.radiusLarge))
                .overlay(RoundedRectangle(cornerRadius: m.radiusLarge).strokeBorder(colors.border))
            if !unavailable.isEmpty {
                Text("Saved access to unavailable channels").font(m.font(.body, .semibold))
                ForEach(unavailable.sorted(), id: \.self) { id in
                    HStack(spacing: m.sp8) {
                        Text(id).lineLimit(1).truncationMode(.middle).help(id)
                        Spacer(minLength: 0)
                        Text(access.permissions[id]?.title ?? "").foregroundStyle(colors.textSecondary)
                        Button("Remove") { setPermission(.off, in: id) }
                            .buttonStyle(.textLink).accessibilityLabel("Remove access to \(id)")
                            .disabled(expanded && alias != access.alias)
                    }
                }
            }
            if access.enabled || count > 0 {
                HStack {
                    Text(access.enabled ? "Channel access" : "Saved channel access").font(m.font(.body, .semibold))
                    Spacer()
                    Text(count == 1 ? "1 channel" : "\(count) channels")
                        .font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                }
                SearchField(prompt: "Search channels", text: $search)
                channelRows(channels).disabled(expanded && alias != access.alias)
            }
        }
        .font(m.font(.body))
        .onChange(of: naming) { _, focused in if !focused { commitAlias() } }
        .onDisappear { if edited != nil && identityError(alias) == nil { commitAlias() } }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
    }

    private var identity: some View {
        LabeledContent("Identity") {
            TextField(
                "Identity",
                text: Binding(
                    get: { alias },
                    set: {
                        edited = $0
                        error = identityError($0)
                        copied = nil
                    })
            ).labelsHidden().textFieldStyle(.field).focused($naming).onSubmit(commitAlias)
        }
    }

    private func identityButton(_ count: Int) -> some View {
        let saving = pendingEnable || alias != access.alias
        let title = saving ? "Save Identity" : copied == nil ? "Copy Setup Prompt" : "Prompt copied"
        return Button {
            if saving {
                commitAlias()
                return
            }
            guard let path = Bundle.main.executableURL?.path else { return }
            let prompt = AgentCommand.prompt(alias: access.alias, executable: path)
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(prompt, forType: .string) { copied = UUID() }
        } label: {
            ZStack {
                Label("Copy Setup Prompt", systemImage: "doc.on.doc").hidden()
                Label(title, systemImage: saving || copied != nil ? "checkmark" : "doc.on.doc")
            }
        }.buttonStyle(.primary)
            .disabled(saving ? identityError(alias) != nil : !access.enabled || count == 0)
            .help(!saving && count == 0 ? "Allow access to a channel first" : title)
    }

    @ViewBuilder private func channelRows(_ channels: [ChatRoom]) -> some View {
        let query = search.hasPrefix("#") ? String(search.dropFirst()) : search
        let results = channels.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.contains(query)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let duplicates = Set(Dictionary(grouping: channels, by: \.name).filter { $0.value.count > 1 }.keys)
        if results.isEmpty {
            Text(channels.isEmpty ? "No joined channels" : "No matching channels").foregroundStyle(colors.textSecondary)
        }
        LazyVStack(spacing: m.sp8) {
            ForEach(results) { room in
                let duplicate = duplicates.contains(room.name)
                HStack(spacing: m.sp8) {
                    Image(systemName: room.channelSymbol).foregroundStyle(colors.textSecondary)
                    VStack(alignment: .leading, spacing: m.sp2) {
                        Text(room.name).lineLimit(1)
                        if duplicate {
                            Text(room.id).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                    }.help(room.id)
                    Spacer(minLength: 0)
                    AgentPermissionMenu(
                        label: duplicate ? "\(room.writtenName), \(room.id)" : room.writtenName,
                        permission: access.permissions[room.id] ?? .off, canPost: room.canPostMessages != false
                    ) { level in setPermission(level, in: room.id) }
                }
            }
        }
    }

    private func setPermission(_ level: AgentPermission, in roomID: String) {
        guard !expanded || alias == access.alias else { return }
        var next = access
        next.permissions[roomID] = level == .off ? nil : level
        apply(next)
    }

    private func toggle(_ enabled: Bool) {
        copied = nil
        edited = nil
        error = nil
        pendingEnable = enabled
        if enabled {
            commitAlias()
            naming = true
        } else if access.enabled {
            var next = access
            next.enabled = false
            apply(next)
        }
    }

    private func commitAlias() {
        guard pendingEnable || (access.enabled && edited != nil) else { return }
        var next = access
        next.enabled = true
        next.alias = alias
        if apply(next) {
            pendingEnable = false
            edited = nil
        }
    }

    @discardableResult private func apply(_ value: AgentAccess) -> Bool {
        do {
            try save(value)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

struct AgentPermissionMenu: View {
    let label: String
    let permission: AgentPermission
    let canPost: Bool
    let onChange: (AgentPermission) -> Void
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    var body: some View {
        let title = permission == .write && !canPost ? "Read & send (currently read only)" : permission.title
        let selection = Binding<AgentPermission>(
            get: { permission },
            set: { next in
                guard next != permission, !(next == .write && !canPost) else { return }
                onChange(next)
            })
        Menu {
            Picker(label, selection: selection) {
                ForEach(AgentPermission.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                        .disabled(option == .write && !canPost)
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: m.sp8) {
                Text(title)
                Image(systemName: "chevron.up.chevron.down").font(m.font(.caption, .medium))
            }
            .foregroundStyle(permission == .off ? colors.textSecondary : colors.textPrimary)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.secondary).controlSize(.small).fixedSize()
        .accessibilityLabel(label).accessibilityValue(title)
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
