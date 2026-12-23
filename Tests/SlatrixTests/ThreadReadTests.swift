import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

struct ThreadReadPolicyTests {
    private static let identity = ThreadReadIdentity(
        accountID: "@reader:example.org", sessionID: UUID(), roomID: "!read:example.org", timelineID: UUID(),
        rootID: "$root", threadSelectionID: UUID(), presentationID: UUID())
    private static let visible = ThreadReadContext(
        identity: identity, eventID: "$reply", isPresented: true, isReady: true, isAtBottom: true,
        isWindowActive: true, isWindowVisible: true, isWindowUnoccluded: true)

    // capability: thread.read-state
    @Test("The latest reply of a ready thread scrolled to the bottom of a visible window is read")
    func visibleBottomIsRead() {
        #expect(
            ThreadReadPolicy.target(Self.visible) == ThreadReadReceiptTarget(identity: Self.identity, eventID: "$reply")
        )
    }

    enum Hidden: String, CaseIterable, CustomTestStringConvertible {
        case paneClosed, stillLoading, scrolledUp, appInactive, windowHidden, windowOccluded, sheetOpen
        case markedUnread, noReadyThread, localEcho, noEvent, covered
        var testDescription: String { rawValue }
        func apply(to context: inout ThreadReadContext) {
            switch self {
            case .paneClosed: context.isPresented = false
            case .stillLoading: context.isReady = false
            case .scrolledUp: context.isAtBottom = false
            case .appInactive: context.isWindowActive = false
            case .windowHidden: context.isWindowVisible = false
            case .windowOccluded: context.isWindowUnoccluded = false
            case .sheetOpen: context.hasModal = true
            case .markedUnread: context.manualUnreadHeld = true
            case .noReadyThread: context.identity = nil
            case .localEcho: context.eventID = "transaction"
            case .noEvent: context.eventID = nil
            case .covered: context.isCovered = true
            }
        }
    }

    @Test("A thread the user cannot actually see is not marked read", arguments: Hidden.allCases)
    func hiddenThreadIsNotRead(reason: Hidden) {
        var context = Self.visible
        reason.apply(to: &context)
        #expect(ThreadReadPolicy.target(context) == nil)
    }

    // capability: thread.read-state
    @Test("A thread summary bar is unread only when another person replied after stored receipts and local reads")
    func summaryUnreadPolicy() {
        let me = "@reader:example.org"
        let reply = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 5))
        let ownReply = ThreadReply(
            senderID: me, senderName: "Reader", avatarURL: nil, timestamp: Date(timeIntervalSince1970: 5))
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: nil, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil))
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: ownReply, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil))
        #expect(
            ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil))
        #expect(
            ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: 4_000, unthreadedReceiptMs: 3_000))
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: 5_000, unthreadedReceiptMs: nil))
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: 4_000, unthreadedReceiptMs: 6_000))
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil,
                locallyReadAt: Date(timeIntervalSince1970: 5)))
        #expect(
            ThreadReadPolicy.isSummaryUnread(
                lastReply: reply, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil,
                locallyReadAt: Date(timeIntervalSince1970: 4)))

        // Event-ID matching distinguishes same-millisecond replies and clears exact matches when lookup fails.
        let replyA = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 5), eventID: "$rA")
        let replyB = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 5), eventID: "$rB")
        #expect(
            !ThreadReadPolicy.isSummaryUnread(
                lastReply: replyA, ownUserID: me, threadReceiptMs: nil, unthreadedReceiptMs: nil,
                receiptEventIDs: ["$rA"]))
        #expect(
            ThreadReadPolicy.isSummaryUnread(
                lastReply: replyB, ownUserID: me, threadReceiptMs: 5_000, unthreadedReceiptMs: nil,
                receiptEventIDs: ["$rA"]))
    }

    // capability: threads.feed
    @Test("The sidebar Threads indicator follows workspace scope, mute state, and every thread unread source")
    func sidebarThreadsUnreadIndicator() {
        var roomA = ChatRoom(id: "!a:example.org", name: "Alpha")
        roomA.spaceIDs = ["!space-1"]
        var roomB = ChatRoom(id: "!b:example.org", name: "Beta")
        roomB.spaceIDs = ["!space-2"]
        var muted = ChatRoom(id: "!m:example.org", name: "Muted", muted: true)
        muted.spaceIDs = ["!space-1"]
        let rooms = [roomA, roomB, muted]

        let replyOtherSpace = ActivityItem(
            id: "other", roomID: "!b:example.org", eventID: "$r1", roomName: "Beta",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: false, threadRootID: "$root", kind: .message)
        let replyMuted = ActivityItem(
            id: "muted", roomID: "!m:example.org", eventID: "$r2", roomName: "Muted",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: "$root", kind: .message)
        let mentionMuted = ActivityItem(
            id: "muted-mention", roomID: "!m:example.org", eventID: "$r3", roomName: "Muted",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me",
            timestamp: Date(timeIntervalSince1970: 3), hasMention: true, threadRootID: "$root", kind: .message)
        let replyA = ActivityItem(
            id: "a-reply", roomID: "!a:example.org", eventID: "$r4", roomName: "Alpha",
            senderID: "@alice:example.org", senderName: "Alice", body: "Hi",
            timestamp: Date(timeIntervalSince1970: 4), hasMention: false, threadRootID: "$root", kind: .message)

        // Unread threads in another space or muted rooms without mentions stay quiet.
        #expect(
            !ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [replyOtherSpace, replyMuted],
                threadFeedUnreadRooms: ["!b:example.org", "!m:example.org"], openRoomID: "!m:example.org",
                openUnreadThreadRootIDs: ["$root"]))
        // An in-workspace activity reply lights Threads up until opened.
        #expect(
            ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [replyA], threadFeedUnreadRooms: [],
                openRoomID: nil, openUnreadThreadRootIDs: []))
        var openedA = replyA
        openedA.opened = true
        #expect(
            !ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [openedA], threadFeedUnreadRooms: [],
                openRoomID: nil, openUnreadThreadRootIDs: []))
        // A mention inside a muted room's thread still lights Threads up.
        #expect(
            ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [mentionMuted], threadFeedUnreadRooms: [],
                openRoomID: nil, openUnreadThreadRootIDs: []))
        // Cached thread feed unread rooms and open-room unread summaries each light Threads up.
        #expect(
            ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [], threadFeedUnreadRooms: ["!a:example.org"],
                openRoomID: nil, openUnreadThreadRootIDs: []))
        #expect(
            ThreadUnreadIndicator.hasUnreadThreads(
                workspaceID: "!space-1", rooms: rooms, activityItems: [], threadFeedUnreadRooms: [],
                openRoomID: "!a:example.org", openUnreadThreadRootIDs: ["$root"]))
    }
}

