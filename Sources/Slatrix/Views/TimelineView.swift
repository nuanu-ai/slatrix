import AppKit
import SwiftUI

struct TimelineView: View {
    @Environment(\.metrics) private var m
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @Environment(\.timelineBarInsets) private var barInsets
    @Environment(\.composerAccessoryHeight) private var accessoryHeight
    let matrix: MatrixService
    @EnvironmentObject var appearance: AppearanceStore
    @Environment(Popovers.self) private var popovers: Popovers?
    @Environment(Toasts.self) private var toasts: Toasts?
    let room: ChatRoom
    var thread = false
    var threadRootID: String? = nil
    var savedIDs: Set<String>
    var onThread: (ChatMessage) -> Void
    /// Opens a thread from its replies link, which shows a count.
    var onOpenReplies: (ChatMessage) -> Void = { _ in }
    var onReply: (ChatMessage) -> Void
    var onEdit: (MessageActionTarget) -> Void
    var onSave: (ChatMessage) -> Void
    /// Goes to a quoted message, with where the reply that quotes it is.
    var onShowReply: ((String, TimelineMemory.Anchor?) -> Void)? = nil
    /// Goes back to a reply whose quote was followed.
    var onBack: ((TimelineMemory.Anchor) -> Void)? = nil
    var onOpenProfile: ((String, ChatUser?) -> Void)? = nil
    var canPinMessages = false
    var onTogglePin: ((ChatMessage) -> Void)? = nil
    /// What the pane shows, for the read checks; nothing once it leaves.
    var onReport: ((PaneReport) -> Void)? = nil
    /// What the read checks take the report for; when it changes, the pane reports again.
    var readKey: AnyHashable? = nil
    var onJumpToLatest: (() -> Void)? = nil
    /// The fully-read event of a conversation opened at its unread line.
    var unreadAnchor: String? = nil
    /// Whether an edit to a message in this conversation is open.
    var editing = false
    var onForward: ((MessageActionTarget) -> Void)? = nil
    var onEditCaption: ((MessageActionTarget) -> Void)? = nil
    var onOpenMedia: ((ChatMessage) -> Void)? = nil
    /// The window's one inline video player.
    var inlineVideo: InlineVideo? = nil
    /// The window's one inline audio/voice player.
    var inlineAudio: InlineAudio? = nil
    /// The header's and the composer's heights, which float over the timeline's ends.
    var insets = EdgeInsets()
    @State private var loadingHistory = false
    /// In a thread, the loading row sits between the root and replies; show it only after the loading delay so short
    /// threads never open with a 40 pt blank gap that snaps replies up when history ends.
    @State private var showThreadOlder = false
    /// True once this thread pane has rendered its entries, so retries or errors never re-hide an already-visible root.
    @State private var showedThreadEntries = false
    @State private var deleting: MessageActionTarget?
    @State private var cancelling: ChatMessage?
    /// Retries and cancellations started here and not yet finished, by message ID.
    @State private var sendActions = Set<String>()
    @State private var linkCopy: LinkCopy?
    @State private var jumps = JumpState()
    @State private var atBottom = false
    /// The message jumped to, while its highlight lasts from the landing.
    @State private var highlighted: String?
    @State private var landing: UUID?
    @State private var layout = TimelineLayoutCache()
    @State private var rowContext = TimelineRowContext()
    @State private var scroller = TimelineScroller()
    /// What "Today", "Yesterday" and "Last reply" are counted to; moves on when the day does.
    @State private var now = Date()
    private struct ThreadOlderState: Equatable {
        var thread: Bool
        var hasOlder: Bool
        var loadingOlder: Bool
        var blocked: Bool
    }

    private var colors: AppColors { appearance.colors }
    private var messages: [ChatMessage] { thread ? matrix.threadMessages : matrix.messages }
    /// A conversation loaded around an older message does not follow new messages.
    private var live: Bool { thread || matrix.focusedEventID == nil }
    /// A thread's page loads for whoever asked for it: its loading row, Retry, or a jump reading back.
    private var loadingOlder: Bool { thread ? matrix.isLoadingThreadPage : loadingHistory }
    private var hasOlder: Bool {
        !matrix.isPreview
            && (thread ? matrix.loadsMoreThreadHistory : (matrix.loadsMoreHistory || matrix.settlingEndReached))
    }
    private var memoryKey: TimelineMemory.Key {
        TimelineMemory.Key(
            sessionID: matrix.notificationSessionID, roomID: room.id, threadRootID: thread ? threadRootID : nil)
    }
    private var rememberedThreadEventID: String? {
        guard thread, jumpTarget == nil else { return nil }
        return TimelineMemory.positions[memoryKey]?.eventID
    }
    /// True while reopening a thread with a remembered or jumped reply beyond page 1 and older pages are still being
    /// fetched before locking the opening position.
    private var awaitingThreadTarget: Bool {
        guard thread, !matrix.isPreview, let rootID = threadRootID, matrix.threadOpening?.rootID == rootID,
            !matrix.isBuildingThreadTimeline, matrix.threadPageError == nil,
            matrix.loadsMoreThreadHistory || matrix.searchingThreadTargetSelection == matrix.threadSelection
        else { return false }
        if let target = jumpTarget {
            guard !messages.contains(where: { $0.eventID == target }) else { return false }
            return matrix.jump?.landed.contains(rootID) != true
        }
        guard let target = rememberedThreadEventID, !messages.contains(where: { $0.eventID == target }) else {
            return false
        }
        return matrix.threadAnchorSearchDoneSelection != matrix.threadSelection
    }
    /// True while a cold thread open is still awaiting its timeline, first page, or a target reply beyond page 1.
    private var awaitingThreadReplies: Bool {
        guard thread, let rootID = threadRootID, matrix.threadOpening?.rootID == rootID else { return false }
        return matrix.isOpeningThread || awaitingThreadTarget
    }
    private var threadAnchorSearchKey: String? {
        guard thread, !matrix.isPreview, let rootID = threadRootID, let target = rememberedThreadEventID,
            matrix.loadsMoreThreadHistory, matrix.threadPageError == nil,
            matrix.threadAnchorSearchDoneSelection != matrix.threadSelection,
            matrix.threadOpening?.rootID == rootID
        else { return nil }
        return "\(rootID):\(matrix.threadSelection):\(target)"
    }
    /// Holds back the synthetic `[root]` row while replies or a remembered/jumped position are still arriving so a
    /// tall thread never flashes its root and teleports off-screen. Once shown, never re-hides an already-visible root.
    private var holdsThreadEntries: Bool {
        guard !showedThreadEntries, awaitingThreadReplies else { return false }
        return matrix.isBuildingThreadTimeline || matrix.threadExpectsReplies
            || TimelineMemory.positions[memoryKey] != nil || jumpTarget != nil
    }
    /// The intro tops a conversation loaded back to its start, or one with nothing else to show.
    var reachedStart: Bool { !thread && (matrix.isPreview || !matrix.hasMoreHistory) }
    /// The message jumped to, when this pane shows it.
    private var jumpTarget: String? {
        thread ? threadRootID.flatMap { matrix.jump?.eventID(inThread: $0) } : matrix.jump?.eventID(inThread: nil)
    }
    /// The reply the way back leads to.
    private var wayBack: TimelineMemory.Anchor? { thread ? nil : matrix.jump?.back.last }
    private var hasNewer: Bool { !thread && matrix.focusedEventID != nil && matrix.hasMoreForwardHistory }
    private var turnsLive: Bool {
        TimelineScrollPolicy.turnsLive(atBottom: atBottom, live: live, hasNewer: hasNewer, editing: editing)
    }

    var body: some View {
        TimelineTable(
            entries: entries, context: updatedContext, live: live, bottomAligned: !thread,
            canOpen: !awaitingThreadReplies,
            focusedEventID: thread ? jumpTarget : jumpTarget ?? matrix.focusedEventID,
            jumpID: jumpTarget == nil ? nil : matrix.jump?.id,
            jumpOffset: thread || jumpTarget == nil ? nil : matrix.jump?.offset,
            sends: matrix.sends[Conversation(roomID: room.id, threadRootID: thread ? threadRootID : nil)] ?? 0,
            startsAtUnread: unreadAnchor != nil,
            memoryKey: memoryKey,
            timelineID: thread ? matrix.threadSelection : matrix.shownTimelineID,
            pagesLanded: thread ? matrix.threadPagesLanded : 0,
            // A thread whose page failed, or that is still opening/seeking a target, does not trigger competing pages;
            // a main timeline settling an empty `endReached` does not trigger redundant older pages.
            canLoadOlder: hasOlder && !loadingOlder
                && !(thread
                    ? (matrix.threadPageError != nil || awaitingThreadReplies
                        || matrix.searchingThreadTargetSelection == matrix.threadSelection)
                    : matrix.settlingEndReached),
            canLoadNewer: hasNewer && !loadingHistory && !matrix.isLoadingForwardHistory,
            scroller: scroller, onLoadOlder: { loadHistory() }, onLoadNewer: { loadHistory(forward: true) },
            onLand: { jump in
                guard let target = jumpTarget, matrix.jump?.id == jump else { return }
                matrix.landed(jump, inThread: thread ? threadRootID : nil)
                highlighted = target
                landing = jump
            },
            onScroll: { atBottom, report in
                self.atBottom = atBottom
                onReport?(report)
            }, onRecent: { jumps.recent = $0 }, isRead: thread ? matrix.readsThread : matrix.readsConversation,
            readKey: readKey, insets: insets,
            barInsets: barInsets
        )
        .overlay(alignment: .bottom) {
            // A conversation still reading its first rows, after the loading delay, holds their place on the composer.
            if !thread && messages.isEmpty && matrix.timelineLoading {
                SkeletonRows(count: 8).fixedSize(horizontal: false, vertical: true)
                    .conversationRow(m, isThread: false).padding(.bottom, insets.bottom)
            }
        }
        .overlay {
            if !thread && messages.isEmpty && matrix.openState == .failed {
                VStack(spacing: m.sp12) {
                    Text("Couldn’t load messages.").font(m.font(.body)).foregroundStyle(colors.textSecondary)
                    Button("Retry") { Task { await matrix.retryOpenRoom() } }.buttonStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .top) {
            if thread && holdsThreadEntries {
                SkeletonRows(count: 6).fixedSize(horizontal: false, vertical: true)
                    .conversationRow(m, isThread: true).padding(.top, insets.top)
            }
        }
        .overlay(alignment: .bottom) {
            if !messages.isEmpty {
                JumpButtons(
                    state: jumps, reply: wayBack, onBack: onBack ?? { _ in },
                    onRecent: {
                        if live { scroller.scrollToBottom() }
                        guard !thread else { return }
                        if let onJumpToLatest {
                            onJumpToLatest()
                        } else if !live {
                            Task { await matrix.selectRoom(room.id) }
                        }
                    }
                )
                .conversationColumn(m, isThread: thread)
                .padding(.bottom, m.sp16 + insets.bottom + accessoryHeight)
                .animation(Motion.overlay, value: accessoryHeight)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
        ) { _ in now = Date() }
        .task(id: turnsLive) {
            guard turnsLive else { return }
            await matrix.goLive { scroller.screenAnchorEventID }
        }
        .task(id: threadAnchorSearchKey) {
            guard let rootID = threadRootID, let target = rememberedThreadEventID else { return }
            matrix.reachThreadAnchor(target, inThread: rootID)
        }
        .onChange(of: thread && !holdsThreadEntries && !messages.isEmpty, initial: true) { _, visible in
            if visible { showedThreadEntries = true }
        }
        .task(
            id: ThreadOlderState(
                thread: thread, hasOlder: hasOlder, loadingOlder: loadingOlder,
                blocked: matrix.threadPageError != nil || matrix.connectionState == .offline)
        ) {
            guard thread, hasOlder, matrix.threadPageError == nil, matrix.connectionState != .offline else {
                showThreadOlder = false
                return
            }
            if loadingOlder {
                guard !showThreadOlder else { return }
                try? await Task.sleep(for: LoadingPresentation.indicatorDelay)
                if !Task.isCancelled { showThreadOlder = true }
            } else if showThreadOlder {
                // Keep the loading row mounted across back-to-back page dispatches so consecutive fetches never bounce
                // the thread by 40 pt between pages.
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled { showThreadOlder = false }
            }
        }
        .loadingInterval(.historyLoading, while: thread && hasOlder && loadingOlder && !showThreadOlder)
        .task(id: landing) {
            // Held long enough to find, then faded by the row.
            guard landing != nil, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            highlighted = nil
        }
        // Repeating doodles behind the messages, staying put while messages scroll over them.
        .background { if appearance.chatWallpaper { WallpaperBackground(ink: colors.wallpaperDoodle) } }
        .background(colors.ground(thread: thread))
        // Every message redraws the timeline; it fills what it is given, so that never lays out the window.
        .layoutIsolated()
        .onDisappear {
            deleting = nil
            cancelling = nil
            linkCopy = nil
            onReport?(PaneReport())
            inlineVideo?.stop(from: rowContext)
            inlineAudio?.stop(from: rowContext)
        }
        .onChange(of: matrix.messageActionContext) { _, _ in
            if let deleting, !matrix.isCurrentMessageAction(deleting) { self.deleting = nil }
            if let linkCopy, !matrix.isCurrentMessagePermalink(linkCopy.target) { self.linkCopy = nil }
        }
        .modal(isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            ConfirmModal(
                title: "Delete message?", message: "This can’t be undone.", action: "Delete",
                onConfirm: {
                    let target = deleting
                    deleting = nil
                    if let target {
                        Task {
                            do { try await matrix.deleteMessage(target) } catch is CancellationError {} catch {
                                if matrix.isCurrentMessageAction(target) {
                                    matrix.errorMessage = MatrixService.safeError(error)
                                }
                            }
                        }
                    }
                }, onCancel: { deleting = nil })
        }
        .modal(isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } })) {
            let failed =
                cancelling.flatMap {
                    matrix.displayedSendFailure(for: SendQueueMessageKey(roomID: $0.roomID, messageID: $0.eventID))
                } != nil
            let prompt = SendCancelPrompt.copy(failed: failed, offline: matrix.connectionState == .offline)
            ConfirmModal(
                title: prompt.title, message: prompt.message, action: prompt.action, cancel: prompt.cancel,
                onConfirm: {
                    if let message = cancelling { cancelSend(message) }
                    cancelling = nil
                }, onCancel: { cancelling = nil })
        }
        .modal(isPresented: Binding(get: { linkCopy?.error != nil }, set: { if !$0 { linkCopy?.error = nil } })) {
            ConfirmModal(
                title: "Couldn’t copy message link", message: linkCopy?.error ?? "Try again in a moment.",
                action: "Retry", kind: .primary,
                onConfirm: { [linkCopy] in if let linkCopy { copyLink(linkCopy.target, format: linkCopy.format) } },
                onCancel: { linkCopy = nil })
        }
    }

