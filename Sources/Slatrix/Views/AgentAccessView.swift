import SwiftUI

struct AgentAccessView: View {
    let name: String
    /// What the account is in, and what it can enter: the open account's channels and its own invitations.
    let rooms: [ChatRoom]
    var others: [ChatRoom] = []
    let access: AgentAccess
    /// Permissions still being set, by channel.
    var changing: [String: AgentPermission] = [:]
    @Binding var error: String?
    let setEnabled: (Bool) throws -> Void
    let setPermission: (AgentPermission, String) async throws -> Void
    @State private var prompt: String?
    @State private var search = ""
    /// The channels listed first. They stay the ones from when the page opened, so a row never moves under the pointer.
    @State private var leading: Set<String>?
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    var body: some View {
        let joined = rooms.filter(AgentAccess.isEligible)
        let granted = Set(access.permissions.filter { $0.value != .off }.keys)
        let listed = (joined + others).filter { access.enabled || granted.contains($0.id) }
        let unavailable = granted.subtracting(listed.map(\.id))
        VStack(alignment: .leading, spacing: m.sp16) {
            Divider().overlay(colors.border)
            if let prompt {
                HStack {
                    Text("Setup prompt copied").font(m.font(.body, .semibold))
                    Spacer()
                    Button("Done") { self.prompt = nil }.buttonStyle(.textLink)
                }
                Text("Paste this into your agent. Keep Slatrix open.")
                Text(prompt).textSelection(.enabled).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
            } else {
                Toggle(isOn: Binding(get: { access.enabled }, set: toggle)) {
                    Text("Agent access").frame(maxWidth: .infinity, alignment: .leading)
                }.font(m.font(.body, .semibold)).toggleStyle(.switch)
                    .controlSize(m.zoom > 1.2 ? .large : .regular)
                if access.enabled || !listed.isEmpty {
                    let direct = listed.filter(\.isDirect)
                    HStack(spacing: m.sp12) {
                        Text("Channels").font(m.font(.body, .semibold))
                        Spacer(minLength: 0)
                        if access.enabled {
                            Button("Copy Setup Prompt", action: copyPrompt).buttonStyle(.primary).fixedSize()
                                .disabled(access.channelCounts(in: joined).allowed == 0)
                        }
                    }
                    if direct.count == listed.count { Text("No channels").foregroundStyle(colors.textSecondary) }
                    let searchable = listed.count >= 8
                    if searchable {
                        SearchField(
                            prompt: direct.isEmpty ? "Search channels" : "Search channels and people", text: $search)
                    }
                    let first = leading ?? Set(joined.map(\.id))
                    let duplicates = Set(Dictionary(grouping: listed, by: \.name).filter { $0.value.count > 1 }.keys)
                    let query = searchable ? search : ""
                    let channels = matches(listed.filter { !$0.isDirect }, first: first, search: query)
                    if channels.isEmpty, direct.count < listed.count {
                        Text("No matching channels").foregroundStyle(colors.textSecondary)
                    }
                    rows(channels, duplicates: duplicates)
                    let people = matches(direct, first: first, search: query)
                    if !people.isEmpty {
                        Text("Direct messages").font(m.font(.body, .semibold))
                        rows(people, duplicates: duplicates)
                    }
                }
                if !unavailable.isEmpty {
                    Text("Saved access to unavailable channels").font(m.font(.body, .semibold))
                    ForEach(unavailable.sorted(), id: \.self) { id in
                        HStack(spacing: m.sp8) {
                            Text(id).lineLimit(1).truncationMode(.middle).help(id)
                            Spacer(minLength: 0)
                            Text(access.permissions[id]?.title ?? "").foregroundStyle(colors.textSecondary)
                            Button("Remove") { change(.off, in: id) }
                                .buttonStyle(.textLink).accessibilityLabel("Remove access to \(id)")
                        }
                    }
                }
            }
        }
        .font(m.font(.body))
        .onAppear { leading = Set(joined.map(\.id)) }
        .onChange(of: access) { _, _ in prompt = nil }
    }

    private func copyPrompt() {
        guard let path = Bundle.main.executableURL?.path else { return }
        let text = AgentCommand.prompt(name: name, executable: path)
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) {
            prompt = text
        } else {
            error = "Couldn’t copy the setup prompt."
        }
    }

    /// The conversations a search leaves, those listed first on top and the rest by name.
    private func matches(_ rooms: [ChatRoom], first: Set<String>, search: String) -> [ChatRoom] {
        let query = search.hasPrefix("#") ? String(search.dropFirst()) : search
        return rooms.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.contains(query)
        }.sorted {
            let (left, right) = (first.contains($0.id), first.contains($1.id))
            if left != right { return left }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func rows(_ results: [ChatRoom], duplicates: Set<String>) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(results) { room in
                let duplicate = duplicates.contains(room.name)
                HStack(spacing: m.sp8) {
                    Image(systemName: room.isDirect ? "person" : room.channelSymbol)
                        .foregroundStyle(colors.textSecondary).frame(width: m.sp16)
                    VStack(alignment: .leading, spacing: m.sp2) {
                        HStack(spacing: m.sp8) {
                            Text(room.name).lineLimit(1)
                            // Anyone can send one under any name, and choosing a permission accepts it.
                            if room.membership == "invite" {
                                Text("Invitation").font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                            }
                        }
                        if duplicate {
                            Text(room.id).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                    }.help(room.id)
                    Spacer(minLength: 0)
                    AgentPermissionMenu(
                        label: duplicate ? "\(room.writtenName), \(room.id)" : room.writtenName,
                        permission: changing[room.id] ?? access.permissions[room.id] ?? .off,
                        canPost: room.canPostMessages != false, busy: changing[room.id] != nil
                    ) { level in change(level, in: room.id) }
                }
                .padding(m.sp8).modifier(SidebarRowFill(selected: false))
                if room.id != results.last?.id { Divider().overlay(colors.border).padding(.horizontal, m.sp8) }
            }
        }.padding(.horizontal, -m.sp8)
    }

    private func change(_ level: AgentPermission, in roomID: String) {
        error = nil
        Task {
            do { try await setPermission(level, roomID) } catch { self.error = MatrixService.safeError(error) }
        }
    }

    private func toggle(_ enabled: Bool) {
        error = nil
        do { try setEnabled(enabled) } catch { self.error = MatrixService.safeError(error) }
    }
}

struct AgentPermissionMenu: View {
    let label: String
    let permission: AgentPermission
    let canPost: Bool
    var busy = false
    let onChange: (AgentPermission) -> Void
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    var body: some View {
        let title = permission == .write && !canPost ? "Read only (server)" : permission.title
        let selection = Binding<AgentPermission>(
            get: { permission },
            set: { next in
                // The same choice again brings back an agent that has left the channel.
                guard !(next == .write && !canPost) else { return }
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
        .disabled(busy)
        .padding(.leading, m.sp24).overlay(alignment: .leading) { DelayedProgress(active: busy) }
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