/// The window's Mark unread hold, which the read policy asks before each write.
@MainActor private final class Reader {
    var hold = ReadStateHold()
}

@MainActor
struct ThreadReadTests {
    /// A loaded thread on `$root` whose latest reply is `$reply`, in a room the user has joined.
    private func fixture() -> ActionFixture {
        let f = ActionFixture()
        f.service.user = ChatUser(id: "@reader:example.org", name: "Reader")
        f.service.messages = [f.message(f.rootID)]
        f.service.threadMessages = [f.message(f.rootID), f.message("$reply", inThread: true)]
        f.service.configureThreadReadForChecks(
            client: f.client, main: f.main, thread: f.thread, rootID: f.rootID, sessionID: f.session,
            selectionID: f.selection, threadID: f.threadLoad, ready: true)
        return f
    }
    private func target(_ f: ActionFixture) throws -> ThreadReadReceiptTarget {
        ThreadReadReceiptTarget(identity: try #require(f.service.threadReadIdentity), eventID: "$reply")
    }

    // capability: activity.badge
    @Test("A reply to an open thread counts in Activity until the reader sees it")
    func openThreadIsNotOpenedReply() {
        let f = fixture()
        f.service.activity.record(
            ActivityItem(
                id: "reply", roomID: f.roomID, eventID: "$late", roomName: "Actions", senderID: "@alice:example.org",
                senderName: "Alice", body: "Reply", timestamp: Date(), hasMention: false, threadRootID: f.rootID,
                kind: .message))
        #expect(ActivityBadge.count(rooms: [], items: f.service.activity.items) == 1)
    }

    @Test("A thread pane's report counts only for the thread ready to read, not one made before it was or for another")
    func reportBelongsToItsThread() throws {
        let f = fixture()
        let identity = try #require(f.service.threadReadIdentity)
        let newest = PaneReport(newestInView: "$reply", laidOut: "$reply")
        f.service.record(newest, thread: nil)
        #expect(f.service.shownThreadReport == nil)
        let reopened = ThreadReadIdentity(
            accountID: identity.accountID, sessionID: identity.sessionID, roomID: identity.roomID,
            timelineID: identity.timelineID, rootID: identity.rootID, threadSelectionID: identity.threadSelectionID,
            presentationID: UUID())
        f.service.record(newest, thread: identity)
        #expect(f.service.shownThreadReport == newest)
        // Late, from a pane on the same thread opened again.
        f.service.record(PaneReport(), thread: reopened)
        #expect(f.service.shownThreadReport == newest)
    }

    // capability: thread.open
    @Test("Opening a thread shows what is cached at once, and makes it readable only once its first page has loaded")
    func readyAfterInitialPage() async throws {
        let f = fixture()
        let root = f.message(f.rootID)
        f.thread.paginationGate.arm()
        defer { f.thread.paginationGate.release() }
        let opened = Recorder<Bool>()
        // Offline, the first page waits for the network indefinitely.
        let loading = Task {
            try await f.service.loadThread(root)
            opened.append(true)
        }
        #expect(await eventually { !opened.all.isEmpty })
        #expect(await eventually { f.thread.paginationGate.isWaiting })
        #expect(f.service.threadMessages == [root] && f.service.threadReadIdentity == nil)
        f.thread.paginationGate.release()
        try await loading.value
        #expect(await eventually { f.service.threadReadIdentity != nil })
        #expect(f.service.hasMoreThreadHistory)
        #expect(f.room.configurations.all.map(\.focus) == [.thread(rootEventId: f.rootID)])
    }

    @Test("A thread whose first page failed stays unread until a retry loads it, and sends no receipt")
    func failedFirstPageStaysUnready() async throws {
        let f = fixture()
        let root = f.message(f.rootID)
        f.thread.failsPagination = true
        try await f.service.loadThread(root)
        await #expect(throws: MatrixServiceError.self) { try await f.service.loadMoreThread(rootID: f.rootID) }
        #expect(f.service.threadReadIdentity == nil && f.service.threadMessages == [root])
        f.thread.failsPagination = false
        _ = try await f.service.loadMoreThread(rootID: f.rootID)
        #expect(f.service.threadReadIdentity != nil)
        #expect(f.thread.writes.all.isEmpty && f.main.writes.all.isEmpty)
    }

    @Test("A thread opened ahead of a click whose first page failed stays unread until a retry loads it")
    func failedPreparedPageStaysUnready() async throws {
        let f = ActionFixture(threadReady: false)
        f.service.user = ChatUser(id: "@reader:example.org", name: "Reader")
        let root = f.message(f.rootID)
        f.service.messages = [root]
        f.thread.failsPagination = true
        f.service.prepareThread(root)
        try await f.service.loadThread(root)
        f.service.setMessageActionThread(rootID: f.rootID)
        #expect(f.service.threadReadIdentity == nil)
        f.thread.failsPagination = false
        _ = try await f.service.loadMoreThread(rootID: f.rootID)
        #expect(f.service.threadReadIdentity != nil)
    }

    // capability: thread.read-state
    @Test("Reading a thread sends one read receipt on the thread timeline and nothing else")
    func sendsThreadReceiptOnce() async throws {
        let f = fixture()
        let target = try target(f)
        try await f.service.markVisibleThreadRead(target, isVisible: { true })
        try await f.service.markVisibleThreadRead(target, isVisible: { true })
        #expect(f.thread.writes.all == ["mark-read"])
        #expect(f.main.writes.all.isEmpty)
    }

    enum Staleness: String, CaseIterable, CustomTestStringConvertible {
        case session, threadReopened, notReady, newReply, undecryptable, left
        var testDescription: String { rawValue }
    }

    @Test("A thread receipt captured before its thread changed sends nothing", arguments: Staleness.allCases)
    func staleReceiptSendsNothing(change: Staleness) async throws {
        let f = fixture()
        let target = try target(f)
        switch change {
        case .session:
            f.session = UUID()
            f.configure()
        case .threadReopened: f.apply(.threadReopened)
        case .left: f.apply(.left)
        case .notReady:
            f.service.configureThreadReadForChecks(
                client: f.client, main: f.main, thread: f.thread, rootID: f.rootID, sessionID: f.session,
                selectionID: f.selection, threadID: f.threadLoad, ready: false)
        case .newReply: f.service.threadMessages.append(f.message("$unseen", inThread: true))
        case .undecryptable: f.service.threadMessages[1].kind = "m.room.encrypted"
        }
        await #expect(throws: CancellationError.self) {
            try await f.service.markVisibleThreadRead(target, isVisible: { true })
        }
        #expect(f.thread.writes.all.isEmpty)
    }