    /// One row per layout row, plus what the row shows from the session; the layout itself changes only with the
    /// messages.
    private var entries: [TimelineEntry] {
        if holdsThreadEntries { return [] }
        let rows = layout.rows(
            messages, firstUnreadEventID: thread ? nil : matrix.firstUnreadEventID,
            unreadAnchor: unreadAnchor, present: matrix.readsConversation,
            watching: matrix.readsConversation && matrix.status == .ready && atBottom, me: matrix.user?.id,
            groups: appearance.density != .compact, threadRootEventID: thread ? threadRootID : nil,
            repliesLine: thread ? matrix.threadRepliesLine : nil, now: now)
        let failures = matrix.displayedSendFailures()
        let waitingToReconnect = matrix.suppressesRecoverableSendFailures
        let externalFailure = matrix.hasExternalSendFailure(in: room.id, visibleIDs: Set(messages.map(\.eventID)))
        let showOlder = thread ? (hasOlder && showThreadOlder) : hasOlder
        let olderBusy = thread ? (loadingOlder || showThreadOlder) : loadingOlder
        let inputs = TimelineLayoutCache.EntryInputs(
            rows: rows, now: now, hasOlder: showOlder, reachedStart: reachedStart,
            reading: !thread && matrix.timelineLoading,
            openFailed: !thread && matrix.openState == .failed,
            hasNewer: hasNewer,
            loadingHistory: olderBusy, welcome: welcome,
            pinned: room.pinnedEventIDs,
            savedIDs: savedIDs, highlighted: highlighted,
            sendFailures: failures, waitingToReconnect: waitingToReconnect, externalFailure: externalFailure,
            pendingSendActions: matrix.pendingSendActions, sendActions: sendActions,
            collapsedMedia: matrix.collapsedMedia,
            unreadThreadRootIDs: thread ? [] : matrix.unreadThreadRootIDs, sheets: layout.sheets)
        return layout.entries(for: inputs) {
            buildEntries(
                rows, showOlder: showOlder, olderBusy: olderBusy, failures: failures,
                waitingToReconnect: waitingToReconnect, externalFailure: externalFailure)
        }
    }

    private var welcome: TimelineWelcome {
        TimelineWelcome(
            name: room.name, topic: room.topic, isDirect: room.isDirect, isPrivate: room.isPrivate,
            isEncrypted: room.isEncrypted)
    }

