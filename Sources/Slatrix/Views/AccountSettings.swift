import SwiftUI

/// Selection here is local to Settings. Only the account switcher changes the sender.
struct AccountSettings<CurrentActions: View>: View {
    let accounts: Accounts
    let onAdd: () -> Void
    @Binding var roomID: String?
    @Binding var selected: MatrixService?
    @Binding var error: String?
    @ViewBuilder let currentActions: () -> CurrentActions
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: m.sp16) {
            if let selected {
                back(roomID == nil ? "Accounts" : "Agent Access") { self.selected = nil }
                if let user = selected.user {
                    HStack {
                        profile(user, service: selected)
                        if selected === accounts.current { active }
                    }
                    if let store = selected.agentStoreID {
                        let access = accounts.access(for: selected)
                        AgentAccessView(
                            accountID: user.id, rooms: selected.rooms, access: access,
                            identityError: { accounts.identityError($0, for: selected) }, error: $error
                        ) { next in
                            guard selected.agentStoreID == store else { throw MatrixServiceError.signedOut }
                            guard accounts.access(for: selected) == access else {
                                throw MatrixServiceError.request("Access changed. Check the account and try again.")
                            }
                            try accounts.save(next, for: selected)
                        }.id(store)
                    } else {
                        Text("Agent access unavailable").foregroundStyle(colors.textSecondary)
                    }
                    if selected === accounts.current { currentActions() }
                } else {
                    Text("Signed out")
                }
            } else if let roomID {
                back("All accounts") { self.roomID = nil }
                channel(roomID)
            } else {
                HStack {
                    Text("Accounts").font(m.font(.title3, .semibold))
                    Spacer()
                    Button(action: onAdd) { Label("Add Account…", systemImage: "plus") }.buttonStyle(.secondary)
                }
                let signedIn = accounts.services.filter { $0.user != nil }
                group {
                    ForEach(signedIn, id: \.notificationSessionID) { service in
                        if let user = service.user {
                            Button {
                                selected = service
                            } label: {
                                HStack(spacing: m.sp12) {
                                    profile(user, service: service)
                                    summary(service)
                                    chevron
                                }.padding(m.sp12)
                            }.buttonStyle(.row).linkCursor()
                            if service !== signedIn.last { Divider().overlay(colors.border) }
                        }
                    }
                }
            }
        }.font(m.font(.body)).foregroundStyle(colors.textPrimary)
    }

    private func back(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            error = nil
            action()
        } label: {
            Label(title, systemImage: "chevron.left")
        }.buttonStyle(.textLink)
    }

    private func profile(_ user: ChatUser, service: MatrixService) -> some View {
        HStack(spacing: m.sp12) {
            AvatarView(name: user.name, size: m.avatar, matrix: service, source: user.avatarURL)
            VStack(alignment: .leading, spacing: m.sp4) {
                Text(user.name).font(m.font(.title3, .semibold))
                Text(user.id).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                    .lineLimit(2).truncationMode(.middle).help(user.id)
            }
            Spacer(minLength: 0)
        }
    }

    private var active: some View {
        Label("Active in chat", systemImage: "checkmark").font(m.font(.caption)).foregroundStyle(colors.textPrimary)
    }

    private func summary(_ service: MatrixService) -> some View {
        VStack(alignment: .trailing, spacing: m.sp4) {
            if service === accounts.current {
                active
            }
            if let alias = accounts.activeAlias(for: service) {
                let access = accounts.access(for: service)
                let count = service.rooms.lazy.filter { access.permission(for: $0) != .off }.count
                Text(alias).font(m.font(.body, .medium)).lineLimit(1).truncationMode(.middle).help(alias)
                Text(count == 1 ? "Agent access · 1 channel" : "Agent access · \(count) channels")
            } else {
                Text(service.agentStoreID == nil ? "Agent access unavailable" : "Agent access off")
            }
        }.font(m.font(.caption)).foregroundStyle(colors.textSecondary)
    }

    @ViewBuilder private func channel(_ roomID: String) -> some View {
        if let room = accounts.current.rooms.first(where: { $0.id == roomID }), AgentAccess.isEligibleChannel(room) {
            let agents = accounts.channelAgents(in: roomID)
            Text("Agent access in \(room.writtenName)").font(m.font(.title3, .semibold))
            if agents.isEmpty {
                Text("No accounts with agent access in this channel").foregroundStyle(colors.textSecondary)
            } else {
                group {
                    ForEach(agents) { agent in
                        HStack(spacing: m.sp12) {
                            let service = accounts.services.first { $0.agentStoreID == agent.id }
                            Button {
                                selected = service
                            } label: {
                                HStack(spacing: m.sp12) {
                                    AvatarView(
                                        name: agent.user.name, size: m.avatar, matrix: service,
                                        source: agent.user.avatarURL)
                                    VStack(alignment: .leading, spacing: m.sp4) {
                                        Text(agent.user.name).font(m.font(.body, .semibold))
                                        Text(agent.alias).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                                    }
                                    Spacer(minLength: 0)
                                    chevron
                                }
                            }.buttonStyle(.row).linkCursor()
                            AgentPermissionMenu(
                                label: agent.alias, permission: agent.permission, canPost: agent.canPost
                            ) { value in
                                do {
                                    try accounts.setPermission(value, for: agent, in: roomID)
                                    error = nil
                                } catch { self.error = error.localizedDescription }
                            }
                        }.padding(m.sp12)
                        if agent.id != agents.last?.id { Divider().overlay(colors.border) }
                    }
                }
            }
        } else {
            Text("Channel unavailable").foregroundStyle(colors.textSecondary)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(m.font(.caption, .medium)).foregroundStyle(colors.textSecondary)
    }

    private func group(@ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0, content: content)
            .background(colors.surfaceCard, in: RoundedRectangle(cornerRadius: m.radiusLarge))
            .overlay(RoundedRectangle(cornerRadius: m.radiusLarge).strokeBorder(colors.border))
    }
}
