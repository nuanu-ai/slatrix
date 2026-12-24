import AppKit
import SwiftUI

/// The sidebar: an inset floating panel with the window buttons on top, the space's name and its menu, the shortcuts,
/// the conversations, and you at the bottom.
struct SidebarView: View {
    @Environment(Accounts.self) private var accounts: Accounts?
    let matrix: MatrixService
    @EnvironmentObject var appearance: AppearanceStore
    @Binding var route: AppRoute
    @Binding var workspaceID: String?
    /// "Find a DM" and the Unreads switch of the DMs list, which takes the column while DMs is picked.
    @Binding var directMessageSearch: String
    @Binding var unreadDirectMessagesOnly: Bool
    var draftRoomIDs: Set<String>
    var draftCount: Int? = nil
    var onSelect: (String) -> Void
    var onOpenMention: ((String) async -> Void)? = nil
    var onCreate: (CreationKind) -> Void
    var onPreferences: () -> Void
    var onProfile: () -> Void
    var onSignOut: () -> Void
    var onReconnect: () -> Void = {}
    var onMarkUnread: (ChatRoom) -> Void
    var onMarkRead: (ChatRoom) -> Void
    var onInviteWorkspace: (String) -> Void
    var onEditWorkspace: (String) -> Void
    var onNotifications: (String) -> Void
    var onHide: () -> Void
    /// Set while an update waits or in the preview, for the button beside you at the bottom.
    var accessory: (title: String, action: () -> Void)? = nil
    var onBrowseChannels: () -> Void
    /// Section titles folded shut; held by the window, so they survive the sidebar moving into the drawer and back.
    @Binding var collapsed: Set<String>
    /// True when presented in the narrow-window drawer over the conversation, so Glass blurs within the window.
    var inDrawer = false
    @State private var connectingTooLong = false
    @Environment(\.metrics) private var m
    @ThemeColors private var colors
    private var workspace: Workspace? { matrix.workspaces.first { $0.id == workspaceID } }
    private var activityCount: Int {
        let scope = ActivityBadge.scoped(rooms: matrix.rooms, items: matrix.activity.items, workspaceID: workspaceID)
        return ActivityBadge.count(rooms: scope.rooms, items: scope.items)
    }
    private var hasUnreadThreads: Bool {
        ThreadUnreadIndicator.hasUnreadThreads(
            workspaceID: workspaceID, rooms: matrix.rooms, activityItems: matrix.activity.items,
            threadFeedUnreadRooms: matrix.threadFeed.unreadRoomIDs, openRoomID: matrix.selectedRoomID,
            openUnreadThreadRootIDs: matrix.unreadThreadRootIDs)
    }
    private var visibleRooms: [ChatRoom] {
        matrix.rooms.filter { room in
            !room.isSpace
                && (room.membership == "invite"
                    || WorkspaceMembership.includes(
                        direct: room.isDirect, spaceIDs: room.spaceIDs, spaceID: workspaceID))
                && room.membership != "leave"
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    // The window buttons are AppKit's and sit here, over the panel.
                    Spacer()
                    IconButton(symbol: "sidebar.left", label: "Hide sidebar", role: .body, action: onHide)
                        .foregroundStyle(colors.textSecondary)
                }.frame(height: m.paneHeader - 2 * m.sidebarInset)
                    .background(WindowDragArea())
                if route == .directMessages {
                    DirectMessagesColumn(
                        matrix: matrix, search: $directMessageSearch, unreadOnly: $unreadDirectMessagesOnly,
                        onBack: { route = .home }, onSelect: onSelect, onCompose: { onCreate(.directMessage) })
                } else {
                    header
                    list
                }
            }
            .padding(.horizontal, m.sp8).fadeOut(bottom: m.sp16)
            footer
        }
        .background { SidebarBackground(colors: colors, cornerRadius: m.radiusPanel, inDrawer: inDrawer) }
        .clipShape(RoundedRectangle(cornerRadius: m.radiusPanel))
        .overlay {
            if colors.highContrast {
                RoundedRectangle(cornerRadius: m.radiusPanel).strokeBorder(colors.border, lineWidth: 1)
            }
        }
        .elevation(.e1, cornerRadius: m.radiusPanel)
        .foregroundStyle(colors.textBody)
    }

    private var list: some View {
        let visibleRooms = visibleRooms
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                shortcut(.activity, label: "Activity", badge: activityCount)
                shortcut(.threads, label: "Threads", unread: hasUnreadThreads)
                shortcut(.saved, label: "Later", count: matrix.savedMessages.list.tab(.inProgress).count)
                shortcut(.drafts, label: "Drafts", count: draftCount ?? draftRoomIDs.count)
                if visibleRooms.contains(where: \.favorite) {
                    roomSection("Starred", rooms: visibleRooms.filter(\.favorite)) { EmptyView() }
                }
                roomSection(
                    "Channels", rooms: visibleRooms.filter { !$0.isDirect && !$0.favorite },
                    add: ("Add channels", .channel)
                ) {
                    Button("Create a channel…") { onCreate(.channel) }
                    Button("Browse channels…", action: onBrowseChannels)
                }
                roomSection(
                    "Direct messages", rooms: visibleRooms.filter { $0.isDirect && !$0.favorite },
                    add: ("New message", .directMessage)
                ) {
                    Button("New message…") { onCreate(.directMessage) }
                    Button("Browse people…") { route = .directory }
                }
            }.padding(.top, m.sp8).padding(.bottom, m.sp8)
        }.scrollIndicators(.hidden)
            .loadingInterval(.sidebarLoading, while: !matrix.roomsLoaded)
            .onChange(of: matrix.rooms.isEmpty, initial: true) { _, empty in
                if !empty { Performance.finishOnScreen(.launchRooms, ["rooms": matrix.rooms.count]) }
            }
    }

    /// The space's name, which opens the spaces menu, and a new message.
    private var header: some View {
        HStack(spacing: m.sp4) {
            SpacesMenu(
                matrix: matrix, workspaceID: workspaceID,
                onSelect: {
                    workspaceID = $0
                    route = .home
                }, onCreate: onCreate, onInvite: onInviteWorkspace, onEdit: onEditWorkspace)
            Spacer(minLength: m.sp2)
            IconButton(symbol: "square.and.pencil", label: "New message", role: .body) { onCreate(.directMessage) }
                .foregroundStyle(colors.textSecondary)
        }.padding(.leading, m.sp2).frame(height: m.control)
    }

    /// You, with your status, accounts, Settings and signing out; and an update or the preview's way out beside you.
    private var footer: some View {
        let sender = accounts?.senderName
        let statusText = matrix.connectionStatusLabel
        let tooltip = [statusText, matrix.homeserverHost].compactMap(\.self).joined(separator: " · ")
        let canManuallyReconnect =
            !matrix.isRetryingConnection && (matrix.connectionState == .running || matrix.canRetryConnection)
        return HStack(spacing: m.sp8) {
            Menu {
                Text(matrix.user?.name ?? "Slatrix")
                if let id = matrix.user?.id { Text(id) }
                Button("Profile", action: onProfile)
                Divider()
                Text(statusText)
                if let host = matrix.homeserverHost { Text(host) }
                if !matrix.isPreview && !matrix.sessionExpired {
                    Button("Reconnect", action: onReconnect).disabled(!canManuallyReconnect)
                }
                Divider()
                if let accounts, !matrix.isPreview {
                    AccountMenuItems(accounts: accounts, inMenuBar: false)
                    Divider()
                    Button("Accounts & Agents…") { AccountMenuItems.post("manage-accounts") }
                }
                Button("Settings…") { onPreferences() }
                Divider()
                Button(
                    matrix.isPreview ? "Leave preview" : matrix.sessionExpired ? "Sign in again" : "Sign out",
                    action: onSignOut)
            } label: {
                HStack(spacing: m.sp8) {
                    AvatarView(
                        name: matrix.user?.name ?? "You", size: m.avatarFooter,
                        presence: matrix.ownPresence(downLongEnough: connectingTooLong), matrix: matrix,
                        source: matrix.user?.avatarURL)
                    Text(sender ?? matrix.user?.name ?? "You").font(m.font(.body)).foregroundStyle(colors.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }.padding(.leading, m.sp8).frame(height: m(36)).modifier(SidebarRowFill(selected: false))
            }.menuStyle(.button).buttonStyle(.row).menuIndicator(.hidden)
                .help(tooltip)
                .accessibilityLabel("Your profile and status")
                .accessibilityValue([sender, matrix.user?.id, statusText].compactMap { $0 }.joined(separator: ", "))
                .task(id: matrix.connectionState == .running || matrix.isPreview) {
                    connectingTooLong = false
                    guard !matrix.isPreview, matrix.connectionState != .running else { return }
                    try? await Task.sleep(for: LoadingPresentation.connectionNoticeDelay)
                    guard !Task.isCancelled else { return }
                    connectingTooLong = true
                }
            if let accessory {
                Button(accessory.title, action: accessory.action).buttonStyle(.primary).controlSize(.small)
            }
        }.padding(.horizontal, m.sp8).padding(.vertical, m.sp8)
    }

    private func shortcut(
        _ item: AppRoute, label: String, badge: Int = 0, count: Int = 0, unread: Bool = false
    ) -> some View {
        let selected = route == item
        return Button {
            route = item
        } label: {
            HStack(spacing: m.sp8) {
                Image(systemName: item.symbol).font(m.font(.body)).frame(width: m.sp16)
                    .foregroundStyle(colors.textSecondary)
                Text(label).font(m.font(.body, unread ? .semibold : .regular))
                Spacer(minLength: 0)
                if badge > 0 {
                    CountBadge(text: UnreadBadge.label(badge), small: true)
                } else if count > 0 {
                    Text("\(count)").font(m.font(.subheadline)).monospacedDigit().foregroundStyle(colors.textSecondary)
                        .padding(.trailing, m.sp2)
                }
            }
            .foregroundStyle(colors.textPrimary)
            .padding(.horizontal, m.sp8).frame(height: m.row)
            .modifier(SidebarRowFill(selected: selected))
        }.buttonStyle(.row)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(unread ? "Unread" : "")
    }

    private func roomSection(
        _ title: String, rooms: [ChatRoom], add: (label: String, kind: CreationKind)? = nil,
        @ViewBuilder menu: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(
                title: title, collapsed: collapsed.contains(title),
                onToggle: {
                    if collapsed.contains(title) { collapsed.remove(title) } else { collapsed.insert(title) }
                }, addLabel: add?.label, onAdd: { add.map { onCreate($0.kind) } }, menu: menu
            ).padding(.top, m.sp12)
            let selectedID = route == .home ? matrix.selectedRoomID : nil
            ForEach(SidebarLayout.sectionRooms(rooms, collapsed: collapsed.contains(title), selectedID: selectedID)) {
                room in
                SidebarRoomRow(
                    room: room, selected: selectedID == room.id, hasDraft: draftRoomIDs.contains(room.id),
                    hasSendFailure: matrix.failedSendRoomIDs.contains(room.id),
                    isPreview: matrix.isPreview, matrix: matrix, onSelect: onSelect, onOpenMention: onOpenMention,
                    onMarkUnread: onMarkUnread,
                    onMarkRead: onMarkRead, onNotifications: onNotifications
                ).equatable()
            }
        }
    }
}