    private func buildEntries(
        _ rows: [TimelineLayout.Row], showOlder: Bool, olderBusy: Bool,
        failures: [SendQueueMessageKey: MessageSendFailure], waitingToReconnect: Bool, externalFailure: Bool
    ) -> [TimelineEntry] {
        var entries: [TimelineEntry] = []
        entries.reserveCapacity(rows.count + 2)
        // A thread's older replies load under its root and the line counting them.
        var olderAt = 0
        if !showOlder && !thread && matrix.openState != .failed
            && (reachedStart || rows.isEmpty && !matrix.timelineLoading)
        {
            entries.append(
                TimelineEntry(
                    id: "welcome",
                    kind: .welcome(welcome)))
        }
        // Read once: each read of a published property costs more than the lookups below.
        let pinned = Set(room.pinnedEventIDs)
        let unreadThreads = thread ? Set<String>() : matrix.unreadThreadRootIDs
        let pending = matrix.pendingSendActions
        let collapsed = matrix.collapsedMedia
        let seen = matrix.user.map { SeenPolicy.headers(rows, me: $0.id) } ?? [:]
        var sawFailureInPane = false
        var previousHadAttachment = false
        let sheets = layout.sheets
        var followsGround = false
        let joining = TimelineLayout.photosJoining(rows) {
            failures[SendQueueMessageKey(roomID: $0.roomID, messageID: $0.eventID)] != nil
        }
        for row in rows {
            let afterGround = followsGround
            followsGround = false
            switch row.kind {
            case .day(let label, let new):
                entries.append(TimelineEntry(id: row.id, kind: .day(label, new: new)))
                previousHadAttachment = false
            case .unread:
                entries.append(TimelineEntry(id: row.id, kind: .unread))
                previousHadAttachment = false
            case .replies(let count):
                entries.append(TimelineEntry(id: row.id, kind: .replies(count)))
                olderAt = entries.count
                previousHadAttachment = false
            case .system(let message, let time):
                entries.append(
                    TimelineEntry(id: row.id, kind: .system(TimelineSystemEntry(message: message, time: time))))
                previousHadAttachment = false
            case .message(let message, let grouped, let time):
                if message.eventID == threadRootID { olderAt = entries.count + 1 }
                let followsAttachment = grouped && previousHadAttachment
                previousHadAttachment = !message.isRedacted && message.attachment != nil
                let key = SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID)
                let failure = failures.isEmpty ? nil : failures[key]
                let own = message.senderID == matrix.user?.id
                let pendingSend = own && message.sendState != "sent"
                let waitStatus = SendWaitStatus.resolve(
                    pendingSend: pendingSend, sendFailure: failure,
                    pendingChange: own ? message.pendingChange : nil,
                    waitingToReconnect: waitingToReconnect,
                    blockedByEarlierFailure: sawFailureInPane || externalFailure)
                if failure != nil { sawFailureInPane = true }
                let entry = TimelineMessageEntry(
                    message: message, grouped: grouped, followsAttachment: followsAttachment, time: time,
                    saved: !savedIDs.isEmpty
                        && savedIDs.contains(
                            SavedMessageReference(roomID: message.roomID, eventID: message.eventID).id),
                    pinned: pinned.contains(message.eventID),
                    highlighted: highlighted == message.eventID,
                    sendFailure: failure,
                    sendWaitStatus: waitStatus,
                    sendBusy: !pending.isEmpty && pending.contains(key) || sendActions.contains(message.id),
                    seenBy: seen[row.id],
                    mediaCollapsed: !collapsed.isEmpty && collapsed.contains(message.eventID),
                    unreadReplies: !unreadThreads.isEmpty && unreadThreads.contains(message.eventID),
                    repliesDay: message.lastReply == nil ? nil : Calendar.current.startOfDay(for: now),
                    sheet: sheets[message.eventID], apart: afterGround && sheets[message.eventID] != nil)
                followsGround = sheets[message.eventID] == nil
                if joining.contains(row.id), case .message(var first)? = entries.last?.kind {
                    // Held only here while it grows, or every picture would copy the ones before it.
                    entries[entries.count - 1].kind = .end
                    first.joined.append(entry)
                    entries[entries.count - 1].kind = .message(first)
                } else {
                    entries.append(TimelineEntry(id: row.id, kind: .message(entry)))
                }
            }
        }
        if showOlder {
            entries.insert(TimelineEntry(id: "older", kind: .loading(olderBusy, immediate: thread)), at: olderAt)
        }
        if hasNewer { entries.append(TimelineEntry(id: "newer", kind: .loading(loadingHistory))) }
        return entries
    }

    private var updatedContext: TimelineRowContext {
        let context = rowContext
        context.matrix = matrix
        context.isThread = thread
        context.isEncrypted = room.isEncrypted
        context.threadRootID = threadRootID
        context.canPin = canPinMessages
        context.canAct =
            !matrix.isPreview && room.membership == "join" && matrix.user != nil && matrix.isAuthenticated
            && (!thread || matrix.hasThreadTimeline(for: threadRootID))
        context.metrics = m
        context.displayScale = displayScale
        context.appearance = appearance
        context.openURL = openURL
        context.onThread = onThread
        context.onOpenReplies = onOpenReplies
        context.onReply = onReply
        context.onEdit = onEdit
        context.onSave = onSave
        context.onDelete = { deleting = $0 }
        context.onReact = { react($1, target: $0) }
        context.onRetrySend = { retrySend($0) }
        context.onCancelSend = { cancelling = $0 }
        context.onCopyLink = { copyLink($0, format: $1) }
        context.copyingLinkFormat = { [linkCopy] in
            guard let linkCopy, linkCopy.attempt != nil, linkCopy.target.eventID == $0 else { return nil }
            return linkCopy.format
        }
        context.onShowReply = onShowReply.map { [scroller] show in { show($0, scroller.place(of: $1)) } }
        context.onOpenProfile = onOpenProfile
        context.onTogglePin = onTogglePin
        context.onForward = onForward
        context.onEditCaption = onEditCaption
        context.onOpenMedia = { onOpenMedia?($0) }
        context.inlineVideo = inlineVideo
        context.inlineAudio = inlineAudio
        context.onPickEmoji = { [popovers] in popovers?.show(.emoji($0)) }
        return context
    }

    /// A link being copied, or the error that copying it ended with. Only the latest request writes the pasteboard.
    private struct LinkCopy {
        var target: MessagePermalinkTarget
        var format: MessagePermalinkFormat
        var attempt: UUID?
        var error: String?
    }

    private func copyLink(_ target: MessagePermalinkTarget, format: MessagePermalinkFormat) {
        guard linkCopy?.attempt == nil || linkCopy?.target.eventID != target.eventID,
            matrix.isCurrentMessagePermalink(target)
        else { return }
        let platform = PlatformIntegration.shared
        let attempt = platform.beginMessageLinkCopy()
        let pasteboard = NSPasteboard.general
        let pasteboardVersion = pasteboard.changeCount
        linkCopy = LinkCopy(target: target, format: format, attempt: attempt)
        Task {
            defer { if linkCopy?.attempt == attempt { linkCopy?.attempt = nil } }
            do {
                let link = try await matrix.messagePermalink(for: target, format: format)
                guard !Task.isCancelled, linkCopy?.attempt == attempt, platform.latestMessageLinkCopy == attempt,
                    pasteboard.changeCount == pasteboardVersion, matrix.isCurrentMessagePermalink(target)
                else { return }
                if format == .direct {
                    pasteboard.writeDirectMatrixLink(link)
                } else {
                    pasteboard.clearContents()
                    pasteboard.setString(link, forType: .string)
                }
                linkCopy = nil
                toasts?.show("Link copied")
            } catch is CancellationError {} catch {
                guard linkCopy?.attempt == attempt, platform.latestMessageLinkCopy == attempt,
                    matrix.isCurrentMessagePermalink(target)
                else { return }
                linkCopy?.error = MatrixService.safeError(error)
            }
        }
    }

    private func react(_ key: String, target: MessageActionTarget) {
        Task {
            do { try await matrix.toggleReaction(target, key: key) } catch is CancellationError {} catch {
                if matrix.isCurrentMessageAction(target) { matrix.errorMessage = MatrixService.safeError(error) }
            }
        }
    }

    private func retrySend(_ message: ChatMessage) {
        guard sendActions.insert(message.id).inserted else { return }
        let account = matrix.notificationSessionID
        Task {
            defer { sendActions.remove(message.id) }
            guard matrix.notificationSessionID == account else { return }
            do { try await matrix.retryMessage(message) } catch {
                if matrix.notificationSessionID == account, matrix.selectedRoomID == message.roomID {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
    }

    private func cancelSend(_ message: ChatMessage) {
        guard sendActions.insert(message.id).inserted else { return }
        let account = matrix.notificationSessionID
        Task {
            defer { sendActions.remove(message.id) }
            guard matrix.notificationSessionID == account else { return }
            do {
                let cancelled = try await matrix.cancelMessage(message)
                if !cancelled, matrix.notificationSessionID == account, matrix.selectedRoomID == message.roomID {
                    matrix.errorMessage = "Too late to cancel; the message may have sent."
                }
            } catch {
                if matrix.notificationSessionID == account, matrix.selectedRoomID == message.roomID {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
    }

    private func loadHistory(forward: Bool = false) {
        guard !loadingHistory else { return }
        loadingHistory = true
        let session = matrix.notificationSessionID
        let selection = matrix.timelineSelectionID
        Task {
            defer { loadingHistory = false }
            guard matrix.selectedRoomID == room.id, matrix.notificationSessionID == session,
                matrix.timelineSelectionID == selection
            else { return }
            do {
                if thread {
                    guard let threadRootID else { throw MatrixServiceError.noRoom }
                    _ = try await matrix.loadMoreThread(rootID: threadRootID)
                } else if forward {
                    _ = try await matrix.loadMoreForward()
                } else {
                    _ = try await matrix.loadMore()
                }
            } catch is CancellationError {} catch {
                // A thread says so in its own banner.
                if !thread, matrix.notificationSessionID == session, matrix.timelineSelectionID == selection {
                    matrix.errorMessage = MatrixService.safeError(error)
                }
            }
        }
    }
}

/// Whether the timeline offers a way to its newest message, and how many new ones are below; apart from the timeline,
/// so a count that changes redraws only the button.
@Observable @MainActor private final class JumpState {
    var recent: Int?
}

/// Over the composer: back to the reply whose quote was followed, and to the newest message.
private struct JumpButtons: View {
    @Environment(\.metrics) private var m
    let state: JumpState
    let reply: TimelineMemory.Anchor?
    let onBack: (TimelineMemory.Anchor) -> Void
    let onRecent: () -> Void

    var body: some View {
        // Side by side, or one over the other where a narrow pane has no room for that.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: m.sp8) { buttons }
            VStack(alignment: .trailing, spacing: m.sp8) { buttons }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(Motion.overlay, value: reply)
        .animation(Motion.overlay, value: state.recent == nil)
    }

    private var transition: AnyTransition { Motion.isReduced ? .opacity : .opacity.combined(with: .offset(y: m(6))) }

    @ViewBuilder private var buttons: some View {
        if let reply {
            Button {
                onBack(reply)
            } label: {
                JumpLabel(title: "Back to reply", symbol: "arrow.uturn.backward")
            }
            .buttonStyle(.row).transition(transition)
        }
        ZStack(alignment: .trailing) {
            if let new = state.recent {
                Button(action: onRecent) { recent(new) }.buttonStyle(.row).transition(transition)
            } else if reply != nil {
                // Its place is kept, so the way back stays under the pointer as it comes.
                recent(0).hidden()
            }
        }
    }

    private func recent(_ new: Int) -> JumpLabel {
        let title = new == 0 ? "Jump to recent" : "\(UnreadBadge.label(new)) new message\(new == 1 ? "" : "s")"
        return JumpLabel(title: title, symbol: "arrow.down", isNew: new > 0)
    }
}

private struct JumpLabel: View {
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    let title: String
    let symbol: String
    var isNew = false

    var body: some View {
        let colors = appearance.colors
        Label(title, systemImage: symbol).font(m.font(.subheadline, .semibold)).monospacedDigit().lineLimit(1)
            .fixedSize()
            .foregroundStyle(isNew ? colors.onAccent : colors.textPrimary)
            .padding(.horizontal, m.sp16).padding(.vertical, m.sp8)
            .background(isNew ? colors.accentFill : colors.overlay, in: Capsule())
            .overlay(Capsule().strokeBorder(isNew ? colors.accentFill : colors.borderStrong, lineWidth: 1))
            .elevation(.e2, cornerRadius: m.sp20, drawsBorder: false)
    }
}

/// Lays the messages out once per change, and pins the "New messages" line to the first unread event as the
/// conversation opens, so reading does not move the line and nothing arriving while it's open adds one. An unread
/// conversation that opens before its read marker takes the line from the fully-read event it opened at.
@MainActor final class TimelineLayoutCache {
    private var input: (messages: [ChatMessage], unread: String?, groups: Bool, repliesLine: Int?, now: Date)?
    /// What each message lies on, by event; those on the ground have none. Compact density and threads have no sheets.
    var sheets: [String: MessageSheet] { showsSheets ? laid : [:] }
    private var laid: [String: MessageSheet] = [:]
    private var showsSheets = false
    /// The messages whose place is settled until the conversation is opened again: neither reading nor an edit moves
    /// one between the ground and a sheet.
    private var settled = Set<String>()
    private var openedAt = Date.distantFuture
    /// The reader has been at the newest message since the last one came past them, so they have seen the sheets.
    private var beenBack = false
    private var rows: [TimelineLayout.Row] = []
    private var unreadBoundary: String?
    private var opened = false
    /// The newest confirmed (or only) event present when partial cached rows first arrived without their unread anchor,
    /// plus its timestamp cutoff in case an opening local echo is later cancelled before backfill lands.
    private var openedNewestEventID: String?
    private var openedCutoff: Date?
    /// Everything a timeline's entries show besides the rows; the timeline redraws for many changes that touch none.
    struct EntryInputs: Equatable {
        var rows: [TimelineLayout.Row]
        var now: Date
        var hasOlder: Bool
        var reachedStart: Bool
        var reading: Bool
        var openFailed: Bool
        var hasNewer: Bool
        var loadingHistory: Bool
        var welcome: TimelineWelcome
        var pinned: [String]
        var savedIDs: Set<String>
        var highlighted: String?
        var sendFailures: [SendQueueMessageKey: MessageSendFailure]
        var waitingToReconnect: Bool
        var externalFailure: Bool
        var pendingSendActions: Set<SendQueueMessageKey>
        var sendActions: Set<String>
        var collapsedMedia: Set<String>
        var unreadThreadRootIDs: Set<String>
        var sheets: [String: MessageSheet]
    }
    private var entryInputs: EntryInputs?
    private var entries: [TimelineEntry] = []

    /// The same array, and so a cheap comparison for the table, until an input changes.
    func entries(for inputs: EntryInputs, build: () -> [TimelineEntry]) -> [TimelineEntry] {
        if inputs != entryInputs {
            entries = build()
            entryInputs = inputs
        }
        return entries
    }

    /// A cache serves one timeline, so `threadRootEventID` never changes under it. The reader is `present` while they
    /// can read what shows, and `watching` while what comes is read as it comes.
    func rows(
        _ messages: [ChatMessage], firstUnreadEventID: String?, unreadAnchor: String? = nil,
        present: Bool = true, watching: Bool = false, clock: Date = Date(), me: String? = nil, groups: Bool,
        threadRootEventID: String? = nil, repliesLine: Int? = nil, now: Date
    ) -> [TimelineLayout.Row] {
        // Once this batch is laid: what it brings past the reader, such as after sleep, they see from now on.
        defer { if watching { beenBack = true } }
        if !opened, !messages.isEmpty {
            if openedNewestEventID == nil {
                let confirmed = messages.last { !$0.isSystem && $0.eventID.hasPrefix("$") }
                openedNewestEventID = confirmed?.eventID ?? messages.last(where: { !$0.isSystem })?.eventID
                openedCutoff = confirmed?.timestamp ?? messages.last(where: { !$0.isSystem })?.timestamp
            }
            let ceiling: Int? =
                openedNewestEventID.flatMap { id in messages.lastIndex { $0.eventID == id } }
                ?? openedCutoff.flatMap { cutoff in messages.lastIndex { $0.timestamp <= cutoff } }
            if let firstUnreadEventID,
                let unreadIndex = messages.firstIndex(where: { $0.eventID == firstUnreadEventID }),
                let ceiling, unreadIndex <= ceiling
            {
                opened = true
                unreadBoundary = firstUnreadEventID
            } else if let unreadAnchor {
                if let anchor = messages.firstIndex(where: { $0.eventID == unreadAnchor }) {
                    opened = true
                    // The read marker can land after the messages; it would go before the next one someone else sent.
                    let afterAnchor = anchor + 1
                    if let ceiling, afterAnchor <= ceiling {
                        unreadBoundary =
                            messages[afterAnchor...ceiling].first { !$0.isSystem && $0.senderID != me }?.eventID
                    }
                }
            } else {
                opened = true
            }
        }
        if let input, input.groups == groups, input.unread == unreadBoundary, input.repliesLine == repliesLine,
            input.now == now, input.messages == messages
        {
            return rows
        }
        showsSheets = groups && threadRootEventID == nil
        if showsSheets {
            lay(
                messages, present: present, watching: watching, clock: clock, unread: firstUnreadEventID, me: me,
                now: now)
        }
        rows = TimelineLayout.rows(
            messages, unreadBoundaryEventID: unreadBoundary, groups: groups, threadRootEventID: threadRootEventID,
            repliesLine: repliesLine, sheets: sheets, now: now, calendar: .current, locale: .current)
        input = (messages, unreadBoundary, groups, repliesLine, now)
        return rows
    }

    /// Settles what the messages that just came lie on. One that comes in front of the reader is read as it comes, so
    /// only what comes past them is new. Once they have seen that and left, the next to come is what's new, and the
    /// sheets before it are read.
    private func lay(
        _ messages: [ChatMessage], present: Bool, watching: Bool, clock: Date, unread firstUnread: String?,
        me: String?, now: Date
    ) {
        openedAt = min(openedAt, now)
        let name = me.map(MatrixID.localpart)
        var unread = false
        for message in messages where !message.isSystem {
            // What comes late, sent before the conversation opened, goes by the server's marker as it is now.
            unread = unread || message.eventID == unreadBoundary || message.eventID == firstUnread
            // A sheet is for what someone wrote to the reader, so their own never has one. A deleted message has nothing
            // left to read, and one still encrypted may yet turn out long.
            guard message.senderID != me, !message.isRedacted, message.kind != "m.room.encrypted",
                message.showsMessageBody
            else {
                // A deleted one keeps the name under it.
                laid[message.eventID] = message.isRedacted && laid[message.eventID] != nil ? .read : nil
                settled.remove(message.eventID)
                continue
            }
            guard !settled.contains(message.eventID) else { continue }
            let arrived = message.timestamp > openedAt
            if opened || arrived { settled.insert(message.eventID) }
            // One sent a while ago, as after sleep or a lost connection, came past the reader too.
            let live = clock.timeIntervalSince(message.timestamp) < TimelineTableCoordinator.justSent
            let seen = arrived && watching && live
            if arrived, !seen {
                if beenBack, !present || !live { laid = laid.mapValues { _ in .read } }
                beenBack = false
            }
            guard arrived ? !seen : unread else {
                laid[message.eventID] = nil
                continue
            }
            // HTML was rendered as it arrived; plain text is worth it only where it may name the reader.
            let plain =
                message.formattedBody == nil
                && !(message.body.utf8.contains { $0 == UInt8(ascii: "@") || $0 == UInt8(ascii: ":") }
                    && ["@room", name].contains { $0.map(message.body.contains) ?? false })
            let runs =
                plain
                ? [MessageBodyRun(text: message.body)]
                : MessageBodyRenderer.shared.render(body: message.body, formattedBody: message.formattedBody).runs
            laid[message.eventID] = MessageSheet.of(runs, me: me)
        }
    }
}

/// What a message row does when someone acts on it, bound to that message by the timeline.
struct MessageRowActions {
    var openProfile: (() -> Void)?
    var thread: () -> Void = {}
    /// Opens the thread from its replies link.
    var openReplies: () -> Void = {}
    /// Opens the thread's timeline ahead of a click on its replies.
    var prepareThread: () -> Void = {}
    var reply: () -> Void = {}
    var save: () -> Void = {}
    /// Nil while the message cannot take a reaction.
    var react: ((String) -> Void)?
    var openReactions: (() -> Void)?
    /// Nil when the message can't be forwarded.
    var forward: (() -> Void)?
    var retrySend: () -> Void = {}
    var cancelSend: () -> Void = {}
    /// Built when a menu opens (a right-click, the toolbar's ellipsis, the text's own menu), never at rest.
    var menu: () -> [MessageMenuCommand] = { [] }
}

/// A message as the timeline shows it at rest. Menus, the reaction picker and confirmations live with the timeline
/// and are made when someone asks for them.
struct MessageRow: View {
    @EnvironmentObject var appearance: AppearanceStore
    let message: ChatMessage
    var grouped = false
    /// Immediately follows an attachment row from the same sender, so it needs structural breathing space above it.
    var followsAttachment = false
    /// The sheet it lies on, which the timeline draws under the row, and whether it stands apart from a message on the
    /// ground above.
    var sheet: MessageSheet? = nil
    var apart = false
    var isThread = false
    var own = false
    var highlighted = false
    var isSaved = false
    var isPinned = false
    var hasUnreadReplies = false
    var sendFailure: MessageSendFailure? = nil
    var sendWaitStatus: SendWaitStatus? = nil
    /// When the picture of a grid that `sendWaitStatus` is about was sent.
    var waitingSince: Date? = nil
    var sendBusy = false
    /// The timeline tracks the pointer for all rows, so hover never resets when a row's values change.
    var hovered = false
    /// See `TimelineRow.watched`.
    var watched = false
    /// Precomputed by the timeline's layout; formatted here only for rows shown elsewhere.
    var timeLabel: String? = nil
    /// Ticks by the time: whether someone has read it, and who, for the tooltip.
    var seen: (read: Bool, tooltip: String?)? = nil
    var avatar: AvatarView? = nil
    /// The thread's last replier, in the replies bar.
    var replierAvatar: AvatarView? = nil
    var replyPreview: ReplyPreviewView? = nil
    var attachment: AttachmentView? = nil
    var linkCard: LinkCardView? = nil
    /// In place of `attachment`, with what each picture carries on the picture.
    var photos: PhotoGrid? = nil
    var actions = MessageRowActions()
    /// Where each reaction sits while the row is hovered, for the timeline's tooltip naming who reacted.
    var reactionFrame: ((String, CGRect) -> Void)? = nil
    @State private var lastLine = LastLine()
    @Environment(\.metrics) private var m
    @Environment(\.mentions) private var mentions
    private var colors: AppColors { appearance.colors }
    private var pendingSend: Bool { own && message.sendState != "sent" }
    private var sending: Bool { pendingSend && sendFailure == nil }
    private var pendingMutation: Bool { own && !pendingSend && message.pendingChange != nil }
    private var effectiveWaitStatus: SendWaitStatus? {
        if let sendWaitStatus { return sendWaitStatus }
        if sending { return .sending }
        if pendingMutation {
            return message.pendingChange == .deleting ? .deleting : .savingEdit
        }
        return nil
    }
    private var compact: Bool { appearance.density == .compact }
    /// On a tint, where the time needs more contrast.
    private var emphasized: Bool { highlighted || sheet == .mention }
    private var time: String { timeLabel ?? message.timestamp.formatted(.dateTime.hour().minute()) }
    private var gutterTime: String {
        TimelineLayout.gutterTime(message.timestamp, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }
    private var fullTime: String {
        TimelineLayout.fullTime(message.timestamp, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }
    private var space: Space {
        Self.space(
            m, grouped: grouped, compact: compact, followsAttachment: followsAttachment, sheet: sheet != nil,
            apart: apart)
    }
    var body: some View {
        let space = space
        let band = RoundedRectangle(cornerRadius: sheet == nil ? m.radius : m.radiusLarge)
        layout
            .frame(maxWidth: m(ConversationGrid.rowWidth))
            .background {
                // A cell shows another message after a scroll; that one's highlight starts afresh, never fading in.
                band.fill(colors.jumpHighlight).opacity(highlighted ? 1 : 0)
                    .animation(highlighted ? nil : Motion.highlight, value: highlighted).id(message.id)
                    .padding(.horizontal, m.sp8).padding(.top, space.above).padding(.bottom, space.below)
            }
            .background {
                // A cell showing another message starts afresh.
                Color.clear.hoverFill(
                    hovered, sheet == nil || sheet == .read ? colors.groundHover(thread: isThread) : colors.sheetHover,
                    in: band
                )
                .id(message.id)
                .padding(.horizontal, m.sp8).padding(.top, space.above).padding(.bottom, space.below)
            }
            .conversationRow(m, isThread: isThread)
            .contentShape(Rectangle())
    }
    private var compactGutter: CGFloat { m(42) }
    private var compactGap: CGFloat { m.sp8 }
    private var compactRail: CGFloat { compactGutter + compactGap }
    private var layout: some View {
        let gutter = m(ConversationGrid.gap(thread: isThread))
        return content(gutter: gutter)
            .padding(.horizontal, m.conversationInset(thread: isThread))
            .padding(.top, space.above + space.top)
            .padding(.bottom, space.bottom + space.below)
    }
    /// Pinned and saved, after the time on a header and in the gutter of a row without one, where they come and go
    /// without moving anything.
    @ViewBuilder private var marks: some View {
        if isPinned {
            Image(systemName: "pin.fill").font(m.font(.subheadline)).foregroundStyle(colors.textSecondary)
                // The needle hangs below the line and would make a header taller.
                .frame(height: m.nsFont(.subheadline).pointSize)
                .help("Pinned").accessibilityLabel("Pinned")
        }
        if isSaved {
            Image(systemName: "bookmark.fill").font(m.font(.subheadline)).foregroundStyle(colors.accent)
                .help("Saved for later").accessibilityLabel("Saved for later")
        }
    }
    /// Where the hovered row's buttons go in its band: beside its first line, or down the whole of a one-line row.
    static func toolbarBand(_ m: Metrics, band: CGRect, firstLine: CGRect) -> CGRect {
        let end = firstLine.maxY + m(5)
        let bottom = band.maxY - end < m.sp4 ? band.maxY : end
        return CGRect(x: band.minX, y: band.minY, width: band.width, height: bottom - band.minY)
    }
    /// The space a row keeps around its content: inside the band its hover, a jump and its sheet fill, and past that
    /// band, so the band sits evenly around what it marks.
    struct Space: Equatable {
        var above, top, bottom, below: CGFloat
    }
    /// Between two rows, more than a blank line leaves between two paragraphs of one message, and more again above a
    /// new sender. The space under a row on the ground is always the same: grouping can change as history arrives, and
    /// the text keeps its distance from the next row.
    static func space(
        _ m: Metrics, grouped: Bool, compact: Bool, followsAttachment: Bool = false, sheet: Bool = false,
        apart: Bool = false
    ) -> Space {
        if compact { return Space(above: 0, top: m(5), bottom: m(5), below: 0) }
        if sheet { return Space(above: m(apart ? 12 : 4), top: m(10), bottom: m(11), below: m(4)) }
        return Space(above: grouped && !followsAttachment ? 0 : m(8), top: m(6), bottom: m(6), below: 0)
    }
    @ViewBuilder private func content(gutter: CGFloat) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: m.sp2) {
                if !message.isRedacted, let replyPreview {
                    replyPreview.id(message.id).rowPart().padding(.leading, compactRail)
                }
                HStack(alignment: .top, spacing: compactGap) {
                    Text(gutterTime)
                        .font(m.font(.subheadline)).monospacedDigit().lineLimit(1)
                        .foregroundStyle(colors.textTertiary)
                        .help(fullTime).rowPart()
                        .overlay(alignment: .leading) {
                            HStack(spacing: m.sp2) {
                                if let status = effectiveWaitStatus {
                                    SendingClock(sentAt: waitingSince ?? message.timestamp, status: status)
                                }
                                marks
                            }
                            .fixedSize().rowPart()
                            .frame(width: 0, alignment: .trailing)
                            .offset(x: -m.sp4)
                        }
                        .frame(width: compactGutter, alignment: .trailing)
                        .padding(.top, m.sp2)
                    VStack(alignment: .leading, spacing: m.sp2) {
                        compactBody
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, isThread ? m(4) : 0)
                }
                .overlay(alignment: .topTrailing) {
                    if let seen, !pendingSend {
                        ReadTicks(read: seen.read).help(seen.tooltip ?? "")
                            .fixedSize().rowPart()
                            .frame(width: 0, alignment: .leading)
                            .offset(x: isThread ? -m(2) : m(2), y: m.sp2)
                    }
                }
                if !message.isRedacted {
                    messageExtras.padding(.leading, compactRail)
                }
            }
        } else {
            HStack(alignment: .top, spacing: gutter) {
                if grouped || !appearance.showAvatars {
                    // One line: a wrap would grow the row on hover.
                    Text(hovered ? gutterTime : "").font(m.font(.subheadline)).monospacedDigit().lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(emphasized ? colors.textSecondary : colors.textTertiary)
                        .help(fullTime)
                        // With or without the time in it, so the wallpaper doesn't come and go under the pointer.
                        .frame(width: m.avatar, alignment: .trailing).rowPart()
                        .contentTransition(.opacity)
                        .overlay(alignment: .trailing) {
                            if grouped {
                                HStack(spacing: m.sp4) {
                                    if let status = effectiveWaitStatus {
                                        SendingClock(sentAt: waitingSince ?? message.timestamp, status: status)
                                    }
                                    marks
                                }
                                .fixedSize()
                                // Hidden rather than gone, or the clock would count its delay again after a hover.
                                .opacity(hovered ? 0 : 1)
                            }
                        }
                        .animation(Motion.hover(hovered), value: hovered).id(message.id)
                        .padding(.top, m.sp2)
                } else {
                    Button {
                        actions.openProfile?()
                    } label: {
                        avatar ?? AvatarView(name: message.senderName, size: m.avatar)
                    }.buttonStyle(.row).disabled(actions.openProfile == nil).linkCursor().help(
                        "View \(message.senderName)’s profile"
                    ).rowPart().padding(.top, m.sp2)
                }
                VStack(alignment: .leading, spacing: m.sp2) {
                    if !grouped {
                        HStack(alignment: .firstTextBaseline, spacing: m(6)) {
                            Button {
                                actions.openProfile?()
                            } label: {
                                Text(message.senderName).font(m.font(.body, .semibold))
                                    .foregroundStyle(colors.textPrimary).lineLimit(1)
                            }.buttonStyle(.row).disabled(actions.openProfile == nil).linkCursor()
                                .help("View \(message.senderName)’s profile").accessibilityLabel(message.senderName)
                            Text(time).font(m.font(.subheadline)).monospacedDigit()
                                .foregroundStyle(emphasized ? colors.textSecondary : colors.textTertiary)
                                .lineLimit(1).layoutPriority(1).help(fullTime)
                            if let seen, !pendingSend {
                                ReadTicks(read: seen.read).help(seen.tooltip ?? "")
                            }
                            marks
                            if let status = effectiveWaitStatus {
                                SendingClock(
                                    sentAt: waitingSince ?? message.timestamp, status: status, showsBlockedLabel: true)
                            }
                        }.rowPart()
                    }
                    if !message.isRedacted, let replyPreview { replyPreview.id(message.id).rowPart() }
                    ReactionTrail(
                        lastLine: endsInText ? lastLine : nil, line: m.lineHeight(.reading), spacing: m.sp4,
                        gap: m.sp8, above: m(5)
                    ) {
                        VStack(alignment: .leading, spacing: m.sp2) {
                            messageText
                            if !message.isRedacted { media }
                        }
                        if showsReactions { reactions }
                    }
                    if !message.isRedacted { underReactions }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    @ViewBuilder private var compactBody: some View {
        if !message.isRedacted && message.kind != "m.room.encrypted" && message.showsMessageBody {
            NativeMessageBody(
                messageID: message.id, body: message.body, formattedBody: message.formattedBody,
                edited: message.isEdited, senderName: message.senderName, onOpenSender: actions.openProfile,
                menuCommands: actions.menu
            )
        } else {
            Button {
                actions.openProfile?()
            } label: {
                Text(message.senderName).font(m.font(.reading, .semibold))
                    .foregroundStyle(colors.textPrimary).lineLimit(1).truncationMode(.tail)
            }.buttonStyle(.row).disabled(actions.openProfile == nil).linkCursor().help("View profile").rowPart()
            if message.isRedacted || message.kind == "m.room.encrypted" || message.isEdited {
                messageText
            }
        }
    }
    @ViewBuilder private var messageText: some View {
        if message.isRedacted {
            Text(ChatMessage.deletedBody).italic().font(m.font(.reading)).foregroundStyle(colors.textSecondary)
                .rowPart()
        } else {
            if message.kind == "m.room.encrypted" {
                // One quiet line per message; the header offers the recovery key once for all of them.
                Label(message.body, systemImage: "lock").font(m.font(.body)).italic()
                    .foregroundStyle(colors.textSecondary).rowPart()
            } else if message.showsMessageBody {
                NativeMessageBody(
                    messageID: message.id, body: message.body, formattedBody: message.formattedBody,
                    edited: message.isEdited, lastLine: lastLine, menuCommands: actions.menu
                )
            }
            if message.isEdited && (!message.showsMessageBody || message.kind == "m.room.encrypted") {
                Text("(edited)").font(m.font(.subheadline)).foregroundStyle(colors.textSecondary).rowPart()
            }
        }
    }
    @ViewBuilder private var messageExtras: some View {
        media
        if showsReactions { WrappingRow(spacing: m.sp4) { reactions }.padding(.top, m(3)) }
        underReactions
    }
    @ViewBuilder private var media: some View {
        // A reused cell shows another message: a download or preview in flight must not carry over.
        if let photos {
            photos.rowPart().padding(.top, m(6)).id(message.id)
        } else {
            if let attachment { attachment.rowPart().padding(.top, m(6)).id(message.id) }
            if let linkCard { linkCard.rowPart().padding(.top, m(6)).id(message.id) }
        }
    }
    /// A grid's pictures carry their own.
    private var showsReactions: Bool { !message.isRedacted && photos == nil && !message.reactions.isEmpty }
    private var endsInText: Bool {
        showsReactions && attachment == nil && linkCard == nil && message.showsMessageBody
            && message.kind != "m.room.encrypted"
            && NativeMessageBody.endsInText(body: message.body, formattedBody: message.formattedBody)
    }
    @ViewBuilder private var underReactions: some View {
        if photos == nil, !isThread, let count = message.replyCount, count > 0 {
            ThreadRepliesBar(
                count: count, lastReply: message.lastReply, avatar: replierAvatar, isUnread: hasUnreadReplies,
                prepare: actions.prepareThread, action: actions.openReplies
            ).rowPart().padding(.top, m.sp4)
        }
        if pendingSend, let failure = sendFailure {
            undelivered(failure)
        }
    }
    private func undelivered(_ failure: MessageSendFailure) -> some View {
        VStack(alignment: .leading, spacing: m.sp4) {
            HStack(alignment: .firstTextBaseline, spacing: m.sp12) {
                Label("Not delivered", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(colors.destructive)
                if failure.canRetry {
                    Button("Retry", action: actions.retrySend).buttonStyle(.textLink)
                }
                Button("Delete", role: .destructive, action: actions.cancelSend).buttonStyle(.textLink)
            }.disabled(sendBusy).overlay(alignment: .trailing) {
                if sendBusy {
                    DelayedProgress().padding(.leading, m.sp8).frame(width: 0, alignment: .leading)
                }
            }
            // A network failure needs only Retry; the others say what to do first.
            if failure.kind != .recoverable {
                Text(failure.message).foregroundStyle(colors.textSecondary)
            }
        }.font(m.font(.subheadline)).rowPart().padding(.top, m.sp2)
    }

    @ViewBuilder private var reactions: some View {
        // A reused cell shows another message: nothing still easing may carry over to it.
        Group {
            ForEach(message.reactions, id: \.key) { reaction in
                Button {
                    actions.react?(reaction.key)
                } label: {
                    ReactionChip(mine: reaction.mine) {
                        Text(EmojiCatalog.presented(reaction.key)).font(m.font(.body)).lineLimit(1)
                        RollingCount(count: reaction.count).font(m.font(.subheadline, .semibold)).monospacedDigit()
                            .foregroundStyle(reaction.mine ? colors.accent : colors.textSecondary)
                            .animation(watched && !Motion.isReduced ? Motion.arrival : nil, value: reaction.count)
                    }
                }.buttonStyle(.chip).disabled(actions.react == nil)
                    .accessibilityLabel(
                        reaction.tooltip(me: mentions.me) { id in mentions.members.first { $0.id == id }?.name }
                    )
                    .background {
                        // Only the hovered row says where its reactions are, so rows at rest do no work for the tooltip.
                        if hovered, let reactionFrame {
                            Color.clear.onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .named(TimelineRow.space))
                            } action: {
                                reactionFrame(reaction.key, $0)
                            }
                        }
                    }.modifier(GrowsIn(watched))
                    // The place it grows into, not every size on the way.
                    .rowPart()
            }
            // Shown on hover only, in space it always has, as Slack does.
            Button {
                actions.openReactions?()
            } label: {
                ReactionChip(mine: false) {
                    Image(systemName: "face.smiling").font(m.font(.body)).foregroundStyle(colors.textSecondary)
                }
            }.buttonStyle(.chip).disabled(actions.openReactions == nil).help("Add reaction").rowPart()
                .opacity(hovered ? 1 : 0).animation(Motion.hover(hovered), value: hovered)
                .allowsHitTesting(hovered).accessibilityHidden(!hovered)
        }.id(message.id)
    }
}

/// A quiet channel system notice (member invite/join/leave/removal, channel rename, or topic update), aligned to the
/// conversation grid without hover toolbars, grouping, or message actions.
struct SystemNoticeRow: View {
    let message: ChatMessage
    var timeLabel: String? = nil
    var isThread = false
    var onOpenProfile: ((String, ChatUser?) -> Void)? = nil

    @Environment(\.metrics) private var m
    @Environment(\.mentions) private var mentions
    @EnvironmentObject private var appearance: AppearanceStore

    private var colors: AppColors { appearance.colors }
    private var compact: Bool { appearance.density == .compact }
    private var time: String { timeLabel ?? message.timestamp.formatted(.dateTime.hour().minute()) }
    private var gutterTime: String {
        TimelineLayout.gutterTime(message.timestamp, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }
    private var fullTime: String {
        TimelineLayout.fullTime(message.timestamp, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }

    var body: some View {
        let memberNames = Dictionary(mentions.members.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let segments = message.systemEvent?.segments(members: memberNames) ?? [.text(message.body)]
        let symbol = message.systemEvent?.symbolName ?? "info.circle"
        Group {
            if compact {
                HStack(alignment: .top, spacing: m.sp8) {
                    Text(gutterTime)
                        .font(m.font(.subheadline)).monospacedDigit().lineLimit(1)
                        .foregroundStyle(colors.textTertiary)
                        .help(fullTime).rowPart()
                        .frame(width: m(42), alignment: .trailing)
                        .padding(.top, m(1))
                    noticeText(segments: segments, includeTime: false)
                }
                .padding(.vertical, m.sp2)
            } else {
                HStack(alignment: .top, spacing: m(ConversationGrid.gap(thread: isThread))) {
                    Image(systemName: symbol)
                        .font(m.font(.caption))
                        .foregroundStyle(colors.textTertiary).rowPart()
                        .frame(width: m.avatar, alignment: .trailing)
                        .padding(.top, m(2))
                        .accessibilityHidden(true)
                    noticeText(segments: segments, includeTime: true).help(fullTime)
                }
                .padding(.vertical, m(5))
            }
        }
        .padding(.horizontal, m.conversationInset(thread: isThread))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func noticeText(segments: [RoomSystemEvent.Segment], includeTime: Bool) -> some View {
        let attributed = Self.attributed(
            segments: segments, time: includeTime ? time : nil, m: m, colors: colors,
            linkable: onOpenProfile != nil)
        return Text(attributed)
            .lineSpacing(m.lineSpacing(.body)).rowPart()
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(
                \.openURL,
                OpenURLAction { url in
                    guard let userID = Self.personID(from: url), let onOpenProfile else { return .discarded }
                    let member = mentions.members.first { $0.id == userID }
                    let fallbackName =
                        segments.compactMap { segment -> String? in
                            if case .person(let id, let name) = segment, id == userID { return name }
                            return nil
                        }.first ?? DisplayNames.name(userID, member: nil)
                    onOpenProfile(userID, member ?? ChatUser(id: userID, name: fallbackName))
                    return .handled
                })
    }

    static func attributed(
        segments: [RoomSystemEvent.Segment], time: String?, m: Metrics, colors: AppColors, linkable: Bool
    ) -> AttributedString {
        var result = AttributedString()
        for segment in segments {
            switch segment {
            case .person(let id, let name):
                var run = AttributedString(name)
                run.font = m.font(.body, .medium)
                run.foregroundColor = colors.textPrimary
                if linkable, let url = personURL(id) { run.link = url }
                result.append(run)
            case .text(let value):
                var run = AttributedString(value)
                run.font = m.font(.body)
                run.foregroundColor = colors.textSecondary
                result.append(run)
            }
        }
        if let time, !time.isEmpty {
            var stamp = AttributedString("  \(time)")
            stamp.font = m.font(.subheadline).monospacedDigit()
            stamp.foregroundColor = colors.textTertiary
            result.append(stamp)
        }
        return result
    }

    static func personURL(_ userID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "slatrix-person"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "id", value: userID)]
        return components.url
    }

    static func personID(from url: URL) -> String? {
        guard url.scheme == "slatrix-person", url.host == "open",
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        return components.queryItems?.first(where: { $0.name == "id" })?.value
    }
}

/// Slack's clock for a send, edit or deletion still going after a few seconds. Lives inline on the header or gutter so
/// a wait-status transition never changes the row's height.
private struct SendingClock: View {
    let sentAt: Date
    let status: SendWaitStatus
    var showsBlockedLabel = false
    @State private var shown: Bool
    @State private var appeared = Date()
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    /// An edit or deletion starts long after its message was sent, as the clock joins the row.
    private var since: Date { status.isChange ? appeared : sentAt }

    init(sentAt: Date, status: SendWaitStatus, showsBlockedLabel: Bool = false) {
        self.sentAt = sentAt
        self.status = status
        self.showsBlockedLabel = showsBlockedLabel
        // A message that has been sending a while, or is waiting on reconnect or an earlier failure, shows at once.
        _shown = State(initialValue: status.showsImmediately || !status.isChange && Self.shows(sentAt))
    }

    private static func shows(_ since: Date) -> Bool {
        LoadingPresentation.showsSendingClock(sendingFor: .seconds(Date().timeIntervalSince(since)))
    }

    var body: some View {
        let visible = status.showsImmediately || shown
        let iconColor = status == .blockedByEarlierFailure ? appearance.colors.warning : appearance.colors.textSecondary
        HStack(alignment: .firstTextBaseline, spacing: m.sp4) {
            Image(systemName: "clock").foregroundStyle(iconColor)
            if showsBlockedLabel && status == .blockedByEarlierFailure {
                Text(status.label).foregroundStyle(appearance.colors.textSecondary).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(m.font(.subheadline))
        .opacity(visible ? 1 : 0).help(status.label).accessibilityHidden(!visible)
        .accessibilityElement(children: .ignore).accessibilityLabel(status.label)
        .task(id: "\(since.timeIntervalSinceReferenceDate)|\(status.showsImmediately)") {
            shown = status.showsImmediately || Self.shows(since)
            guard !shown else { return }
            let left = LoadingPresentation.sendingClockDelay - .seconds(Date().timeIntervalSince(since))
            try? await Task.sleep(for: left)
            if !Task.isCancelled { shown = status.showsImmediately || Self.shows(since) }
        }
    }
}

/// A reaction's pill: 22 pt, or as tall as the line of text it stands in. Gray at rest; yours are tinted with an accent
/// edge.
private struct ReactionChip<Content: View>: View {
    let mine: Bool
    @ViewBuilder let content: Content
    @State private var hovering = false
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    var body: some View {
        let colors = appearance.colors
        // The emoji and its count on one baseline: centered frames put the count low, as an emoji's line is taller.
        HStack(alignment: .firstTextBaseline, spacing: m.sp4) { content }.padding(.horizontal, m.sp8)
            .frame(minHeight: 0, idealHeight: m(22), maxHeight: .infinity)
            .background(mine ? colors.accentTint : colors.sunken, in: Capsule())
            .overlay {
                Capsule().fill(colors.hover).opacity(hovering ? 1 : 0)
                    .animation(Motion.hover(hovering), value: hovering)
            }
            .overlay {
                Capsule().strokeBorder(mine ? colors.accentLine : .clear, lineWidth: 1)
            }
            .animation(Motion.overlay, value: hovering)
            .onHover { hovering = $0 }
    }
}

/// A reaction added while the reader watches grows into its place.
private struct GrowsIn: ViewModifier {
    @State private var shown: Bool
    init(_ grows: Bool) { _shown = State(initialValue: !grows) }
    func body(content: Content) -> some View {
        content.scaleEffect(shown || Motion.isReduced ? 1 : 0.85).opacity(shown ? 1 : 0)
            .onAppear { if !shown { withAnimation(Motion.arrival) { shown = true } } }
    }
}

/// A count whose number rolls up to a higher one and down to a lower one when it animates.
private struct RollingCount: View, Animatable {
    private let count: Int
    private var shown: Double
    var animatableData: Double {
        get { shown }
        set { shown = newValue }
    }

    init(count: Int) {
        self.count = count
        shown = Double(count)
    }

    var body: some View {
        let rolling = shown != Double(count)
        let low = shown.rounded(.down)
        // As wide as the number it lands on from the start.
        Text("\(count)").fixedSize().opacity(rolling ? 0 : 1).overlay {
            if rolling {
                GeometryReader { geometry in
                    ForEach([low, low + 1], id: \.self) { number in
                        let away = number - shown
                        Text("\(Int(number))").fixedSize().offset(y: away * geometry.size.height * 0.6)
                            .opacity(1 - abs(away))
                    }
                }
            }
        }
    }
}

/// A message and its reactions, its other views: after the last word where they all fit on that line, or else in lines of
/// their own under the message.
private struct ReactionTrail: Layout {
    /// Nil where what ends the message is no line of text.
    let lastLine: LastLine?
    /// How tall a line of the message is, and so a reaction in it: the first one adds no height.
    let line: CGFloat
    /// Between reactions, before the first one on the last line, and over them on their own.
    let spacing, gap, above: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (message, reactions) = frames(proposal, subviews)
        let bottom = beside(message, reactions) ? message.maxY : reactions.last?.maxY ?? message.maxY
        return CGSize(width: max(message.width, reactions.map(\.maxX).max() ?? 0), height: bottom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (message, reactions) = frames(ProposedViewSize(width: bounds.width, height: nil), subviews)
        for (view, frame) in zip(subviews, [message] + reactions) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size))
        }
    }

    /// The first reaction on a line of its own starts below the message.
    private func beside(_ message: CGRect, _ reactions: [CGRect]) -> Bool {
        reactions.first.map { $0.minY < message.maxY } ?? true
    }

    private func frames(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (message: CGRect, reactions: [CGRect]) {
        guard let body = subviews.first else { return (.zero, []) }
        // Measuring the message finds where its last line ends.
        let message = CGRect(
            origin: .zero, size: body.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)))
        let chips = subviews.dropFirst()
        let width = proposal.width ?? .infinity
        if !chips.isEmpty, let end = lastLine?[width] {
            var x = end.x + gap
            let beside = chips.map { chip in
                let frame = CGRect(
                    x: x, y: message.maxY - end.up - line / 2, width: chip.sizeThatFits(.unspecified).width,
                    height: line)
                x = frame.maxX + spacing
                return frame
            }
            if x - spacing <= width { return (message, beside) }
        }
        let below = WrappingRow(spacing: spacing).frames(width: width, chips).frames
        return (message, below.map { $0.offsetBy(dx: 0, dy: message.maxY + above) })
    }
}

/// Its views in lines as wide as the column, as Slack wraps reactions, so none is ever squeezed.
struct WrappingRow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        frames(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: proposal.width ?? bounds.width, subviews).frames) {
            let origin = CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY)
            view.place(at: origin, proposal: ProposedViewSize(frame.size))
        }
    }

    fileprivate func frames(
        width: CGFloat, _ subviews: some Collection<LayoutSubview>
    ) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var origin = CGPoint.zero
        var size = CGSize.zero
        for view in subviews {
            // Never wider than the column: a pill with a long custom key truncates it instead.
            let ideal = view.sizeThatFits(.unspecified).width
            let fit = view.sizeThatFits(ProposedViewSize(width: min(ideal, width), height: nil))
            if origin.x > 0, origin.x + fit.width > width { origin = CGPoint(x: 0, y: size.height + spacing) }
            frames.append(CGRect(origin: origin, size: fit))
            origin.x += fit.width + spacing
            size = CGSize(width: max(size.width, origin.x - spacing), height: max(size.height, origin.y + fit.height))
        }
        return (frames, size)
    }
}

/// The replies bar: who replied last, how many replies and when. Hovering fills it with an opaque elevated surface
/// and offers the thread, at the same height, fitting its content without stretching across the window.
struct ThreadRepliesBar: View {
    static let maxWidth: CGFloat = 340
    let count: Int
    let lastReply: ThreadReply?
    let avatar: AvatarView?
    var isUnread = false
    let prepare: () -> Void
    let action: () -> Void
    @State var hovering = false
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m.radius)
        let replyWord = count == 1 ? "reply" : "replies"
        Button(action: action) {
            FitWidthLayout(max: m(Self.maxWidth)) {
                HStack(spacing: m.sp8) {
                    if let avatar { avatar }
                    Text("\(count) \(replyWord)").font(m.font(.body, .semibold))
                        .foregroundStyle(colors.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    // Keep both labels in one ZStack so hovering near the trailing edge never shrinks the hit box under
                    // the pointer.
                    ZStack(alignment: .leading) {
                        if let lastReply {
                            Text(ThreadReply.lastReplyText(lastReply.timestamp, now: Date())).font(m.font(.body))
                                .foregroundStyle(colors.textSecondary)
                                .lineLimit(1).truncationMode(.tail)
                                .opacity(hovering ? 0 : 1)
                        }
                        HStack(spacing: m.sp8) {
                            Text("View thread").font(m.font(.body)).foregroundStyle(colors.textSecondary)
                                .lineLimit(1).truncationMode(.tail)
                            Image(systemName: "chevron.right").font(m.font(.subheadline, .semibold))
                                .foregroundStyle(colors.textSecondary)
                                .offset(x: hovering && !Motion.isReduced ? m(2.5) : 0)
                        }
                        .opacity(hovering ? 1 : 0)
                    }
                    // Last, so reading the thread takes the dot and moves nothing.
                    if isUnread { Circle().fill(colors.accent).frame(width: m(6), height: m(6)) }
                }
                .lineLimit(1).padding(.horizontal, m.sp8)
                .frame(minHeight: m(26), alignment: .leading)
                .background(hovering ? colors.overlay : .clear, in: shape)
                .overlay(shape.strokeBorder(hovering ? colors.border : .clear, lineWidth: 1))
                .surfaceSheen(cornerRadius: m.radius, active: hovering)
                .animation(Motion.overlay, value: hovering)
            }
        }.buttonStyle(.chip)
            .onHover {
                hovering = $0
                if $0 { prepare() }
            }
            .accessibilityLabel(
                isUnread ? "\(count) \(replyWord), unread, view thread" : "\(count) \(replyWord), view thread"
            )
            // The face lines up with the text above; the hover box reaches past it.
            .padding(.leading, -m.sp8)
    }
}

struct RowPartFrames: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

private struct ReportsRowPartsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Set by `TimelineRow.reportsParts`.
    var reportsRowParts: Bool {
        get { self[ReportsRowPartsKey.self] }
        set { self[ReportsRowPartsKey.self] = newValue }
    }
}

