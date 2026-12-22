import SwiftUI

/// Opening a profile never changes the sender. Switching is a separate action.
struct AccountSettings<CurrentActions: View>: View {
    let accounts: Accounts
    let onAdd: () -> Void
    let onSwitch: ((MatrixService) -> Void)?
    @Binding var roomID: String?
    @Binding var selected: MatrixService?
    @Binding var error: String?
    @ViewBuilder let currentActions: () -> CurrentActions
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    @State private var creating = false
    @State private var pendingID: UUID?
    @State private var copiedRequest: String?
    @State private var forgetting: SavedAgent?
    @State private var confirming: SavedAgent?
    @State private var joining: String?
    @State private var joinByAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: m.sp16) {
            if let selected {
                HStack {
                    back(roomID == nil ? "Accounts & Agents" : "Agent Access") { self.selected = nil }
                    Spacer()
                    if selected !== accounts.current, let onSwitch, selected.user != nil {
                        Button("Switch to This Account") { onSwitch(selected) }.buttonStyle(.textLink)
                    }
                }
                if let user = selected.user {
                    HStack {
                        profile(user, service: selected, detail: true)
                        if selected === accounts.current { active }
                    }
                    if accounts.isAgent(selected) { invitation(selected, id: user.id) }
                    if let store = selected.agentStoreID {
                        let access = accounts.access(for: selected)
                        AgentAccessView(
                            accountID: user.id, rooms: selected.rooms, access: access,
                            onJoin: accounts.isAgent(selected) ? { joinByAddress = true } : nil,
                            identityError: { accounts.identityError($0, for: selected) }, error: $error
                        ) { next in
                            guard selected.agentStoreID == store else { throw MatrixServiceError.signedOut }
                            guard accounts.access(for: selected) == access else {
                                throw MatrixServiceError.request("Access changed. Check the account and try again.")
                            }
                            try accounts.save(next, for: selected)
                        }.id(store)
                    } else {
                        Text(unavailable(selected)).foregroundStyle(colors.textSecondary)
                    }
                    if selected === accounts.current { currentActions() }
                } else {
                    Text("Signed out")
                }
            } else if let roomID {
                back("All accounts") { self.roomID = nil }
                channel(roomID)
            } else if creating {
                back("Accounts & Agents") { creating = false }.disabled(accounts.creatingAgent)
                Text("Create Agent").font(m.font(.title3, .semibold))
                CreateAgentView(
                    homeserver: accounts.current.homeserverURL ?? "", busy: accounts.creatingAgent, error: $error,
                    preview: accounts.knownID,
                    validation: { accounts.identityError($0, for: nil) },
                    onCancel: {
                        creating = false
                        error = nil
                    }
                ) { form in
                    run { try await accounts.createAgent(form) }
                }.disabled(accounts.creatingAgent)
            } else if let agent = accounts.pendingAgents.first(where: { $0.id == pendingID }) {
                back("Accounts & Agents") { pendingID = nil }.disabled(accounts.creatingAgent)
                pending(agent).disabled(accounts.creatingAgent)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: m.sp12) {
                        Text("Accounts & Agents").font(m.font(.title3, .semibold)).fixedSize()
                        Spacer(minLength: 0)
                        actions.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: m.sp12) {
                        Text("Accounts & Agents").font(m.font(.title3, .semibold))
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: m.sp12) { actions }.fixedSize()
                            VStack(alignment: .leading, spacing: m.sp8) { actions }
                        }
                    }
                }.controlSize(.small).disabled(accounts.creatingAgent)
                VStack(spacing: 0) {
                    ForEach(accounts.settingsAccounts, id: \.id) { row in
                        switch row.account {
                        case .signedIn(let service):
                            accountRow(service)
                        case .pending(let agent):
                            Divider().overlay(colors.border)
                            Button {
                                error = nil
                                pendingID = agent.id
                            } label: {
                                HStack(spacing: m.sp12) {
                                    profile(
                                        ChatUser(id: agent.registrationAddress, name: agent.form.displayName),
                                        service: nil)
                                    Text(status(agent)).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                                    chevron
                                }.padding(.vertical, m.sp12)
                            }.buttonStyle(.row).linkCursor()
                        }
                    }
                }
            }
        }.font(m.font(.body)).foregroundStyle(colors.textPrimary)
            .modal(isPresented: $joinByAddress) {
                if let selected {
                    CreationSheet(
                        matrix: selected, kind: .join, onCreated: { _, _, _ in }, onClose: { joinByAddress = false })
                }
            }
            .modal(item: $confirming) { agent in
                let warning = accounts.signInWarning(for: agent)
                ConfirmModal(
                    title: warning?.title ?? "", message: warning?.message ?? "", action: warning?.action ?? "",
                    onConfirm: {
                        confirming = nil
                        resume(agent)
                    }, onCancel: { confirming = nil })
            }
            .modal(item: $forgetting) { agent in
                ConfirmModal(
                    title: "Forget the password for \(agent.registrationAddress)?",
                    message: "The server account will remain. You may lose access to it.",
                    action: "Forget Password",
                    onConfirm: {
                        forgetting = nil
                        do {
                            try accounts.forgetAgent(agent.id)
                            pendingID = nil
                        } catch { self.error = MatrixService.safeError(error) }
                    }, onCancel: { forgetting = nil })
            }
    }

    private func resume(_ agent: SavedAgent) { run { try await accounts.resumeAgent(agent.id) } }

    private func run(_ operation: @escaping @MainActor () async throws -> MatrixService?) {
        error = nil
        let previous = Set(accounts.pendingAgents.map(\.id))
        Task {
            do {
                let service = try await operation()
                selected = service
                if service != nil { pendingID = nil }
                creating = false
            } catch {
                self.error = MatrixService.safeError(error)
            }
            if let newAgent = accounts.pendingAgents.first(where: { !previous.contains($0.id) }) {
                pendingID = newAgent.id
                creating = false
            }
        }
    }

    @ViewBuilder private func accountRow(_ service: MatrixService) -> some View {
        if let user = service.user {
            Divider().overlay(colors.border)
            Button {
                error = nil
                selected = service
            } label: {
                HStack(spacing: m.sp12) {
                    profile(user, service: service)
                    summary(service)
                    chevron
                }.padding(.vertical, m.sp12)
            }.buttonStyle(.row).linkCursor()
        }
    }

    @ViewBuilder private var actions: some View {
        Button(action: onAdd) {
            ZStack {
                Text("Create Agent…").hidden()
                Text("Add Account…")
            }
        }.buttonStyle(.secondary).accessibilityLabel("Add Account…")
        Button {
            error = nil
            creating = true
        } label: {
            ZStack {
                Text("Add Account…").hidden()
                Text("Create Agent…")
            }
        }.buttonStyle(.secondary).accessibilityLabel("Create Agent…")
    }

    private func copyID(_ id: String) -> some View {
        Button("Copy ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id, forType: .string)
        }.buttonStyle(.textLink).help(id)
    }

    private func status(_ agent: SavedAgent) -> String {
        switch agent.phase {
        case .approval: "Awaiting approval"
        case .unconfirmed: "Registration unconfirmed"
        case .registered: "Finish account setup"
        case .configured: "Signed out"
        }
    }

    @ViewBuilder private func pending(_ agent: SavedAgent) -> some View {
        HStack {
            profile(
                ChatUser(id: agent.registrationAddress, name: agent.form.displayName), service: nil,
                detail: agent.phase == .registered || agent.phase == .configured)
            Menu {
                Button("Forget Password…", role: .destructive) { forgetting = agent }
            } label: {
                Image(systemName: "ellipsis")
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: m.iconButton)
                .accessibilityLabel("Account actions")
        }
        Divider().overlay(colors.border)
        Label(status(agent), systemImage: agent.phase == .approval ? "clock" : "person.crop.circle")
            .font(m.font(.body, .semibold))
        switch agent.phase {
        case .approval:
            Text("Ask your admin to approve this account and invite it to the workspace.")
            copyRequest(agent.approvalRequest)
        case .unconfirmed: EmptyView()
        case .configured:
            Text("Sign in with the saved password. You can enable agent access after signing in.")
        case .registered:
            Text("Finish setting up this agent’s profile and CLI identity.")
        }
        Text("CLI identity · \(agent.form.alias)").font(m.font(.caption)).foregroundStyle(colors.textSecondary)
        HStack(spacing: m.sp12) {
            Spacer()
            DelayedProgress(active: accounts.creatingAgent).frame(width: m.sp16)
            Button(resumeTitle(agent)) {
                if accounts.signInWarning(for: agent) == nil { resume(agent) } else { confirming = agent }
            }.buttonStyle(.primary)
        }
    }

    private func unavailable(_ service: MatrixService) -> String {
        service.sessionExpired ? "Session expired" : "Agent access unavailable"
    }

    private func resumeTitle(_ agent: SavedAgent) -> String {
        switch agent.phase {
        case .approval: "Check Again"
        case .unconfirmed: "Try Again"
        case .registered: "Finish Setup"
        case .configured: "Sign In"
        }
    }

    private func copyRequest(_ request: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(request, forType: .string) {
                copiedRequest = request
            } else {
                error = "Couldn’t copy the request."
            }
        } label: {
            ZStack(alignment: .leading) {
                Text("Copy Request for Admin").hidden()
                Text(copiedRequest == request ? "Request copied" : "Copy Request for Admin")
            }
        }.buttonStyle(.textLink).task(id: copiedRequest) {
            guard copiedRequest != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedRequest = nil }
        }.onDisappear { copiedRequest = nil }
    }

    private func invitation(_ service: MatrixService, id: String) -> some View {
        let invitations = service.rooms.filter { $0.membership == "invite" && !$0.isDirect }
        return VStack(alignment: .leading, spacing: m.sp8) {
            if !invitations.isEmpty {
                Text("Invitations").font(m.font(.body, .semibold))
            } else if !service.rooms.contains(where: AgentAccess.isEligibleChannel) {
                Text(service.workspaces.isEmpty ? "Awaiting invitation" : "Join a channel to grant access")
                if service.workspaces.isEmpty {
                    copyRequest("Please invite \(id) to the workspace.")
                }
            }
            ForEach(invitations, id: \.id) { room in
                HStack {
                    Text(room.isSpace ? room.name : room.writtenName)
                    Spacer()
                    Button(room.isSpace ? "Join Workspace" : "Join Channel") {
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

    private func profile(_ user: ChatUser, service: MatrixService?, detail: Bool = false) -> some View {
        HStack(spacing: m.sp12) {
            AvatarView(name: user.name, size: m.avatar, matrix: service, source: user.avatarURL)
            VStack(alignment: .leading, spacing: m.sp4) {
                Text(user.name).font(m.font(.title3, .semibold))
                HStack(spacing: m.sp8) {
                    Text(user.id).font(m.font(.caption)).foregroundStyle(colors.textSecondary)
                        .lineLimit(2).truncationMode(.middle).help(user.id)
                    if detail { copyID(user.id).fixedSize() }
                }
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
                let counts = access.channelCounts(in: service.rooms)
                Text(alias).font(m.font(.body, .medium)).lineLimit(1).truncationMode(.middle).help(alias)
                if accounts.isAgent(service) && counts.allowed == 0 {
                    if service.rooms.contains(where: { $0.membership == "invite" && !$0.isDirect }) {
                        Text("Invitation received")
                    } else if service.rooms.contains(where: AgentAccess.isEligibleChannel) {
                        Text("Choose channels")
                    } else {
                        Text(service.workspaces.isEmpty ? "Awaiting invitation" : "Join a channel")
                    }
                } else {
                    let channels = counts.allowed == 1 ? "1 channel" : "\(counts.allowed) channels"
                    Text("\(channels) · \(counts.writable) can send")
                }
            } else if accounts.isAgent(service) {
                Text(service.agentStoreID == nil ? unavailable(service) : "Agent access off")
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
                VStack(spacing: 0) {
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

}