/// The space's name at the top of the sidebar, opening a menu of every space, ⌘1–⌘9 beside each, with what to do
/// in this one. A dot marks unread messages in the others.
private struct SpacesMenu: View {
    let matrix: MatrixService
    let workspaceID: String?
    let onSelect: (String?) -> Void
    let onCreate: (CreationKind) -> Void
    let onInvite: (String) -> Void
    let onEdit: (String) -> Void
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @ThemeColors private var colors

    private func item(_ space: Workspace?, index: Int, colors: AppColors) -> some View {
        let badge: UnreadBadge = space?.id == workspaceID ? .none : WorkspaceRail.badge(space?.id, rooms: matrix.rooms)
        let name = space?.name ?? "All conversations"
        let title: String = if case .count(let count) = badge { "\(name)  \(count)" } else { name }
        let key: KeyEquivalent? = index < 9 ? KeyEquivalent(Character("\(index + 1)")) : nil
        return Toggle(isOn: Binding(get: { space?.id == workspaceID }, set: { _ in onSelect(space?.id) })) {
            Label {
                Text(title)
            } icon: {
                Image(nsImage: SpaceTile.image(space, unread: badge != .none, matrix: matrix, colors: colors))
            }
        }.keyboardShortcut(key.map { KeyboardShortcut($0) })
    }