private struct RowPart: ViewModifier {
    @Environment(\.reportsRowParts) private var reports
    func body(content: Content) -> some View {
        content.background {
            if reports {
                GeometryReader {
                    let frame = $0.frame(in: .named(TimelineRow.space))
                    Color.clear.preference(key: RowPartFrames.self, value: frame.isEmpty ? [] : [frame])
                }
            }
        }
    }
}

extension View {
    /// Something in a row that no message's buttons cover or keep the pointer from. Message text answers for itself, line by line.
    func rowPart() -> some View { modifier(RowPart()) }
}

/// The button under the pointer, by its column. The timeline tracks the pointer for the toolbar as it does for rows.
@Observable @MainActor final class ToolbarAim {
    private(set) var column: Int?
    /// The pointer is above or below the buttons, having come for them: they take its click there.
    private(set) var reaching = false

    func aim(at column: Int?, reaching: Bool) {
        if self.column != column { self.column = column }
        if self.reaching != reaching { self.reaching = reaching }
    }
}

/// A hovered message's buttons: three one-click reactions, a hairline divider, then add reaction, reply in thread, save
/// and more. Slack hangs them over the row above; here they sit inside their own row on purpose, so reaching for them
/// never leaves the message, and hang as a card only where the row's first line has no room.
struct MessageToolbar: View {
    /// A square button of the small bars over files and media.
    static let button: CGFloat = 24
    /// A button's width; the next one starts where it ends.
    static let column: CGFloat = 32
    /// The visible hover shape in a column.
    private static let shape = CGSize(width: 28, height: 26)
    /// Between the card's sides and its buttons.
    static let cardPadding: CGFloat = 3
    static let cardHeight: CGFloat = 30

