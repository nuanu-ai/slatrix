import Foundation
import MatrixRustSDK
import Observation

struct ActivityItem: Identifiable, Hashable {
    enum Kind: String, Hashable { case message, invite, reaction }
    var id: String
    var roomID: String
    var eventID: String?
    var roomName: String
    var senderID: String
    var senderName: String
    var body: String
    var timestamp: Date
    var hasMention: Bool
    var threadRootID: String?
    var kind: Kind
    var avatarURL: String? = nil
    var allowsNativeNotification = true
    /// The reader has seen its message, so it leaves Activity’s count.
    var opened = false
}

/// Activity's red count, as in Slack: unread mentions, thread replies Activity lists that you haven't opened, and
/// invitations. Direct messages and channels keep their own badges, so their messages count only as mentions.
enum ActivityBadge {
    /// Rooms and activity items in the shown workspace, excluding rooms you already left so a left room's old reply
    /// can never keep a phantom count on Activity.
    static func scoped(rooms: [ChatRoom], items: [ActivityItem], workspaceID: String?) -> (
        rooms: [ChatRoom], items: [ActivityItem]
    ) {
        let scopedRooms = rooms.filter { room in
            room.membership != "leave"
                && (room.membership == "invite"
                    || (!room.isSpace
                        && WorkspaceMembership.includes(
                            direct: room.isDirect, spaceIDs: room.spaceIDs, spaceID: workspaceID)))
        }
        let ids = Set(scopedRooms.map(\.id))
        let inviteIDs = Set(scopedRooms.filter { $0.membership == "invite" }.map(\.id))
        let scopedItems = items.filter { item in
            ids.contains(item.roomID) && (item.kind != .invite || inviteIDs.contains(item.roomID))
        }
        return (scopedRooms, scopedItems)
    }

    /// Whether Activity lists `room` in its Unread / Mentions summary: every room counted by the badge (invitations
    /// and rooms with mentions, even when `hasUnread` is false) is always surfaced, while muted rooms without mentions
    /// or a manual unread flag stay quiet.
    static func isSummaryRoom(_ room: ChatRoom, mentionsOnly: Bool) -> Bool {
        room.membership != "leave"
            && (room.membership == "invite"
                || (mentionsOnly ? room.mentions > 0 : UnreadBadge(room) != .none))
    }

    static func count(rooms: [ChatRoom], items: [ActivityItem]) -> Int {
        let mentions = rooms.reduce(0) { count, room in
            switch room.membership {
            case "invite": count + 1
            case "leave": count
            default: count + room.mentions
            }
        }
        // A reply that mentions you already counts through its room's mentions.
        return mentions + items.count { $0.kind == .message && $0.threadRootID != nil && !$0.hasMention && !$0.opened }
    }

    /// Whether Activity marks the item unread: a thread reply until you open it, a mention until you open it or read
    /// its conversation's mentions, anything else until you open it or read its conversation, so the marks match what
    /// the count holds.
    static func isUnread(_ item: ActivityItem, room: ChatRoom?) -> Bool {
        guard !item.opened else { return false }
        if item.kind == .invite { return true }
        if item.kind == .message && item.threadRootID != nil && !item.hasMention { return true }
        guard let room else { return false }
        return item.hasMention ? room.mentions > 0 : UnreadBadge(room) != .none
    }

    /// Whether a server read receipt at `(receiptEventID, receiptTimestampMs)` covers `item`. Reactions match by
    /// timestamp only because `item.eventID` is the reacted message, which may have been read before the reaction.
    static func isCoveredByReceipt(
        _ item: ActivityItem, receiptEventID: String, receiptTimestampMs: UInt64?
    ) -> Bool {
        if item.kind != .reaction, let eventID = item.eventID, receiptEventID == eventID { return true }
        guard let receiptTimestampMs else { return false }
        let itemMs = UInt64(max(0, (item.timestamp.timeIntervalSince1970 * 1000).rounded()))
        return receiptTimestampMs >= itemMs
    }
}

enum ActivityFeedFilter: String, CaseIterable {
    case all = "All"
    case mentions = "Mentions"
    case threads = "Threads"
}