    var body: some View {
        let entries = WorkspaceRail.entries(workspaces: matrix.workspaces, rooms: matrix.rooms)
        let current = matrix.workspaces.first { $0.id == workspaceID }
        let othersUnread = WorkspaceRail.hasOtherUnread(current: workspaceID, entries: entries, rooms: matrix.rooms)
        Menu {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, space in
                // The menu is AppKit's and draws in the window's colors, not the frame's.
                item(space, index: index, colors: appearance.colors)
            }
            Divider()
            if let current {
                Button("Invite people to \(current.name)…") { onInvite(current.id) }
                    .disabled(matrix.isPreview || current.canInvite == false)
                Button("Space settings…") { onEdit(current.id) }.disabled(matrix.isPreview)
                Divider()
            }
            Button("Create a space…") { onCreate(.workspace) }
            Button("Join a space…") { onCreate(.join) }
        } label: {
            HStack(spacing: m.sp4) {
                Text(current?.name ?? "All conversations").font(m.font(.title3, .semibold))
                    .foregroundStyle(colors.textPrimary).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(m.font(.subheadline, .semibold))
                    .foregroundStyle(colors.textSecondary)
                if othersUnread {
                    Circle().fill(colors.accentFill).frame(width: m(6), height: m(6))
                }
            }
            .padding(.horizontal, m(6)).frame(height: m.row)
            .modifier(SidebarRowFill(selected: false))
        }
        // A borderless-button menu hands its label to AppKit, which moves the chevron before the name.
        .menuStyle(.button).buttonStyle(.row).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
        .help("Switch space")
        .accessibilityLabel(
            "\(current?.name ?? "All conversations"), switch space"
                + (othersUnread ? ", other spaces have unread messages" : ""))
    }
}