    private struct Item {
        var symbol: String?
        var emoji = ""
        let label: String
        let action: () -> Void
    }

    let quick: [String]
    let isThread: Bool
    let isSaved: Bool
    /// A message still sending offers only its menu.
    let pending: Bool
    let actions: MessageRowActions
    /// The band the buttons fill in their row, and how far down it the line beside them is centered.
    struct Band: Equatable {
        var height: CGFloat
        var line: CGFloat
    }
    /// Nil hangs the buttons as a card.
    var band: Band? = nil
    /// How far above and below them a click still counts for a pointer reaching for one.
    var reach: CGFloat = 0
    var aim = ToolbarAim()
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    /// Left out, not dimmed, while the message can't take a reaction: a faded emoji looks broken.
    private var reactions: [Item] {
        guard !pending, let react = actions.react else { return [] }
        return quick.map { emoji in
            Item(
                emoji: EmojiCatalog.presented(emoji), label: "React with \(EmojiCatalog.shortcode(for: emoji))",
                action: { react(emoji) })
        }
    }
    private var commands: [Item] {
        guard !pending else { return [] }
        var items: [Item] = []
        if let openReactions = actions.openReactions {
            items.append(Item(symbol: "face.smiling", label: "Find another reaction", action: openReactions))
        }
        if !isThread { items.append(Item(symbol: "text.bubble", label: "Reply in thread", action: actions.thread)) }
        items.append(
            Item(
                symbol: isSaved ? "bookmark.fill" : "bookmark", label: isSaved ? "Remove from Later" : "Save for later",
                action: actions.save))
        return items
    }
    /// How many buttons there are, the menu included.
    var columns: Int { reactions.count + commands.count + 1 }

