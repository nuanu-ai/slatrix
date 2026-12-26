import AppKit
import Combine
import QuickLook
import SwiftUI

/// What the window shows. The window never sits on `directMessages`: that is the sidebar's DMs list, beside a
/// conversation on `home`.
enum AppRoute: String, CaseIterable {
    case home, directMessages, activity, files, saved, threads, drafts, directory, search, channels
    var title: String {
        switch self {
        case .home: "Home"
        case .directMessages: "DMs"
        case .activity: "Activity"
        case .files: "Files"
        case .saved: "Later"
        case .threads: "Threads"
        case .drafts: "Drafts"
        case .directory: "People"
        case .search: "Search"
        case .channels: "Channels"
        }
    }
    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .directMessages: "bubble.left.and.bubble.right"
        case .activity: "bell"
        case .files: "doc.on.doc"
        case .saved: "bookmark"
        case .threads: "bubble.left"
        case .drafts: "paperplane"
        case .directory: "person.crop.square"
        case .search: "magnifyingglass"
        case .channels: "number"
        }
    }
}

struct AccountWindow: View {
    let accounts: Accounts
    let localStore: ProtectedLocalStateStore
    let attachmentDrafts: AttachmentDraftStore

    var body: some View {
        RootView(
            matrix: accounts.current, localStore: localStore, attachmentDrafts: attachmentDrafts, accounts: accounts
        )
        .id(accounts.presentationID)
        .environment(accounts)
    }
}

