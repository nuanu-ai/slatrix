import Foundation
import MatrixRustSDK

/// Ignore a stale room summary only while it still describes the messages we acknowledged.
struct RoomUnreadSnapshot: Equatable {
    let unread, messages, mentions: Int
    let marked: Bool
    let latest: Date?

    init(_ room: ChatRoom) {
        unread = room.unread
        messages = room.unreadMessages
        mentions = room.mentions
        marked = room.isMarkedUnread
        latest = room.latest?.timestamp
    }
}

/// A local read runs ahead of sync. The remaining count includes mentions outside the Activity window.
struct RoomAcknowledgement {
    var snapshot: RoomUnreadSnapshot
    let wholeRoom: Bool
    let through: Date
    var remainingMentions: Int

    /// Stop projecting once sync catches up or the room shows evidence of a new arrival.
    mutating func apply(to room: inout ChatRoom) -> Bool {
        guard room.membership == "join" else { return false }
        let synced = RoomUnreadSnapshot(room)
        guard synced.latest == snapshot.latest, !synced.marked || snapshot.marked,
            synced.unread <= snapshot.unread, synced.messages <= snapshot.messages,
            synced.mentions <= snapshot.mentions
        else { return false }
        if wholeRoom {
            guard room.hasUnread || room.mentions > 0 else { return false }
            room.clearUnread()
        } else if synced.mentions <= remainingMentions {
            return false
        }
        snapshot = synced
        room.mentions = remainingMentions
        return true
    }
}

extension ChatRoom {
    mutating func clearUnread() {
        unread = 0
        unreadMessages = 0
        mentions = 0
        isMarkedUnread = false
    }
}

enum UnreadNavigation {
    // Counts decide whether to offer an existing anchor, never where unread
    // messages start. Explicit history/thread navigation always wins.
    static func resumeAnchor(for room: ChatRoom?, selectedRoomID: String?, explicitEventID: String?, opensThread: Bool)
        -> String?
    {
        guard let room, room.id != selectedRoomID, room.membership == "join",
            room.unreadMessages > 0 || room.unread > 0, explicitEventID == nil, !opensThread,
            let id = room.fullyReadEventID, isRemoteEventID(id)
        else { return nil }
        return id
    }

    static func isRemoteEventID(_ id: String) -> Bool {
        MatrixID.isValid(id, sigil: "$")
    }
}

enum UnreadMapping {
    /// What the unread line needs from one timeline item.
    struct Mark {
        var isReadMarker = false
        /// The remote event a reader would see, if the item is one.
        var shownEventID: String?
        /// Your own messages never get the line.
        var isOwn = false
    }

    static func mark(virtual: VirtualTimelineItem?, event: EventTimelineItem?, shown: Bool) -> Mark {
        guard virtual != .readMarker else { return Mark(isReadMarker: true) }
        guard shown, let event, event.isRemote, case .eventId(let id) = event.eventOrTransactionId,
            UnreadNavigation.isRemoteEventID(id)
        else { return Mark() }
        return Mark(shownEventID: id, isOwn: event.isOwn)
    }

    static func firstUnreadEventID(in items: [TimelineItem], roomID: String, ownUserID: String?) -> String? {
        firstUnreadEventID(
            in: items.map { item in
                let event = item.asEvent()
                return mark(
                    virtual: item.asVirtual(), event: event,
                    shown: event.flatMap { MatrixMapping.message($0, roomID: roomID, ownUserID: ownUserID) }
                        .map { !$0.isSystem } ?? false)
            })
    }

    static func firstUnreadEventID(in marks: [Mark]) -> String? {
        guard let marker = marks.firstIndex(where: \.isReadMarker) else { return nil }
        return marks[(marker + 1)...].lazy.filter { !$0.isOwn }.compactMap(\.shownEventID).first
    }
}

@MainActor
enum UnreadSDKActions {
    /// The receipt goes on `latestEventID`, or on the timeline's latest event by then, not on the message: the SDK never
    /// points one at your own message, so after it the server would still count what others added to it, a reaction say,
    /// as unread.
    static func acknowledge(
        timeline: Timeline, eventID: String, latestEventID: String? = nil, validate: () throws -> Void
    ) async throws {
        try validate()
        if let latestEventID {
            try await timeline.sendReadReceipt(receiptType: .read, eventId: latestEventID)
        } else {
            try await timeline.markAsRead(receiptType: .read)
        }
        try validate()
        try await timeline.sendReadReceipt(receiptType: .fullyRead, eventId: eventID)
        try validate()
    }

    static func markRoomRead(room: Room, validate: () throws -> Void) async throws {
        try validate()
        // The room's newest event may be a reply in a thread. The SDK leaves those out of the channel's unread count,
        // and a receipt on one too, so the channel's own newest event gets its receipt first. The room's is looked up
        // before that goes out, so what comes meanwhile stays unread.
        let whole = try await room.timeline()
        let newest = await whole.latestEventId()
        let channel = try await room.timelineWithConfiguration(configuration: MatrixService.liveConfiguration)
        try validate()
        try await channel.markAsRead(receiptType: .read)
        try validate()
        guard let newest else { return }
        try await whole.sendReadReceipt(receiptType: .read, eventId: newest)
        try validate()
        try await whole.sendReadReceipt(receiptType: .fullyRead, eventId: newest)
        try validate()
    }

    static func loadForward(timeline: Timeline, validate: () throws -> Void) async throws -> Bool {
        try validate()
        let endReached = try await timeline.paginateForwards(numEvents: 50)
        try validate()
        return endReached
    }
}