    var body: some View {
        let divided = reactions.count
        let items = reactions + commands
        let buttons = HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.label) { column, item in
                Button(action: item.action) {
                    face {
                        if let symbol = item.symbol { Image(systemName: symbol) } else { Text(item.emoji) }
                    }
                }
                .buttonStyle(style(column)).help(item.label).accessibilityLabel(item.label)
                .overlay(alignment: .leading) {
                    if column == divided, divided > 0 {
                        Rectangle().fill(appearance.colors.borderStrong).frame(width: 1, height: m(15))
                            .offset(y: lineOffset).allowsHitTesting(false)
                    }
                }
            }
            Menu {
                NativeMessageMenuCommands(commands: actions.menu())
            } label: {
                face { Image(systemName: "ellipsis") }
            }.menuStyle(.button).buttonStyle(style(items.count)).menuIndicator(.hidden)
                .help("More actions")
                .accessibilityLabel("More actions")
        }.foregroundStyle(appearance.colors.textSecondary)
        Group {
            if band == nil {
                buttons.padding(.horizontal, m(Self.cardPadding))
                    .background {
                        Color.clear.floatingToolbarSurface(cornerRadius: m(9)).padding(
                            .vertical, aim.reaching ? reach : 0)
                    }
            } else {
                buttons
            }
        }.padding(.vertical, aim.reaching ? 0 : reach)
    }

    private func face(@ViewBuilder _ label: () -> some View) -> some View {
        label().font(m.font(.body)).frame(width: m(Self.shape.width), height: faceHeight)
    }

    /// Centered on the line, so in a short band the shape is as tall as fits around it.
    private var faceHeight: CGFloat {
        let full = m(Self.shape.height)
        return band.map { min(full, 2 * min($0.line, $0.height - $0.line) - m(1)) } ?? full
    }

    /// How far the line sits below the buttons' middle.
    private var lineOffset: CGFloat { band.map { $0.line - $0.height / 2 } ?? 0 }

    private func style(_ column: Int) -> ColumnButtonStyle {
        // Only while reached for: a menu opens under its button's frame, and VoiceOver outlines it.
        let height = (band?.height ?? m(Self.cardHeight)) + (aim.reaching ? 2 * reach : 0)
        return ColumnButtonStyle(
            size: CGSize(width: m(Self.column), height: height),
            offset: lineOffset, cornerRadius: m(6), hovered: aim.column == column)
    }
}