/// A space's tile for a menu item, which takes only an image: its photo or initial on its color, with a dot while
/// it has unread messages.
@MainActor enum SpaceTile {
    static func image(_ space: Workspace?, unread: Bool, matrix: MatrixService, colors: AppColors) -> NSImage {
        let side: CGFloat = 18
        let photo = space?.avatarURL.flatMap { matrix.isPreview ? nil : matrix.avatarImages.cachedImage(for: $0) }
        let fill = space.map { NSColor(avatarColor($0.name)) } ?? NSColor(colors.sunken)
        let accent = NSColor(colors.accentFill)
        let letter = space.map { String(initials($0.name).prefix(1)) } ?? "∗"
        let letterColor = NSColor(space == nil ? colors.textSecondary : colors.onAccent)
        let image = NSImage(size: NSSize(width: side + (unread ? 4 : 0), height: side), flipped: false) { _ in
            let tile = NSRect(x: 0, y: 0, width: side, height: side)
            let shape = NSBezierPath(roundedRect: tile, xRadius: 5, yRadius: 5)
            if let photo {
                NSGraphicsContext.current?.saveGraphicsState()
                shape.addClip()
                NSGraphicsContext.current?.cgContext.draw(photo, in: tile)
                NSGraphicsContext.current?.restoreGraphicsState()
            } else {
                fill.setFill()
                shape.fill()
                let text = NSAttributedString(
                    string: letter,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: letterColor,
                    ])
                let size = text.size()
                text.draw(at: NSPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
            }
            if unread {
                accent.setFill()
                NSBezierPath(ovalIn: NSRect(x: side - 2, y: side - 6, width: 6, height: 6)).fill()
            }
            return true
        }
        return image
    }
}

