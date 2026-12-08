import Foundation

struct ThreadReadIdentity: Hashable {
    let accountID: String
    let sessionID: UUID
    let roomID: String
    let timelineID: UUID
    let rootID: String
    let threadSelectionID: UUID
    let presentationID: UUID
}
struct ThreadReadReceiptTarget: Hashable {
    let identity: ThreadReadIdentity
    let eventID: String
}
struct ThreadReadContext: Equatable {
    var identity: ThreadReadIdentity?
    var eventID: String?
    var isPresented = false
    var isReady = false
    /// Its newest message from the server is at or before the newest in view.
    var isAtBottom = false
    var isWindowActive = false
    var isWindowVisible = false
    var isWindowUnoccluded = false
    var hasModal = false
    /// Something lies over the thread: the media viewer or a dialog.
    var isCovered = false
    var manualUnreadHeld = false
}

enum ThreadReadPolicy {
    /// The thread is shown: open and ready, in a window that can read, with nothing over it.
    static func isShown(_ context: ThreadReadContext) -> Bool {
        context.identity != nil && context.isPresented && context.isReady && context.isWindowActive
            && context.isWindowVisible && context.isWindowUnoccluded && !context.hasModal && !context.isCovered
    }
    static func target(_ context: ThreadReadContext) -> ThreadReadReceiptTarget? {
        guard let identity = context.identity, isShown(context), context.isAtBottom, !context.manualUnreadHeld,
            identity.accountID.hasPrefix("@"), identity.accountID.contains(":"), identity.roomID.hasPrefix("!"),
            UnreadNavigation.isRemoteEventID(identity.rootID),
            let event = context.eventID, UnreadNavigation.isRemoteEventID(event)
        else { return nil }
        return ThreadReadReceiptTarget(identity: identity, eventID: event)
    }
    static func isCurrent(_ target: ThreadReadReceiptTarget, in context: ThreadReadContext) -> Bool {
        self.target(context) == target
    }
    /// Whether `messages` holds at least one remote, sent, decrypted reply from someone else. Without one, Matrix's
    /// thread `markAsRead` targets the root with `thread_id: root`, which servers reject with `400 M_INVALID_PARAM`.
    static func hasReadableReply(in messages: [ChatMessage], rootID: String, ownUserID: String?) -> Bool {
        messages.contains {
            $0.eventID != rootID && UnreadNavigation.isRemoteEventID($0.eventID) && $0.senderID != ownUserID
                && $0.sendState == "sent" && $0.kind != "m.room.encrypted"
        }
    }
    /// Whether a channel timeline's thread summary bar has an unread reply from someone else.
    static func isSummaryUnread(
        lastReply: ThreadReply?, ownUserID: String?, threadReceiptMs: UInt64?, unthreadedReceiptMs: UInt64?,
        locallyReadAt: Date? = nil, receiptEventIDs: Set<String> = [], locallyReadEventID: String? = nil
    ) -> Bool {
        guard let lastReply, let ownUserID, lastReply.senderID != ownUserID else { return false }
        if let replyEventID = lastReply.eventID {
            if locallyReadEventID == replyEventID || receiptEventIDs.contains(replyEventID) { return false }
            if let locallyReadAt, locallyReadAt > lastReply.timestamp { return false }
            if locallyReadEventID == nil, let locallyReadAt, locallyReadAt >= lastReply.timestamp { return false }
        } else if let locallyReadAt, locallyReadAt >= lastReply.timestamp {
            return false
        }
        let replyMs = ActivityBadge.milliseconds(for: lastReply.timestamp)
        // When `lastReply.eventID` is known and did not match `receiptEventIDs`, require a strictly newer receipt
        // event timestamp so a same-millisecond newer reply is never cleared by a receipt on an earlier reply.
        if lastReply.eventID != nil {
            if let threadReceiptMs, threadReceiptMs > replyMs { return false }
            if let unthreadedReceiptMs, unthreadedReceiptMs > replyMs { return false }
        } else {
            if let threadReceiptMs, threadReceiptMs >= replyMs { return false }
            if let unthreadedReceiptMs, unthreadedReceiptMs >= replyMs { return false }
        }
        return true
    }
}

/// Whether the sidebar's Threads row highlights unread threads in the shown workspace, as Slack's does.
enum ThreadUnreadIndicator {
    static func hasUnreadThreads(
        workspaceID: String?, rooms: [ChatRoom], activityItems: [ActivityItem], threadFeedUnreadRooms: Set<String>,
        openRoomID: String?, openUnreadThreadRootIDs: Set<String>
    ) -> Bool {
        var inScope: [String: ChatRoom] = [:]
        for room in rooms where room.membership == "join" && !room.isSpace {
            if WorkspaceMembership.includes(direct: room.isDirect, spaceIDs: room.spaceIDs, spaceID: workspaceID) {
                inScope[room.id] = room
            }
        }
        if activityItems.contains(where: { item in
            guard item.kind == .message, item.threadRootID != nil, !item.opened, let room = inScope[item.roomID] else {
                return false
            }
            return !room.muted || item.hasMention
        }) {
            return true
        }
        if threadFeedUnreadRooms.contains(where: { id in inScope[id].map { !$0.muted } ?? false }) {
            return true
        }
        if let openRoomID, !openUnreadThreadRootIDs.isEmpty, let room = inScope[openRoomID], !room.muted {
            return true
        }
        return false
    }
}