    @Test("A thread that stops being visible while its receipt waits behind another read sends nothing")
    func visibilityIsRecheckedAfterQueueing() async throws {
        let f = fixture()
        f.service.messages = [f.message(f.rootID)]
        let mainRead = ReadReceiptTarget(
            accountID: "@reader:example.org", sessionGeneration: f.session, timelineGeneration: f.selection,
            roomID: f.roomID, eventID: f.rootID)
        f.main.gate.arm()
        let blocking = Task { try await f.service.markVisibleRead(mainRead, isCurrent: { true }) }
        #expect(await eventually { f.main.gate.isWaiting })
        var asked = false
        var visible = true
        let target = try target(f)
        let queued = Task {
            try await f.service.markVisibleThreadRead(target) {
                asked = true
                return visible
            }
        }
        // The first visibility check has passed, so the receipt is now queued behind the main read.
        #expect(await eventually { asked })
        visible = false
        f.main.gate.release()
        try await blocking.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(f.thread.writes.all.isEmpty)
    }

    /// Reads the conversation, or the thread, retrying on `delays` while `isCurrent` holds.
    private func read(
        _ f: ActionFixture, inThread: Bool, delays: [Duration], isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        if inThread {
            try await f.service.markVisibleThreadRead(try target(f), retries: delays, isVisible: isCurrent)
        } else {
            try await f.service.markVisibleRead(
                ReadReceiptTarget(
                    accountID: "@reader:example.org", sessionGeneration: f.session, timelineGeneration: f.selection,
                    roomID: f.roomID, eventID: f.rootID), retries: delays, isCurrent: isCurrent)
        }
    }

