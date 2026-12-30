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
                    if accounts.isAgent(selected) { invitations(selected) }
                    if let store = selected.agentStoreID {
                        AgentAccessView(
                            name: user.id, rooms: selected.rooms,
                            others: accounts.conversationsToAdd(for: selected), access: accounts.access(for: selected),
                            changing: accounts.changing[store] ?? [:],
                            setStartsDirect: { starts in
                                guard selected.agentStoreID == store else { throw MatrixServiceError.signedOut }
                                var next = accounts.access(for: selected)
                                next.startsDirect = starts
                                try accounts.save(next, for: selected)
                            }, error: $error
                        ) { enabled in
                            guard selected.agentStoreID == store else { throw MatrixServiceError.signedOut }
                            var next = accounts.access(for: selected)
                            next.enabled = enabled
                            try accounts.save(next, for: selected)
                        } setPermission: { level, room in
                            guard selected.agentStoreID == store else { throw MatrixServiceError.signedOut }
                            try await accounts.setPermission(level, for: selected, in: room)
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
                    homeserver: accounts.current.homeserverURL ?? "", busy: accounts.creatingAgent,
                    preview: accounts.knownID,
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
            .modal(item: $confirming) { agent in
                let warning = SignOutWarning.agentSession(agent)
                ConfirmModal(
                    title: warning.title, message: warning.message, action: warning.action,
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
            Text("Ask your admin to approve this account.")
        case .configured:
            Text("Sign in with the saved password. You can enable agent access after signing in.")
        case .unconfirmed, .registered: EmptyView()
        }
        HStack(spacing: m.sp12) {
            Spacer()
            DelayedProgress(active: accounts.creatingAgent).frame(width: m.sp16)
            let proceed = Button(resumeTitle(agent)) {
                if accounts.replacesSession(agent) { confirming = agent } else { resume(agent) }
            }
            if agent.phase == .approval {
                proceed.buttonStyle(.secondary)
                copyRequest(agent.approvalRequest)
            } else {
                proceed.buttonStyle(.primary)
            }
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
            ZStack {
                Text("Copy Request for Admin").hidden()
                Text(copiedRequest == request ? "Request copied" : "Copy Request for Admin")
            }
        }.buttonStyle(.primary).task(id: copiedRequest) {
            guard copiedRequest != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedRequest = nil }
        }.onDisappear { copiedRequest = nil }
    }

    @ViewBuilder private func invitations(_ service: MatrixService) -> some View {
        // What is listed below is joined by choosing its permission.
        let listed = Set(
            accounts.access(for: service).enabled ? accounts.conversationsToAdd(for: service).map(\.id) : [])
        let invitations = service.rooms.filter {
            $0.membership == "invite" && !$0.isDirect && !listed.contains($0.id)
        }
        if !invitations.isEmpty {
            VStack(alignment: .leading, spacing: m.sp8) {
                Text("Invitations").font(m.font(.body, .semibold))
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
            let access = accounts.access(for: service)
            if access.enabled {
                if accounts.isAgent(service) && access.channelCounts(in: service.rooms).allowed == 0 {
                    let invited = service.rooms.contains { $0.membership == "invite" }
                    Text(invited ? "Invitation received" : "Choose channels")
                } else {
                    Text(access.summary(in: service.rooms))
                }
            } else if accounts.isAgent(service) {
                Text(service.agentStoreID == nil ? unavailable(service) : "Agent access off")
            }
        }.font(m.font(.caption)).foregroundStyle(colors.textSecondary)
    }

    @ViewBuilder private func channel(_ roomID: String) -> some View {
        if let room = accounts.current.rooms.first(where: { $0.id == roomID }), AgentAccess.isEligible(room) {
            let agents = accounts.channelAgents(in: roomID)
            Text("Agent access in \(room.writtenName)").font(m.font(.title3, .semibold))
            if agents.isEmpty {
                Text("No accounts with agent access").foregroundStyle(colors.textSecondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(agents) { agent in
                        HStack(spacing: m.sp12) {
                            Button {
                                selected = agent.service
                            } label: {
                                HStack(spacing: m.sp12) {
                                    AvatarView(
                                        name: agent.user.name, size: m.avatar, matrix: agent.service,
                                        source: agent.user.avatarURL)
                                    VStack(alignment: .leading, spacing: m.sp4) {
                                        Text(agent.user.name).font(m.font(.body, .semibold))
                                        Text(agent.user.id).font(m.font(.caption)).foregroundStyle(
                                            colors.textSecondary)
                                    }
                                    Spacer(minLength: 0)
                                    chevron
                                }
                            }.buttonStyle(.row).linkCursor()
                            AgentPermissionMenu(
                                label: agent.user.name, permission: agent.permission, canPost: agent.canPost,
                                busy: agent.busy
                            ) { level in
                                error = nil
                                Task {
                                    do {
                                        try await accounts.setPermission(level, for: agent.service, in: roomID)
                                    } catch { self.error = MatrixService.safeError(error) }
                                }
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
