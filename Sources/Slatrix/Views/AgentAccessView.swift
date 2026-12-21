import SwiftUI

struct AgentAccessView: View {
    let accountID: String
    let rooms: [ChatRoom]
    let access: AgentAccess
    let identityError: (String) -> String?
    @Binding var error: String?
    let save: (AgentAccess) throws -> Void
    @State private var editing = false
    @State private var checking: String?
    @State private var prompt: String?
    @State private var pendingEnable = false
    @State private var search = ""
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    private var alias: String {
        access.alias.isEmpty ? MatrixID.localpart(accountID).lowercased() : access.alias
    }
    private var expanded: Bool { access.enabled || pendingEnable }

    var body: some View {
        let channels = rooms.filter(AgentAccess.isEligibleChannel)
        let granted = Set(access.permissions.filter { $0.value != .off }.keys)
        let unavailable = granted.subtracting(channels.map(\.id))
        let counts = access.channelCounts(in: channels)
        let searchEnabled = channels.count >= 8
        VStack(alignment: .leading, spacing: m.sp16) {
            Divider().overlay(colors.border)
            if let checking {
                checkAccess(checking, channels: channels)
            } else if let prompt {
                HStack {
                    Text("Setup prompt copied").font(m.font(.body, .semibold))
                    Spacer()
                    Button("Done") { self.prompt = nil }.buttonStyle(.textLink)
                }
                Text("Paste this into your agent. Keep Slatrix open.")
                Text(prompt).textSelection(.enabled).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
            } else {
                Toggle(isOn: Binding(get: { expanded }, set: toggle)) {
                    Text("Agent access").frame(maxWidth: .infinity, alignment: .leading)
                }.font(m.font(.body, .semibold)).toggleStyle(.switch)
                    .controlSize(m.zoom > 1.2 ? .large : .regular)
                if expanded {
                    CLIIdentityRow(
                        alias: alias, editing: $editing, validation: identityError, error: $error, commit: commitAlias)
                }
                if access.enabled, !editing, counts.allowed > 0, identityError(alias) == nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: m.sp12) {
                            Spacer(minLength: 0)
                            setupActions(channels)
                        }
                        VStack(alignment: .leading, spacing: m.sp8) { setupActions(channels) }
                    }
                }
                if !channels.isEmpty && (access.enabled || granted.count > unavailable.count) {
                    HStack {
                        Text(access.enabled ? "Channels" : "Saved permissions").font(m.font(.body, .semibold))
                        Spacer()
                        Text(
                            access.enabled
                                ? "\(counts.allowed) of \(channels.count) allowed · \(counts.writable) can send"
                                : "Inactive"
                        )
                        .font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                    }
                    if searchEnabled { SearchField(prompt: "Search channels", text: $search) }
                    channelRows(channels, search: searchEnabled ? search : "").disabled(!access.enabled || editing)
                }
                if !unavailable.isEmpty {
                    Text("Saved access to unavailable channels").font(m.font(.body, .semibold))
                    ForEach(unavailable.sorted(), id: \.self) { id in
                        HStack(spacing: m.sp8) {
                            Text(id).lineLimit(1).truncationMode(.middle).help(id)
                            Spacer(minLength: 0)
                            Text(access.permissions[id]?.title ?? "").foregroundStyle(colors.textSecondary)
                            Button("Remove") { setPermission(.off, in: id) }
                                .buttonStyle(.textLink).accessibilityLabel("Remove access to \(id)")
                                .disabled(editing)
                        }
                    }
                }
            }
        }
        .font(m.font(.body))
        .onChange(of: access) { _, _ in
            prompt = nil
            if !access.enabled { checking = nil }
        }
        .onChange(of: editing) { _, active in if !active { pendingEnable = false } }
    }

    @ViewBuilder private func setupActions(_ channels: [ChatRoom]) -> some View {
        Button("Check Access") {
            checking = channels.first { access.permission(for: $0) != .off }?.id
        }.buttonStyle(.textLink).fixedSize()
        Button("Copy Setup Prompt") {
            guard let path = Bundle.main.executableURL?.path else { return }
            let text = AgentCommand.prompt(alias: access.alias, executable: path)
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(text, forType: .string) {
                prompt = text
            } else {
                error = "Couldn’t copy the setup prompt."
            }
        }.buttonStyle(.primary).fixedSize()
    }

    @ViewBuilder private func checkAccess(_ id: String, channels: [ChatRoom]) -> some View {
        HStack {
            Text("Check Access").font(m.font(.body, .semibold))
            Spacer()
            Button("Done") { checking = nil }.buttonStyle(.textLink)
        }
        Text("CLI identity · --as \(access.alias)").textSelection(.enabled)
        let room = channels.first { $0.id == id }
        let duplicates = Set(Dictionary(grouping: channels, by: \.name).filter { $0.value.count > 1 }.keys)
        Picker("Channel", selection: Binding(get: { id }, set: { checking = $0 })) {
            if room == nil { Text("Channel unavailable").tag(id) }
            ForEach(channels) { item in
                Text(duplicates.contains(item.name) ? "\(item.writtenName) · \(item.id)" : item.writtenName).tag(
                    item.id)
            }
        }
        if let reason = identityError(access.alias) {
            Text(reason)
        } else if let room {
            switch access.permission(for: room) {
            case .off: Text("CLI access is off for this channel.")
            case .read: Text("This agent can read messages but can’t send them.")
            case .write: Text("This agent can read and send messages.")
            }
        }
    }

    @ViewBuilder private func channelRows(_ channels: [ChatRoom], search: String) -> some View {
        let query = search.hasPrefix("#") ? String(search.dropFirst()) : search
        let results = channels.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.contains(query)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let duplicates = Set(Dictionary(grouping: channels, by: \.name).filter { $0.value.count > 1 }.keys)
        if results.isEmpty {
            Text("No matching channels").foregroundStyle(colors.textSecondary)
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
        guard !editing, access.enabled || level == .off else { return }
        var next = access
        next.permissions[roomID] = level == .off ? nil : level
        apply(next)
    }

    private func toggle(_ enabled: Bool) {
        error = nil
        if enabled {
            if let reason = identityError(alias) {
                pendingEnable = true
                editing = true
                error = reason
            } else {
                _ = commitAlias(alias)
            }
        } else {
            editing = false
            pendingEnable = false
            guard access.enabled else { return }
            var next = access
            next.enabled = false
            apply(next)
        }
    }

    private func commitAlias(_ value: String) -> Bool {
        var next = access
        next.enabled = true
        next.alias = value
        return apply(next)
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
        let title = permission == .write && !canPost ? "Read only (server)" : permission.title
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
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.row).fixedSize()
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