    // capability: conversation.read
    @Test(
        "A receipt the server turned down goes again after each delay until one goes through", arguments: [false, true])
    func failedReceiptIsRetried(inThread: Bool) async throws {
        let f = fixture()
        let timeline = inThread ? f.thread : f.main
        timeline.failsNextWrites = 3
        try await read(f, inThread: inThread, delays: [.zero, .zero, .zero], isCurrent: { true })
        let fullyRead = inThread ? [] : ["fully:\(f.rootID)"]
        #expect(timeline.writes.all == Array(repeating: "mark-read", count: 4) + fullyRead)
    }

    @Test("A refused receipt is not sent again once the read policy no longer sends it", arguments: [false, true])
    func retryStopsWhenNoLongerCurrent(inThread: Bool) async throws {
        let f = fixture()
        let timeline = inThread ? f.thread : f.main
        timeline.failsNextWrites = 3
        var asked = 0
        await #expect(throws: CancellationError.self) {
            try await read(f, inThread: inThread, delays: [.zero, .zero, .zero]) {
                asked += 1
                return timeline.writes.all.isEmpty
            }
        }
        #expect(asked > 1 && timeline.writes.all == ["mark-read"])
    }

    @Test("Mark unread while a refused receipt goes again stops the writes after the one in flight")
    func markUnreadDuringRetry() async throws {
        let f = fixture()
        let target = ReadReceiptTarget(
            accountID: "@reader:example.org", sessionGeneration: f.session, timelineGeneration: f.selection,
            roomID: f.roomID, eventID: f.rootID)
        let context = ReadStateContext(
            accountID: target.accountID, sessionGeneration: f.session, timelineGeneration: f.selection,
            roomID: f.roomID, selectedRoomID: f.roomID, latestVisibleEventID: f.rootID, isJoined: true,
            isMainTimeline: true, isLiveTimeline: true, isCaughtUp: true, isAtBottom: true, isWindowActive: true,
            isWindowVisible: true, isWindowUnoccluded: true)
        let reader = Reader()
        f.main.failsNextWrites = 1
        f.main.gate.arm()
        let reading = Task {
            try await f.service.markVisibleRead(target, retries: [.zero]) {
                ReadStatePolicy.isCurrent(target, in: context, hold: reader.hold)
            }
        }
        #expect(await eventually { f.main.gate.isWaiting })
        // The first attempt fails; the retry's first write waits.
        f.main.gate.release()
        f.main.gate.arm()
        #expect(await eventually { f.main.gate.isWaiting && f.main.writes.all.count == 2 })
        reader.hold.markUnread(context)
        f.main.gate.release()
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(f.main.writes.all == ["mark-read", "mark-read"])
    }

    @Test("A thread closed and opened again has no report until its pane reports again")
    func reopenedThreadHasNoReport() throws {
        let f = fixture()
        let report = PaneReport(newestInView: "$reply", laidOut: "$reply")
        f.service.record(report, thread: try #require(f.service.threadReadIdentity))
        #expect(f.service.shownThreadReport == report)
        f.apply(.threadReopened)
        #expect(f.service.threadReadIdentity != nil)
        #expect(f.service.shownThreadReport == nil)
    }

    @Test("A receipt in flight when the thread is reopened finishes once and is not credited to the new pane")
    func inFlightReceiptAfterReopen() async throws {
        let f = fixture()
        let target = try target(f)
        f.thread.gate.arm()
        let reading = Task { try await f.service.markVisibleThreadRead(target, isVisible: { true }) }
        #expect(await eventually { f.thread.gate.isWaiting })
        f.apply(.threadReopened)
        f.thread.gate.release()
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(f.thread.writes.all == ["mark-read"])
    }

    // capability: conversation.read
    @Test("A reaction or unread count bump in an already-open conversation re-sends a read receipt without looping")
    func reactionOrUnreadIncreaseReacknowledgesOpenConversation() async throws {
        let f = fixture()
        let target = ReadReceiptTarget(
            accountID: "@reader:example.org", sessionGeneration: f.session, timelineGeneration: f.selection,
            roomID: f.roomID, eventID: f.rootID)
        try await f.service.markVisibleRead(target, retries: []) { true }
        #expect(f.main.writes.all == ["mark-read", "fully:\(f.rootID)"])

        // A second call with nothing new stays suppressed.
        let beforeToken = f.service.unreadAckToken
        try await f.service.markVisibleRead(target, retries: []) { true }
        #expect(f.main.writes.all.count == 2 && f.service.unreadAckToken == beforeToken)

        // Adding your own reaction never triggers a new receipt.
        var ownReaction = f.service.messages[0]
        ownReaction.reactions = [MessageReaction(key: "👍", count: 1, mine: true)]
        f.service.messages = [ownReaction]
        #expect(f.service.unreadAckToken == beforeToken)

        // Someone else's reaction on the latest (already-read) message bumps unreadAckToken and allows a new receipt.
        var otherReaction = ownReaction
        otherReaction.reactions = [MessageReaction(key: "👍", count: 2, mine: true)]
        f.service.messages = [otherReaction]
        #expect(f.service.unreadAckToken == beforeToken + 1)
        try await f.service.markVisibleRead(target, retries: []) { true }
        #expect(f.main.writes.all == ["mark-read", "fully:\(f.rootID)", "mark-read", "fully:\(f.rootID)"])

        // An unread count increase on the open room (e.g., reaction/edit on an earlier message) also re-arms once.
        let tokenBeforeRoom = f.service.unreadAckToken
        var room = ChatRoom(id: f.roomID, name: "Actions")
        f.service.rooms = [room]
        #expect(f.service.unreadAckToken == tokenBeforeRoom)
        room.unread = 1
        f.service.rooms = [room]
        #expect(f.service.unreadAckToken == tokenBeforeRoom + 1)
        // Clearing unread back to 0 must never bump the token again (no receipt loop).
        room.unread = 0
        f.service.rooms = [room]
        #expect(f.service.unreadAckToken == tokenBeforeRoom + 1)
    }

    // capability: thread.read-state
    @Test("A reaction from someone else in an already-open thread re-sends a thread read receipt")
    func reactionInOpenThreadReacknowledgesThread() async throws {
        let f = fixture()
        let target = try target(f)
        try await f.service.markVisibleThreadRead(target, retries: []) { true }
        #expect(f.thread.writes.all == ["mark-read"])

        let beforeToken = f.service.threadAckToken
        var reacted = f.service.threadMessages[1]
        reacted.reactions = [MessageReaction(key: "🔥", count: 1, mine: false)]
        f.service.threadMessages = [f.service.threadMessages[0], reacted]
        #expect(f.service.threadAckToken == beforeToken + 1)

        try await f.service.markVisibleThreadRead(target, retries: []) { true }
        #expect(f.thread.writes.all == ["mark-read", "mark-read"])
    }

    // capability: activity.badge
    @Test(
        "Reading a thread to the bottom marks older paginated-out Activity replies opened without consuming newer unrendered ones"
    )
    func markVisibleThreadReadClearsAllThreadActivityItems() async throws {
        let f = fixture()
        f.service.threadMessages[1].timestamp = Date(timeIntervalSince1970: 1_000)
        f.service.activity.record(
            ActivityItem(
                id: "older-reply", roomID: f.roomID, eventID: "$paginated-out", roomName: "Actions",
                senderID: "@alice:example.org", senderName: "Alice", body: "Older reply",
                timestamp: Date(timeIntervalSince1970: 500), hasMention: false, threadRootID: f.rootID, kind: .message))
        f.service.activity.record(
            ActivityItem(
                id: "newer-reply", roomID: f.roomID, eventID: "$not-in-timeline-yet", roomName: "Actions",
                senderID: "@alice:example.org", senderName: "Alice", body: "Newer reply",
                timestamp: Date(timeIntervalSince1970: 2_000), hasMention: false, threadRootID: f.rootID, kind: .message
            ))
        f.service.activity.record(
            ActivityItem(
                id: "other-thread-reply", roomID: f.roomID, eventID: "$other-reply", roomName: "Actions",
                senderID: "@alice:example.org", senderName: "Alice", body: "Other thread",
                timestamp: Date(timeIntervalSince1970: 500), hasMention: false, threadRootID: "$other-root",
                kind: .message))
        #expect(ActivityBadge.count(rooms: [], items: f.service.activity.items) == 3)

        try await f.service.markVisibleThreadRead(try target(f), retries: []) { true }

        #expect(f.service.activity.items.first { $0.id == "older-reply" }?.opened == true)
        #expect(f.service.activity.items.first { $0.id == "newer-reply" }?.opened == false)
        #expect(f.service.activity.items.first { $0.id == "other-thread-reply" }?.opened == false)
        #expect(ActivityBadge.count(rooms: [], items: f.service.activity.items) == 2)
    }

    // capability: thread.read-state
    @Test(
        "A thread with no remote reply from anyone else sends no threaded read receipt on the root",
        arguments: [false, true])
    func rootOnlyOrOwnRepliesOnlySendNoThreadReceipt(hasOwnReply: Bool) async throws {
        let f = fixture()
        let root = f.message(f.rootID, sender: "@alice:example.org")
        var items = [root]
        if hasOwnReply {
            items.append(f.message("$mine", inThread: true, sender: "@reader:example.org"))
        }
        f.service.threadMessages = items
        let latestID = try #require(items.last?.eventID)
        let target = ThreadReadReceiptTarget(identity: try #require(f.service.threadReadIdentity), eventID: latestID)
        await #expect(throws: CancellationError.self) {
            try await f.service.markVisibleThreadRead(target, retries: [], isVisible: { true })
        }
        #expect(f.thread.writes.all.isEmpty)
    }

    // capability: thread.read-state
    @Test("Open room thread summaries reflect stored thread receipts and clear immediately once read")
    func openRoomUnreadThreadRootsTrackReceiptsAndClearOnRead() async throws {
        let room = FakeOpenRoom("!threads:example.org", cached: [])
        room.eventTimestamps = ["$read-reply": 2_000]
        room.receipts = [
            .thread(threadRootEventId: "$t1"): UserReceipt(
                eventId: "$read-reply", receipt: Receipt(timestamp: 2_000))
        ]
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@reader:example.org", name: "Reader"))
        matrix.rooms = [ChatRoom(id: "!threads:example.org", name: "Threads")]
        matrix.selectedRoomID = "!threads:example.org"

        var readRoot = ChatMessage(
            id: "$t1", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Already read", timestamp: Date(timeIntervalSince1970: 1))
        readRoot.replyCount = 1
        readRoot.lastReply = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 2))

        var unreadRoot = ChatMessage(
            id: "$t2", roomID: "!threads:example.org", senderID: "@reader:example.org", senderName: "Reader",
            body: "Unread thread", timestamp: Date(timeIntervalSince1970: 1))
        unreadRoot.replyCount = 1
        unreadRoot.lastReply = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 3))

        var ownReplyRoot = ChatMessage(
            id: "$t3", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Own latest reply", timestamp: Date(timeIntervalSince1970: 1))
        ownReplyRoot.replyCount = 1
        ownReplyRoot.lastReply = ThreadReply(
            senderID: "@reader:example.org", senderName: "Reader", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 4))

        // A receipt whose event lookup fails must not use client receipt wall-clock time to hide a newer reply.
        room.receipts[.thread(threadRootEventId: "$t4")] = UserReceipt(
            eventId: "$earlier-unresolvable", receipt: Receipt(timestamp: 99_000))
        var unresolvableReceiptRoot = ChatMessage(
            id: "$t4", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Unresolvable earlier receipt", timestamp: Date(timeIntervalSince1970: 1))
        unresolvableReceiptRoot.replyCount = 2
        unresolvableReceiptRoot.lastReply = ThreadReply(
            senderID: "@alice:example.org", senderName: "Alice", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 5), eventID: "$newer-reply")

        // An unjoined thread in a channel (even with an "All messages" non-mention Activity item) stays quiet.
        var unjoinedRoot = ChatMessage(
            id: "$t5", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Someone else's thread", timestamp: Date(timeIntervalSince1970: 1))
        unjoinedRoot.replyCount = 2
        unjoinedRoot.lastReply = ThreadReply(
            senderID: "@bob:example.org", senderName: "Bob", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 6), eventID: "$unjoined-reply")
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: "!threads:example.org", eventID: "$unjoined-reply"),
                roomID: "!threads:example.org", eventID: "$unjoined-reply", roomName: "Threads",
                senderID: "@bob:example.org", senderName: "Bob", body: "Channel reply",
                timestamp: Date(timeIntervalSince1970: 6), hasMention: false, threadRootID: "$t5", kind: .message))

        // A thread where I was mentioned in Activity still marks unread even before I open it.
        var mentionedRoot = ChatMessage(
            id: "$t6", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Mentioned thread", timestamp: Date(timeIntervalSince1970: 1))
        mentionedRoot.replyCount = 1
        mentionedRoot.lastReply = ThreadReply(
            senderID: "@bob:example.org", senderName: "Bob", avatarURL: nil,
            timestamp: Date(timeIntervalSince1970: 7), eventID: "$mention-reply")
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: "!threads:example.org", eventID: "$mention-reply"),
                roomID: "!threads:example.org", eventID: "$mention-reply", roomName: "Threads",
                senderID: "@bob:example.org", senderName: "Bob", body: "@reader hi",
                timestamp: Date(timeIntervalSince1970: 7), hasMention: true, threadRootID: "$t6", kind: .message))

        matrix.messages = [readRoot, unreadRoot, ownReplyRoot, unresolvableReceiptRoot, unjoinedRoot, mentionedRoot]
        #expect(await eventually { matrix.unreadThreadRootIDs == ["$t2", "$t4", "$t6"] })

        // Reading `$t2` clears its unread indicator immediately, before sync echoes the receipt back.
        let reply = ChatMessage(
            id: "$r2", roomID: "!threads:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "New reply", timestamp: Date(timeIntervalSince1970: 3), threadRootID: "$t2")
        let timeline = ActionTimeline()
        matrix.threadMessages = [unreadRoot, reply]
        matrix.configureThreadReadForChecks(
            client: FakeClient(rooms: [room]), main: timeline, thread: timeline, rootID: "$t2",
            sessionID: matrix.notificationSessionID, selectionID: matrix.timelineSelectionID,
            threadID: UUID(), ready: true)
        let target = ThreadReadReceiptTarget(identity: try #require(matrix.threadReadIdentity), eventID: "$r2")
        try await matrix.markVisibleThreadRead(target, retries: [], isVisible: { true })
        #expect(matrix.unreadThreadRootIDs == ["$t4", "$t6"])

        // Excluding the room leaves its open-room unread threads untouched; including it clears them via threaded receipts.
        await matrix.markAllThreadsRead(inWorkspace: nil, excludingRooms: ["!threads:example.org"])
        #expect(matrix.unreadThreadRootIDs == ["$t4", "$t6"])
        #expect(room.sentSingleReceipts.all.isEmpty)

        await matrix.markAllThreadsRead(inWorkspace: nil)
        #expect(matrix.unreadThreadRootIDs.isEmpty)
        #expect(Set(room.sentSingleReceipts.all.map(\.eventID)) == ["$newer-reply", "$mention-reply"])
        #expect(room.markedReceipts.all.isEmpty)
    }
}