/// A button that takes clicks across its whole column, around a small hover shape.
private struct ColumnButtonStyle: ButtonStyle {
    let size: CGSize
    /// How far the shape sits below the column's middle.
    let offset: CGFloat
    let cornerRadius: CGFloat
    let hovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        IconButtonStyle(cornerRadius: cornerRadius, brightensOnHover: true, hovered: hovered)
            .makeBody(configuration: configuration)
            .offset(y: offset)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
    }
}

/// The toolbar for the hovered row, with the account's recent emoji; it redraws when they change.
struct HoveredMessageToolbar: View {
    let entry: TimelineMessageEntry
    let context: TimelineRowContext
    var band: MessageToolbar.Band? = nil
    var reach: CGFloat = 0
    var aim = ToolbarAim()
    var body: some View {
        if let appearance = context.appearance {
            // Observe async pin-permission updates only in the active hover toolbar so resting rows never redraw.
            let _ = context.pinPermission.allowed
            toolbar.environment(\.metrics, context.metrics).environmentObject(appearance)
        }
    }
    var toolbar: MessageToolbar? {
        guard let matrix = context.matrix else { return nil }
        let message = entry.message
        return MessageToolbar(
            quick: EmojiRecents.quick(matrix.recentEmoji), isThread: context.isThread, isSaved: entry.saved,
            pending: message.senderID == matrix.user?.id && message.sendState != "sent",
            actions: context.actions(for: entry, target: context.actionTarget(for: message)), band: band, reach: reach,
            aim: aim)
    }
}

extension TimelineRowContext {
    func actionTarget(for message: ChatMessage) -> MessageActionTarget? {
        let surface: MessageActionTarget.Surface? = isThread ? threadRootID.map { .thread(rootID: $0) } : .conversation
        return surface.flatMap { matrix?.captureMessageAction(message: message, surface: $0) }
    }

    func actions(for row: TimelineMessageEntry, target: MessageActionTarget?) -> MessageRowActions {
        let message = row.message
        var actions = MessageRowActions(
            openProfile: onOpenProfile.map { open in
                {
                    open(
                        message.senderID,
                        ChatUser(id: message.senderID, name: message.senderName, avatarURL: message.avatarURL))
                }
            },
            thread: { self.onThread(message) }, openReplies: { self.onOpenReplies(message) },
            prepareThread: { self.matrix?.prepareThread(message) },
            reply: { self.onReply(message) }, save: { self.onSave(message) },
            react: target.map { target in { self.onReact(target, $0) } },
            openReactions: target.map { target in
                {
                    guard self.matrix?.isCurrentMessageAction(target) == true else { return }
                    self.onPickEmoji(EmojiPick { self.onReact(target, $0) })
                }
            },
            forward: onForward.flatMap { forward in
                guard let target, ForwardMessageContent.supports(message) else { return nil }
                return { forward(target) }
            },
            retrySend: { self.onRetrySend(message) }, cancelSend: { self.onCancelSend(message) })
        actions.menu = { [actions] in self.menu(row, target: target, actions: actions) }
        return actions
    }

    /// What VoiceOver offers on a message besides its menu.
    func accessibilityCommands(for row: TimelineMessageEntry, actions: MessageRowActions) -> [MessageMenuCommand] {
        if row.message.senderID == matrix?.user?.id && row.message.sendState != "sent" {
            return [MessageMenuCommand(id: "cancel-send", title: "Cancel sending…", perform: actions.cancelSend)]
        }
        var commands: [MessageMenuCommand] = []
        if !isThread {
            commands.append(MessageMenuCommand(id: "thread", title: "Reply in thread", perform: actions.thread))
        }
        commands += [
            MessageMenuCommand(
                id: "reaction", title: "Add reaction", isEnabled: actions.openReactions != nil,
                perform: { actions.openReactions?() }),
            MessageMenuCommand(
                id: "save", title: row.saved ? "Remove from Later" : "Save for later", perform: actions.save),
        ]
        return commands
    }