/// Orders and deduplicates Activity's room summaries and individual events, newest first.
enum ActivityFeedPolicy {
    static func filteredItems(
        _ items: [ActivityItem], roomsByID: [String: ChatRoom], filter: ActivityFeedFilter, unreadOnly: Bool
    ) -> [ActivityItem] {
        items.filter { item in
            let matchesFilter: Bool =
                switch filter {
                case .all: true
                case .mentions: item.hasMention
                case .threads: item.kind == .message && item.threadRootID != nil
                }
            return matchesFilter && (!unreadOnly || ActivityBadge.isUnread(item, room: roomsByID[item.roomID]))
        }
        .sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp }
    }

    static func summaryRooms(
        _ rooms: [ChatRoom], items: [ActivityItem], filter: ActivityFeedFilter
    ) -> [ChatRoom] {
        guard filter != .threads else { return [] }
        let roomsByID = Dictionary(rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var unreadItemsByRoom: [String: Int] = [:]
        var unreadMentionsByRoom: [String: Int] = [:]
        var unreadInvitesByRoom = Set<String>()
        for item in items where ActivityBadge.isUnread(item, room: roomsByID[item.roomID]) {
            if item.kind == .invite {
                unreadInvitesByRoom.insert(item.roomID)
            } else {
                unreadItemsByRoom[item.roomID, default: 0] += 1
                if item.hasMention { unreadMentionsByRoom[item.roomID, default: 0] += 1 }
            }
        }
        return rooms.filter { room in
            guard ActivityBadge.isSummaryRoom(room, mentionsOnly: filter == .mentions) else { return false }
            if room.membership == "invite" { return !unreadInvitesByRoom.contains(room.id) }
            if filter == .mentions || room.mentions > 0 {
                return (unreadMentionsByRoom[room.id] ?? 0) < room.mentions
            }
            if room.isMarkedUnread { return true }
            return (unreadItemsByRoom[room.id] ?? 0) == 0
        }
        .sorted { lhs, rhs in
            let lhsInvite = lhs.membership == "invite"
            let rhsInvite = rhs.membership == "invite"
            if lhsInvite != rhsInvite { return lhsInvite }
            switch (lhs.latest?.timestamp, rhs.latest?.timestamp) {
            case (let a?, let b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            let byName = lhs.name.localizedStandardCompare(rhs.name)
            return byName == .orderedSame ? lhs.id < rhs.id : byName == .orderedAscending
        }
    }
}

/// One parsed entry from `/_matrix/client/v3/notifications`, before local event cache hydration / decryption.
struct ServerNotificationEntry: Equatable, Sendable {
    var eventID: String
    var roomID: String
    var senderID: String
    var eventType: String
    var timestampMs: UInt64
    var read: Bool
    var hasHighlight: Bool
    var body: String? = nil
    var formattedBody: String? = nil
    var threadRootID: String? = nil
    var inReplyToID: String? = nil
    var reactionTargetID: String? = nil
    var reactionKey: String? = nil
}

@MainActor
@Observable final class ActivityService {
    private(set) var items: [ActivityItem] = []
    var mentions: [ActivityItem] { items.filter(\.hasMention) }
    private var seen: [String] = []
    private var seenIDs = Set<String>()
    static let maximumItems = 300

    func contains(id: String) -> Bool { seenIDs.contains(id) }

    func clear() {
        items = []
        seen = []
        seenIDs = []
    }

    /// Only notifications delivered by SDK sync enter this session-local feed.
    @discardableResult
    func receive(
        _ notification: NotificationItem, roomID: String, ownUserID: String, names: [String: String] = [:],
        receivedAt: Date = Date()
    ) -> ActivityItem? {
        var item: ActivityItem
        switch notification.event {
        case .timeline(let event):
            // Deleted before it synced or an edit event, it still notifies under All messages; skip it.
            guard !Self.isEditEvent(notification.rawEvent),
                let built = Self.timelineItem(
                    from: event, roomID: roomID, roomName: notification.roomInfo.displayName, ownUserID: ownUserID,
                    senderName: Self.senderName(notification, event.senderId()),
                    avatarURL: notification.senderInfo.avatarUrl,
                    hasMention: notification.hasMention == true,
                    threadRootID: notification.threadId ?? event.threadRootEventId(),
                    reactionKey: Self.reactionKey(notification.rawEvent), names: names, opened: false)
            else { return nil }
            item = built
        case .invite(let sender):
            item = ActivityItem(
                id: Self.key(roomID: roomID, eventID: "invite:\(sender)"), roomID: roomID, eventID: nil,
                roomName: notification.roomInfo.displayName, senderID: sender,
                senderName: Self.senderName(notification, sender),
                body: "You were invited to this conversation", timestamp: receivedAt, hasMention: false,
                threadRootID: nil, kind: .invite, avatarURL: notification.senderInfo.avatarUrl)
        }
        item.allowsNativeNotification = notification.actions.map { $0.contains(.notify) } ?? true
        return record(item) ? item : nil
    }

    nonisolated static func timelineItem(
        from event: TimelineEvent, roomID: String, roomName: String, ownUserID: String, senderName: String,
        avatarURL: String?, hasMention: Bool, threadRootID: String?, reactionKey: String,
        names: [String: String] = [:], opened: Bool = false
    ) -> ActivityItem? {
        guard event.senderId() != ownUserID, !MatrixMapping.isRedacted(event) else { return nil }
        var body = "Message preview unavailable"
        var kind: ActivityItem.Kind = .message
        var targetEventID = event.eventId()
        var detectedSelfMention = false
        if let content = try? event.content() {
            guard case .messageLike(let like) = content else { return nil }
            switch like {
            case .roomMessage(let type, let inReplyTo):
                let reply = inReplyTo != nil
                switch type {
                case .text(let value):
                    body = Self.previewBody(value.body, formatted: value.formatted, names: names, reply: reply)
                    detectedSelfMention = Self.mentionsUser(ownUserID, body: value.body, formatted: value.formatted)
                case .notice(let value):
                    body = Self.previewBody(value.body, formatted: value.formatted, names: names, reply: reply)
                    detectedSelfMention = Self.mentionsUser(ownUserID, body: value.body, formatted: value.formatted)
                case .emote(let value):
                    body = Self.previewBody(value.body, formatted: value.formatted, names: names, reply: reply)
                    detectedSelfMention = Self.mentionsUser(ownUserID, body: value.body, formatted: value.formatted)
                default: body = "Shared an attachment"
                }
            case .reactionContent(let relatedEventID):
                kind = .reaction
                targetEventID = relatedEventID
                body = reactionKey.isEmpty ? "Reacted to a message" : "Reacted \(reactionKey)"
            case .poll(let question): body = "Poll: " + String(question.prefix(4096))
            case .sticker: body = "Shared a sticker"
            case .roomEncrypted: body = "Encrypted message · Unlock encryption to read it"
            default: return nil
            }
        }
        return ActivityItem(
            id: Self.key(roomID: roomID, eventID: event.eventId()), roomID: roomID, eventID: targetEventID,
            roomName: roomName, senderID: event.senderId(), senderName: senderName, body: String(body.prefix(4096)),
            timestamp: Date(timeIntervalSince1970: Double(event.timestamp()) / 1000),
            hasMention: kind == .message && (hasMention || detectedSelfMention),
            threadRootID: kind == .message ? threadRootID : nil,
            kind: kind, avatarURL: avatarURL, opened: opened)
    }

    nonisolated static func parseServerNotifications(_ data: Data) -> [ServerNotificationEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawList = root["notifications"] as? [[String: Any]]
        else { return [] }
        var entries: [ServerNotificationEntry] = []
        entries.reserveCapacity(rawList.count)
        for item in rawList {
            guard let event = item["event"] as? [String: Any],
                let eventID = event["event_id"] as? String, UnreadNavigation.isRemoteEventID(eventID),
                let roomID = (item["room_id"] as? String) ?? (event["room_id"] as? String), roomID.hasPrefix("!"),
                let senderID = event["sender"] as? String,
                let eventType = event["type"] as? String
            else { continue }
            if let unsigned = event["unsigned"] as? [String: Any], unsigned["redacted_because"] != nil { continue }
            let content = event["content"] as? [String: Any]
            let relatesTo = content?["m.relates_to"] as? [String: Any]
            let relType = relatesTo?["rel_type"] as? String
            if relType == "m.replace" { continue }
            let tsNumber = (event["origin_server_ts"] as? NSNumber) ?? (item["ts"] as? NSNumber)
            let timestampMs = tsNumber?.uint64Value ?? 0
            let read = item["read"] as? Bool ?? false
            var hasHighlight = false
            if let actions = item["actions"] as? [Any] {
                for action in actions {
                    if let dict = action as? [String: Any], dict["set_tweak"] as? String == "highlight" {
                        if (dict["value"] as? Bool) ?? true { hasHighlight = true }
                    }
                }
            }
            let threadRootID = relType == "m.thread" ? relatesTo?["event_id"] as? String : nil
            let inReplyToID = (relatesTo?["m.in_reply_to"] as? [String: Any])?["event_id"] as? String
            let reactionTargetID = eventType == "m.reaction" ? relatesTo?["event_id"] as? String : nil
            let reactionKey = eventType == "m.reaction" ? relatesTo?["key"] as? String : nil
            entries.append(
                ServerNotificationEntry(
                    eventID: eventID, roomID: roomID, senderID: senderID, eventType: eventType,
                    timestampMs: timestampMs, read: read, hasHighlight: hasHighlight,
                    body: content?["body"] as? String,
                    formattedBody: content?["formatted_body"] as? String,
                    threadRootID: threadRootID, inReplyToID: inReplyToID,
                    reactionTargetID: reactionTargetID, reactionKey: reactionKey))
        }
        return entries
    }

    nonisolated static func isEditEvent(_ rawEvent: String) -> Bool {
        guard let data = rawEvent.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = json["content"] as? [String: Any],
            let relatesTo = content["m.relates_to"] as? [String: Any]
        else { return false }
        return relatesTo["rel_type"] as? String == "m.replace"
    }

    private nonisolated static func mentionsUser(_ userID: String, body: String, formatted: FormattedBody?) -> Bool {
        let runs = MessageBodyRenderer.shared.render(
            body: body, formattedBody: MatrixMapping.htmlBody(formatted)
        ).runs
        return runs.contains { $0.mention == userID }
    }

    private nonisolated static func reactionKey(_ rawEvent: String) -> String {
        guard let data = rawEvent.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = json["content"] as? [String: Any],
            let relatesTo = content["m.relates_to"] as? [String: Any],
            let key = relatesTo["key"] as? String
        else { return "" }
        return key
    }

    private nonisolated static func senderName(_ notification: NotificationItem, _ userID: String) -> String {
        DisplayNames.name(
            userID, member: notification.senderInfo.displayName, ambiguous: notification.senderInfo.isNameAmbiguous)
    }

    nonisolated static func key(roomID: String, eventID: String) -> String {
        "\(roomID.utf8.count):\(roomID)\(eventID)"
    }

    nonisolated static func previewBody(
        _ body: String, formatted: FormattedBody?, names: [String: String] = [:], reply: Bool = false
    )
        -> String
    {
        String(
            MatrixMapping.previewText(
                reply ? DesktopMessageNotification.withoutReplyFallback(body) : body, formatted: formatted,
                names: names
            ).prefix(4096))
    }

    nonisolated static func previewBody(for message: ChatMessage, names: [String: String] = [:]) -> String {
        String(MatrixMapping.messagePreviewText(message, names: names).prefix(4096))
    }

    /// The people a message event mentions, so their names can be looked up before it shows.
    nonisolated static func mentionedIDs(_ event: TimelineEvent) -> Set<String> {
        guard case .messageLike(.roomMessage(let type, _))? = try? event.content() else { return [] }
        let text: (body: String, formatted: FormattedBody?)
        switch type {
        case .text(let value): text = (value.body, value.formatted)
        case .notice(let value): text = (value.body, value.formatted)
        case .emote(let value): text = (value.body, value.formatted)
        default: return []
        }
        let runs = MessageBodyRenderer.shared.render(
            body: text.body, formattedBody: MatrixMapping.htmlBody(text.formatted)
        ).runs
        return Set(runs.compactMap(\.mention).filter { $0 != "@room" })
    }

    nonisolated static func mentionedIDs(_ notification: NotificationItem) -> Set<String> {
        guard case .timeline(let event) = notification.event else { return [] }
        return mentionedIDs(event)
    }

    /// Drops the rows of deleted messages, by key. They stay recorded, so they never come back.
    func remove(_ keys: Set<String>) {
        let kept = items.filter { !keys.contains($0.id) }
        if kept.count != items.count { items = kept }
    }

    /// Opens the items whose message the reader has seen, returning those that just transitioned from unopened.
    @discardableResult
    func markSeen(_ isSeen: (ActivityItem) -> Bool) -> [ActivityItem] {
        var openedNow: [ActivityItem] = []
        for index in items.indices where !items[index].opened && isSeen(items[index]) {
            items[index].opened = true
            openedNow.append(items[index])
        }
        return openedNow
    }

    @discardableResult
    func record(_ item: ActivityItem) -> Bool {
        if seenIDs.contains(item.id) {
            // A later decryption may improve the same notification without notifying twice.
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                var updated = item
                if updated.kind == .invite { updated.timestamp = items[index].timestamp }
                updated.opened = items[index].opened
                items[index] = updated
            }
            return false
        }
        seenIDs.insert(item.id)
        seen.append(item.id)
        if seen.count > Self.maximumItems * 4 { seenIDs.remove(seen.removeFirst()) }
        items.append(item)
        items.sort { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp }
        if items.count > Self.maximumItems { items.removeLast(items.count - Self.maximumItems) }
        return true
    }
}
