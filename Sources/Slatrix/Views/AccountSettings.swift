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

    @State private var creating = false
    @State private var forgetting: SavedAgent?
    @State private var joining: String?
    @State private var joinByAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: m.sp16) {
            if let selected {
                back(roomID == nil ? "Accounts" : "Agent Access") { self.selected = nil }
                if let user = selected.user {
                    HStack {
                        profile(user, service: selected)
                        if selected === accounts.current { active }
                    }
                    if accounts.isAgent(selected) { invitation(selected, id: user.id) }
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
            } else if creating {
                back("Accounts") { creating = false }.disabled(accounts.creatingAgent)
                Text("Create Agent").font(m.font(.title3, .semibold))
                CreateAgentView(homeserver: accounts.current.homeserverURL ?? "", busy: accounts.creatingAgent) {
                    form in
                    run { try await accounts.createAgent(form) }
                }.disabled(accounts.creatingAgent)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Accounts").font(m.font(.title3, .semibold))
                        Spacer()
                        actions.fixedSize()
                    }
                    actions
                }
                ForEach(accounts.pendingAgents) { agent in pending(agent) }
                let pendingIDs = Set(accounts.pendingAgents.filter { $0.phase == .registered }.map(\.userID))
                let signedIn = accounts.services.filter { $0.user.map { !pendingIDs.contains($0.id) } ?? false }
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
            .modal(item: $forgetting) { agent in
                ConfirmModal(
                    title: "Forget the password for \(agent.userID)?",
                    message: "The server account will remain. You may lose access to it.",
                    action: "Forget Password",
                    onConfirm: {
                        forgetting = nil
                        do { try accounts.forgetAgent(agent.id) } catch { self.error = MatrixService.safeError(error) }
                    }, onCancel: { forgetting = nil })
            }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> MatrixService?) {
        error = nil
        let previous = Set(accounts.pendingAgents.map(\.id))
        Task {
            do {
                selected = try await operation()
                creating = false
            } catch {
                if accounts.pendingAgents.contains(where: { !previous.contains($0.id) }) { creating = false }
                self.error = MatrixService.safeError(error)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: m.sp12) {
            Button(action: onAdd) { Label("Add Account…", systemImage: "plus") }.buttonStyle(.secondary)
            Button("Create Agent…") {
                error = nil
                creating = true
            }.buttonStyle(.secondary)
        }.disabled(accounts.creatingAgent)
    }

    private func copyID(_ id: String) -> some View {
        Button("Copy ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id, forType: .string)
        }.buttonStyle(.textLink).help(id)
    }

    private func pending(_ agent: SavedAgent) -> some View {
        group {
            VStack(alignment: .leading, spacing: m.sp8) {
                HStack {
                    Text(agent.form.displayName).font(m.font(.body, .semibold))
                    Spacer()
                    DelayedProgress(active: accounts.creatingAgent).frame(width: m.sp16)
                    Menu {
                        if agent.phase == .unconfirmed {
                            Button("Retry Registration") {
                                run { try await accounts.resumeAgent(agent.id, retryRegistration: true) }
                            }
                        }
                        Button("Forget Password…", role: .destructive) { forgetting = agent }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: m.iconButton).accessibilityLabel(
                        "More actions")
                }
                HStack {
                    Text(agent.userID).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    copyID(agent.userID)
                }
                HStack {
                    switch agent.phase {
                    case .approval: Text("Awaiting approval · Send this ID to your admin.")
                    case .unconfirmed: Text("Registration unconfirmed")
                    case .registered: Text("Finish account setup")
                    case .configured: Text("Signed out")
                    }
                    Spacer()
                    Button(agent.phase == .approval ? "Check Again" : "Sign In") {
                        run { try await accounts.resumeAgent(agent.id) }
                    }.buttonStyle(.secondary)
                }
            }.padding(m.sp12).foregroundStyle(colors.textSecondary)
        }.disabled(accounts.creatingAgent)
    }

    private func invitation(_ service: MatrixService, id: String) -> some View {
        let invitations = service.rooms.filter { $0.membership == "invite" && !$0.isDirect }
        return VStack(alignment: .leading, spacing: m.sp8) {
            HStack {
                if invitations.isEmpty && !service.rooms.contains(where: AgentAccess.isEligibleChannel) {
                    Text(service.workspaces.isEmpty ? "Awaiting invitation" : "Join a channel to grant access")
                }
                copyID(id)
                Spacer(minLength: 0)
                Button("Join Channel…") { joinByAddress = true }.buttonStyle(.secondary)
            }
            ForEach(invitations, id: \.id) { room in
                HStack {
                    Text(room.isSpace ? room.name : room.writtenName)
                    Spacer()
                    Button("Join") {
                        joining = room.id
                        Task {
                            defer { joining = nil }
                            do { _ = try await service.acceptInvitation(room.id) } catch {
                                self.error = MatrixService.safeError(error)
                            }
                        }
                    }.buttonStyle(.secondary).disabled(joining != nil)
                }
            }
        }.modal(isPresented: $joinByAddress) {
            CreationSheet(matrix: service, kind: .join, onCreated: { _, _, _ in }, onClose: { joinByAddress = false })
        }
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
                if accounts.isAgent(service) && count == 0 {
                    if service.rooms.contains(where: { $0.membership == "invite" && !$0.isDirect }) {
                        Text("Invitation received")
                    } else if service.rooms.contains(where: AgentAccess.isEligibleChannel) {
                        Text("Choose channels")
                    } else {
                        Text(service.workspaces.isEmpty ? "Awaiting invitation" : "Join a channel")
                    }
                } else {
                    let label = accounts.isAgent(service) ? "Ready" : "Agent access"
                    Text(count == 1 ? "\(label) · 1 channel" : "\(label) · \(count) channels")
                }
            } else {
                Text(
                    service.agentStoreID == nil
                        ? "Agent access unavailable" : accounts.isAgent(service) ? "Disabled" : "Agent access off")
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