struct RootView: View {
    let matrix: MatrixService
    /// Drafts, saved messages and recent searches, each account's sealed with its vault key.
    private let localStore: ProtectedLocalStateStore
    /// Where desktop notifications for messages go; whoever passes one in tells it the account, since the window's
    /// account changes and clears go to `PlatformIntegration`'s.
    private let notifications: DesktopNotificationDelivery
    @ObservedObject private var platform = PlatformIntegration.shared
    @ObservedObject private var updater = AppUpdater.shared
    @EnvironmentObject var appearance: AppearanceStore
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.metrics) private var m
    @State private var route = AppRoute.home
    @State private var workspaceID: String?
    @State private var workspaceInitialized = false
    @State private var pendingRoomID: String?
    @State private var preferredRoomID: String?
    /// The sidebar column lists direct messages, as Slack's DMs view does, while the one open shows beside it.
    @State private var directMessagesColumn = false
    @State private var directMessageSearch = ""
    @State private var unreadDirectMessagesOnly = false
    @AppStorage("layout.sidebarWidth") private var preferredSidebarWidth = 280.0
    @AppStorage("layout.sidebarHidden") private var sidebarHidden = false
    /// The rail and sidebar over the conversation while they are collapsed.
    @State private var sidebarDrawer = false
    @State private var collapsedSections: Set<String> = []
    /// The dragged thread and details pane width at 100% zoom; 0 until dragged, for each pane's own width.
    @AppStorage("layout.paneWidth") private var preferredPaneWidth = 0.0
    @State private var widths = PaneWidths()
    /// Only flips when the active `(paneOpen, sidebarHidden)` layout actually crosses a fold/cover threshold, so
    /// resizing across unused pane thresholds never rebuilds `RootView`.
    @State private var effectiveArrangement = EffectiveArrangement(
        availableWidth: 1_440, paneOpen: false, sidebarHidden: false)
    /// Preferences, ⌘K and the shortcuts list, shown in the window like Slack's. Not read by this body, so opening
    /// one re-renders only the modal host, not the whole window.
    @State private var modals = InWindowModal()
    @State private var searchBar = SearchBar()
    @State private var recentSearches: [String] = []
    /// Any modal at all, such as a confirmation the timeline opened; read outside the body only.
    @State private var modalShown = false
    private let accounts: Accounts?
    @State private var switchingAccount = false
    @State private var signingInAgain = false
    @State private var expiredAgent: SavedAgent?
    @State private var identityPrompt = false
    @State private var showRecovery = false
    @State private var editingProfile = false
    @State private var creation: CreationKind?
    @State private var inviteTargetRoomID: String?
    /// Anchored cards such as the emoji picker; like `modals`, read only by its host.
    @State private var popovers = Popovers()
    /// The full profile in the right-hand pane, over the thread or details until closed.
    @State private var profilePane: ProfileSelection?
    @State private var roomDetails: DetailsSelection?
    @State private var roomNotifications: DetailsSelection?
    @State private var forwarding: ForwardSelection?
    @State private var mediaCaption: CaptionSelection?
    @State private var matrixJoin: MatrixJoinSelection?
    @State private var pendingMatrixLink: PendingMatrixLink?
    @State private var matrixLinkTask: Task<Void, Never>?
    @State private var channelDetails: ChannelDetailsSelection?
    @State private var leaving: ChatRoom?
    @State private var toasts = Toasts()
    @State private var channelPanel: ChannelPanel?
    /// The screen a conversation was picked on, which stays up until that conversation can replace it.
    @State private var pickedFrom: Screen?
    @State private var pinPermissionRoomID: String?
    @State private var pinPermission = false
    @State private var threadRoot: ChatMessage?
    /// Threads left open in a conversation, by room, for this session: coming back opens them again, as in Slack.
    @State private var leftThreads: [String: ChatMessage] = [:]
    /// The thread whose "Also send to #channel" is checked; another thread starts unchecked, as in Slack.
    @State private var channelCopyRootID: String?
    @State private var navigationGeneration = UUID()
    @State private var composerGeneration = UUID()
    @State private var composerStateIdentity: ComposerIdentity?
    @State private var threadReadyID: String?
    @State private var openingThreadID: String?
    @State private var unreadResumeEventID: String?
    @State private var threadLoadError: String?
    @State private var pendingThreadOpen: ThreadOpenRequest?
    @State private var threadOpenTask: Task<Void, Never>?
    @State private var threadOpenError: String?
    @State private var replyTarget: MessageReplyTarget?
    @State private var replyOpening = false
    @State private var replyError: String?
    @State private var editTarget: MessageEditTarget?
    @State private var editActionTarget: MessageActionTarget?
    @State private var editText = ""
    @State private var drafts = ComposerDrafts()
    @State private var viewer = MediaViewerState()
    @StateObject private var attachmentDrafts: AttachmentDraftController
    @State private var invitationResponseID: String?
    @State private var navigationNotice: String?
    @State private var sendingComposers: [String: Bool] = [:]
    @State private var localAccess: ProtectedLocalStateAccess?
    @State private var localRevision: UInt64 = 0
    @State private var localLoadIdentity: ComposerIdentity?
    @State private var localTransitionTask: Task<Void, Never>?
    @State private var localSaveTask: Task<Void, Never>?
    @State private var localGeneration = UUID()
    @State private var localReady = false
    @State private var localError: String?
    @State private var bootstrapping = true
    @State private var history = NavigationHistory()
    @State private var logoutConfirmation = false
    @StateObject private var logoutRecovery = LogoutRecoveryController()
    @State private var windowCanRead = false
    @State private var hostWindow = WindowReference()
    @State private var readHold = ReadStateHold()
    private var colors: AppColors { appearance.colors }
    /// Threads and profiles share one pane width, as in Slack.
    private static let paneWidth: CGFloat = 400
    /// Where the window buttons end, in window points: inset as far as they sit from the top, then AppKit's three
    /// 14-point buttons 20 points apart.
    private var windowButtonsWidth: CGFloat { (m.paneHeader - 14) / 2 + 54 }
    static let searchWidth: CGFloat = 180
    private struct EffectiveArrangement: Equatable {
        var sidebarFits: Bool
        var paneFits: Bool

        init(availableWidth: CGFloat, paneOpen: Bool, sidebarHidden: Bool) {
            let arrangement = SidebarLayout.arrangement(availableWidth: availableWidth)
            sidebarFits = paneOpen ? arrangement.sidebarFitsBesidePane : arrangement.sidebarFits
            if paneOpen {
                let collapsed = sidebarHidden || !sidebarFits
                paneFits = collapsed ? arrangement.paneFitsAlone : arrangement.paneFitsBesideSidebar
            } else {
                paneFits = true
            }
        }
    }
    private var currentArrangement: SidebarLayout.Arrangement {
        // Touch `effectiveArrangement` so SwiftUI re-evaluates `RootView` only when an active threshold crosses,
        // while reading the live `@ObservationIgnored` width so opening a pane sees the current size immediately.
        _ = effectiveArrangement
        return SidebarLayout.arrangement(availableWidth: widths.available / m.zoom)
    }
    private var paneOpen: Bool { profilePane != nil || (room != nil && (threadRoot != nil || channelPanel != nil)) }
    /// Whether an open pane sits beside the conversation; otherwise it takes the conversation's place.
    private var paneBeside: Bool {
        let a = currentArrangement
        return sidebarCollapsed ? a.paneFitsAlone : a.paneFitsBesideSidebar
    }
    private var paneCovers: Bool { paneOpen && !paneBeside }
    /// A thread in the conversation's place.
    private var threadCovers: Bool { paneCovers && profilePane == nil && threadRoot != nil }
    /// The open thread couldn't load.
    @ViewBuilder private var threadNotice: some View {
        if let text = threadLoadError ?? matrix.threadPageError, let root = threadRoot {
            let openedWith = matrix.threadOpening?.openedWith
            Banner(text: text, symbol: "exclamationmark.triangle.fill") {
                Button("Retry") { [open = threadAction { _ in openedWith }, opened = threadLoadError == nil] in
                    // A thread that opened and then failed a page asks for that page again.
                    if opened { matrix.retryThreadPage() } else { open(root) }
                }
            }
        }
    }
    private var coverage: Coverage {
        Coverage(
            pane: paneCovers, viewer: viewer.message != nil, dialog: modalShown,
            drawer: sidebarCollapsed && sidebarDrawer, identity: identityPrompt, profile: profilePane != nil)
    }
    /// The rail and sidebar leave for a drawer: hidden by hand, or no room beside a readable conversation and an
    /// open pane.
    private var sidebarCollapsed: Bool {
        let a = currentArrangement
        return sidebarHidden || !(paneOpen ? a.sidebarFitsBesidePane : a.sidebarFits)
    }
    // The widths below write discrete resolved values into `widths`, so views only redraw when their own resolved
    // width or threshold actually changes rather than on every pixel of a window resize.
    private struct WidthInputs: Equatable {
        var available: CGFloat
        var zoom: CGFloat
        var paneOpen: Bool
        var sidebarCollapsed: Bool
        var preferredSidebar: Double
        var preferredPane: Double
    }
    /// The thread or details pane width at 100% zoom, nil when it covers the conversation.
    private func paneWidth(_ widths: PaneWidths, sidebarCollapsed collapsed: Bool? = nil) -> CGFloat? {
        guard paneOpen else { return nil }
        return SidebarLayout.paneWidth(
            preferred: widths.paneDrag ?? CGFloat(preferredPaneWidth), ideal: Self.paneWidth,
            availableWidth: widths.available / m.zoom, sidebarShown: !(collapsed ?? sidebarCollapsed))
    }
    /// Pane width plus its divider, at 100% zoom.
    private func occupiedPaneWidth(_ widths: PaneWidths, sidebarCollapsed collapsed: Bool? = nil) -> CGFloat {
        paneWidth(widths, sidebarCollapsed: collapsed).map { $0 + SidebarLayout.handleWidth } ?? 0
    }
    private func sidebarWidth(_ widths: PaneWidths, sidebarCollapsed collapsed: Bool? = nil) -> CGFloat {
        m(
            SidebarLayout.effective(
                preferred: widths.sidebarDrag ?? SidebarLayout.validatedPreferred(preferredSidebarWidth),
                availableWidth: widths.available / m.zoom,
                inspectorWidth: occupiedPaneWidth(widths, sidebarCollapsed: collapsed)))
    }
    private func searchFits(_ widths: PaneWidths, sidebarCollapsed collapsed: Bool? = nil) -> Bool {
        let isCollapsed = collapsed ?? sidebarCollapsed
        let available = widths.available / m.zoom
        // Beside the sidebar, or after the window buttons and the button that brings it back.
        let leading =
            isCollapsed
            ? (windowButtonsWidth + m.control + m.sp12) / m.zoom
            : (sidebarWidth(widths, sidebarCollapsed: isCollapsed) + m.sidebarInset) / m.zoom
                + SidebarLayout.handleWidth
        return SidebarLayout.searchFits(
            availableWidth: available,
            toolbarWidth: available - leading - occupiedPaneWidth(widths, sidebarCollapsed: isCollapsed))
    }
    /// The width a right pane would take if shown at the current window width, kept current even while closed so
    /// opening a pane at a narrower width starts at its settled width on frame one.
    private func candidatePaneWidth(_ widths: PaneWidths) -> CGFloat {
        let available = widths.available / m.zoom
        let sidebarShown =
            !(sidebarHidden || !SidebarLayout.arrangement(availableWidth: available).sidebarFitsBesidePane)
        return SidebarLayout.paneWidth(
            preferred: widths.paneDrag ?? CGFloat(preferredPaneWidth), ideal: Self.paneWidth,
            availableWidth: available, sidebarShown: sidebarShown) ?? Self.paneWidth
    }
    private func syncWidths(sidebarCollapsed collapsed: Bool? = nil) {
        let nextSidebar = sidebarWidth(widths, sidebarCollapsed: collapsed)
        if abs(widths.resolvedSidebarWidth - nextSidebar) > 0.01 {
            widths.resolvedSidebarWidth = nextSidebar
        }
        let nextPane = m(paneWidth(widths, sidebarCollapsed: collapsed) ?? candidatePaneWidth(widths))
        if abs(widths.resolvedPaneWidth - nextPane) > 0.01 {
            widths.resolvedPaneWidth = nextPane
        }
        let nextSearch = searchFits(widths, sidebarCollapsed: collapsed)
        if widths.resolvedSearchFits != nextSearch {
            widths.resolvedSearchFits = nextSearch
        }
    }
    private var layoutMeasurement: some View {
        GeometryReader { geometry in
            let inputs = WidthInputs(
                available: geometry.size.width, zoom: m.zoom, paneOpen: paneOpen,
                sidebarCollapsed: sidebarCollapsed, preferredSidebar: preferredSidebarWidth,
                preferredPane: preferredPaneWidth)
            Color.clear.onChange(of: inputs, initial: true) { _, nextInputs in
                widths.available = nextInputs.available
                let available = nextInputs.available / nextInputs.zoom
                let nextEffective = EffectiveArrangement(
                    availableWidth: available, paneOpen: nextInputs.paneOpen, sidebarHidden: sidebarHidden)
                if nextEffective != effectiveArrangement { effectiveArrangement = nextEffective }
                let collapsed = sidebarHidden || !nextEffective.sidebarFits
                syncWidths(sidebarCollapsed: collapsed)
            }
        }
    }

    private var room: ChatRoom? { shownRoom(matrix, workspaceID: workspaceID) }
    private struct Screen {
        var route: AppRoute
    }
    private var screen: Screen {
        ConversationNavigation.shown(
            Screen(route: route), from: pickedFrom, showing: room?.id, opening: pendingRoomID)
    }
    /// The fully-read event of a conversation opened at its unread line, from the cache or at the line from the server.
    private var unreadAnchor: String? {
        matrix.focusedEventID == nil || unreadResumeEventID == matrix.focusedEventID ? unreadResumeEventID : nil
    }
    private var draftAddresses: Set<AttachmentDraftAddress> {
        guard localReady, composerStateIdentity == composerIdentity else { return [] }
        return drafts.addresses.union(attachmentDrafts.queues.filter { !$0.value.isEmpty }.keys)
            .union(attachmentDrafts.files.filter { !$0.value.isEmpty }.keys)
    }
    private var draftRoomIDs: Set<String> { Set(draftAddresses.map(\.roomID)) }
    private var savedIDs: Set<String> { Set(matrix.savedMessages.list.saved.map(\.id)) }
    private struct ComposerIdentity: Equatable {
        var userID: String?
        var isPreview: Bool
        var sessionID: UUID
    }
    private struct ComposerContext {
        var generation: UUID
        var identity: ComposerIdentity
    }
    private struct ThreadOpenRequest: Identifiable {
        let id = UUID()
        let message: ChatMessage
        let owner: ComposerIdentity
        let selection: UUID
        let navigation: UUID
        let workspace: String?
        let sourceRoute: AppRoute
        let selectedRoomID: String?
        let openedWith: Int?
    }
    private struct ProfileSelection: Identifiable {
        var id: String
        var fallback: ChatUser?
    }
    private struct DetailsSelection: Identifiable { var id: String }
    private struct ChannelDetailsSelection: Identifiable {
        let room: ChatRoom
        let tab: RoomInfoView.Tab
        var id: String { room.id }
    }
    private struct ForwardSelection: Identifiable {
        let target: MessageActionTarget
        let navigation: UUID
        let workspaceID: String?
        var id: UUID { target.id }
    }
    private struct CaptionSelection: Identifiable {
        let target: MessageActionTarget
        let navigation: UUID
        let workspaceID: String?
        var id: UUID { target.id }
    }
    private struct MatrixJoinSelection: Identifiable {
        let request: MatrixRoomJoinRequest
        let navigation: UUID
        var id: UUID { request.id }
    }
    private struct PendingMatrixLink {
        enum Source {
            case url(URL)
            case resolved(MatrixLinkResolution)
        }
        let id = UUID()
        let source: Source
        let accountID: String
        let session: UUID
        let navigation: UUID
        let route: AppRoute
        let workspaceID: String?
        var fromOS = false
    }
    private var composerIdentity: ComposerIdentity {
        ComposerIdentity(userID: matrix.user?.id, isPreview: matrix.isPreview, sessionID: matrix.notificationSessionID)
    }
    private var composerContext: ComposerContext {
        ComposerContext(generation: composerGeneration, identity: composerIdentity)
    }
    private var editContext: MessageEditTarget.Context {
        MessageEditTarget.Context(
            sessionID: matrix.notificationSessionID, userID: matrix.user?.id, roomID: matrix.selectedRoomID,
            timelineID: matrix.timelineSelectionID, threadID: threadRoot?.eventID, readyThreadID: threadReadyID)
    }
    private var hasPresentedSheet: Bool {
        showRecovery || creation != nil || channelDetails != nil || leaving != nil
            || roomDetails != nil || roomNotifications != nil || forwarding != nil
            || mediaCaption != nil || matrixJoin != nil || logoutConfirmation
            || logoutRecovery.request != nil || logoutRecovery.isBusy
    }
    private var hasNativeModal: Bool { ReadInputs.hasNativeModal }

    /// Every modal, for actions that must wait for all of them; read outside the body only.
    private var hasModal: Bool { hasPresentedSheet || modals.current != nil || modalShown }

    @MainActor init(
        matrix: MatrixService, localStore: ProtectedLocalStateStore,
        attachmentDrafts: AttachmentDraftStore, notifications: DesktopNotificationDelivery? = nil,
        accounts: Accounts? = nil
    ) {
        self.accounts = accounts
        self.matrix = matrix
        self.localStore = localStore
        _attachmentDrafts = StateObject(wrappedValue: AttachmentDraftController(store: attachmentDrafts))
        self.notifications = notifications ?? PlatformIntegration.shared.delivery
    }

    var body: some View {
        ModalHost(
            top: m.paneHeader,
            onCovered: { shown in
                modalShown = shown
                // A notification that arrived while a modal was open opens once it closes.
                if !shown { openPendingNotification() }
            }
        ) {
            PopoverHost(popovers: popovers) {
                windowContent.environment(popovers).environment(toasts)
            } card: { kind in
                popoverCard(kind)
            }
            .modal(
                item: Binding(get: { modals.current }, set: { if $0 == nil { closeModal() } }),
                closesOnClickOutside: true, content: modal)
        }
        .onChange(of: matrix.status) { _, status in
            if status == .signedOut {
                accounts?.signedOut(matrix, signingInAgain: signingInAgain, agent: expiredAgent)
                signingInAgain = false
            }
        }
        .disabled(switchingAccount)
        .focusedSceneValue(
            \.accountActionsEnabled,
            !bootstrapping && !switchingAccount && !sendingComposers.values.contains(true) && !hasPresentedSheet
                && modals.current == nil && !modalShown
                && !matrix.verification.isPresented && matrix.canChangeAuthentication
        )
        .covered(coverage.viewer)
        .overlay {
            MediaViewer(matrix: matrix, viewer: viewer, onForward: startForward)
        }
        // Outside the modal host, so modals open links and show mentions as the window does.
        .environment(\.openURL, OpenURLAction(handler: handleOpenURL))
        .environment(\.mentions, MentionContext(me: matrix.user?.id))
    }

    @ViewBuilder private func modal(_ kind: InWindowModal.Kind) -> some View {
        switch kind {
        case .preferences(let tab, let roomID):
            PreferencesView(
                matrix: matrix, onClose: closeModal,
                onLogout: {
                    closeModal()
                    signOut()
                },
                // Preferences sits above every other modal, so it steps aside for the one it opens.
                onRecovery: {
                    closeModal()
                    showRecovery = true
                },
                onEditProfile: {
                    closeModal()
                    editingProfile = true
                }, tab: tab, workspaceID: workspaceID,
                onAddAccount: editTarget == nil ? { switchAccount(to: nil, fromSettings: true) } : nil,
                onSwitchAccount: editTarget == nil ? { switchAccount(to: $0, fromSettings: true) } : nil,
                accessRoomID: roomID
            ).onAppear { Performance.finishOnScreen(.preferencesOpen) }
        case .switcher:
            QuickSwitcherView(
                matrix: matrix, visited: history.entries,
                onSelect: {
                    selectRoom($0)
                    closeModal()
                }, onMatrixLink: { enqueueMatrixLink($0) }, onClose: closeModal
            ).onAppear { Performance.finishOnScreen(.searchOpen) }
                // Slack's switcher hangs below the title bar, not centered.
                .modalSurface().frame(maxHeight: .infinity, alignment: .top).padding(.top, m(112))
        case .shortcuts: KeyboardShortcutsView(onClose: closeModal)
        }
    }

    @ViewBuilder private func popoverCard(_ kind: Popovers.Kind) -> some View {
        switch kind {
        case .emoji(let pick):
            EmojiPicker(recent: matrix.recentEmoji) { emoji in
                popovers.close()
                pick.action(emoji)
            }
        }
    }

    private func closeModal() {
        guard modals.current != nil else { return }
        modals.current = nil
        // What a modal held back: a notification to open, and messages the reader can see again.
        openPendingNotification()
        Task {
            await acknowledgeVisibleTimeline(retries: [])
            await acknowledgeVisibleThread(retries: [])
        }
    }

    private var windowContent: some View {
        readAwareContent
            .disabled(logoutRecovery.isBusy)
            .overlay {
                if logoutRecovery.isBusy {
                    VStack(spacing: m.sp12) {
                        DelayedProgress()
                        Text("Signing out…").font(m.font(.body))
                    }
                    .padding(m.sp24).background(colors.raised, in: RoundedRectangle(cornerRadius: m.radiusLarge))
                }
            }
            .background(ViewerInvalidation(matrix: matrix, viewer: viewer))
            .background(
                MessageActionInvalidation(matrix: matrix) {
                    if let editActionTarget, !matrix.isCurrentMessageAction(editActionTarget) { cancelCurrentEdit() }
                    cancelStaleForward()
                    cancelStaleCaption()
                }
            )
            .background(layoutMeasurement)
    }

    private var readAwareContent: some View {
        notificationAwareContent
            .onAppear {
                SlatrixTermination.flush = {
                    await sendsUnderway()
                    try await flushLocalData()
                    await attachmentDrafts.close()
                }
                windowCanRead = PlatformIntegration.canRead(hostWindow.window)
            }
            .background(
                WindowReader(reference: hostWindow) {
                    windowCanRead = PlatformIntegration.canRead(hostWindow.window)
                }
            )
            .onReceive(readWindowChanges) { notification in
                if notification.name == NSWindow.willBeginSheetNotification {
                    windowCanRead = false
                } else {
                    DispatchQueue.main.async {
                        windowCanRead = PlatformIntegration.canRead(hostWindow.window)
                        if notification.name == NSWindow.didEndSheetNotification { openPendingNotification() }
                    }
                }
                // Sync doesn't say when your profile changes elsewhere, so coming back to Slatrix checks.
                if notification.name == NSApplication.didBecomeActiveNotification {
                    Task { await matrix.refreshOwnProfile() }
                    // Nothing says when a message is deleted in a conversation that isn't open, so coming back asks.
                    matrix.recheckCopies()
                    matrix.reconcileActivityReceipts()
                    matrix.refreshUnreadThreads(force: true)
                }
            }
            .background(
                ReadTracking(
                    matrix: matrix, inputs: readInputs, onReadContext: { readHold.observe($0) },
                    readOpening: { await readOpening() },
                    acknowledgeTimeline: { await acknowledgeVisibleTimeline() },
                    acknowledgeThread: { await acknowledgeVisibleThread() },
                    acknowledgeActivity: { newlySeen in
                        guard !readHold.blocks(readContext) else { return }
                        matrix.acknowledgeSeenActivity(newlySeen) { !readHold.blocks(readContext) }
                    }))
    }

    private var notificationAwareContent: some View {
        observedContent
            .onReceive(platform.$pendingNotification) { target in
                guard let target else { return }
                Task { @MainActor in
                    guard platform.pendingNotification == target else { return }
                    if pendingMatrixLink?.fromOS == true { cancelMatrixLink() }
                    openPendingNotification()
                }
            }
            .onReceive(platform.$incomingMatrixLink) { url in
                guard url != nil else { return }
                // A standalone AppKit panel runs in modal mode and does not end a window sheet.
                RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { openPendingNotification() } }
            }
            .onChange(of: switchingAccount) { _, switching in
                if !switching, platform.incomingMatrixLink != nil { openPendingNotification() }
            }
            .onChange(of: sendingComposers.values.contains(true)) { _, sending in
                if !sending { openPendingNotification() }
            }
            .onChange(of: hasPresentedSheet) { _, shown in
                if !shown { Task { @MainActor in openPendingNotification() } }
            }
            .onChange(of: matrix.verification.isPresented, initial: true) { _, shown in
                if shown { closeModal() }
                if !shown { Task { @MainActor in openPendingNotification() } }
            }
            .onChange(of: navigationGeneration) { _, generation in
                if let request = pendingMatrixLink, request.navigation != generation { cancelMatrixLink() }
            }
            .onChange(of: matrix.connectionState) { previous, current in
                if previous != .running, current == .running {
                    if threadLoadError != nil, let root = threadRoot, openingThreadID == nil {
                        openThread(root, room: root.roomID, openedWith: matrix.threadOpening?.openedWith)
                    } else if threadOpenError != nil, let request = pendingThreadOpen, isCurrentThreadOpen(request) {
                        openThread(request.message, openedWith: request.openedWith)
                    } else if replyError != nil, !replyOpening, let target = replyTarget {
                        prepareReply(target)
                    }
                }
            }
    }

    private var roomObservedContent: some View {
        presentedContent
            .background(
                RoomListWatcher(
                    matrix: matrix, notifications: appearance.notifications, onRooms: roomsChanged,
                    onWorkspaces: settleWorkspace)
            )
            .onChange(of: workspaceID, initial: true) { _, id in
                appearance.activeWorkspaceID = id
            }
            .onDisappear {
                appearance.activeWorkspaceID = nil
            }
            .onChange(of: workspaceID) { _, id in
                Performance.finishOnScreen(.workspaceSwitch)
                cancelStaleThreadOpen()
                cancelStaleForward()
                cancelStaleCaption()
                if let request = pendingMatrixLink, request.workspaceID != id { cancelMatrixLink() }
                if let target = editTarget, room?.id != target.message.roomID { cancelCurrentEdit() }
                if let target = replyTarget, room?.id != target.message.roomID { cancelReply() }
                if matrix.user != nil {
                    UserDefaults.standard.set(id ?? WorkspaceRail.allToken, forKey: "workspace.\(storageKey)")
                }
                if route == .home && !hasPendingMatrixNavigation && pendingRoomID == nil
                    && invitationResponseID == nil && room == nil
                {
                    matrix.setMessageActionThread(rootID: nil)
                    matrix.closeThread()
                    threadRoot = nil
                    route = .home
                    if let first = matrix.rooms.first(where: {
                        !$0.isDirect && (id == nil || $0.spaceIDs.contains(id!))
                    }) {
                        selectRoom(first.id)
                    }
                }
            }
    }

    private var navigationObservedContent: some View {
        roomObservedContent
            .onChange(of: composerIdentity) { _, _ in
                logoutRecovery.invalidate()
                PlatformIntegration.shared.setNotificationAccount(matrix.isPreview ? nil : matrix.user?.id)
                resetUI()
                openPendingNotification()
            }
            .onChange(of: editTarget?.id) { _, id in
                if id == nil, platform.pendingNotification != nil || platform.incomingMatrixLink != nil {
                    openPendingNotification()
                }
            }
            .onChange(of: sidebarCollapsed) { _, _ in sidebarDrawer = false }
            // Saved here or merged from another device, it reaches the vault either way.
            .onChange(of: matrix.savedMessages.list) { _, _ in saveLocalData() }
            .onChange(of: route) { _, next in
                matrix.showsConversation = next == .home
                // DMs picked in the drawer keeps it open on the list.
                if !(next == .home && directMessagesColumn) { sidebarDrawer = false }
                if let request = pendingMatrixLink, request.route != next { cancelMatrixLink() }
                if next != .home {
                    directMessagesColumn = false
                    // Back here, what is unread goes by the server's marker; this one would make read messages new again.
                    if matrix.focusedEventID == nil { unreadResumeEventID = nil }
                    cancelCurrentEdit()
                    cancelReply()
                    channelPanel = nil
                    navigationGeneration = UUID()
                    pendingRoomID = nil
                    matrix.setMessageActionThread(rootID: nil)
                    matrix.closeThread()
                    threadRoot = nil
                    threadReadyID = nil
                    openingThreadID = nil
                }
            }
            .onChange(of: threadRoot?.eventID) { _, id in
                updateActionThreadVisibility()
                if id != nil {
                    profilePane = nil
                    channelPanel = nil
                }
            }
            .onChange(of: threadReadyID) { _, _ in updateActionThreadVisibility() }
            .onChange(of: navigationGeneration) { _, _ in
                popovers.close()
                cancelStaleThreadOpen()
                cancelStaleForward()
                cancelStaleCaption()
            }
            .onChange(of: matrix.timelineSelectionID) { _, _ in cancelStaleThreadOpen() }
            .onChange(of: editContext) { _, _ in
                if let target = editTarget, !target.isCurrent(editTarget, in: editContext) { cancelCurrentEdit() }
                if let target = replyTarget, target.threadID != nil, !replyOpening,
                    target.threadID != threadRoot?.eventID
                {
                    cancelReply()
                }
            }
    }

    // A single long modifier chain exceeds the type checker's time limit in some Swift releases.
    private var observedContent: some View {
        navigationObservedContent
            .onChange(of: systemScheme, initial: true) { _, scheme in appearance.systemIsDark = scheme == .dark }
            .onReceive(NotificationCenter.default.publisher(for: .menuAction)) { notification in
                let action = notification.userInfo?["action"] as? String ?? ""
                if action == "switch-account" || action == "add-account" {
                    switchAccount(to: notification.object as? MatrixService)
                } else {
                    handleMenu(action)
                }
            }
            .onChange(of: appearance.notifications) { _, enabled in
                if !enabled { PlatformIntegration.shared.clearNotifications() }
            }
            .onChange(of: appearance.notificationPreview) { _, _ in platform.clearNotificationPreviews() }
            .task(id: LaterReminderInputs(lists: reminderLists, preview: appearance.notificationPreview)) {
                await syncLaterReminders()
            }
    }

    private struct LaterReminderInputs: Equatable {
        var lists: [String: SavedMessages]
        var preview: Bool
    }

    private var reminderLists: [String: SavedMessages] {
        guard appearance.notifications else { return [:] }
        var lists: [String: SavedMessages] = [:]
        for service in accounts?.services ?? [matrix] where !service.isPreview {
            if let id = service.user?.id { lists[id] = service.savedMessages.list }
        }
        return lists
    }

    private func syncLaterReminders() async {
        let services = accounts?.services ?? [matrix]
        await platform.laterReminders.sync(reminderLists, preview: appearance.notificationPreview) { account, item in
            guard let service = services.first(where: { $0.user?.id == account }),
                let target = MatrixNotificationTarget(accountID: account, roomID: item.roomID, eventID: item.eventID)
            else { return nil }
            let room = service.rooms.first { $0.id == item.roomID }
            var (title, body) = (room?.name ?? "Slatrix", "Reminder")
            if let message = try? await service.messagePreview(roomID: item.roomID, eventID: item.eventID) {
                let text = DesktopMessageNotification.message(
                    room: room?.name ?? "", sender: message.senderName, direct: room?.isDirect ?? false,
                    body: ActivityService.previewBody(for: message))
                (title, body) = (text.title, "Reminder: \(text.text)")
            }
            return DesktopMessageNotification(target: target, title: title, body: body, playSound: true)
        }
    }

    private var linkPresentedContent: some View {
        mainContent
            .modal(item: $matrixJoin) { selection in
                MatrixRoomJoinView(
                    matrix: matrix, request: selection.request,
                    onJoined: { finishMatrixJoin($0, selection: selection) }, onClose: { matrixJoin = nil })
            }
    }

    private var presentedContent: some View {
        linkPresentedContent
            .modal(item: $channelDetails, closesOnClickOutside: true) { selection in
                RoomInfoView(
                    matrix: matrix, room: selection.room, tab: selection.tab, onClose: { channelDetails = nil },
                    onInvite: { presentCreation(.invite) }, onRecovery: { showRecovery = true },
                    onOpenProfile: { id, fallback in
                        channelDetails = nil
                        profilePane = ProfileSelection(id: id, fallback: fallback)
                    },
                    onEditDetails: { roomDetails = DetailsSelection(id: selection.room.id) },
                    onNotifications: { roomNotifications = DetailsSelection(id: selection.room.id) })
            }
            .modal(item: $creation) { kind in
                CreationSheet(
                    matrix: matrix, kind: kind, workspaceID: workspaceID,
                    roomID: kind == .invite ? inviteTargetRoomID : matrix.selectedRoomID,
                    onCreated: { id, isWorkspace, notice in
                        if kind != .invite {
                            if isWorkspace {
                                workspaceID = id
                                workspaceInitialized = true
                            } else {
                                selectRoom(id)
                            }
                        }
                        navigationNotice = notice
                        creation = nil
                        inviteTargetRoomID = nil
                    },
                    onClose: {
                        creation = nil
                        inviteTargetRoomID = nil
                    })
            }
            .modal(isPresented: $showRecovery) {
                EncryptionRecoveryView(matrix: matrix, onClose: { showRecovery = false })
            }
            .modal(isPresented: $editingProfile) {
                ProfileEditor(matrix: matrix, onClose: { editingProfile = false })
            }
            .modal(item: $roomDetails) { selection in
                RoomDetailsEditor(matrix: matrix, roomID: selection.id, onClose: { roomDetails = nil })
            }
            .modal(item: $leaving) { room in
                ConfirmModal(
                    title: "Leave \(room.name)?", message: "You may need an invitation to rejoin.", action: "Leave",
                    onConfirm: {
                        leaving = nil
                        run { try await matrix.leaveRoom(room.id) }
                    }, onCancel: { leaving = nil })
            }
            .modal(item: $roomNotifications) { selection in
                RoomNotificationSettingsView(matrix: matrix, roomID: selection.id, onClose: { roomNotifications = nil })
            }
            .modal(item: $forwarding) { selection in
                ForwardMessageView(
                    matrix: matrix, target: selection.target, visited: history.entries,
                    onForwarded: { room in
                        toasts.show(room.isDirect ? "Forwarded to \(room.name)" : "Forwarded to #\(room.name)")
                    },
                    onClose: {
                        guard forwarding?.id == selection.id else { return }
                        forwarding = nil
                    })
            }
            .modal(item: $mediaCaption) { selection in
                MediaCaptionEditor(
                    matrix: matrix, target: selection.target,
                    onClose: {
                        guard mediaCaption?.id == selection.id else { return }
                        mediaCaption = nil
                    })
            }
            .modifier(VerificationPresentation(service: matrix.verification, enabled: !hasPresentedSheet))
            .modal(item: Binding(get: { logoutRecovery.request }, set: { if $0 == nil { logoutRecovery.cancel() } })) {
                request in
                LogoutRecoveryView(
                    controller: logoutRecovery, request: request,
                    onRetry: { retryLogout(request) }, onLocalSignOut: { localLogout(request) },
                    onCancel: logoutRecovery.cancel)
            }
            .modal(isPresented: $logoutConfirmation) {
                let expiredWarning = expiredWarning
                ConfirmModal(
                    title: expiredWarning?.title ?? "Sign out of Slatrix?",
                    message: expiredWarning?.message
                        ?? (accounts?.isAgent(matrix) == true
                            ? "You can sign the agent back in from Accounts & Agents."
                            : "You’ll need your recovery key to read encrypted messages when you sign back in."),
                    action: expiredWarning?.action ?? "Sign out",
                    onConfirm: {
                        logoutConfirmation = false
                        if !logoutRecovery.isBusy { beginLogout() }
                    }, onCancel: { logoutConfirmation = false })
            }
            .task {
                Task.detached(priority: .utility) { ComposerAttachmentImporter.cleanupOrphans() }
                matrix.notifications = notifications
                matrix.notificationHandler = { notification in
                    let identity = composerIdentity
                    let session = matrix.notificationSessionID
                    guard appearance.notifications, identity.userID == notification.target.accountID,
                        !identity.isPreview
                    else { return }
                    platform.setNotificationAccount(identity.userID)
                    Task {
                        let target = notification.target
                        let value = notification.applyingPreviewPreference(appearance.notificationPreview)
                        do {
                            try await notifications.deliver(value) {
                                // A shown pane gets the chance to lay the message out; its first answer decides.
                                let seen = await waitObserving(
                                    for: {
                                        target.eventID.map {
                                            readInputs.seen(matrix)(
                                                $0, target.roomID, notification.threadRootID, notification.isReaction)
                                        } ?? false
                                    }, deadline: .now + ReadStatePolicy.layoutDeadline)
                                return seen != true && appearance.notifications && composerIdentity == identity
                                    && matrix.notificationSessionID == session
                            }
                        } catch {
                            if composerIdentity == identity, matrix.notificationSessionID == session {
                                matrix.errorMessage = MatrixService.safeError(error)
                            }
                        }
                    }
                }
                if accounts == nil { await matrix.restore() }
                bootstrapping = false
                loadLocalData()
                if accounts != nil { roomsChanged(matrix.rooms) }
                appearance.systemIsDark = systemScheme == .dark
                platform.setNotificationAccount(matrix.isPreview ? nil : matrix.user?.id)
                openPendingNotification()
            }
    }

    private var mainContent: some View {
        Group {
            if bootstrapping {
                DelayedProgress(interval: .appLoading).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if matrix.user == nil && !matrix.isPreview {
                LoginView(matrix: matrix, onCancel: accounts?.isAdding == true ? { accounts?.cancelAdding() } : nil) {
                    matrix.enterPreview()
                }.onAppear {
                    Performance.cancel(.launchRooms)
                    Performance.cancel(.launchConversation)
                }
            } else {
                IdentityGate(
                    verification: matrix.verification, accountID: matrix.isPreview ? nil : matrix.user?.id,
                    isOnline: matrix.connectionState == .running, retryToken: matrix.reconnectCount,
                    hasIdentity: { await matrix.accountHasIdentity() }, onRecovery: { showRecovery = true },
                    onPrompting: { identityPrompt = $0 }
                ) {
                    HStack(spacing: 0) {
                        if !sidebarCollapsed {
                            sidebar().padding([.leading, .vertical], m.sidebarInset).transition(.move(edge: .leading))
                            WithWidths(widths) { widths in
                                ResizeHandle(
                                    currentWidth: widths.resolvedSidebarWidth, onChange: resizeSidebar,
                                    onCommit: commitSidebarWidth,
                                    onReset: {
                                        widths.sidebarDrag = nil
                                        preferredSidebarWidth = Double(SidebarLayout.defaultWidth)
                                        syncWidths()
                                    })
                            }
                        }
                        HStack(spacing: 0) {
                            VStack(spacing: 0) {
                                if screen.route == .home {
                                    if let room {
                                        channelContent(room)
                                    } else if !matrix.roomsLoaded {
                                        toolbar { EmptyView() }
                                        syncingView
                                    } else {
                                        toolbar { EmptyView() }
                                        noRoomsView
                                    }
                                } else {
                                    collectionContent(screen.route)
                                }
                            }
                            // A composer that grows or a message that arrives lays out this column, not the window.
                            .layoutIsolated()
                            // Too narrow for both: the pane takes the conversation's place under the toolbar, as Slack
                            // shows one or the other, until it closes.
                            .overlay {
                                if paneCovers {
                                    inspector(room).overlay(alignment: .top) { Divider().overlay(colors.border) }
                                        .padding(.top, m.paneHeader)
                                        .transition(.opacity)
                                }
                            }
                            .animation(Motion.pane, value: paneCovers)
                            // Banners float over the conversation instead of pushing it down, under whichever header is
                            // on top: a pane in the conversation's place brings its own, with its close button. A thread
                            // there floats its own notice in the same column, first, so neither lies over the other.
                            .overlay(alignment: .top) {
                                VStack(spacing: 0) {
                                    if threadCovers { threadNotice }
                                    banners
                                }.padding(.top, (paneCovers ? 2 : 1) * m.paneHeader)
                            }
                            if paneOpen && paneBeside {
                                WithWidths(widths) { widths in
                                    ResizeHandle(
                                        pane: .trailing,
                                        label: profilePane != nil
                                            ? "Profile width" : threadRoot != nil ? "Thread width" : "Details width",
                                        currentWidth: widths.resolvedPaneWidth, onChange: resizePane,
                                        onCommit: commitPaneWidth,
                                        onReset: {
                                            widths.paneDrag = nil
                                            preferredPaneWidth = 0
                                            syncWidths()
                                        })
                                }
                                Sized(widths, width: \.resolvedPaneWidth) {
                                    inspector(room).layoutIsolated()
                                }
                            }
                        }
                    }
                    .covered(coverage.drawer)
                    .overlay(alignment: .leading) { drawer }
                    .animation(Motion.pane, value: sidebarCollapsed)
                }
            }
        }
        .coordinateSpace(.named(SearchBar.space))
        .focusedSceneValue(\.sidebarShown, !sidebarCollapsed || sidebarDrawer)
        .focusedSceneValue(\.rightPaneShown, paneOpen)
        .overlay(alignment: .topLeading) {
            SearchMenu(
                bar: searchBar, matrix: matrix, recents: recentSearches, visited: history.entries,
                top: m.paneHeader, onPick: pickSearch)
        }
        // The window moves by its top edge wherever nothing there takes the click, and its buttons sit centered in it,
        // level with the toolbar across every theme.
        .background(alignment: .top) {
            WindowDragArea().frame(height: m.paneHeader)
                .background(WindowButtonsCentering())
        }
        // The header has no background of its own: it goes on from the conversation, or from the list in its place.
        .background(screen.route == .home ? colors.ground : colors.canvas)
        .foregroundStyle(colors.textBody).ignoresSafeArea(.container, edges: .top)
    }

    /// What needs attention until it resolves, across the top of the pane: the connection, waits that can be
    /// cancelled, and errors.
    private var banners: some View {
        VStack(spacing: 0) {
            if matrix.sessionExpired {
                Banner(
                    text: "Your session expired. Sign in again.", symbol: "exclamationmark.circle.fill",
                    tone: .destructive
                ) {
                    Button("Sign in again", action: signOut)
                }
            }
            ConnectionBanner(matrix: matrix, onRetry: retryConnection)
            if pendingMatrixLink != nil {
                Banner(text: "Opening…", tone: .neutral) {
                    Button("Cancel") {
                        cancelMatrixLink()
                        openPendingNotification()
                    }
                }.loadingInterval(.linkLoading)
            }
            if let request = pendingThreadOpen, isCurrentThreadOpen(request) {
                if let threadOpenError {
                    Banner(text: threadOpenError, symbol: "exclamationmark.triangle.fill") {
                        Button("Retry") {
                            if isCurrentThreadOpen(request) {
                                openThread(request.message, openedWith: request.openedWith)
                            }
                        }
                        Button("Cancel") { if pendingThreadOpen?.id == request.id { cancelThreadOpen() } }
                    }
                } else {
                    AfterLoadingDelay(active: true, hasContent: false, offline: false, interval: .threadLoading) {
                        Banner(text: "Opening thread…", tone: .neutral) {
                            Button("Cancel") { if pendingThreadOpen?.id == request.id { cancelThreadOpen() } }
                        }
                    }
                }
            }
            ErrorBanner(matrix: matrix)
            if let navigationNotice {
                Banner(
                    text: navigationNotice, symbol: "exclamationmark.triangle.fill",
                    onDismiss: { self.navigationNotice = nil })
            }
            if let target = platform.pendingNotification, target.accountID == matrix.user?.id {
                Banner(text: "Opening…", tone: .neutral) {
                    Button("Cancel") { PlatformIntegration.shared.consumeNotification(target) }
                }.loadingInterval(.linkLoading)
            }
            if let localError {
                Banner(text: localError, symbol: "exclamationmark.circle.fill", tone: .destructive) {
                    Button("Retry") {
                        if localAccess == nil { loadLocalData(retry: true) } else { saveLocalData() }
                    }
                }
            }
            if let error = attachmentDrafts.errorMessage {
                Banner(text: error, symbol: "exclamationmark.circle.fill", tone: .destructive) {
                    Button("Retry saving") { retryAttachmentDrafts() }
                }
            }
        }
        .animation(
            Motion.overlay,
            value: [
                pendingMatrixLink != nil, pendingThreadOpen != nil, threadOpenError != nil, navigationNotice != nil,
                platform.pendingNotification != nil, localError != nil, attachmentDrafts.errorMessage != nil,
            ])
    }

    @ViewBuilder private func inspector(_ room: ChatRoom?) -> some View {
        if let profilePane {
            ProfilePane(
                matrix: matrix, people: matrix.people, userID: profilePane.id, fallback: profilePane.fallback,
                onOpenConversation: { id in
                    self.profilePane = nil
                    selectRoom(id)
                },
                onEditProfile: { editingProfile = true }, onClose: { self.profilePane = nil })
        } else if let room, let root = threadRoot {
            threadPanel(root: root, room: room)
        } else if let room, let channelPanel {
            listPanel(channelPanel, room: room)
        }
    }

    private func resizeSidebar(_ width: CGFloat) {
        guard width.isFinite else { return }
        let limit = SidebarLayout.effective(
            preferred: SidebarLayout.maximumWidth, availableWidth: widths.available / m.zoom,
            inspectorWidth: occupiedPaneWidth(widths))
        widths.sidebarDrag = min(limit, max(SidebarLayout.minimumWidth, width / m.zoom))
        syncWidths()
    }
    private func resizePane(_ width: CGFloat) {
        guard width.isFinite else { return }
        widths.paneDrag = min(SidebarLayout.maximumPaneWidth, max(SidebarLayout.minimumPaneWidth, width / m.zoom))
        syncWidths()
    }
    private func commitPaneWidth() {
        guard widths.paneDrag != nil else { return }
        // Keep what is on screen, not a drag past the limit, so a wider window later does not jump.
        if let shown = paneWidth(widths) { preferredPaneWidth = Double(shown) }
        widths.paneDrag = nil
        syncWidths()
    }
    private func commitSidebarWidth() {
        guard let width = widths.sidebarDrag else { return }
        preferredSidebarWidth = Double(width)
        widths.sidebarDrag = nil
        syncWidths()
    }

    /// The keyed read task retries a refused receipt; a one-off caller sends it once.
    private func acknowledgeVisibleTimeline(retries: [Duration] = MatrixService.receiptRetries) async {
        guard let target = automaticReadTarget else { return }
        let current = {
            PlatformIntegration.canRead(hostWindow.window) && modals.current == nil
                && ReadStatePolicy.isCurrent(target, in: readContext, hold: readHold)
        }
        do {
            try await Task.sleep(for: .milliseconds(350))
            guard current() else { return }
            try await matrix.markVisibleRead(target, retries: retries, isCurrent: current)
        } catch {
            // An unseen or offline snapshot stays unread; retry on the next visible live update.
        }
    }

    private func readOpening() async {
        guard let opening = ReadStatePolicy.opening(readContext, hold: readHold) else { return }
        let current = {
            PlatformIntegration.canRead(hostWindow.window) && modals.current == nil
                && ReadStatePolicy.opening(readContext, hold: readHold)?.visit == opening.visit
        }
        do {
            try await Task.sleep(for: .milliseconds(350))
            guard current() else { return }
            try await matrix.readOpened(opening, reaches: { readHold.opening?.end = $0 }, isCurrent: current)
            if readHold.opening?.visit == opening.visit { readHold.opening = nil }
        } catch {
            // It is read on the next connection or message, or when the reader comes back to it.
        }
    }

    private var threadReadContext: ThreadReadContext { readInputs.threadReadContext(matrix) }
    private var automaticThreadReadTarget: ThreadReadReceiptTarget? { ThreadReadPolicy.target(threadReadContext) }
    private func acknowledgeVisibleThread(retries: [Duration] = MatrixService.receiptRetries) async {
        guard let target = automaticThreadReadTarget else { return }
        let current = {
            PlatformIntegration.canRead(hostWindow.window) && modals.current == nil
                && ThreadReadPolicy.isCurrent(target, in: threadReadContext)
        }
        do {
            try await Task.sleep(for: .milliseconds(350))
            guard current() else { return }
            try await matrix.markVisibleThreadRead(target, retries: retries, isVisible: current)
        } catch {
            // Anything not confirmed as seen stays unread.
        }
    }

    private func retryConnection() {
        let account = matrix.notificationSessionID
        Task {
            guard matrix.notificationSessionID == account else { return }
            do { try await matrix.retryConnection() } catch is CancellationError {} catch {
                if matrix.notificationSessionID == account { matrix.errorMessage = MatrixService.safeError(error) }
            }
        }
    }

    private var readWindowChanges: Publishers.MergeMany<NotificationCenter.Publisher> {
        Publishers.MergeMany(
            [
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification, NSWindow.willCloseNotification,
            ].map { NotificationCenter.default.publisher(for: $0) })
    }
    private var readInputs: ReadInputs {
        ReadInputs(
            route: screen.route, workspaceID: workspaceID, windowCanRead: windowCanRead, window: hostWindow,
            hasPresentedSheet: hasPresentedSheet, threadRootID: threadRoot?.eventID,
            threadReadyID: threadReadyID, openingThreadID: openingThreadID, threadLoadFailed: threadLoadError != nil,
            localReady: localReady, readHold: readHold,
            conversationCovered: coverage.conversation, threadCovered: coverage.thread)
    }
    private var readContext: ReadStateContext { readInputs.readContext(matrix) }
    private var automaticReadTarget: ReadReceiptTarget? { ReadStatePolicy.automaticTarget(readContext, hold: readHold) }
    private func markReadState(_ targetRoom: ChatRoom, unread: Bool) {
        guard !matrix.isPreview, targetRoom.membership == "join" else { return }
        var rollback: (context: ReadStateContext, token: UUID)?
        if targetRoom.id == matrix.selectedRoomID {
            if unread {
                let context = readContext
                if !readHold.blocks(context), let token = readHold.markUnread(context) {
                    rollback = (context, token)
                }
            } else {
                readHold.clearForExplicitRead(readContext)
            }
        }
        let account = matrix.notificationSessionID
        let seenItemIDs =
            unread
            ? Set<String>()
            : Set(matrix.activity.items.filter { $0.roomID == targetRoom.id && $0.kind != .invite }.map(\.id))
        Task {
            guard matrix.notificationSessionID == account else { return }
            do {
                try await matrix.setMarkedUnread(targetRoom.id, value: unread)
                if !unread, matrix.notificationSessionID == account, !seenItemIDs.isEmpty {
                    matrix.activity.markSeen { seenItemIDs.contains($0.id) }
                }
            } catch {
                guard matrix.notificationSessionID == account else { return }
                if let rollback { readHold.rollbackMarkUnread(rollback.context, token: rollback.token) }
                matrix.errorMessage = MatrixService.safeError(error)
            }
        }
    }

    /// An update waiting, or the preview's one way out: everything else in it is the real interface.
    private var sidebarAccessory: (title: String, action: () -> Void)? {
        if matrix.isPreview { return ("Sign in", leavePreview) }
        return updater.updateAvailable ? ("Update", { updater.checkForUpdates() }) : nil
    }

    /// The conversation list, as a floating inset panel beside the conversation or in the drawer.
    /// Draws in `onSidebar`, with AppKit controls forced dark on colored sidebar islands.
    private func sidebar(inDrawer: Bool = false) -> some View {
        Sized(widths, width: \.resolvedSidebarWidth) { sidebarContent(inDrawer: inDrawer) }
            .environment(\.onSidebar, true)
            .transformEnvironment(\.colorScheme) { if colors.coloredSidebar { $0 = .dark } }
    }
    private func sidebarContent(inDrawer: Bool) -> some View {
        SidebarView(
            matrix: matrix,
            route: Binding(
                get: { screen.route == .home && directMessagesColumn ? .directMessages : screen.route },
                set: { next in
                    if next == .directMessages { return openDirectMessages() }
                    directMessagesColumn = false
                    if next == .threads { matrix.prepareThreads(workspaceID: workspaceID) }
                    route = next
                }),
            workspaceID: Binding(
                get: { workspaceID },
                set: {
                    Performance.start(.workspaceSwitch)
                    directMessagesColumn = false
                    workspaceID = $0
                    workspaceInitialized = true
                    if route == .threads { matrix.prepareThreads(workspaceID: $0) }
                }), directMessageSearch: $directMessageSearch,
            unreadDirectMessagesOnly: $unreadDirectMessagesOnly, draftRoomIDs: draftRoomIDs,
            draftCount: draftAddresses.count,
            onSelect: selectRoom, onOpenMention: openMention, onCreate: presentCreation,
            onPreferences: { handleMenu("preferences") },
            onProfile: {
                if let me = matrix.user { profilePane = ProfileSelection(id: me.id, fallback: me) }
            },
            onSignOut: signOut,
            onReconnect: retryConnection,
            onMarkUnread: { markReadState($0, unread: true) },
            onMarkRead: { markReadState($0, unread: false) },
            onInviteWorkspace: { id in
                inviteTargetRoomID = id
                creation = .invite
            }, onEditWorkspace: { roomDetails = DetailsSelection(id: $0) },
            onNotifications: { roomNotifications = DetailsSelection(id: $0) },
            onHide: { handleMenu("toggle-sidebar") }, accessory: sidebarAccessory,
            onBrowseChannels: presentPublicDirectory, collapsed: $collapsedSections, inDrawer: inDrawer
        ).layoutIsolated()
    }

    /// The collapsed sidebar, slid over the conversation from the title bar's button, with a scrim that closes it.
    private var drawer: some View {
        let shown = sidebarCollapsed && sidebarDrawer
        return ZStack(alignment: .leading) {
            if shown {
                Button {
                    sidebarDrawer = false
                } label: {
                    colors.scrim.contentShape(Rectangle())
                }.buttonStyle(.row)
                    .focusable(false).accessibilityLabel("Close sidebar").transition(.opacity)
                sidebar(inDrawer: true).padding([.leading, .vertical], m.sidebarInset)
                    .transition(.move(edge: .leading))
            }
        }
        .animation(Motion.pane, value: shown)
    }

    /// The toolbar over the conversation or a page: the sidebar's button while it is folded, the title, the page's own
    /// buttons, then back and forward beside search, as Slack has them. Over a conversation the title and search keep
    /// to the messages' column.
    private func toolbar<Title: View, Trailing: View>(
        grid: Bool = false, @ViewBuilder title: () -> Title, @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        // The window buttons are AppKit chrome and do not zoom.
        ToolbarGrid(
            chromeStart: windowButtonsWidth + m.sp16, spacing: m.sp12, margin: m.conversationInset(thread: false),
            zoom: m.zoom, grid: grid
        ) {
            if sidebarCollapsed { SidebarToggle(matrix: matrix) { handleMenu("toggle-sidebar") } }
            HStack(spacing: m.sp12) {
                title().frame(maxWidth: .infinity, alignment: .leading)
                trailing()
                ToolbarCapsule {
                    IconButton(symbol: "chevron.left", label: "Back", role: .body) { navigateHistory(-1) }
                        .disabled(!history.canGoBack)
                    IconButton(symbol: "chevron.right", label: "Forward", role: .body) { navigateHistory(1) }
                        .disabled(!history.canGoForward)
                }
                .contextMenu {
                    ForEach(Array(history.entries.enumerated()).reversed(), id: \.offset) { index, id in
                        Button(matrix.rooms.first { $0.id == id }?.name ?? "Conversation") {
                            if let target = history.jump(to: index) { selectRoom(target, record: false) }
                        }
                    }
                }
                TitleSearch(bar: searchBar, widths: widths, fits: \.resolvedSearchFits) {
                    SearchBarField(
                        bar: searchBar,
                        prompt: WorkspaceRail.searchPrompt(workspaceID: workspaceID, workspaces: matrix.workspaces),
                        matrix: matrix, recents: recentSearches, visited: history.entries, onPick: pickSearch
                    ).frame(width: m(Self.searchWidth))
                }.disabled(matrix.user == nil)
            }
        }
        .frame(height: m.paneHeader).background(WindowDragArea())
        .foregroundStyle(colors.textSecondary)
    }

    private func channelContent(_ room: ChatRoom) -> some View {
        VStack(spacing: 0) {
            if room.membership == "invite" {
                channelHeader(room)
                inviteView(room).covered(coverage.pane)
            } else {
                TimelineUnderBars { insets in
                    TimelineView(
                        matrix: matrix, room: room, savedIDs: savedIDs,
                        onThread: openThreadAction, onOpenReplies: openRepliesAction,
                        onReply: { [session = matrix.notificationSessionID, timeline = matrix.timelineSelectionID] in
                            startReply($0, surface: .conversation, session: session, timeline: timeline)
                        }, onEdit: startEdit, onSave: toggleSave,
                        onShowReply: { quoted, reply in
                            selectRoom(
                                room.id, record: true, eventID: quoted, way: reply.map { .quote(in: $0) } ?? .other)
                        },
                        onBack: { selectRoom(room.id, record: true, eventID: $0.eventID, way: .back(to: $0)) },
                        onOpenProfile: openProfile,
                        canPinMessages: canPin(room), onTogglePin: togglePin,
                        onReport: { [timeline = matrix.shownTimelineID] in matrix.record($0, timeline: timeline) },
                        onJumpToLatest: { jumpToLatest(room.id) }, unreadAnchor: unreadAnchor,
                        editing: editTarget?.surface == .conversation, onForward: startForward,
                        onEditCaption: startCaption,
                        onOpenMedia: { [viewer] in viewer.open($0, surface: .conversation) },
                        inlineVideo: viewer.inlineVideo, inlineAudio: viewer.inlineAudio,
                        insets: insets
                    )
                    .id("\(room.id):\(matrix.shownTimelineID)")
                    // A pane in its place covers all but the toolbar.
                    .covered(coverage.pane)
                } header: {
                    channelHeader(room).scrollEdge(.top, colors.ground)
                } footer: {
                    VStack(spacing: 0) {
                        if room.canPostMessages == false {
                            let reply = replyTarget.flatMap {
                                $0.message.roomID == room.id
                                    && ($0.threadID == nil || $0.threadID != threadRoot?.eventID) ? $0 : nil
                            }
                            let draftAddress = editTarget == nil ? AttachmentDraftAddress(roomID: room.id) : nil
                            ComposerNotice(text: Self.cannotPost).padding(.top, m.sp4).padding(.bottom, m.sp12)
                                .overlay(alignment: .top) {
                                    VStack(alignment: .leading, spacing: m.sp8) {
                                        ToastHost(toasts: toasts).frame(maxWidth: .infinity)
                                        if hasComposerAccessories(reply: reply, drafts: draftAddress) {
                                            composerAccessories(reply: reply, drafts: draftAddress)
                                        }
                                    }
                                    .alignmentGuide(.top) { $0[.bottom] + m.sp8 }
                                }
                        } else if let target = editTarget, target.surface == .conversation,
                            target.message.roomID == room.id
                        {
                            editComposer(target, room: room, topOverlay: AnyView(ToastHost(toasts: toasts)))
                                .padding(.top, m.sp4).padding(.bottom, m.sp12)
                        } else {
                            let reply = replyTarget.flatMap {
                                $0.message.roomID == room.id
                                    && ($0.threadID == nil || $0.threadID != threadRoot?.eventID) ? $0 : nil
                            }
                            let draftAddress = editTarget == nil ? AttachmentDraftAddress(roomID: room.id) : nil
                            BindingScope({ draftBinding(room.id) }) { text in
                                MessageComposer(
                                    text: text,
                                    placeholder: senderPlaceholder("Message \(room.writtenName)"),
                                    members: matrix.members,
                                    recentSenders: { [matrix] in
                                        matrix.messages.reversed().filter { !$0.isSystem }.map(\.senderID)
                                    },
                                    canMentionRoom: matrix.canMentionRoom,
                                    onTyping: { [context = composerContext] typing in
                                        guard isCurrentComposer(context), !context.identity.isPreview else { return }
                                        Task {
                                            guard isCurrentComposer(context) else { return }
                                            await matrix.setTyping(
                                                typing, roomID: room.id, sessionID: context.identity.sessionID)
                                        }
                                    },
                                    onSendText: {
                                        [context = composerContext, reply = scopedReply(roomID: room.id)] body, card in
                                        try await sendText(
                                            body, card: card, room: room, context: context, reply: reply)
                                    },
                                    onSendFile: {
                                        [context = composerContext, reply = scopedReply(roomID: room.id)]
                                        file, attachReply in
                                        try await sendFile(
                                            file, room: room, context: context, reply: attachReply ? reply : nil)
                                    },
                                    onSendCaptionedFile: {
                                        [context = composerContext, reply = scopedReply(roomID: room.id)]
                                        file, caption in
                                        try await sendFile(
                                            file, room: room, context: context, caption: caption, reply: reply)
                                    },
                                    queuedFiles: attachmentBinding(AttachmentDraftAddress(roomID: room.id)),
                                    sendingState: sendingBinding(room.id),
                                    linkCards: { drafts.linkCard(room.id) { linkCards(room) } }, matrix: matrix,
                                    onError: { [context = composerContext] error in
                                        guard isCurrentComposer(context) else { return }
                                        matrix.errorMessage = error
                                    },
                                    allowsSend: !matrix.sessionExpired
                                        && attachmentDrafts.canSend(AttachmentDraftAddress(roomID: room.id))
                                        && replyAllowsSend(roomID: room.id),
                                    onDiscardAttachments: attachmentDrafts.discard,
                                    requiresTextForSend: false,
                                    isReplying: scopedReply(roomID: room.id) != nil,
                                    onConversationKey: { conversationKey($0, room: room, threadRootID: nil) },
                                    isPrimary: true,
                                    inputDisabled: !localReady || !attachmentDrafts.ready,
                                    topOverlay: AnyView(ToastHost(toasts: toasts)),
                                    accessories: hasComposerAccessories(reply: reply, drafts: draftAddress)
                                        ? AnyView(composerAccessories(reply: reply, drafts: draftAddress)) : nil
                                )
                            }
                            .id("composer-\(composerGeneration)-\(room.id)")
                            .padding(.top, m.sp4).padding(.bottom, m.sp12)
                        }
                    }
                    .animation(Motion.content, value: editTarget?.id)
                    // As wide as the sheets above it.
                    .padding(.horizontal, m.sp8).conversationRow(m, isThread: false).scrollEdge(
                        .bottom, colors.ground, wallpaper: appearance.chatWallpaper ? colors.wallpaperDoodle : nil
                    )
                    .covered(coverage.pane)
                }
            }
        }.task(id: room.id + (matrix.user?.id ?? "")) { await loadPinPermission(room) }
            .dropToUpload("Upload to \(room.writtenName)")
    }
    private static let cannotPost = "You don’t have permission to post in this channel."
    private func openChannelPanel(_ panel: ChannelPanel?) {
        if panel != nil {
            if threadRoot != nil { closeThread() }
            profilePane = nil
        }
        channelPanel = panel
    }
    private func channelHeader(_ room: ChatRoom) -> some View {
        toolbar(grid: true) {
            ChannelHeader.Title(matrix: matrix, room: room) { headerAction($0, room: room) }
        } trailing: {
            // In the toolbar, so it never covers or moves a message.
            if matrix.hasLockedMessages {
                if matrix.verification.deviceStatus == .unverified {
                    Menu("Verify device") {
                        Button("Use another device") { Task { await matrix.verification.requestVerification() } }
                        Button("Use recovery key…") { showRecovery = true }
                    }
                    .menuStyle(.button).buttonStyle(.secondary).controlSize(.small)
                    .disabled(matrix.isPreview)
                } else {
                    Button("Unlock messages") { showRecovery = true }.buttonStyle(.secondary).controlSize(.small)
                        .disabled(matrix.isPreview)
                }
            }
            ChannelHeader(
                matrix: matrix, room: room, panel: Binding(get: { channelPanel }, set: openChannelPanel)
            ) { headerAction($0, room: room) }
        }
    }
    private func headerAction(_ action: ChannelHeader.Action, room: ChatRoom) {
        switch action {
        case .details(let tab): channelDetails = ChannelDetailsSelection(room: room, tab: tab)
        case .profile(let person): openProfile(person.id, fallback: person)
        case .notifications: roomNotifications = DetailsSelection(id: room.id)
        case .agentAccess:
            guard !hasModal, !hasNativeModal, !identityPrompt, !matrix.verification.isPresented else { return }
            Performance.start(.preferencesOpen)
            modals.current = .preferences(.accounts, roomID: room.id)
        case .star: run { try await matrix.setFavorite(room, value: !room.favorite) }
        case .invite: presentCreation(.invite)
        case .markUnread: markReadState(room, unread: true)
        case .markRead: markReadState(room, unread: false)
        case .copyLink:
            run {
                let link = try await matrix.roomPermalink(room.id)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
                toasts.show("Link copied")
            }
        case .search: handleMenu("search-conversation")
        case .leave: leaving = room
        }
    }
    /// Pinned messages or files, beside the conversation as a thread is, so the conversation stays put.
    private func listPanel(_ panel: ChannelPanel, room: ChatRoom) -> some View {
        VStack(spacing: 0) {
            PaneHeader(
                title: panel == .pins ? "Pinned" : "Files", subtitle: room.writtenName,
                closeLabel: panel == .pins ? "Close pinned" : "Close files"
            ) { channelPanel = nil }
            switch panel {
            case .pins:
                PinnedMessagesView(
                    matrix: matrix, service: matrix.pinnedMessages, room: room,
                    onOpen: { message in selectRoom(message.roomID, record: true, eventID: message.eventID) },
                    onOpenProfile: openProfile)
            case .files:
                SharedFilesView(
                    matrix: matrix, service: matrix.sharedFiles, workspaceID: workspaceID, channelID: room.id,
                    onOpen: { selectRoom($0.roomID, record: true, eventID: $0.eventID) },
                    onOpenMedia: { [viewer] in viewer.open($0, files: $1) })
            }
        }.background(colors.canvas)
    }
    private func threadPanel(root: ChatMessage, room: ChatRoom) -> some View {
        TimelineUnderBars { insets in
            TimelineView(
                matrix: matrix, room: room, thread: true, threadRootID: root.eventID,
                savedIDs: savedIDs, onThread: { _ in },
                onReply: { [session = matrix.notificationSessionID, timeline = matrix.timelineSelectionID] in
                    startReply($0, surface: .thread(rootID: root.eventID), session: session, timeline: timeline)
                }, onEdit: startEdit, onSave: toggleSave,
                onShowReply: { quoted, _ in selectRoom(room.id, record: true, eventID: quoted) },
                onOpenProfile: openProfile,
                canPinMessages: canPin(room), onTogglePin: togglePin,
                onReport: { [identity = matrix.threadReadIdentity] in matrix.record($0, thread: identity) },
                readKey: matrix.threadReadIdentity, onForward: startForward, onEditCaption: startCaption,
                onOpenMedia: { [viewer] in viewer.open($0, surface: .thread(rootID: root.eventID)) },
                inlineVideo: viewer.inlineVideo, inlineAudio: viewer.inlineAudio,
                insets: insets
            ).id("\(root.eventID):\(matrix.threadSelection)")
        } header: {
            PaneHeader(title: "Thread", subtitle: room.writtenName, closeLabel: "Close thread", onClose: closeThread)
                .scrollEdge(.top, colors.canvas)
        } footer: {
            VStack(spacing: 0) {
                if room.canPostMessages == false {
                    let reply = replyTarget.flatMap { $0.belongsTo(roomID: room.id, threadID: root.eventID) ? $0 : nil }
                    let draftAddress =
                        editTarget == nil ? AttachmentDraftAddress(roomID: room.id, threadRootID: root.eventID) : nil
                    ComposerNotice(text: Self.cannotPost).padding(.top, m.sp4).padding(.bottom, m.sp12)
                        .overlay(alignment: .top) {
                            if hasComposerAccessories(reply: reply, drafts: draftAddress) {
                                composerAccessories(reply: reply, drafts: draftAddress)
                                    .alignmentGuide(.top) { $0[.bottom] + m.sp8 }
                            }
                        }
                } else if let target = editTarget, target.surface == .thread(rootID: root.eventID),
                    target.message.roomID == room.id
                {
                    editComposer(target, room: room, isThread: true).padding(.top, m.sp4).padding(.bottom, m.sp12)
                } else {
                    let reply = replyTarget.flatMap { $0.belongsTo(roomID: room.id, threadID: root.eventID) ? $0 : nil }
                    let draftAddress =
                        editTarget == nil ? AttachmentDraftAddress(roomID: room.id, threadRootID: root.eventID) : nil
                    BindingScope({ threadDraftBinding(root.eventID, roomID: room.id) }) { text in
                        MessageComposer(
                            text: text, placeholder: senderPlaceholder("Reply") + "…",
                            members: matrix.members,
                            recentSenders: { [matrix] in matrix.threadMessages.reversed().map(\.senderID) },
                            canMentionRoom: matrix.canMentionRoom,
                            onTyping: { _ in },
                            onSendText: {
                                [
                                    context = composerContext,
                                    reply = scopedReply(roomID: room.id, threadID: root.eventID)
                                ]
                                body, card
                                in
                                try await sendText(
                                    body, card: card, room: room, threadID: root.eventID, context: context,
                                    reply: reply)
                            },
                            onSendFile: {
                                [
                                    context = composerContext,
                                    reply = scopedReply(roomID: room.id, threadID: root.eventID)
                                ] file, attachReply in
                                try await sendFile(
                                    file, room: room, threadID: root.eventID, context: context,
                                    reply: attachReply ? reply : nil)
                            },
                            onSendCaptionedFile: {
                                [
                                    context = composerContext,
                                    reply = scopedReply(roomID: room.id, threadID: root.eventID)
                                ] file, caption in
                                try await sendFile(
                                    file, room: room, threadID: root.eventID, context: context, caption: caption,
                                    reply: reply)
                            },
                            queuedFiles: attachmentBinding(
                                AttachmentDraftAddress(roomID: room.id, threadRootID: root.eventID)),
                            sendingState: sendingBinding("thread:" + root.eventID),
                            linkCards: {
                                drafts.linkCard(ThreadDraftAddress(roomID: room.id, rootID: root.eventID).id) {
                                    linkCards(room)
                                }
                            }, matrix: matrix,
                            onError: { [context = composerContext] error in
                                guard isCurrentComposer(context) else { return }
                                matrix.errorMessage = error
                            },
                            allowsSend: !matrix.sessionExpired
                                && attachmentDrafts.canSend(
                                    AttachmentDraftAddress(roomID: room.id, threadRootID: root.eventID))
                                && replyAllowsSend(roomID: room.id, threadID: root.eventID),
                            onDiscardAttachments: attachmentDrafts.discard,
                            requiresTextForSend: false,
                            isReplying: scopedReply(roomID: room.id, threadID: root.eventID) != nil,
                            onConversationKey: { conversationKey($0, room: room, threadRootID: root.eventID) },
                            isThread: true,
                            inputDisabled: !localReady || !attachmentDrafts.ready || threadReadyID != root.eventID
                                || matrix.selectedRoomID != root.roomID,
                            accessories: hasComposerAccessories(reply: reply, drafts: draftAddress)
                                ? AnyView(composerAccessories(reply: reply, drafts: draftAddress)) : nil
                        )
                    }
                    .id("thread-composer-\(composerGeneration)-\(root.eventID)").padding(.top, m.sp4)
                    let withFiles = hasQueuedFiles(roomID: room.id, threadID: root.eventID)
                    Toggle(
                        isOn: Binding(
                            get: { copiesToChannel(roomID: room.id, threadID: root.eventID) },
                            set: { channelCopyRootID = $0 ? root.eventID : nil })
                    ) {
                        if room.isDirect {
                            Text("Also send as direct message")
                        } else if room.isPrivate {
                            // Named as its header names it, by its lock.
                            Text(
                                "Also send to \(Image(systemName: room.channelSymbol)) \(Text(room.name).fontWeight(.semibold))"
                            )
                        } else {
                            Text("Also send to \(Text(room.writtenName).fontWeight(.semibold))")
                        }
                    }.toggleStyle(.checkbox).font(m.font(.body)).foregroundStyle(colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, m.sp8).padding(.bottom, m.sp12)
                        .disabled(threadReadyID != root.eventID || withFiles)
                }
            }
            .animation(Motion.content, value: editTarget?.id)
            .conversationColumn(m, isThread: true).scrollEdge(
                .bottom, colors.canvas, wallpaper: appearance.chatWallpaper ? colors.wallpaperDoodle : nil)
        }
        // Its notice floats under its header, as the conversation's banners do, so showing it moves no row.
        .overlay(alignment: .top) { if !threadCovers { threadNotice.padding(.top, m.paneHeader) } }
        .background(colors.canvas).dropToUpload("Upload to thread")
    }
    @State private var threadsUnreadOnly = false
    private var browsedWorkspace: Workspace? { matrix.workspaces.first { $0.id == workspaceID } }
    private func collectionContent(_ route: AppRoute) -> some View {
        VStack(spacing: 0) {
            toolbar {
                if route == .channels {
                    VStack(alignment: .leading, spacing: m(1)) {
                        Text(route.title).font(m.font(.title3, .semibold)).foregroundStyle(colors.textPrimary)
                        Text(browsedWorkspace?.name ?? matrix.homeserverURL.flatMap { URL(string: $0)?.host } ?? "")
                            .font(m.font(.subheadline))
                            .foregroundStyle(colors.textSecondary)
                    }.lineLimit(1)
                } else if route == .search {
                    HStack(spacing: m.sp8) {
                        Image(systemName: "magnifyingglass").font(m.font(.title3)).foregroundStyle(colors.textSecondary)
                        let submittedText = searchBar.submitted?.text ?? ""
                        Text(submittedText.isEmpty ? "Search" : "“\(submittedText)”")
                            .font(m.font(.title3, .semibold)).foregroundStyle(colors.textPrimary).lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                    }
                } else {
                    Text(route.title).font(m.font(.title3, .semibold)).foregroundStyle(colors.textPrimary)
                }
            } trailing: {
                if route == .directory {
                    Button {
                        creation = .directMessage
                    } label: {
                        Label("New message", systemImage: "square.and.pencil")
                    }.buttonStyle(.secondary)
                } else if route == .threads {
                    ThreadsToolbarControls(
                        matrix: matrix, feed: matrix.threadFeed, workspaceID: $workspaceID,
                        unreadOnly: $threadsUnreadOnly)
                }
            }
            routeBody(route)
                // A pane in its place covers all but the toolbar.
                .covered(coverage.pane)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) { ToastHost(toasts: toasts).padding(.bottom, m.sp24) }
    }
    @ViewBuilder private func routeBody(_ route: AppRoute) -> some View {
        switch route {
        case .channels:
            PublicRoomDirectoryView(
                matrix: matrix, service: matrix.publicDirectory, workspace: browsedWorkspace,
                onResolve: openBrowsedChannel
            ).id(workspaceID)
        case .directory: PeopleDirectoryView(matrix: matrix, people: matrix.people, onOpenProfile: openProfile)
        case .threads:
            ThreadsFeedView(
                matrix: matrix, feed: matrix.threadFeed, workspaceID: $workspaceID, unreadOnly: threadsUnreadOnly,
                onOpen: openRepliesAction)
        case .files:
            SharedFilesView(
                matrix: matrix, service: matrix.sharedFiles, workspaceID: workspaceID,
                onOpen: { selectRoom($0.roomID, record: true, eventID: $0.eventID) },
                onOpenMedia: { [viewer] in viewer.open($0, files: $1) })
        case .saved: savedCollection
        case .drafts: draftsCollection
        case .activity:
            ActivityFeedView(
                matrix: matrix, activity: matrix.activity, workspaceID: $workspaceID, onOpenMessage: openActivity,
                onOpenRoom: selectRoom, onOpenMention: openMention,
                onMarkRoomRead: { markReadState($0, unread: false) },
                onMarkItemRead: { item in
                    guard item.kind != .invite else { return }
                    if item.threadRootID != nil {
                        Task { await matrix.markActivityThreadItemRead(item) }
                    } else if let room = matrix.rooms.first(where: { $0.id == item.roomID }),
                        room.membership == "join", room.hasUnread || room.mentions > 0
                    {
                        markReadState(room, unread: false)
                    } else {
                        matrix.activity.markSeen { $0.id == item.id }
                    }
                },
                onMarkAllRead: { markAllRead(inWorkspace: workspaceID) }
            )
            // For deletions or cross-device reads since the app last synced, including receipt-only thread reads
            // that arrive quietly without changing RoomInfo while Activity stays open.
            .onAppear {
                matrix.recheckCopies()
                matrix.reconcileActivityReceipts()
                matrix.backfillActivityNotifications()
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { break }
                    if matrix.activity.items.contains(where: { !$0.opened && $0.kind != .invite }) {
                        await matrix.reconcileActivityReceipts().value
                    }
                }
            }
        case .search:
            SearchResultsView(
                matrix: matrix, bar: searchBar,
                onOpenMessage: { selectRoom($0.roomID, record: true, eventID: $0.eventID) },
                onOpenRoom: selectRoom, onOpenProfile: openProfile)
        case .home, .directMessages: EmptyView()
        }
    }
    private var savedCollection: some View {
        SavedMessagesView(
            matrix: matrix, list: matrix.savedMessages.list,
            actions: LaterActions(
                open: { item in selectRoom(item.roomID, record: true, eventID: item.eventID) },
                move: { item, state in
                    matrix.savedMessages.set(roomID: item.roomID, eventID: item.eventID, state: state)
                    toasts.show(state.moved)
                },
                remind: { item, date in
                    matrix.savedMessages.remind(roomID: item.roomID, eventID: item.eventID, at: date)
                },
                remove: { item in
                    matrix.savedMessages.set(roomID: item.roomID, eventID: item.eventID, saved: false)
                    toasts.show("Removed from Later")
                })
        ).id(composerGeneration)
    }
    private var draftsCollection: some View {
        let pending = draftAddresses.sorted { $0.id < $1.id }
        return Group {
            if pending.isEmpty {
                EmptyStateView(symbol: "paperplane", title: "No drafts")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(pending, id: \.self) { address in
                            Button {
                                if let root = address.threadRootID {
                                    openThreadDraft(ThreadDraftAddress(roomID: address.roomID, rootID: root))
                                } else {
                                    selectRoom(address.roomID)
                                }
                            } label: {
                                draftRow(
                                    roomID: address.roomID, body: draftSummary(address),
                                    thread: address.threadRootID != nil)
                            }.buttonStyle(.row)
                            Divider().overlay(colors.border).padding(.leading, m.sp20)
                        }
                    }
                    .frame(maxWidth: m(ConversationGrid.collectionWidth), alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
    private func draftSummary(_ address: AttachmentDraftAddress) -> String {
        let draft =
            address.threadRootID.map {
                drafts.threads[ThreadDraftAddress(roomID: address.roomID, rootID: $0).id] ?? ""
            } ?? drafts.conversations[address.roomID] ?? ""
        let text = ComposerFormat.message(draft: draft).body
        let count = max(attachmentDrafts.queues[address]?.count ?? 0, attachmentDrafts.files[address]?.count ?? 0)
        return text + (count == 0 ? "" : (text.isEmpty ? "" : "\n") + "\(count) attachment\(count == 1 ? "" : "s")")
    }
    @ViewBuilder private func attachmentDraftStatus(_ address: AttachmentDraftAddress) -> some View {
        if !attachmentDrafts.ready {
            HStack(spacing: m.sp8) {
                DelayedProgress()
                Text("Restoring attachments…")
                Spacer()
            }.font(m.font(.subheadline)).foregroundStyle(colors.textSecondary).padding(m.sp12).modifier(
                ComposerCard(colors: colors)
            )
            .loadingInterval(.attachmentsLoading)
        }
        if localReady && attachmentDrafts.needsReview(address) {
            HStack(alignment: .top, spacing: m.sp8) {
                Image(systemName: "exclamationmark.triangle")
                Text("Upload interrupted; it may have sent.")
                Spacer()
                Button("Send anyway") { attachmentDrafts.allowResend(address) }.buttonStyle(.textLink)
            }.font(m.font(.subheadline)).padding(m.sp12).modifier(ComposerCard(colors: colors))
        }
        ForEach(localReady ? attachmentDrafts.files[address, default: []].filter { $0.url == nil } : []) { file in
            HStack(alignment: .top, spacing: m.sp8) {
                Image(systemName: "doc.badge.exclamationmark")
                VStack(alignment: .leading, spacing: m.sp4) {
                    Text(file.filename).fontWeight(.medium)
                    Text(file.errorMessage ?? "Saved attachment unavailable")
                }
                Spacer()
                Button("Remove") { attachmentDrafts.removeUnavailable(file, at: address) }.buttonStyle(.textLink)
            }.font(m.font(.subheadline)).padding(m.sp12).modifier(ComposerCard(colors: colors))
        }
    }
    private func retryAttachmentDrafts() {
        let identity = composerIdentity
        Task {
            guard composerIdentity == identity else { return }
            if !attachmentDrafts.ready {
                await attachmentDrafts.open(accountID: matrix.isPreview ? nil : identity.userID)
            } else {
                do { try await attachmentDrafts.flush() } catch { matrix.errorMessage = error.localizedDescription }
            }
        }
    }
    private func draftRow(roomID: String, body: String, thread: Bool) -> some View {
        VStack(alignment: .leading, spacing: m.sp8) {
            HStack(spacing: m.sp8) {
                Image(systemName: thread ? "bubble.left.and.bubble.right" : "square.and.pencil").foregroundStyle(
                    colors.textSecondary)
                RoomName(matrix: matrix, roomID: roomID).font(m.font(.reading, .semibold))
                if thread { Text("Thread reply").font(m.font(.subheadline)).foregroundStyle(colors.textSecondary) }
                Spacer()
                Image(systemName: "chevron.right").font(m.font(.subheadline)).foregroundStyle(colors.textSecondary)
            }
            Text(body).font(m.font(.body)).foregroundStyle(colors.textSecondary).lineLimit(3)
        }.padding(.horizontal, m.sp20).padding(.vertical, m.sp16).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(FeedRowHover())
            .contentShape(Rectangle())
    }
    private func openThreadDraft(_ address: ThreadDraftAddress) {
        let identity = composerIdentity
        let request = UUID()
        navigationGeneration = request
        Task {
            do {
                let root = try await matrix.messagePreview(roomID: address.roomID, eventID: address.rootID)
                guard composerIdentity == identity, navigationGeneration == request else { return }
                openThread(root)
            } catch {
                guard composerIdentity == identity, navigationGeneration == request else { return }
                matrix.errorMessage = MatrixService.safeError(error)
            }
        }
    }
    private var syncingView: some View {
        DelayedProgress(interval: .conversationLoading).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var noRoomsView: some View {
        let workspace = matrix.workspaces.first { $0.id == workspaceID }
        return EmptyStateView(
            symbol: workspace == nil ? "bubble.left.and.bubble.right" : "number",
            title: workspace == nil ? "No conversations yet" : "No channels yet"
        ) {
            if let workspace {
                Button("Create a channel") { presentCreation(.channel) }
                    .disabled(matrix.isPreview || workspace.canManageRooms == false)
            } else {
                Button("Join a conversation") { presentCreation(.join) }
            }
        }
    }
    private func inviteView(_ room: ChatRoom) -> some View {
        let busy = matrix.pendingInvitationRoomIDs.contains(room.id)
        return VStack(spacing: m.sp20) {
            EmptyStateView(
                symbol: room.isSpace ? "square.stack.3d.up" : "envelope.open", title: "You’re invited to \(room.name)"
            ).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: m.sp12) {
                Button("Decline") { respondToInvitation(room, accepting: false) }.buttonStyle(.secondary)
                Button(room.isSpace ? "Join workspace" : "Join") { respondToInvitation(room, accepting: true) }
                    .buttonStyle(.primary)
            }.disabled(busy || matrix.isPreview)
            // Reserved, so the buttons never move when the spinner comes and goes.
            DelayedProgress().opacity(busy ? 1 : 0)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func respondToInvitation(_ room: ChatRoom, accepting: Bool) {
        let session = matrix.notificationSessionID
        let navigation = navigationGeneration
        invitationResponseID = room.id
        Task {
            defer {
                if invitationResponseID == room.id {
                    invitationResponseID = nil
                    if matrix.notificationSessionID == session, navigationGeneration == navigation,
                        matrix.selectedRoomID == room.id, !matrix.rooms.contains(where: { $0.id == room.id }),
                        let first = matrix.rooms.first(where: {
                            $0.membership == "join" && !$0.isDirect
                                && (workspaceID == nil || $0.spaceIDs.contains(workspaceID!))
                        })
                    {
                        selectRoom(first.id)
                    }
                }
            }
            guard matrix.notificationSessionID == session else { return }
            do {
                if accepting {
                    let destination = try await matrix.acceptInvitation(room.id)
                    guard matrix.notificationSessionID == session, navigationGeneration == navigation,
                        matrix.selectedRoomID == room.id
                    else { return }
                    if destination.kind == .workspace {
                        workspaceID = destination.id
                        workspaceInitialized = true
                        preferredRoomID = nil
                    } else {
                        selectRoom(destination.id)
                    }
                } else {
                    try await matrix.declineInvitation(room.id)
                }
            } catch is CancellationError {} catch {
                if matrix.notificationSessionID == session, navigationGeneration == navigation,
                    matrix.selectedRoomID == room.id
                {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
    }
    private func presentCreation(_ kind: CreationKind) {
        inviteTargetRoomID = kind == .invite ? matrix.selectedRoomID : nil
        creation = kind
    }
    private var replyOwner: MessageReplyTarget.Owner {
        .init(userID: matrix.user?.id, sessionID: matrix.notificationSessionID)
    }
    private func scopedReply(roomID: String, threadID: String? = nil) -> MessageReplyTarget? {
        replyTarget.flatMap { $0.belongsTo(roomID: roomID, threadID: threadID) ? $0 : nil }
    }
    private func replyAllowsSend(roomID: String, threadID: String? = nil) -> Bool {
        if threadID == nil, let target = replyTarget, target.message.roomID == roomID,
            target.threadID != nil, target.threadID != threadRoot?.eventID
        {
            return false
        }
        return scopedReply(roomID: roomID, threadID: threadID) == nil || (!replyOpening && replyError == nil)
    }
    private func cancelReply() {
        replyTarget = nil
        replyOpening = false
        replyError = nil
    }
    private func replyBanner(_ target: MessageReplyTarget) -> some View {
        VStack(alignment: .leading, spacing: m.sp8) {
            HStack(alignment: .top, spacing: m.sp12) {
                Rectangle().fill(colors.accent).frame(width: m(3), height: m.control)
                VStack(alignment: .leading, spacing: m.sp4) {
                    Text("Replying to \(target.message.senderName)\(target.threadID == nil ? "" : " in thread")").font(
                        m.font(.subheadline, .semibold))
                    NativeMessageBody(
                        body: target.message.body, formattedBody: target.message.formattedBody,
                        showsSpoilerControl: false
                    ).lineLimit(1)
                }
                Spacer(minLength: 0)
                IconButton(symbol: "xmark", label: "Cancel reply", role: .subheadline) {
                    guard target.isCurrent(replyTarget, owner: replyOwner) else { return }
                    cancelReply()
                }
            }.overlay(alignment: .trailing) {
                DelayedProgress(
                    active: replyOpening, offline: matrix.connectionState == .offline, interval: .replyLoading
                ).padding(.trailing, m.iconButton + m.sp8)
            }
            if !replyOpening, let replyError {
                HStack(alignment: .firstTextBaseline, spacing: m.sp8) {
                    Text(replyError).foregroundStyle(colors.textSecondary)
                    Button("Retry") { prepareReply(target) }.buttonStyle(.textLink)
                }.font(m.font(.subheadline))
            }
        }.padding(.horizontal, m.sp16).padding(.vertical, m.sp8).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ComposerCard(colors: colors))
    }
    private func hasComposerAccessories(reply: MessageReplyTarget?, drafts: AttachmentDraftAddress?) -> Bool {
        if reply != nil { return true }
        guard let drafts else { return false }
        if !attachmentDrafts.ready { return true }
        if localReady && attachmentDrafts.needsReview(drafts) { return true }
        return localReady && attachmentDrafts.files[drafts, default: []].contains { $0.url == nil }
    }
    private func composerAccessories(reply: MessageReplyTarget?, drafts: AttachmentDraftAddress?) -> some View {
        VStack(alignment: .leading, spacing: m.sp8) {
            if let reply { replyBanner(reply) }
            if let drafts { attachmentDraftStatus(drafts) }
        }
    }
    private func startReply(_ message: ChatMessage, surface: MessageReplyTarget.Surface, session: UUID, timeline: UUID)
    {
        guard !matrix.isPreview, localReady, pendingRoomID == nil, route == .home,
            room?.id == message.roomID, room?.membership == "join",
            matrix.notificationSessionID == session, matrix.timelineSelectionID == timeline
        else { return }
        if case .thread(let rootID) = surface {
            guard threadRoot?.eventID == rootID, threadReadyID == rootID else { return }
        }
        guard let target = MessageReplyTarget(message: message, surface: surface, owner: replyOwner) else { return }
        cancelCurrentEdit()
        replyTarget = target
        prepareReply(target)
    }
    private func prepareReply(_ target: MessageReplyTarget) {
        guard target.isCurrent(replyTarget, owner: replyOwner), !matrix.isPreview,
            route == .home, room?.id == target.message.roomID, room?.membership == "join"
        else { return }
        replyError = nil
        if pendingRoomID == nil, matrix.isLiveTimelineReady(roomID: target.message.roomID),
            target.threadID == nil || (threadRoot?.eventID == target.threadID && threadReadyID == target.threadID)
        {
            replyOpening = false
            return
        }
        let generation = UUID()
        navigationGeneration = generation
        replyOpening = true
        Task { @MainActor in
            @MainActor func isCurrent() -> Bool {
                navigationGeneration == generation && target.isCurrent(replyTarget, owner: replyOwner) && route == .home
                    && room?.id == target.message.roomID && room?.membership == "join"
            }
            guard isCurrent() else { return }
            do {
                var root: ChatMessage?
                if let rootID = target.threadID {
                    root = try await ThreadRootResolver.resolve(
                        roomID: target.message.roomID, rootID: rootID,
                        candidates: matrix.messages + matrix.threadMessages + matrix.threadFeed.roots,
                        load: { try await matrix.messagePreview(roomID: $0, eventID: $1) },
                        validate: { guard isCurrent() else { throw CancellationError() } })
                    guard isCurrent() else { return }
                    guard let root, root.eventID == rootID, root.roomID == target.message.roomID, !root.isRedacted,
                        root.threadRootID == nil
                    else {
                        throw MatrixServiceError.request("The thread’s first message is gone. Your draft is kept.")
                    }
                }
                guard isCurrent() else { return }
                selectRoom(target.message.roomID, record: true, thread: root, restoringReply: target)
            } catch {
                guard isCurrent() else { return }
                replyOpening = false
                replyError = MatrixService.safeError(error)
            }
        }
    }

    private func selectRoom(_ id: String) { selectRoom(id, record: true) }

    /// Slack's DMs view: the list takes the sidebar column, beside the direct message read last, or the newest.
    private func openDirectMessages() {
        directMessagesColumn = true
        route = .home
        guard room?.isDirect != true else { return }
        guard let id = ChatRoom.directMessageToOpen(matrix.rooms, visited: history.visited)
        else { return }
        // Picked in the drawer, the list stays open there.
        let drawer = sidebarDrawer
        selectRoom(id)
        sidebarDrawer = drawer
    }
    private func selectRoom(
        _ id: String, record: Bool, eventID: String? = nil, thread: ChatMessage? = nil,
        threadRootHint: String? = nil, way: WayBack.Way = .other, openedWith: Int? = nil,
        keepPendingNotification: Bool = false, restoringReply: MessageReplyTarget? = nil
    ) {
        sidebarDrawer = false
        cancelThreadOpen()
        // From Activity, Later or Search, a jump into the conversation selected before is a visit of its own.
        readHold.select(
            id, eventID: eventID, opensThread: thread != nil,
            selectedRoomID: route == .home ? matrix.selectedRoomID : nil)
        if !keepPendingNotification, let target = PlatformIntegration.shared.pendingNotification {
            PlatformIntegration.shared.consumeNotification(target)
        }
        navigationNotice = nil
        let resumeAnchor =
            matrix.isPreview || restoringReply != nil
            ? nil
            : UnreadNavigation.resumeAnchor(
                for: matrix.rooms.first { $0.id == id }, selectedRoomID: matrix.selectedRoomID,
                explicitEventID: eventID, opensThread: thread != nil)
        let destinationEventID = eventID ?? resumeAnchor
        let previousRoomID = matrix.selectedRoomID
        if let current = previousRoomID, current != id, let open = threadRoot { leftThreads[current] = open }
        // Only a plain visit to another room: a jump to a message, an explicit thread, or clicking the current room
        // never replays an old `leftThreads` entry.
        let leftThread =
            previousRoomID != id && thread == nil && eventID == nil && restoringReply == nil ? leftThreads[id] : nil
        if leftThread != nil { leftThreads[id] = nil }
        let requiresRoomSelection = !matrix.isLiveTimelineReady(roomID: id) || pendingRoomID != nil
        // The cases below that open a new timeline.
        if destinationEventID != nil || thread == nil || requiresRoomSelection {
            Performance.start(.roomOpen)
            if !matrix.isPreview { Performance.start(.roomTimeline) }
        }
        let generation = UUID()
        let identity = composerIdentity
        navigationGeneration = generation
        if record { history.record(id) }
        pickedFrom = screen
        pendingRoomID = id
        if let target = matrix.rooms.first(where: { $0.id == id }) {
            if !target.isDirect { directMessagesColumn = false }
            if !target.isDirect, let current = workspaceID, !target.spaceIDs.contains(current) {
                workspaceID = WorkspaceRail.home(of: target, current: current, workspaces: matrix.workspaces)
                workspaceInitialized = true
            }
        } else {
            workspaceID = nil
            workspaceInitialized = true
        }
        route = .home
        if id != matrix.selectedRoomID { channelPanel = nil }
        matrix.setMessageActionThread(rootID: nil)
        let parkedCurrentThread = matrix.selectedRoomID != nil && matrix.selectedRoomID != id && threadRoot != nil
        if parkedCurrentThread { matrix.parkThread() } else { matrix.closeThread() }
        threadLoadError = nil
        cancelCurrentEdit()
        if restoringReply == nil { cancelReply() }
        unreadResumeEventID = resumeAnchor
        preferredRoomID = id
        UserDefaults.standard.set(id, forKey: "room.\(storageKey)")
        if matrix.isPreview {
            threadRoot = nil
            threadReadyID = nil
            openingThreadID = nil
            matrix.selectPreviewRoom(id)
            pendingRoomID = nil
            if let thread = thread ?? leftThread {
                threadRoot = thread
                matrix.openPreviewThread(thread)
                threadReadyID = thread.eventID
            }
        } else {
            let restoredThread = thread ?? leftThread
            // A conversation still open from earlier goes up with this click, together with any thread left open in
            // it, so the channel opens at its final width without a full-width flash or double row measurement.
            let shownRoom =
                restoringReply == nil && eventID == nil && matrix.showRecentRoom(id, containing: resumeAnchor)
            var shownThread = false
            if shownRoom {
                if eventID == nil { matrix.clearJump() }
                if let restoredThread {
                    if matrix.showRecentThread(restoredThread, openedWith: openedWith) {
                        threadRoot = restoredThread
                        threadReadyID = restoredThread.eventID
                        openingThreadID = nil
                        shownThread = true
                    } else if previousRoomID != id {
                        matrix.beginThreadOpening(restoredThread, openedWith: openedWith)
                        threadRoot = restoredThread
                        threadReadyID = nil
                        openingThreadID = restoredThread.eventID
                    } else {
                        threadRoot = nil
                        threadReadyID = nil
                        openingThreadID = nil
                    }
                } else {
                    threadRoot = nil
                    threadReadyID = nil
                    openingThreadID = nil
                }
                if destinationEventID == nil && restoringReply == nil && (restoredThread == nil || shownThread) {
                    pendingRoomID = nil
                }
            } else {
                threadRoot = nil
                threadReadyID = nil
                openingThreadID = nil
            }
            Task { @MainActor in
                guard navigationGeneration == generation, composerIdentity == identity else { return }
                if let restoringReply {
                    guard restoringReply.isCurrent(replyTarget, owner: replyOwner), route == .home, room?.id == id
                    else {
                        pendingRoomID = nil
                        return
                    }
                }
                var replyRoot: ChatMessage?
                if let resumeAnchor, eventID == nil {
                    if !shownRoom { await matrix.resumeRoom(id, at: resumeAnchor) }
                } else if let destinationEventID {
                    replyRoot = await matrix.jumpToMessage(
                        roomID: id, eventID: destinationEventID, threadRootHint: threadRootHint, way: way,
                        isAwaited: { navigationGeneration == generation },
                        opened: { if navigationGeneration == generation { pendingRoomID = nil } })
                } else if !shownRoom && (thread == nil || requiresRoomSelection) {
                    await matrix.selectRoom(id)
                }
                guard navigationGeneration == generation, composerIdentity == identity, matrix.selectedRoomID == id
                else { return }
                pendingRoomID = nil
                if let restoringReply {
                    guard restoringReply.isCurrent(replyTarget, owner: replyOwner), route == .home, room?.id == id
                    else { return }
                    guard matrix.isLiveTimelineReady(roomID: id) else {
                        replyOpening = false
                        replyError = "Couldn’t load recent messages. Try again."
                        return
                    }
                }
                // A jump to a thread reply opens its thread beside the conversation, as Slack does.
                if let targetThread = thread ?? replyRoot ?? leftThread {
                    if !(shownThread && threadReadyID == targetThread.eventID) {
                        await loadThread(
                            targetThread, generation: generation, identity: identity, restoringReply: restoringReply,
                            openedWith: openedWith)
                    }
                } else if let restoringReply, restoringReply.isCurrent(replyTarget, owner: replyOwner) {
                    replyOpening = false
                    replyError = nil
                }
            }
        }
    }
    /// A live conversation scrolls to its newest message itself; what was still opening in it is dropped.
    private func jumpToLatest(_ id: String) {
        guard matrix.focusedEventID == nil else { return selectRoom(id) }
        if matrix.leaveJump() { pendingRoomID = nil }
    }
    /// A thread in the conversation on screen opens beside it, which stays as it is; one elsewhere opens with its
    /// conversation.
    private func openThread(_ root: ChatMessage, room id: String, openedWith: Int?) {
        guard id == matrix.selectedRoomID, pendingRoomID == nil, route == .home,
            matrix.isPreview || matrix.isLiveTimelineReady(roomID: id)
        else { return selectRoom(id, record: true, thread: root, openedWith: openedWith) }
        let generation = UUID()
        navigationGeneration = generation
        leftThreads[id] = nil
        matrix.setMessageActionThread(rootID: nil)
        threadReadyID = nil
        threadLoadError = nil
        if matrix.isPreview {
            threadRoot = root
            matrix.openPreviewThread(root)
            threadReadyID = root.eventID
            return
        }
        let identity = composerIdentity
        Task { @MainActor in
            await loadThread(
                root, generation: generation, identity: identity, restoringReply: nil, openedWith: openedWith)
        }
    }
    private func loadThread(
        _ thread: ChatMessage, generation: UUID, identity: ComposerIdentity, restoringReply: MessageReplyTarget?,
        openedWith: Int?, autoRetried: Bool = false
    ) async {
        let id = thread.roomID
        let startedReconnect = matrix.reconnectCount
        let startedOffline = matrix.connectionState != .running
        threadRoot = thread
        openingThreadID = thread.eventID
        do {
            try await matrix.loadThread(thread, openedWith: openedWith)
            guard navigationGeneration == generation, composerIdentity == identity,
                matrix.selectedRoomID == id, threadRoot?.eventID == thread.eventID
            else { return }
            threadReadyID = thread.eventID
            openingThreadID = nil
            Performance.finishOnScreen(.threadOpen, ["messages": matrix.threadMessages.count])
            if let restoringReply, restoringReply.isCurrent(replyTarget, owner: replyOwner) {
                replyOpening = false
                replyError = nil
            }
        } catch {
            guard navigationGeneration == generation, composerIdentity == identity, matrix.selectedRoomID == id
            else { return }
            if !autoRetried, matrix.connectionState == .running,
                startedOffline || matrix.reconnectCount != startedReconnect
            {
                await loadThread(
                    thread, generation: generation, identity: identity, restoringReply: restoringReply,
                    openedWith: openedWith, autoRetried: true)
                return
            }
            openingThreadID = nil
            if let restoringReply, restoringReply.isCurrent(replyTarget, owner: replyOwner) {
                replyOpening = false
                replyError = MatrixService.safeError(error)
            } else {
                threadLoadError = MatrixService.safeError(error)
            }
        }
    }
    private func navigateHistory(_ step: Int) {
        guard let target = history.step(step) else { return }
        selectRoom(target, record: false)
    }
    /// Opens a message's thread from a place that showed no reply count.
    private var openThreadAction: (ChatMessage) -> Void { threadAction { _ in nil } }
    /// Opens a thread from its replies link or a Threads item, with the count it showed.
    private var openRepliesAction: (ChatMessage) -> Void { threadAction(\.replyCount) }
    private func threadAction(_ openedWith: @escaping (ChatMessage) -> Int?) -> (ChatMessage) -> Void {
        let owner = composerIdentity
        let selection = matrix.timelineSelectionID
        let navigation = navigationGeneration
        let workspace = workspaceID
        let sourceRoute = route
        return { message in
            guard owner == composerIdentity, selection == matrix.timelineSelectionID,
                navigation == navigationGeneration,
                workspace == workspaceID, sourceRoute == route
            else { return }
            openThread(message, openedWith: openedWith(message))
        }
    }
    private func openThread(_ message: ChatMessage, openedWith: Int? = nil, autoRetried: Bool = false) {
        guard pendingRoomID == nil, localReady,
            matrix.rooms.contains(where: { $0.id == message.roomID && $0.membership == "join" })
        else { return }
        let startedReconnect = matrix.reconnectCount
        let startedOffline = matrix.connectionState != .running
        let rootID = message.threadRootID ?? message.eventID
        let candidates = [message] + matrix.messages + matrix.threadMessages + matrix.threadFeed.roots
        if matrix.isPreview {
            guard let root = candidates.first(where: { $0.eventID == rootID && $0.roomID == message.roomID }) else {
                return
            }
            openThread(root, room: root.roomID, openedWith: openedWith)
            return
        }
        Performance.start(.threadOpen)
        cancelThreadOpen()
        cancelReply()
        if let root = ThreadRootResolver.cached(roomID: message.roomID, rootID: rootID, candidates: candidates) {
            openThread(root, room: root.roomID, openedWith: openedWith)
            return
        }
        navigationGeneration = UUID()
        let request = ThreadOpenRequest(
            message: message, owner: composerIdentity,
            selection: matrix.timelineSelectionID, navigation: navigationGeneration,
            workspace: workspaceID, sourceRoute: route,
            selectedRoomID: matrix.selectedRoomID, openedWith: openedWith)
        pendingThreadOpen = request
        threadOpenTask = Task { @MainActor in
            do {
                let root = try await ThreadRootResolver.resolve(
                    roomID: message.roomID, rootID: rootID, candidates: candidates,
                    load: { try await matrix.messagePreview(roomID: $0, eventID: $1) },
                    validate: { guard isCurrentThreadOpen(request) else { throw CancellationError() } })
                guard isCurrentThreadOpen(request) else { return }
                threadOpenTask = nil
                pendingThreadOpen = nil
                threadOpenError = nil
                openThread(root, room: root.roomID, openedWith: openedWith)
            } catch is CancellationError {
                if pendingThreadOpen?.id == request.id { cancelThreadOpen() }
            } catch {
                guard isCurrentThreadOpen(request) else {
                    if pendingThreadOpen?.id == request.id { cancelThreadOpen() }
                    return
                }
                if !autoRetried, matrix.connectionState == .running,
                    startedOffline || matrix.reconnectCount != startedReconnect
                {
                    openThread(message, openedWith: openedWith, autoRetried: true)
                    return
                }
                threadOpenTask = nil
                threadOpenError =
                    (error as? ThreadRootResolver.Failure)?.localizedDescription ?? MatrixService.safeError(error)
            }
        }
    }
    private func isCurrentThreadOpen(_ request: ThreadOpenRequest) -> Bool {
        pendingThreadOpen?.id == request.id && request.owner == composerIdentity && !matrix.isPreview
            && request.selection == matrix.timelineSelectionID && request.navigation == navigationGeneration
            && request.workspace == workspaceID
            && route == request.sourceRoute && pendingRoomID == nil && localReady
            && matrix.selectedRoomID == request.selectedRoomID
            && matrix.rooms.contains(where: { $0.id == request.message.roomID && $0.membership == "join" })
    }
    private func cancelThreadOpen() {
        threadOpenTask?.cancel()
        threadOpenTask = nil
        pendingThreadOpen = nil
        threadOpenError = nil
    }
    private func cancelStaleThreadOpen() {
        if let request = pendingThreadOpen, !isCurrentThreadOpen(request) { cancelThreadOpen() }
    }
    private func openPendingNotification() {
        let canNavigate =
            editTarget == nil && !bootstrapping && !hasModal && !hasNativeModal
            && !matrix.verification.isPresented
        if canNavigate, !switchingAccount, let url = platform.takeMatrixLink() {
            enqueueMatrixLink(url, fromOS: true)
            return
        }
        if resumeMatrixLink() { return }
        guard canNavigate, let target = platform.pendingNotification, !matrix.isPreview else { return }
        if matrix.user?.id != target.accountID {
            if let other = accounts?.services.first(where: { $0.user?.id == target.accountID }) {
                switchAccount(to: other)
            }
            return
        }
        guard let destination = matrix.rooms.first(where: { $0.id == target.roomID }) else { return }
        platform.consumeNotification(target)
        selectRoom(target.roomID, record: true, eventID: destination.membership == "join" ? target.eventID : nil)
    }
    private func handleOpenURL(_ url: URL) -> OpenURLAction.Result {
        // A mention opens its person's profile, as a click on a sender's name does.
        if case .user(let userID)? = (try? MatrixLinkService.parse(url))?.id {
            openProfile(userID, fallback: nil)
            return .handled
        }
        if MatrixLinkService.isMatrixCandidate(url) {
            enqueueMatrixLink(url)
            return .handled
        }
        do {
            try platform.openExternal(url)
            return .handled
        } catch {
            matrix.errorMessage = error.localizedDescription
            return .discarded
        }
    }
    private func presentPublicDirectory() {
        guard !hasModal, !hasNativeModal, !matrix.verification.isPresented else { return }
        cancelMatrixLink()
        route = .channels
    }
    /// A channel picked in Browse channels opens like a link to it: straight in when joined, else its join review.
    private func openBrowsedChannel(_ resolution: MatrixLinkResolution) {
        guard let accountID = matrix.user?.id, resolution.accountID == accountID,
            resolution.sessionID == matrix.notificationSessionID, route == .channels
        else { return }
        cancelMatrixLink()
        pendingMatrixLink = PendingMatrixLink(
            source: .resolved(resolution), accountID: accountID, session: matrix.notificationSessionID,
            navigation: navigationGeneration, route: route, workspaceID: workspaceID)
        _ = resumeMatrixLink()
    }
    private func enqueueMatrixLink(_ url: URL, fromOS: Bool = false) {
        guard let accountID = matrix.user?.id, !matrix.isPreview else {
            matrix.errorMessage = "Sign in to open this link."
            return
        }
        cancelMatrixLink()
        pendingMatrixLink = PendingMatrixLink(
            source: .url(url), accountID: accountID, session: matrix.notificationSessionID,
            navigation: navigationGeneration, route: route, workspaceID: workspaceID, fromOS: fromOS)
        _ = resumeMatrixLink()
    }
    private func cancelMatrixLink() {
        matrixLinkTask?.cancel()
        matrixLinkTask = nil
        pendingMatrixLink = nil
    }
    private func isCurrentMatrixLink(_ request: PendingMatrixLink) -> Bool {
        pendingMatrixLink?.id == request.id && matrix.user?.id == request.accountID
            && matrix.notificationSessionID == request.session && navigationGeneration == request.navigation
            && route == request.route && workspaceID == request.workspaceID && !matrix.isPreview
    }
    @discardableResult private func resumeMatrixLink() -> Bool {
        guard let request = pendingMatrixLink else { return false }
        guard isCurrentMatrixLink(request) else {
            cancelMatrixLink()
            return false
        }
        guard !bootstrapping, !hasModal, !hasNativeModal, !matrix.verification.isPresented else { return true }
        guard matrixLinkTask == nil else { return true }
        matrixLinkTask = Task { @MainActor in
            defer {
                if pendingMatrixLink?.id == request.id { matrixLinkTask = nil }
            }
            do {
                let resolution: MatrixLinkResolution
                switch request.source {
                case .url(let url):
                    guard let resolved = try await matrix.resolveMatrixLink(url) else {
                        throw MatrixServiceError.request("This link isn’t supported.")
                    }
                    resolution = resolved
                case .resolved(let resolved): resolution = resolved
                }
                guard !Task.isCancelled, isCurrentMatrixLink(request), resolution.sessionID == request.session,
                    resolution.accountID == request.accountID
                else { return }
                guard !hasModal, !hasNativeModal, !matrix.verification.isPresented else { return }
                pendingMatrixLink = nil
                matrixLinkTask = nil
                switch resolution.destination {
                case .profile(let userID): openProfile(userID, fallback: nil)
                case .conversation(let roomID, let eventID): selectRoom(roomID, record: true, eventID: eventID)
                case .workspace(let spaceID): openMatrixWorkspace(spaceID)
                case .join(let join): matrixJoin = MatrixJoinSelection(request: join, navigation: request.navigation)
                }
            } catch is CancellationError {
                if pendingMatrixLink?.id == request.id {
                    pendingMatrixLink = nil
                    matrixLinkTask = nil
                }
            } catch {
                guard isCurrentMatrixLink(request), !Task.isCancelled else { return }
                pendingMatrixLink = nil
                matrixLinkTask = nil
                matrix.errorMessage = MatrixService.safeError(error)
            }
        }
        return true
    }
    private func openMatrixWorkspace(_ spaceID: String) {
        navigationGeneration = UUID()
        workspaceID = spaceID
        workspaceInitialized = true
        preferredRoomID = nil
        pendingRoomID = nil
        route = .home
        matrix.setMessageActionThread(rootID: nil)
        matrix.closeThread()
        threadRoot = nil
        if let first = matrix.rooms.first(where: {
            !$0.isSpace && !$0.isDirect && $0.membership == "join" && $0.spaceIDs.contains(spaceID)
        }) {
            selectRoom(first.id)
        }
    }
    private func finishMatrixJoin(_ destination: MatrixRoomJoinDestination, selection: MatrixJoinSelection) {
        guard matrix.notificationSessionID == selection.request.sessionID,
            matrix.user?.id == selection.request.accountID
        else { return }
        // Joined, but not yet known as a channel or workspace: keep the success state.
        guard let isSpace = destination.isSpace else { return }
        matrixJoin = nil
        guard navigationGeneration == selection.navigation else {
            navigationNotice = destination.warning ?? "Joined. Find it in your sidebar."
            return
        }
        if isSpace {
            openMatrixWorkspace(destination.roomID)
        } else {
            selectRoom(destination.roomID, record: true, eventID: destination.eventID)
        }
        navigationNotice = destination.warning
    }
    private func openMention(_ id: String) async {
        let navigation = navigationGeneration
        let session = matrix.notificationSessionID
        let source = route
        let workspace = workspaceID
        let item = await matrix.unreadMention(in: id)
        guard !Task.isCancelled, route == source, workspaceID == workspace, navigation == navigationGeneration,
            session == matrix.notificationSessionID,
            matrix.rooms.contains(where: { $0.id == id && $0.membership == "join" && $0.mentions > 0 })
        else { return }
        if let item {
            openActivity(item)
        } else {
            navigationNotice = "Couldn’t find that mention."
        }
    }
    private func openActivity(_ item: ActivityItem) {
        if item.kind == .invite {
            if matrix.workspaces.contains(where: { $0.id == item.roomID }) {
                workspaceID = item.roomID
                workspaceInitialized = true
                route = .home
            } else {
                selectRoom(item.roomID)
            }
            return
        }
        if let eventID = item.eventID {
            selectRoom(item.roomID, record: true, eventID: eventID, threadRootHint: item.threadRootID)
        } else {
            selectRoom(item.roomID)
        }
    }
    private func markAllRead(inWorkspace spaceID: String?) {
        guard !matrix.isPreview else { return }
        let scope = ActivityBadge.scoped(rooms: matrix.rooms, items: matrix.activity.items, workspaceID: spaceID)
        let roomsToRead = scope.rooms.filter { $0.membership == "join" && UnreadBadge($0) != .none }
        let readRoomIDs = Set(roomsToRead.map(\.id))
        for room in roomsToRead { markReadState(room, unread: false) }
        // Rooms written above mark their own items seen on success; mark non-thread local items for already-read rooms
        // immediately and send threaded receipts for unread threads in already-read rooms.
        let localNonThreadIDs = Set(
            scope.items.filter { $0.kind != .invite && $0.threadRootID == nil && !readRoomIDs.contains($0.roomID) }
                .map(\.id))
        if !localNonThreadIDs.isEmpty { matrix.activity.markSeen { localNonThreadIDs.contains($0.id) } }
        Task { await matrix.markAllThreadsRead(inWorkspace: spaceID, excludingRooms: readRoomIDs) }
    }
    private func updateActionThreadVisibility() {
        matrix.setMessageActionThread(rootID: threadRoot?.eventID == threadReadyID ? threadReadyID : nil)
    }
    private func startForward(_ target: MessageActionTarget) {
        guard !hasModal, !hasNativeModal, !matrix.verification.isPresented,
            !matrix.isPreview, localReady, pendingRoomID == nil, route == .home,
            room?.id == target.message.roomID, room?.membership == "join",
            matrix.isCurrentMessageAction(target)
        else { return }
        forwarding = ForwardSelection(target: target, navigation: navigationGeneration, workspaceID: workspaceID)
    }
    private func cancelStaleForward() {
        guard let selection = forwarding else { return }
        guard selection.navigation == navigationGeneration, selection.workspaceID == workspaceID,
            route == .home, pendingRoomID == nil,
            room?.id == selection.target.message.roomID, room?.membership == "join",
            matrix.isCurrentMessageAction(selection.target)
        else {
            forwarding = nil
            return
        }
    }
    private func startCaption(_ target: MessageActionTarget) {
        guard !hasModal, !hasNativeModal, !matrix.verification.isPresented,
            !matrix.isPreview, localReady, pendingRoomID == nil, route == .home,
            room?.id == target.message.roomID, room?.membership == "join",
            matrix.isCurrentMessageAction(target)
        else { return }
        mediaCaption = CaptionSelection(target: target, navigation: navigationGeneration, workspaceID: workspaceID)
    }
    private func cancelStaleCaption() {
        guard let selection = mediaCaption else { return }
        guard selection.navigation == navigationGeneration, selection.workspaceID == workspaceID,
            route == .home, pendingRoomID == nil,
            room?.id == selection.target.message.roomID, room?.membership == "join",
            matrix.isCurrentMessageAction(selection.target)
        else {
            mediaCaption = nil
            return
        }
    }
    private func startEdit(_ action: MessageActionTarget) {
        let message = action.message
        guard !matrix.isPreview, localReady, pendingRoomID == nil, route == .home,
            room?.id == message.roomID, room?.membership == "join", matrix.isCurrentMessageAction(action),
            let target = MessageEditTarget(message: message, surface: action.surface, context: editContext)
        else { return }
        editTarget = target
        editActionTarget = action
        editText = ComposerFormat.draft(body: message.body, html: message.formattedBody)
        cancelReply()
    }
    private func cancelCurrentEdit() {
        editTarget = nil
        editActionTarget = nil
        editText = ""
    }
    private func isCurrentEdit(_ target: MessageEditTarget, context: ComposerContext) -> Bool {
        guard let action = editActionTarget, action.message.eventID == target.message.eventID,
            action.surface == target.surface,
            matrix.isCurrentMessageAction(action)
        else { return false }
        return isCurrentComposer(context) && pendingRoomID == nil && route == .home
            && room?.id == target.message.roomID && room?.membership == "join"
            && target.isCurrent(editTarget, in: editContext)
    }
    private func editBinding(_ target: MessageEditTarget, context: ComposerContext) -> Binding<String> {
        Binding(
            get: { isCurrentEdit(target, context: context) ? editText : "" },
            set: { value in
                guard isCurrentEdit(target, context: context) else { return }
                target.write(value, current: editTarget, context: editContext, text: &editText)
            })
    }
    private func editComposer(
        _ target: MessageEditTarget, room: ChatRoom, isThread: Bool = false, topOverlay: AnyView? = nil
    ) -> some View {
        let context = composerContext
        return BindingScope({ editBinding(target, context: context) }) { text in
            MessageComposer(
                text: text, placeholder: "Edit message", members: matrix.members,
                recentSenders: { [matrix] in
                    (isThread ? matrix.threadMessages : matrix.messages).reversed().filter { !$0.isSystem }
                        .map(\.senderID)
                },
                canMentionRoom: matrix.canMentionRoom, isEditing: true,
                onTyping: { _ in },
                onCancelEdit: {
                    guard isCurrentEdit(target, context: context) else { return }
                    if target.finish(current: &editTarget, context: editContext, text: &editText) {
                        editActionTarget = nil
                    }
                },
                onSendText: { body, card in
                    guard isCurrentEdit(target, context: context), let action = editActionTarget else {
                        throw CancellationError()
                    }
                    try await matrix.editMessage(action, body: body, card: card)
                },
                sendingState: sendingBinding("edit:\(target.id)"),
                linkCards: { linkCards(room, editing: target.message) }, matrix: matrix,
                onError: { error in
                    guard isCurrentEdit(target, context: context) else { return }
                    matrix.errorMessage = error
                }, allowsSend: !matrix.sessionExpired && isCurrentEdit(target, context: context), isThread: isThread,
                topOverlay: topOverlay
            )
        }
        .id("edit-\(composerGeneration)-\(target.id)").disabled(!isCurrentEdit(target, context: context))
    }
    private func attachmentBinding(_ address: AttachmentDraftAddress) -> Binding<[URL]> {
        let context = composerContext
        return Binding(
            get: { isCurrentComposer(context) ? attachmentDrafts.queues[address] ?? [] : [] },
            set: { value in
                guard isCurrentComposer(context) else { return }
                attachmentDrafts.set(value, at: address)
            })
    }
    private func sendingBinding(_ key: String) -> Binding<Bool> {
        let context = composerContext
        return Binding(
            get: { isCurrentComposer(context) ? sendingComposers[key] ?? false : false },
            set: { value in
                guard isCurrentComposer(context) else { return }
                sendingComposers[key] = value
            })
    }
    private func draftBinding(_ id: String) -> Binding<String> {
        let context = composerContext
        let target = ComposerDraftTarget(roomID: id, editing: nil)
        return Binding(
            get: {
                guard isCurrentComposer(context) else { return "" }
                return target.read(draft: drafts.conversations[id], editText: editText, editing: nil)
            },
            set: { value in
                guard isCurrentComposer(context) else { return }
                if target.write(value, editing: nil, draft: &drafts.conversations[id], editText: &editText) {
                    saveLocalData()
                }
            })
    }
    private func threadDraftBinding(_ rootID: String, roomID: String) -> Binding<String> {
        let context = composerContext
        let key = ThreadDraftAddress(roomID: roomID, rootID: rootID).id
        let target = ComposerDraftTarget(roomID: roomID, threadRootID: rootID, editing: nil)
        return Binding(
            get: {
                guard isCurrentComposer(context) else { return "" }
                return target.read(draft: drafts.threads[key], editText: editText, editing: nil)
            },
            set: { value in
                guard isCurrentComposer(context) else { return }
                if target.write(value, editing: nil, draft: &drafts.threads[key], editText: &editText) {
                    saveLocalData()
                }
            })
    }
    private func linkCards(_ room: ChatRoom, editing message: ChatMessage? = nil) -> LinkCardDraft {
        LinkCardDraft(
            asks: matrix.rooms.first { $0.id == room.id }?.isEncrypted ?? room.isEncrypted, editing: message
        ) { [matrix] link, asked in
            await matrix.linkCard(for: link, roomID: room.id, asked: asked)
        }
    }
    private func hasQueuedFiles(roomID: String, threadID: String?) -> Bool {
        attachmentDrafts.queues[AttachmentDraftAddress(roomID: roomID, threadRootID: threadID)]?.isEmpty == false
    }
    /// What "Also send to #channel" shows, and so what a reply sent from that thread does.
    private func copiesToChannel(roomID: String, threadID: String?) -> Bool {
        ChannelCopy.isChecked(
            checkedRootID: channelCopyRootID, threadID: threadID,
            hasFiles: hasQueuedFiles(roomID: roomID, threadID: threadID))
    }
    private func sendText(
        _ body: String, card: () async -> LinkCard?, room: ChatRoom, threadID: String? = nil, context: ComposerContext,
        reply: MessageReplyTarget?
    ) async throws {
        try assertComposerContext(context)
        guard !matrix.isPreview else { throw MatrixServiceError.preview }
        try assertComposerDestination(room: room, threadID: threadID)
        guard attachmentDrafts.canSend(AttachmentDraftAddress(roomID: room.id, threadRootID: threadID)) else {
            throw MatrixServiceError.request("Check your attachments, then send.")
        }
        guard replyAllowsSend(roomID: room.id, threadID: threadID),
            MessageReplyTarget.authorizes(
                reply, current: replyTarget, owner: replyOwner, roomID: room.id, threadID: threadID),
            reply == nil
                || (route == .home && room.id == self.room?.id
                    && matrix.isLiveTimelineReady(roomID: room.id) && !replyOpening && replyError == nil
                    && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        else {
            throw MatrixServiceError.request("The reply changed. Check it and send again.")
        }
        let alsoToChannel = copiesToChannel(roomID: room.id, threadID: threadID)
        try await matrix.sendMessage(
            body, card: card, threadRootID: threadID, replyToID: reply?.message.eventID, roomID: room.id,
            alsoToChannel: alsoToChannel)
        // Slack unchecks "Also send to #channel" once a reply goes.
        if threadID != nil, isCurrentComposer(context), channelCopyRootID == threadID { channelCopyRootID = nil }
        if isCurrentComposer(context), let reply { reply.finish(current: &replyTarget, owner: replyOwner) }
    }
    private func sendFile(
        _ file: URL, room: ChatRoom, threadID: String? = nil, context: ComposerContext, caption: String? = nil,
        reply: MessageReplyTarget? = nil
    ) async throws {
        try assertComposerContext(context)
        try assertComposerDestination(room: room, threadID: threadID)
        func assertReplyStillValid() throws {
            guard reply != nil else { return }
            guard replyAllowsSend(roomID: room.id, threadID: threadID),
                MessageReplyTarget.authorizes(
                    reply, current: replyTarget, owner: replyOwner, roomID: room.id, threadID: threadID),
                route == .home && room.id == self.room?.id
                    && matrix.isLiveTimelineReady(roomID: room.id) && !replyOpening && replyError == nil
            else {
                throw MatrixServiceError.request("The reply changed. Check it and send again.")
            }
        }
        try assertReplyStillValid()
        let address = AttachmentDraftAddress(roomID: room.id, threadRootID: threadID)
        try await attachmentDrafts.prepareSend(file, at: address)
        do {
            try assertComposerContext(context)
            try assertComposerDestination(room: room, threadID: threadID)
            try assertReplyStillValid()
            try await matrix.uploadFile(
                file, threadRootID: threadID, roomID: room.id, captionDraft: caption,
                replyToID: reply?.message.eventID)
        } catch let delivery as AttachmentDeliveryError {
            if isCurrentComposer(context) { await attachmentDrafts.didFail(file, at: address) }
            throw delivery.underlying
        } catch {
            if isCurrentComposer(context) { await attachmentDrafts.didCancel(file, at: address) }
            throw error
        }
        if isCurrentComposer(context) {
            await attachmentDrafts.didSend(file, at: address)
            if let reply { reply.finish(current: &replyTarget, owner: replyOwner) }
        }
    }
    private func isCurrentComposer(_ context: ComposerContext) -> Bool {
        localReady && context.generation == composerGeneration && context.identity == composerIdentity
            && composerStateIdentity == context.identity
    }
    private func assertComposerContext(_ context: ComposerContext) throws {
        guard isCurrentComposer(context) else {
            throw MatrixServiceError.request("You signed in again. Reopen the conversation to send.")
        }
    }
    private func assertComposerDestination(room: ChatRoom, threadID: String?) throws {
        guard matrix.selectedRoomID == room.id, pendingRoomID == nil else {
            throw MatrixServiceError.request("Open this conversation to send.")
        }
        if let threadID {
            guard threadReadyID == threadID, threadRoot?.eventID == threadID, threadRoot?.roomID == room.id else {
                throw MatrixServiceError.request("Open the thread to reply.")
            }
        }
    }
    private func canPin(_ room: ChatRoom) -> Bool {
        !matrix.pinnedMessages.isUpdating && !matrix.isPreview
            && (room.canPinMessages ?? (pinPermissionRoomID == room.id && pinPermission))
    }
    private func loadPinPermission(_ room: ChatRoom) async {
        pinPermissionRoomID = nil
        pinPermission = false
        guard !matrix.isPreview, room.membership == "join", room.canPinMessages == nil else { return }
        let identity = composerIdentity
        do {
            let allowed = try await matrix.pinnedMessages.permissionToPin(roomID: room.id)
            guard !Task.isCancelled, composerIdentity == identity, matrix.selectedRoomID == room.id else { return }
            pinPermissionRoomID = room.id
            pinPermission = allowed
        } catch {
            // Pin actions stay unavailable until the SDK can confirm permission.
        }
    }
    private func togglePin(_ message: ChatMessage) {
        let identity = composerIdentity
        let generation = composerGeneration
        let pinned = matrix.rooms.first { $0.id == message.roomID }?.pinnedEventIDs.contains(message.eventID) == true
        Task {
            guard composerIdentity == identity, composerGeneration == generation, !matrix.isPreview else { return }
            do {
                if pinned {
                    _ = try await matrix.pinnedMessages.unpin(eventID: message.eventID, roomID: message.roomID)
                } else {
                    _ = try await matrix.pinnedMessages.pin(eventID: message.eventID, roomID: message.roomID)
                }
            } catch is CancellationError {} catch {
                if composerIdentity == identity, composerGeneration == generation {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
    }
    /// Slack's profile in the side pane, starting from the name and photo the room already knows.
    private func openProfile(_ userID: String, fallback: ChatUser?) {
        guard matrix.user != nil else { return }
        profilePane = ProfileSelection(id: userID, fallback: fallback ?? matrix.members.first { $0.id == userID })
    }
    private func toggleSave(_ message: ChatMessage) {
        guard localReady else { return }
        guard matrix.isPreview || message.eventID.hasPrefix("$") else {
            matrix.errorMessage = "Wait for the message to send, then save it."
            return
        }
        let save = !savedIDs.contains(SavedMessageReference(roomID: message.roomID, eventID: message.eventID).id)
        matrix.savedMessages.set(roomID: message.roomID, eventID: message.eventID, saved: save)
        toasts.show(save ? "Message saved for later" : "Removed from Later")
    }
    private func run(_ action: @escaping () async throws -> Void) {
        let session = matrix.notificationSessionID
        Task {
            guard matrix.notificationSessionID == session else { return }
            do { try await action() } catch is CancellationError {} catch {
                if matrix.notificationSessionID == session { matrix.errorMessage = MatrixService.safeError(error) }
            }
        }
    }
    private func roomsChanged(_ rooms: [ChatRoom]) {
        settleWorkspace()
        cancelStaleThreadOpen()
        cancelStaleForward()
        cancelStaleCaption()
        if let target = editTarget, room?.id != target.message.roomID || room?.membership != "join" {
            cancelCurrentEdit()
        }
        if let target = replyTarget, room?.id != target.message.roomID || room?.membership != "join" {
            cancelReply()
        }
        openPendingNotification()
        if route == .home && !hasPendingMatrixNavigation && pendingRoomID == nil && invitationResponseID == nil
            && room == nil
        {
            let preferred = rooms.first {
                $0.id == preferredRoomID && ($0.isDirect || workspaceID == nil || $0.spaceIDs.contains(workspaceID!))
            }
            if let first = preferred
                ?? rooms.first(where: { !$0.isDirect && (workspaceID == nil || $0.spaceIDs.contains(workspaceID!)) })
            {
                selectRoom(first.id, record: true, keepPendingNotification: true)
            }
        }
    }
    /// Opens the remembered workspace, or the busiest one on first launch, once rooms are known, and moves off
    /// a workspace that is gone.
    private func settleWorkspace() {
        guard matrix.roomsLoaded, !hasPendingMatrixNavigation else { return }
        let remembered =
            workspaceInitialized
            ? workspaceID ?? WorkspaceRail.allToken : UserDefaults.standard.string(forKey: "workspace.\(storageKey)")
        let showing = matrix.rooms.first { $0.id == (pendingRoomID ?? matrix.selectedRoomID) }
        let next = WorkspaceRail.choose(
            remembered: remembered, showing: showing, workspaces: matrix.workspaces, rooms: matrix.rooms)
        if next != workspaceID { workspaceID = next }
        workspaceInitialized = true
    }
    private var hasPendingMatrixNavigation: Bool { pendingMatrixLink != nil || platform.incomingMatrixLink != nil }
    private var storageKey: String { matrix.isPreview ? "preview" : matrix.user?.id ?? "signed-out" }
    private var localState: ProtectedLocalState {
        ProtectedLocalState(
            drafts: drafts.conversations, threadDrafts: drafts.threads, saved: matrix.savedMessages.list.saved,
            recentSearches: recentSearches, savedRemovals: matrix.savedMessages.list.removed)
    }
    private func loadLocalData(retry: Bool = false) {
        if composerStateIdentity != composerIdentity { clearComposerState() }
        preferredRoomID = UserDefaults.standard.string(forKey: "room.\(storageKey)")
        settleWorkspace()
        let identity = composerIdentity
        guard retry || localLoadIdentity != identity else { return }
        localLoadIdentity = identity
        localError = nil
        guard let accountID = identity.userID, !identity.isPreview else {
            localReady = true
            let previous = localTransitionTask
            localTransitionTask = Task {
                await previous?.value
                guard composerIdentity == identity else { return }
                await attachmentDrafts.open(accountID: nil)
            }
            return
        }
        localReady = false
        let generation = UUID()
        localGeneration = generation
        let previous = localTransitionTask
        localTransitionTask = Task { @MainActor in
            await previous?.value
            guard localGeneration == generation, composerIdentity == identity else { return }
            do {
                let access = try await localStore.open(accountID: accountID)
                guard localGeneration == generation, composerIdentity == identity else { return }
                localAccess = access
                localRevision = 0
                drafts.conversations = access.state.drafts
                drafts.threads = access.state.threadDrafts
                matrix.savedMessages.merge(
                    SavedMessages(saved: access.state.saved, removed: access.state.savedRemovals ?? []),
                    accountID: accountID)
                recentSearches = access.state.recentSearches ?? []
                localReady = true
                localError = nil
                await attachmentDrafts.open(accountID: accountID)
            } catch {
                guard localGeneration == generation, composerIdentity == identity else { return }
                localError = "Couldn’t open your drafts. " + MatrixService.safeError(error)
            }
        }
    }
    /// Capture account, revision and contents before starting asynchronous work.
    private func capturedLocalSave() -> (() async throws -> Void)? {
        guard let access = localAccess, localReady else { return nil }
        localRevision += 1
        let state = localState
        let revision = localRevision
        return { try await localStore.save(state, access: access, revision: revision) }
    }
    private func saveLocalData() {
        guard let save = capturedLocalSave(), let generation = localAccess?.generation else { return }
        let revision = localRevision
        localSaveTask?.cancel()
        localSaveTask = Task { @MainActor in
            do {
                // Coalesce typing bursts; quitting and switching always commit a final snapshot.
                try await Task.sleep(for: .milliseconds(150))
                try Task.checkCancellation()
                try await save()
                if localAccess?.generation == generation, localRevision == revision { localError = nil }
            } catch is CancellationError {} catch {
                if localAccess?.generation == generation, localRevision == revision {
                    localError = "Couldn’t save your drafts. " + MatrixService.safeError(error)
                }
            }
        }
    }
    private var logoutOwner: LogoutOwner {
        LogoutOwner(sessionID: matrix.notificationSessionID, userID: matrix.user?.id, isPreview: matrix.isPreview)
    }
    private var expiredWarning: SignOutWarning? {
        guard matrix.sessionExpired else { return nil }
        if let agent = accounts?.agent(for: matrix) { return .agentSession(agent) }
        return SignOutWarning.forExpiredSession(
            queuedCount: matrix.queuedSendCount, hasFailedSends: !matrix.failedSendRoomIDs.isEmpty,
            isSoftLogout: matrix.sessionExpiredIsSoftLogout)
    }
    /// Signing out asks first. The sample workspace has nothing to lose, so leaving it goes straight to sign-in.
    private func signOut() {
        if matrix.isPreview {
            leavePreview()
        } else if matrix.sessionExpired {
            if expiredWarning != nil {
                logoutConfirmation = true
            } else {
                beginLogout()
            }
        } else {
            logoutConfirmation = true
        }
    }
    private func leavePreview() {
        matrix.exitPreview()
        resetUI()
    }
    private func beginLogout() {
        signingInAgain = matrix.sessionExpired
        // Signing out clears the user the agent is known by.
        expiredAgent = accounts?.agent(for: matrix)
        let owner = logoutOwner
        Task { @MainActor in
            await logoutRecovery.signOut(
                owner: owner, current: { logoutOwner }, flush: { try await flushLocalData() },
                remote: { try await matrix.logout() }, report: { matrix.errorMessage = MatrixService.safeError($0) })
        }
    }
    private func retryLogout(_ request: LogoutRecoveryRequest) {
        Task { @MainActor in
            await logoutRecovery.retry(
                request, current: { logoutOwner }, flush: { try await flushLocalData() },
                remote: { try await matrix.logout() }, report: { matrix.errorMessage = MatrixService.safeError($0) })
        }
    }
    private func localLogout(_ request: LogoutRecoveryRequest) {
        Task { @MainActor in
            await logoutRecovery.signOutLocally(
                request, current: { logoutOwner }, flush: { try await flushLocalData() },
                local: { try await matrix.logoutLocally() },
                report: { matrix.errorMessage = MatrixService.safeError($0) })
        }
    }

    private func senderPlaceholder(_ action: String) -> String {
        guard let name = accounts?.senderName else { return action }
        return "\(action) as \(name)"
    }

    private func switchAccount(to target: MatrixService?, fromSettings: Bool = false) {
        guard let accounts, !switchingAccount, !sendingComposers.values.contains(true), !hasNativeModal,
            matrix.canChangeAuthentication, !matrix.verification.isPresented
        else { return }
        guard editTarget == nil else {
            matrix.errorMessage = "Finish editing your message before switching accounts."
            return
        }
        if fromSettings {
            guard case .preferences = modals.current, !hasPresentedSheet else { return }
            closeModal()
        } else if hasModal {
            return
        }
        switchingAccount = true
        Task { @MainActor in
            defer { switchingAccount = false }
            do {
                try await flushLocalData()
                guard !sendingComposers.values.contains(true) else { return }
                await attachmentDrafts.close()
                if let target { accounts.select(target) } else { accounts.add() }
            } catch {
                matrix.errorMessage = "Couldn’t save your drafts. " + MatrixService.safeError(error)
            }
        }
    }

    /// A message that waits for its link's card goes before the app quits.
    private func sendsUnderway() async {
        let limit = ContinuousClock.now + .seconds(2)
        while sendingComposers.values.contains(true), .now < limit {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
    private func flushLocalData() async throws {
        localSaveTask?.cancel()
        await localTransitionTask?.value
        if let save = capturedLocalSave() { try await save() }
        try await attachmentDrafts.flush()
    }
    private func clearComposerState() {
        localSaveTask?.cancel()
        localSaveTask = nil
        let save = capturedLocalSave()
        let previous = localTransitionTask
        localTransitionTask = Task {
            await previous?.value
            if let save { try? await save() }
            // Account replacement keeps encrypted copies; dispose only temporary plaintext.
            await attachmentDrafts.deactivate()
        }
        localGeneration = UUID()
        localAccess = nil
        localLoadIdentity = nil
        localReady = false
        localError = nil
        drafts.clear()
        recentSearches = []
        searchBar.text = ""
        searchBar.submitted = nil
        searchBar.close()
        composerGeneration = UUID()
        composerStateIdentity = composerIdentity
        sendingComposers = [:]
        invitationResponseID = nil
        navigationNotice = nil
        readHold = ReadStateHold()
        cancelCurrentEdit()
        cancelReply()
        forwarding = nil
        mediaCaption = nil
        navigationGeneration = UUID()
        pendingRoomID = nil
        preferredRoomID = nil
        matrix.setMessageActionThread(rootID: nil)
        matrix.closeThread()
        threadRoot = nil
        threadReadyID = nil
        openingThreadID = nil
        threadLoadError = nil
        unreadResumeEventID = nil
    }
    private func resetUI() {
        cancelThreadOpen()
        cancelMatrixLink()
        matrixJoin = nil
        viewer.close()
        viewer.inlineVideo.stop()
        viewer.inlineAudio.stop()
        clearComposerState()
        workspaceID = nil
        workspaceInitialized = false
        channelDetails = nil
        leaving = nil
        channelPanel = nil
        pinPermissionRoomID = nil
        pinPermission = false
        route = .home
        history = NavigationHistory()
        directMessagesColumn = false
        directMessageSearch = ""
        unreadDirectMessagesOnly = false
        modals.current = nil
        showRecovery = false
        creation = nil
        inviteTargetRoomID = nil
        popovers.close()
        profilePane = nil
        roomDetails = nil
        roomNotifications = nil
        leftThreads = [:]
        loadLocalData()
    }
    private func closeThread() {
        if let id = matrix.selectedRoomID { leftThreads[id] = nil }
        navigationGeneration = UUID()
        if replyTarget?.threadID != nil { cancelReply() }
        matrix.setMessageActionThread(rootID: nil)
        matrix.closeThread()
        threadRoot = nil
        threadReadyID = nil
        openingThreadID = nil
    }
    /// The profile, or else a thread or channel panel.
    private func closePane() {
        if profilePane != nil {
            profilePane = nil
            return
        }
        if route == .home, threadRoot != nil { closeThread() }
        channelPanel = nil
    }
    /// Slack's plain-key shortcuts from a composer; false lets the key do its usual thing.
    private func conversationKey(_ action: ConversationKeys.Action, room: ChatRoom, threadRootID: String?) -> Bool {
        switch action {
        // Esc as the window has it: it closes the profile, or a pane in the conversation's place, before marking read.
        case .markRead: handleMenu("mark-read")
        case .markAllRead: handleMenu("mark-all-read")
        case .editLastMessage:
            let messages = threadRootID == nil ? matrix.messages : matrix.threadMessages
            guard let message = ConversationKeys.lastEditable(messages, userID: matrix.user?.id),
                let target = matrix.captureMessageAction(
                    message: message, surface: threadRootID.map { .thread(rootID: $0) } ?? .conversation)
            else { return false }
            startEdit(target)
            return editTarget != nil
        }
        return true
    }
    private func pickSearch(_ item: SearchSuggestion) {
        searchBar.close()
        switch item {
        case .search(let text), .recent(let text):
            searchBar.text = text
            recentSearches = RecentSearches.adding(text, to: recentSearches)
            saveLocalData()
            searchBar.submitted = MessageSearchQuery.parse(text, rooms: matrix.rooms, me: matrix.user?.id)
            route = .search
        case .conversation(let room):
            searchBar.text = ""
            selectRoom(room.id)
        }
    }
    private func handleMenu(_ action: String) {
        // The media viewer covers the window: Esc closes it, and nothing else reaches what is under it.
        if viewer.message != nil {
            if action == "mark-read" { viewer.close() }
            return
        }
        // Esc reaches here when nothing in the modal took it: it closes the modal, as in Slack.
        if modals.current != nil, action == "mark-read" { return closeModal() }
        guard !hasModal, !hasNativeModal, !matrix.verification.isPresented else { return }
        if action == "shortcuts" {
            modals.current = .shortcuts
            return
        }
        if action == "preferences" || action == "manage-accounts" {
            Performance.start(.preferencesOpen)
            modals.current = .preferences(action == "manage-accounts" ? .accounts : .appearance)
            return
        }
        guard matrix.user != nil else { return }
        if action == "search" { Performance.start(.searchOpen) }
        switch action {
        case "search": modals.current = .switcher
        case "search-messages": searchBar.focus()
        case "search-conversation":
            // Slack's ⌘F: the bar, already narrowed to the open conversation.
            let name = room.map { $0.name.contains(" ") ? "\"\($0.name)\"" : ($0.isDirect ? "@" : "#") + $0.name }
            searchBar.focus(text: route == .home ? name.map { "in:\($0) " } : nil)
        case "new-message": creation = .directMessage
        case "new-channel": creation = .channel
        case "back": navigateHistory(-1)
        case "forward": navigateHistory(1)
        case "threads":
            matrix.prepareThreads(workspaceID: workspaceID)
            route = .threads
        case "dms": openDirectMessages()
        case "activity": route = .activity
        case "later": route = .saved
        case "people": route = .directory
        case "files": route = .files
        case "browse-channels": presentPublicDirectory()
        case _ where action.hasPrefix("workspace-"):
            let rail = WorkspaceRail.entries(workspaces: matrix.workspaces, rooms: matrix.rooms)
            guard let index = Int(action.dropFirst("workspace-".count)), rail.indices.contains(index - 1) else {
                return
            }
            Performance.start(.workspaceSwitch)
            directMessagesColumn = false
            workspaceID = rail[index - 1]?.id
            workspaceInitialized = true
            route = .home
        case "toggle-sidebar":
            // A window too narrow for the sidebar can only show it as the drawer.
            let a = currentArrangement
            if !(paneOpen ? a.sidebarFitsBesidePane : a.sidebarFits) {
                sidebarDrawer.toggle()
            } else {
                sidebarHidden.toggle()
                sidebarDrawer = false
            }
        case "toggle-pane": closePane()
        case "mark-read":
            switch coverage.escape(profile: profilePane != nil, inConversation: route == .home && room != nil) {
            case .closeDrawer: sidebarDrawer = false
            case .closePane: closePane()
            case .markRead: if let room { markReadState(room, unread: false) }
            case .nothing: break
            }
        case "mark-all-read":
            markAllRead(inWorkspace: nil)
        case "react-last":
            guard route == .home, editTarget == nil, !coverage.conversation,
                let last = matrix.messages.last(where: { $0.sendState == "sent" && !$0.isRedacted && !$0.isSystem }),
                let target = matrix.captureMessageAction(message: last, surface: .conversation)
            else { return }
            popovers.show(.emoji(EmojiPick { key in run { try await matrix.toggleReaction(target, key: key) } }))
        case "previous-conversation", "next-conversation", "previous-unread", "next-unread":
            let direction = action.hasPrefix("previous") ? -1 : 1
            let currentID = pendingRoomID ?? matrix.selectedRoomID
            let unreadOnly = action.hasSuffix("unread")
            let target: String?
            if route == .home && directMessagesColumn {
                // Through the DMs list, as the sidebar column shows it.
                let shown = ChatRoom.directMessages(
                    matrix.rooms, matching: directMessageSearch, unreadOnly: unreadDirectMessagesOnly,
                    keeping: matrix.selectedRoomID)
                target = ConversationNavigation.step(
                    shown, from: currentID, unreadOnly: unreadOnly, direction: direction)
            } else {
                target = ConversationNavigation.target(
                    rooms: matrix.rooms, currentID: currentID, workspaceID: workspaceID, unreadOnly: unreadOnly,
                    direction: direction)
            }
            if let target { selectRoom(target) }
        default: break
        }
    }
}

/// The open conversation as the window shows it: hidden while another workspace is on screen.
@MainActor private func shownRoom(_ matrix: MatrixService, workspaceID: String?) -> ChatRoom? {
    matrix.selectedRoom.flatMap { $0.isDirect || workspaceID == nil || $0.spaceIDs.contains(workspaceID!) ? $0 : nil }
}

/// What the read policies need from the window's own state.
private struct ReadInputs {
    var route: AppRoute
    var workspaceID: String?
    var windowCanRead: Bool
    var window: WindowReference
    var hasPresentedSheet: Bool
    var threadRootID: String?
    var threadReadyID: String?
    var openingThreadID: String?
    var threadLoadFailed: Bool
    var localReady: Bool
    var readHold: ReadStateHold
    /// Something lies over the conversation, or over the thread, so it isn't on screen.
    var conversationCovered: Bool
    var threadCovered: Bool

    @MainActor static var hasNativeModal: Bool {
        NSApp.modalWindow != nil
            || NSApp.windows.contains { $0.frameAutosaveName == "SlatrixMainWindow" && $0.attachedSheet != nil }
    }

    @MainActor func readContext(_ matrix: MatrixService) -> ReadStateContext {
        let latest = matrix.messages.last(where: { !$0.isSystem && $0.eventID.hasPrefix("$") })
        let visible = windowCanRead && PlatformIntegration.canRead(window.window)
        return ReadStateContext(
            accountID: matrix.user?.id, sessionGeneration: matrix.notificationSessionID,
            timelineGeneration: matrix.timelineSelectionID, roomID: matrix.selectedRoomID ?? "",
            selectedRoomID: matrix.selectedRoomID,
            latestVisibleEventID: latest?.eventID, isLatestEncrypted: latest?.kind == "m.room.encrypted",
            isPreview: matrix.isPreview,
            isJoined: shownRoom(matrix, workspaceID: workspaceID)?.membership == "join",
            isMainTimeline: route == .home,
            isLiveTimeline: matrix.focusedEventID == nil, isCaughtUp: matrix.status == .ready,
            isAtBottom: latest.map { latest in
                TimelinePositions(matrix.messages.lazy.map(\.eventID)).ask {
                    ReadStatePolicy.isSeen(
                        latest.eventID, newestInView: matrix.shownConversationReport?.newestInView, position: $0)
                }
            } ?? false,
            isWindowActive: visible, isWindowVisible: visible, isWindowUnoccluded: visible,
            hasModal: hasPresentedSheet || Self.hasNativeModal || matrix.verification.isPresented,
            isCovered: conversationCovered
        )
    }

    @MainActor func threadReadContext(_ matrix: MatrixService) -> ThreadReadContext {
        let identity = matrix.threadReadIdentity
        let hasReply =
            identity.map {
                ThreadReadPolicy.hasReadableReply(
                    in: matrix.threadMessages, rootID: $0.rootID, ownUserID: $0.accountID)
            } ?? false
        let latest = hasReply ? matrix.threadMessages.last(where: { $0.eventID.hasPrefix("$") }) : nil
        let visible = windowCanRead && PlatformIntegration.canRead(window.window)
        return ThreadReadContext(
            identity: identity, eventID: latest?.kind == "m.room.encrypted" ? nil : latest?.eventID,
            isPresented: route == .home && threadRootID == identity?.rootID
                && shownRoom(matrix, workspaceID: workspaceID)?.id == identity?.roomID,
            isReady: identity != nil && localReady && matrix.status == .ready && threadReadyID == identity?.rootID
                && openingThreadID == nil && !threadLoadFailed,
            isAtBottom: latest.map { latest in
                TimelinePositions(matrix.threadMessages.lazy.map(\.eventID)).ask {
                    ReadStatePolicy.isSeen(
                        latest.eventID, newestInView: matrix.shownThreadReport?.newestInView, position: $0)
                }
            } ?? false, isWindowActive: visible, isWindowVisible: visible,
            isWindowUnoccluded: visible,
            hasModal: hasPresentedSheet || Self.hasNativeModal || matrix.verification.isPresented,
            isCovered: threadCovered, manualUnreadHeld: readHold.blocks(readContext(matrix)))
    }

    /// Whether the reader has seen a message, by its event, its room and its thread's root when it has one: nil while
    /// its pane, shown, has yet to lay it out.
    @MainActor func seen(_ matrix: MatrixService) -> (String, String, String?, Bool) -> Bool? {
        let conversation = readContext(matrix)
        let thread = threadReadContext(matrix)
        let messages = TimelinePositions(matrix.messages.lazy.map(\.eventID))
        let replies = TimelinePositions(matrix.threadMessages.lazy.map(\.eventID))
        let encryptedMessages = Set(
            matrix.messages.lazy.filter { $0.kind == "m.room.encrypted" }.map(\.eventID))
        let encryptedReplies = Set(
            matrix.threadMessages.lazy.filter { $0.kind == "m.room.encrypted" }.map(\.eventID))
        let reports = (conversation: matrix.shownConversationReport, thread: matrix.shownThreadReport)
        return { eventID, roomID, threadRootID, isReaction in
            if isReaction && threadRootID == nil {
                return ReadStatePolicy.seenReaction(
                    eventID, roomID: roomID, conversation: conversation, thread: thread, messages: messages,
                    replies: replies, conversationReport: reports.conversation, threadReport: reports.thread)
            }
            if !isReaction {
                let encrypted =
                    threadRootID == nil ? encryptedMessages.contains(eventID) : encryptedReplies.contains(eventID)
                if encrypted { return false }
            }
            let shown = ReadStatePolicy.isShown(
                roomID: roomID, threadRootID: threadRootID, conversation: conversation, thread: thread)
            return threadRootID == nil
                ? ReadStatePolicy.seen(eventID, shown: shown, in: messages, report: reports.conversation)
                : ReadStatePolicy.seen(eventID, shown: shown, in: replies, report: reports.thread)
        }
    }
}

/// What decides which of Activity's messages the reader has seen.
private struct SeenInputs: Equatable {
    let conversation: ReadStateContext
    let thread: ThreadReadContext
    let reports: [PaneReport?]
    let items: [String]
    /// The shown timelines' lengths and ends: a page of older messages or decryption changes what is seen.
    let timelines: [Ends]

    struct Ends: Equatable {
        let count: Int
        let first: String?
        let last: String?
        let locked: Int
        init(_ messages: [ChatMessage]) {
            count = messages.count
            first = messages.first?.eventID
            last = messages.last?.eventID
            locked = messages.count { $0.kind == "m.room.encrypted" }
        }
    }
}

/// Pairs a read target with the session's reconnect count and unread re-arm token so receipts that failed while
/// disconnected or that cover new reactions on an already-read message are sent.
private struct ReconnectReadKey<Target: Equatable>: Equatable {
    let target: Target
    let reconnect: Int
    let ackToken: Int
}

/// Marks what the reader can see as read. Apart from the window, so a new message reruns only these checks.
private struct ReadTracking: View {
    let matrix: MatrixService
    let inputs: ReadInputs
    let onReadContext: (ReadStateContext) -> Void
    let readOpening: () async -> Void
    let acknowledgeTimeline: () async -> Void
    let acknowledgeThread: () async -> Void
    let acknowledgeActivity: ([ActivityItem]) -> Void
    var body: some View {
        let context = inputs.readContext(matrix)
        let thread = inputs.threadReadContext(matrix)
        let reconnect = matrix.reconnectCount
        let unreadAck = matrix.unreadAckToken
        let threadAck = matrix.threadAckToken
        Color.clear
            .onChange(of: context) { _, context in onReadContext(context) }
            .onChange(of: ReadStatePolicy.isShown(context), initial: true) { matrix.readsConversation = $1 }
            .onChange(of: ThreadReadPolicy.isShown(thread), initial: true) { matrix.readsThread = $1 }
            .task(
                id: ReadStatePolicy.opening(context, hold: inputs.readHold).map {
                    ReconnectReadKey(target: $0.visit, reconnect: reconnect, ackToken: unreadAck)
                }
            ) { await readOpening() }
            .task(
                id: ReadStatePolicy.automaticTarget(context, hold: inputs.readHold).map {
                    ReconnectReadKey(target: $0, reconnect: reconnect, ackToken: unreadAck)
                }
            ) { await acknowledgeTimeline() }
            .task(
                id: ThreadReadPolicy.target(thread).map {
                    ReconnectReadKey(target: $0, reconnect: reconnect, ackToken: threadAck)
                }
            ) { await acknowledgeThread() }
            // Activity takes what the reader has seen off its count, the messages that land in view too.
            .onChange(
                of: SeenInputs(
                    conversation: context, thread: thread,
                    reports: [matrix.shownConversationReport, matrix.shownThreadReport],
                    items: matrix.activity.items.map(\.id),
                    timelines: [.init(matrix.messages), .init(matrix.threadMessages)]), initial: true
            ) {
                let seen = inputs.seen(matrix)
                let newlySeen = matrix.markActivitySeen { item in
                    item.eventID.flatMap { seen($0, item.roomID, item.threadRootID, item.kind == .reaction) } == true
                }
                if !newlySeen.isEmpty { acknowledgeActivity(newlySeen) }
            }
    }
}

/// Follows the room list for the window, so a change to a room reruns these checks, not the window's body.
private struct RoomListWatcher: View {
    let matrix: MatrixService
    let notifications: Bool
    let onRooms: ([ChatRoom]) -> Void
    let onWorkspaces: () -> Void
    var body: some View {
        Color.clear
            .onChange(of: UnreadBadge.dock(matrix.rooms, notifications: notifications), initial: true) { _, count in
                PlatformIntegration.shared.setBadge(count)
            }
            .onChange(of: matrix.rooms) { _, rooms in onRooms(rooms) }
            .onChange(of: matrix.workspaces) { _, _ in onWorkspaces() }
    }
}

/// The title bar's button for the collapsed sidebar. Reads the room list itself, so unread changes redraw only it.
private struct AccountActionsKey: FocusedValueKey { typealias Value = Bool }
private struct SidebarShownKey: FocusedValueKey { typealias Value = Bool }
private struct RightPaneShownKey: FocusedValueKey { typealias Value = Bool }

extension FocusedValues {
    var accountActionsEnabled: Bool? {
        get { self[AccountActionsKey.self] }
        set { self[AccountActionsKey.self] = newValue }
    }

    /// Whether the window shows its sidebar, inline or as the drawer, for the View menu's Show or Hide Sidebar.
    var sidebarShown: Bool? {
        get { self[SidebarShownKey.self] }
        set { self[SidebarShownKey.self] = newValue }
    }
    /// Whether a thread, list or profile shows beside the conversation, for the View menu's Hide Right Pane.
    var rightPaneShown: Bool? {
        get { self[RightPaneShownKey.self] }
        set { self[RightPaneShownKey.self] = newValue }
    }
}

private struct SidebarToggle: View {
    let matrix: MatrixService
    let action: () -> Void
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    var body: some View {
        let badge = UnreadBadge.combined(matrix.rooms)
        let colors = appearance.colors
        ToolbarCapsule {
            IconButton(symbol: "sidebar.left", label: "Show sidebar", role: .body, action: action)
        }
        // A count for mentions and direct messages, a dot for the rest.
        .overlay(alignment: .topTrailing) {
            switch badge {
            case .count(let count):
                CountBadge(text: count, small: true).overlay(Capsule().stroke(colors.canvas, lineWidth: m.sp2))
                    .offset(x: m(6), y: -m.sp4)
            case .bold:
                Circle().fill(colors.accentFill).frame(width: m(8), height: m(8))
                    .overlay(Circle().stroke(colors.canvas, lineWidth: m.sp2)).offset(x: m.sp2, y: -m.sp2)
            case .none: EmptyView()
            }
        }
        .accessibilityValue(
            {
                switch badge {
                case .count(let count): "\(count) unread"
                case .bold: "Unread messages"
                case .none: ""
                }
            }())
    }
}

/// The title bar's search field, or in a narrow window a button that opens it in its place until it closes.
private struct TitleSearch<Field: View>: View {
    let bar: SearchBar
    let widths: PaneWidths
    let fits: (PaneWidths) -> Bool
    @ViewBuilder let field: () -> Field
    @State private var open = false
    var body: some View {
        let fits = fits(widths)
        return Group {
            if fits || open || bar.menuOpen {
                // Opened from the button, ⌘G or ⌘F: the field was not there to take the cursor, so it takes it now.
                field().onAppear { if open { bar.focus() } }
            } else {
                ToolbarCapsule {
                    IconButton(symbol: "magnifyingglass", label: "Search", role: .body) { open = true }
                }
            }
        }
        .onChange(of: bar.focusRequests) { _, _ in if !fits { open = true } }
        .onChange(of: bar.menuOpen) { _, menuOpen in if !menuOpen { open = false } }
    }
}

/// The toolbar's sidebar button, when there is one, `chromeStart` from its leading edge, and then the rest. On the grid
/// the rest keeps to the conversation's column, starting past the button where the column would put it under the
/// button; off it, it fills the toolbar inside `margin`.
private struct ToolbarGrid: Layout {
    let chromeStart: CGFloat
    let spacing: CGFloat
    let margin: CGFloat
    let zoom: CGFloat
    let grid: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 0, height: proposal.height ?? height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let rest = subviews.last else { return }
        var chromeEnd: CGFloat = 0
        if subviews.count > 1 {
            let size = subviews[0].sizeThatFits(.unspecified)
            subviews[0].place(
                at: CGPoint(x: bounds.minX + chromeStart, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(size))
            chromeEnd = chromeStart + size.width + spacing
        }
        // The title keeps to the messages' column, the buttons to the window's corner.
        let leading =
            grid
            ? ConversationGrid.column(width: bounds.width / zoom, thread: false, chrome: chromeEnd / zoom).leading
                * zoom
            : max(margin, chromeEnd)
        rest.place(
            at: CGPoint(x: bounds.minX + leading, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: max(0, bounds.width - margin - leading), height: bounds.height))
    }
}

/// A lost connection, once it has lasted a moment. On its own, so connection changes redraw only the banner.
private struct ConnectionBanner: View {
    let matrix: MatrixService
    let onRetry: () -> Void
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var shown = false
    var body: some View {
        let notice = matrix.connectionErrorMessage
        let text = ConnectionHealth.bannerText(notice: notice, queuedCount: matrix.queuedSendCount)
        ZStack {
            if shown, let text {
                Banner(
                    text: text,
                    symbol: matrix.isRetryingConnection ? nil : matrix.connectionSymbol
                ) {
                    if matrix.isRetryingConnection {
                        Text("Retrying…").foregroundStyle(appearance.colors.textSecondary)
                    } else if matrix.canRetryConnection {
                        Button("Retry", action: onRetry)
                    }
                }.transition(.opacity)
            }
        }
        .animation(Motion.overlay, value: shown)
        .task(id: notice != nil) {
            shown = false
            guard notice != nil else { return }
            let start = ContinuousClock.now
            try? await Task.sleep(for: LoadingPresentation.connectionNoticeDelay)
            guard !Task.isCancelled else { return }
            shown = LoadingPresentation.showsConnectionNotice(downFor: .now - start)
        }
    }
}

private struct ErrorBanner: View {
    let matrix: MatrixService
    var body: some View {
        ZStack {
            if let error = matrix.errorMessage {
                Banner(
                    text: error, symbol: "exclamationmark.triangle.fill", onDismiss: { matrix.errorMessage = nil }
                ).transition(.opacity)
            }
        }
        .animation(Motion.overlay, value: matrix.errorMessage != nil)
    }
}

/// Who is typing in the open conversation, on a line of its own so typing redraws nothing else.
private struct RoomName: View {
    let matrix: MatrixService
    let roomID: String
    var body: some View { Text(matrix.rooms.first { $0.id == roomID }?.name ?? "Conversation") }
}

/// Makes a binding inside its own body: SwiftUI reads a binding when it compares a view's inputs, and what the
/// binding reads, such as a draft that changes with every keystroke, then redraws whichever view made it.
private struct BindingScope<Value, Content: View>: View {
    let binding: () -> Binding<Value>
    @ViewBuilder let content: (Binding<Value>) -> Content
    init(_ binding: @escaping () -> Binding<Value>, @ViewBuilder content: @escaping (Binding<Value>) -> Content) {
        self.binding = binding
        self.content = content
    }
    var body: some View { content(binding()) }
}

/// Closes the media viewer once its message leaves what is shown; on its own, so new messages do not redraw the
/// window.
private struct ViewerInvalidation: View {
    let matrix: MatrixService
    let viewer: MediaViewerState
    var body: some View {
        Color.clear
            .onChange(of: matrix.messages) {
                if viewer.files == nil && viewer.surface == .conversation { viewer.update(from: matrix.messages) }
            }
            .onChange(of: matrix.threadMessages) {
                if viewer.files == nil && viewer.surface != .conversation { viewer.update(from: matrix.threadMessages) }
            }
            .onChange(of: matrix.sharedFiles.items) {
                if viewer.files != nil { viewer.update(from: matrix.sharedFiles.items.map(\.message)) }
            }
    }
}

/// Drops stale edit, forward and caption flows when action context changes; on its own, so thread opens do not redraw
/// the window.
private struct MessageActionInvalidation: View {
    let matrix: MatrixService
    let onChange: () -> Void
    var body: some View {
        Color.clear.onChange(of: matrix.messageActionContext) { _, _ in onChange() }
    }
}

/// A card floating above the composer: it never moves what is under it.
private struct ComposerCard: ViewModifier {
    @Environment(\.metrics) private var m
    let colors: AppColors
    func body(content: Content) -> some View {
        content.background(colors.overlay).clipShape(RoundedRectangle(cornerRadius: m.radiusLarge))
            .elevation(.e2, cornerRadius: m.radiusLarge)
    }
}

/// Discrete resolved pane widths and toolbar threshold. Raw inputs stay `@ObservationIgnored` so window resize steps
/// never invalidate the sidebar, dividers, or search bar while their resolved outputs stay unchanged.
@Observable final class PaneWidths {
    @ObservationIgnored var available: CGFloat = 1_440
    @ObservationIgnored var sidebarDrag: CGFloat?
    @ObservationIgnored var paneDrag: CGFloat?
    var resolvedSidebarWidth: CGFloat = SidebarLayout.defaultWidth
    var resolvedPaneWidth: CGFloat = 400
    var resolvedSearchFits = true
}

/// `content`, built once by its parent, as wide as `width` makes it.
private struct Sized<Content: View>: View {
    let widths: PaneWidths
    let width: (PaneWidths) -> CGFloat
    let content: Content
    init(_ widths: PaneWidths, width: @escaping (PaneWidths) -> CGFloat, @ViewBuilder content: () -> Content) {
        self.widths = widths
        self.width = width
        self.content = content()
    }
    var body: some View { content.frame(width: width(widths)) }
}

/// Builds `content` from the widths, so only it redraws as they change.
private struct WithWidths<Content: View>: View {
    let widths: PaneWidths
    @ViewBuilder let content: (PaneWidths) -> Content
    init(_ widths: PaneWidths, @ViewBuilder content: @escaping (PaneWidths) -> Content) {
        self.widths = widths
        self.content = content
    }
    var body: some View { content(widths) }
}