    private func menu(_ row: TimelineMessageEntry, target: MessageActionTarget?, actions: MessageRowActions)
        -> [MessageMenuCommand]
    {
        let message = row.message
        let own = message.senderID == matrix?.user?.id
        let copyText = MessageMenuCommand(
            id: MessageMenuCommand.copyTextID, title: "Copy text",
            perform: { [members = matrix?.members ?? []] in
                // The text as shown, so a mention copies as "@Name", never as its link or ID.
                let rendered = MessageBodyRenderer.shared.render(
                    body: message.body, formattedBody: message.formattedBody, revealSpoilers: true)
                let runs = MessageBodyRenderer.named(rendered.runs) { id in members.first { $0.id == id }?.name }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(runs.map(\.text).joined(), forType: .string)
            })
        var commands: [MessageMenuCommand] = []
        if own && message.sendState != "sent" {
            if let failure = row.sendFailure, failure.canRetry {
                commands.append(
                    MessageMenuCommand(
                        id: "retry-send", title: "Retry", isEnabled: !row.sendBusy, perform: actions.retrySend))
            }
            commands.append(copyText)
            commands.append(
                MessageMenuCommand(
                    id: "cancel-send", title: row.sendFailure == nil ? "Cancel sending…" : "Delete message…",
                    isEnabled: !row.sendBusy, isDestructive: true, perform: actions.cancelSend))
            return commands
        }
        if let openProfile = actions.openProfile {
            commands.append(MessageMenuCommand(id: "profile", title: "View profile", perform: openProfile))
            commands.append(MessageMenuCommand(id: "profile-divider", title: "", isSeparator: true))
        }
        commands.append(
            MessageMenuCommand(
                id: "reaction", title: "Add reaction…", isEnabled: actions.openReactions != nil,
                perform: { actions.openReactions?() }))
        if !isThread {
            commands.append(MessageMenuCommand(id: "thread", title: "Reply in thread", perform: actions.thread))
        }
        commands += [
            MessageMenuCommand(id: "reply", title: "Reply", perform: actions.reply),
            MessageMenuCommand(
                id: "save", title: row.saved ? "Remove from Later" : "Save for later", perform: actions.save),
        ]
        if onForward != nil, ForwardMessageContent.supports(message) {
            commands.append(
                MessageMenuCommand(
                    id: "forward", title: "Forward…", isEnabled: actions.forward != nil,
                    perform: { actions.forward?() }))
        }
        if let onTogglePin {
            commands.append(
                MessageMenuCommand(
                    id: "pin", title: row.pinned ? "Unpin from conversation" : "Pin to conversation",
                    isEnabled: self.canPin && (row.pinned || !message.isRedacted) && message.eventID.hasPrefix("$"),
                    perform: { onTogglePin(message) }))
        }
        let link = permalinkTarget(for: message)
        let copying = copyingLinkFormat(message.eventID)
        commands += [
            copyText,
            MessageMenuCommand(
                id: "copy-link", title: copying == .web ? "Copying link…" : "Copy link",
                isEnabled: link != nil && copying == nil, perform: { if let link { self.onCopyLink(link, .web) } }),
            MessageMenuCommand(
                id: "copy-direct-link", title: copying == .direct ? "Copying link…" : "Copy direct link",
                isEnabled: link != nil && copying == nil, perform: { if let link { self.onCopyLink(link, .direct) } }),
        ]
        if own && !message.isRedacted {
            commands.append(MessageMenuCommand(id: "edit-divider", title: "", isSeparator: true))
            if message.supportsCaptionEditing, let onEditCaption {
                commands.append(
                    MessageMenuCommand(
                        id: "edit-caption", title: "Edit caption…", isEnabled: target != nil,
                        perform: { if let target { onEditCaption(target) } }))
            }
            if message.supportsTextEditing {
                commands.append(
                    MessageMenuCommand(
                        id: "edit", title: "Edit message", isEnabled: target != nil,
                        perform: { if let target { self.onEdit(target) } }))
            }
            commands.append(
                MessageMenuCommand(
                    id: "delete", title: "Delete message…", isEnabled: target != nil, isDestructive: true,
                    perform: { if let target { self.onDelete(target) } }))
        }
        return commands
    }

    private func canAct(on message: ChatMessage) -> Bool {
        canAct && message.eventID.hasPrefix("$") && message.sendState == "sent" && !message.isRedacted
    }

    /// Actions for a resting row: captures the SDK action target only when the user actually interacts or opens a menu,
    /// so evaluating `TimelineRow.body` never subscribes cells to `messages`, `threadMessages` or action context.
    func rowActions(for row: TimelineMessageEntry) -> MessageRowActions {
        let message = row.message
        let actionable = canAct(on: message)
        var actions = MessageRowActions(
            openProfile: onOpenProfile.map { open in
                {
                    open(
                        message.senderID,
                        ChatUser(id: message.senderID, name: message.senderName, avatarURL: message.avatarURL))
                }
            },
            thread: { self.onThread(message) }, openReplies: { self.onOpenReplies(message) },
            prepareThread: { self.matrix?.prepareThread(message) },
            reply: { self.onReply(message) }, save: { self.onSave(message) },
            react: actionable
                ? { emoji in
                    guard let target = self.actionTarget(for: message) else { return }
                    self.onReact(target, emoji)
                } : nil,
            openReactions: actionable
                ? {
                    guard let target = self.actionTarget(for: message),
                        self.matrix?.isCurrentMessageAction(target) == true
                    else { return }
                    self.onPickEmoji(EmojiPick { self.onReact(target, $0) })
                } : nil,
            forward: onForward.flatMap { send in
                guard actionable, ForwardMessageContent.supports(message) else { return nil }
                return {
                    guard let target = self.actionTarget(for: message) else { return }
                    send(target)
                }
            },
            retrySend: { self.onRetrySend(message) }, cancelSend: { self.onCancelSend(message) })
        actions.menu = {
            let target = self.actionTarget(for: message)
            return self.actions(for: row, target: target).menu()
        }
        return actions
    }

    func rowAttachmentActions(for message: ChatMessage) -> AttachmentActions {
        let actionable = canAct(on: message)
        return AttachmentActions(
            open: { self.onOpenMedia(message) },
            forward: actionable && ForwardMessageContent.supports(message)
                ? onForward.map { send in
                    {
                        guard let target = self.actionTarget(for: message) else { return }
                        send(target)
                    }
                } : nil,
            copyLink: { if let link = self.permalinkTarget(for: message) { self.onCopyLink(link, .web) } },
            inlineVideo: matrix.flatMap { matrix in inlineVideo?.slot(message, matrix: matrix, in: self) },
            inlineAudio: matrix.flatMap { matrix in inlineAudio?.slot(message, matrix: matrix, in: self) })
    }

    func attachmentActions(for message: ChatMessage, target: MessageActionTarget?) -> AttachmentActions {
        AttachmentActions(
            open: { self.onOpenMedia(message) },
            forward: ForwardMessageContent.supports(message)
                ? target.flatMap { target in self.onForward.map { forward in { forward(target) } } } : nil,
            copyLink: { if let link = self.permalinkTarget(for: message) { self.onCopyLink(link, .web) } },
            inlineVideo: matrix.flatMap { matrix in inlineVideo?.slot(message, matrix: matrix, in: self) },
            inlineAudio: matrix.flatMap { matrix in inlineAudio?.slot(message, matrix: matrix, in: self) })
    }

    private func permalinkTarget(for message: ChatMessage) -> MessagePermalinkTarget? {
        guard let matrix else { return nil }
        let surface: MessageActionTarget.Surface
        if isThread {
            guard let rootID = matrix.messageActionContext.readyThreadID else { return nil }
            surface = .thread(rootID: rootID)
        } else {
            surface = .conversation
        }
        return matrix.captureMessagePermalink(message: message, surface: surface)
    }
}

/// Measured heights of the floating header and composer bars over a timeline, pushed synchronously to the table in
/// `TimelineUnderBars`'s layout pass before the table places or opens.
@MainActor final class TimelineBarInsets {
    private(set) var current = EdgeInsets()
    private(set) var measured = false
    var onChange: ((EdgeInsets) -> Void)?

    func update(_ new: EdgeInsets) {
        let changed = !measured || new.top != current.top || new.bottom != current.bottom
        current = new
        measured = true
        if changed { onChange?(new) }
    }
}

private struct TimelineBarInsetsKey: EnvironmentKey {
    static let defaultValue: TimelineBarInsets? = nil
}

extension EnvironmentValues {
    var timelineBarInsets: TimelineBarInsets? {
        get { self[TimelineBarInsetsKey.self] }
        set { self[TimelineBarInsetsKey.self] = newValue }
    }
}

/// Height of floating cards above the composer (reply banner, attachment draft status, mention menu) so `Jump to recent`
/// stays clear of them without resizing the timeline's bottom inset.
struct ComposerAccessoryHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ComposerAccessoryHeightEnvironmentKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension EnvironmentValues {
    var composerAccessoryHeight: CGFloat {
        get { self[ComposerAccessoryHeightEnvironmentKey.self] }
        set { self[ComposerAccessoryHeightEnvironmentKey.self] = newValue }
    }
}

/// Measures the floating header and composer bars before placing the timeline under them, so the table receives its
/// real insets synchronously before its first `open()`.
private struct TimelineBarsLayout: Layout {
    let onMeasure: @MainActor (EdgeInsets) -> Void

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return proposal.replacingUnspecifiedDimensions() }
        return first.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 3 else {
            for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
            return
        }
        let barProposal = ProposedViewSize(width: bounds.width, height: bounds.height)
        let headerSize = subviews[1].sizeThatFits(barProposal)
        let footerSize = subviews[2].sizeThatFits(barProposal)
        if bounds.width > 0 && bounds.height > 0 {
            let measured = EdgeInsets(top: headerSize.height, leading: 0, bottom: footerSize.height, trailing: 0)
            MainActor.assumeIsolated { onMeasure(measured) }
        }
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        subviews[1].place(
            at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: headerSize.height))
        subviews[2].place(
            at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
            proposal: ProposedViewSize(width: bounds.width, height: footerSize.height))
    }
}

/// A timeline with its header over its top and its composer over its bottom, floating so rows scroll under both. Their
/// heights, tracked here as the composer grows, keep the timeline's own view of the screen between them.
struct TimelineUnderBars<Timeline: View, Header: View, Footer: View>: View {
    @State private var insets = EdgeInsets()
    @State private var barInsets = TimelineBarInsets()
    @State private var accessoryHeight: CGFloat = 0
    let timeline: (EdgeInsets) -> Timeline
    @ViewBuilder let header: Header
    @ViewBuilder let footer: Footer

    var body: some View {
        TimelineBarsLayout(onMeasure: measured) {
            timeline(insets)
                .environment(\.timelineBarInsets, barInsets)
                .environment(\.composerAccessoryHeight, accessoryHeight)
            ZStack(alignment: .top) { header }
            ZStack(alignment: .bottom) { footer }
                .onPreferenceChange(ComposerAccessoryHeightKey.self) { accessoryHeight = $0 }
        }
        .coordinateSpace(.named(WallpaperBackground.pane))
    }

    private func measured(_ new: EdgeInsets) {
        barInsets.update(new)
        if insets != new { DispatchQueue.main.async { insets = new } }
    }
}