/// One conversation in the sidebar. Equal while what it shows is, so a change to one room redraws one row.
private struct SidebarRoomRow: View, Equatable {
    let room: ChatRoom
    let selected: Bool
    let hasDraft: Bool
    let hasSendFailure: Bool
    let isPreview: Bool
    let matrix: MatrixService
    let onSelect: (String) -> Void
    let onOpenMention: ((String) async -> Void)?
    let onMarkUnread: (ChatRoom) -> Void
    let onMarkRead: (ChatRoom) -> Void
    let onNotifications: (String) -> Void
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.room == rhs.room && lhs.selected == rhs.selected && lhs.hasDraft == rhs.hasDraft
            && lhs.hasSendFailure == rhs.hasSendFailure && lhs.isPreview == rhs.isPreview
    }

    var body: some View {
        let badge = UnreadBadge(room)
        let jump = room.isDirect || room.membership != "join" || isPreview ? nil : onOpenMention
        HStack(spacing: 0) {
            conversation(badge, includesCount: jump == nil)
            if case .count(let count) = badge, let jump {
                Button {
                    Task { await jump(room.id) }
                } label: {
                    CountBadge(text: count, small: true).padding(.trailing, m.sp8).frame(height: m.row)
                }
                .buttonStyle(.row)
                .help("Go to mention")
                .accessibilityLabel("Go to mention in \(room.name)")
                .accessibilityValue(count)
            }
        }
        .modifier(SidebarRowFill(selected: selected))
        .onHover { if $0 { matrix.prepareRoom(room.id) } }
        .contextMenu { roomMenu }
    }

    private func conversation(_ badge: UnreadBadge, includesCount: Bool) -> some View {
        Button {
            onSelect(room.id)
        } label: {
            HStack(spacing: m.sp8) {
                if room.isDirect {
                    AvatarView(
                        name: room.name, size: m.avatarSmall,
                        presence: room.partnerID.flatMap { matrix.presence.dots[$0] },
                        matrix: matrix, source: room.avatarURL
                    ).opacity(room.muted && !selected ? 0.5 : 1).frame(width: m.sp16)
                } else {
                    Image(systemName: room.channelSymbol).font(m.font(.body)).frame(width: m.sp16)
                        .foregroundStyle(selected ? colors.textSecondary : colors.textTertiary)
                }
                Text(room.name).font(m.font(.body, badge != .none ? .semibold : .regular)).lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: m.sp2)
                if hasSendFailure {
                    Image(systemName: "exclamationmark.circle.fill").font(m.font(.subheadline))
                        .foregroundStyle(colors.destructive).help("Message not delivered").accessibilityHidden(true)
                }
                if hasDraft { Image(systemName: "pencil").font(m.font(.subheadline)) }
                if includesCount, case .count(let count) = badge { CountBadge(text: count, small: true) }
            }
            // As in Slack, a read or muted conversation recedes, so an unread one stands out by more than its weight.
            .foregroundStyle(selected || (badge != .none && !room.muted) ? colors.textPrimary : colors.textSecondary)
            .padding(.horizontal, m.sp8).frame(height: m.row)
        }.buttonStyle(.row).help(room.name)
            .accessibilityAddTraits(selected ? .isSelected : [])
            // Bold, dimming and the lock don't reach VoiceOver.
            .accessibilityValue(
                [
                    room.isPrivate && !room.isDirect ? "Private channel" : nil,
                    hasSendFailure ? "Message not delivered" : nil, badge != .none ? "Unread" : nil,
                    room.muted ? "Muted" : nil,
                ].compactMap(\.self).joined(separator: ", ")
            )
    }

    @ViewBuilder private var roomMenu: some View {
        if room.hasUnread || room.mentions > 0 {
            Button("Mark as read") { onMarkRead(room) }.disabled(isPreview || room.membership != "join")
        } else {
            Button("Mark as unread") { onMarkUnread(room) }.disabled(isPreview || room.membership != "join")
        }
        Divider()
        let noun = room.isDirect ? "conversation" : "channel"
        Button(room.favorite ? "Unstar \(noun)" : "Star \(noun)") {
            Task {
                do { try await matrix.setFavorite(room, value: !room.favorite) } catch {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
        Button("Notifications…") { onNotifications(room.id) }.disabled(
            isPreview || room.membership != "join")
    }
}

/// A sidebar row's fill: a quiet gray for the open one, a lighter one under the pointer. Hover is the row's own
/// state, so moving the pointer redraws one row, never the list.
struct SidebarRowFill: ViewModifier {
    let selected: Bool
    @State private var hovering = false
    @Environment(\.metrics) private var m
    @ThemeColors private var colors

    func body(content: Content) -> some View {
        content.background(
            selected ? colors.selection : hovering ? colors.hover : .clear,
            in: RoundedRectangle(cornerRadius: m.radius)
        ).animation(Motion.hover(hovering), value: hovering).onHover { hovering = $0 }
    }
}
