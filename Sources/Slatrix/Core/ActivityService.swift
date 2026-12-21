import Foundation
import MatrixRustSDK
import Observation

struct ActivityItem: Identifiable, Hashable {
    enum Kind: String, Hashable { case message, invite, reaction }
    var id: String
    var roomID: String
    var eventID: String?
    /// Server event ID to acknowledge in read receipts when it differs from the jumped-to `eventID` (e.g. an edit
    /// event introducing a mention on an older message).
    var receiptEventID: String? = nil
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

    nonisolated static func milliseconds(for date: Date) -> UInt64 {
        let ms = (date.timeIntervalSince1970 * 1000).rounded()
        guard ms.isFinite, ms > 0 else { return 0 }
        guard ms < Double(UInt64.max) else { return UInt64.max }
        return UInt64(ms)
    }

    /// Whether a server read receipt at `(receiptEventID, receiptTimestampMs)` covers `item`. Reactions match by
    /// timestamp only because `item.eventID` is the reacted message, which may have been read before the reaction.
    static func isCoveredByReceipt(
        _ item: ActivityItem, receiptEventID: String, receiptTimestampMs: UInt64?
    ) -> Bool {
        if item.kind != .reaction, let eventID = item.receiptEventID ?? item.eventID {
            if receiptEventID == eventID { return true }
            guard let receiptTimestampMs else { return false }
            return receiptTimestampMs > milliseconds(for: item.timestamp)
        }
        guard let receiptTimestampMs else { return false }
        return receiptTimestampMs >= milliseconds(for: item.timestamp)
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
        var latestActivityByRoom: [String: Date] = [:]
        for item in items {
            if latestActivityByRoom[item.roomID].map({ item.timestamp > $0 }) ?? true {
                latestActivityByRoom[item.roomID] = item.timestamp
            }
            guard ActivityBadge.isUnread(item, room: roomsByID[item.roomID]) else { continue }
            if item.kind == .invite {
                unreadInvitesByRoom.insert(item.roomID)
            } else {
                unreadItemsByRoom[item.roomID, default: 0] += 1
                if item.hasMention { unreadMentionsByRoom[item.roomID, default: 0] += 1 }
            }
        }
        return rooms.filter { room in
            guard ActivityBadge.isSummaryRoom(room, mentionsOnly: filter == .mentions) else { return false }
            if room.membership == "invite" {
                // Invites only appear as individual rows in All; Mentions keeps the summary row.
                return filter == .mentions || !unreadInvitesByRoom.contains(room.id)
            }
            if filter == .all, room.isMarkedUnread { return true }
            if filter == .mentions || room.mentions > 0 {
                return (unreadMentionsByRoom[room.id] ?? 0) < room.mentions
            }
            return (unreadItemsByRoom[room.id] ?? 0) == 0
        }
        .sorted { lhs, rhs in
            let lhsInvite = lhs.membership == "invite"
            let rhsInvite = rhs.membership == "invite"
            if lhsInvite != rhsInvite { return lhsInvite }
            let lhsTime = [lhs.latest?.timestamp, latestActivityByRoom[lhs.id]].compactMap { $0 }.max()
            let rhsTime = [rhs.latest?.timestamp, latestActivityByRoom[rhs.id]].compactMap { $0 }.max()
            switch (lhsTime, rhsTime) {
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
    var editedEventID: String? = nil
    var reactionTargetID: String? = nil
    var reactionKey: String? = nil
}

@MainActor
@Observable final class ActivityService {
    private(set) var items: [ActivityItem] = []
    var mentions: [ActivityItem] { items.filter(\.hasMention) }
    private var seen: [String] = []
    private var seenIDs = Set<String>()
    private var removed: [String] = []
    private var removedIDs = Set<String>()
    /// Rows inserted by `/notifications` backfill only, so a subsequent live SDK event can still alert natively once.
    private var backfilledOnlyIDs = Set<String>()
    /// Delivery deduplication outlives the displayed rows. An evicted unread mention is still a jump target.
    private var evictedMentions = Set<String>()

    func isBackfill(_ id: String) -> Bool { backfilledOnlyIDs.contains(id) }
    static let maximumItems = 300
    nonisolated static let encryptedPlaceholder = "Encrypted message · Unlock encryption to read it"

    func contains(id: String) -> Bool { seenIDs.contains(id) || removedIDs.contains(id) }

    /// True for unseen events and for backfilled encrypted placeholders that may now decrypt after key restore.
    func needsHydration(id: String) -> Bool {
        if removedIDs.contains(id) { return false }
        if !seenIDs.contains(id) || evictedMentions.contains(id) { return true }
        return items.first(where: { $0.id == id })?.body == Self.encryptedPlaceholder
    }

    func clear() {
        items = []
        seen = []
        seenIDs = []
        removed = []
        removedIDs = []
        backfilledOnlyIDs = []
        evictedMentions = []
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
            let meta = Self.rawEventMeta(notification.rawEvent)
            let hasMention = notification.hasMention == true
            // Plain edits under All messages shouldn't clutter Activity; edits that add a mention still notify.
            guard !meta.isEdit || hasMention else { return nil }
            let bodyOverride: (body: String, formatted: FormattedBody?)? =
                meta.isEdit ? meta.newBody.map { ($0, meta.newFormattedBody) } : nil
            guard
                let built = Self.timelineItem(
                    from: event, roomID: roomID, roomName: notification.roomInfo.displayName, ownUserID: ownUserID,
                    senderName: Self.senderName(notification, event.senderId()),
                    avatarURL: notification.senderInfo.avatarUrl, hasMention: hasMention,
                    threadRootID: notification.threadId ?? event.threadRootEventId(),
                    reactionKey: meta.reactionKey, names: names, opened: false, detectEncryptedMention: false,
                    targetEventID: meta.isEdit ? meta.editedEventID : nil, bodyOverride: bodyOverride)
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
        guard !isRemoved(item) else { return nil }
        item.allowsNativeNotification = notification.actions.map { $0.contains(.notify) } ?? true
        let wasBackfilledOnly = backfilledOnlyIDs.remove(item.id) != nil
        let inserted = record(item)
        return (inserted || wasBackfilledOnly) ? item : nil
    }

    /// Records a backfilled server notification without suppressing a live native alert for the same event, and
    /// upgrades an earlier locked encrypted placeholder in place once keys are restored.
    @discardableResult
    func recordBackfilled(_ item: ActivityItem) -> Bool {
        guard !isRemoved(item) else { return false }
        if evictedMentions.remove(item.id) != nil {
            insertRow(item)
            return true
        }
        if seenIDs.contains(item.id) {
            if let index = items.firstIndex(where: { $0.id == item.id }),
                items[index].body == Self.encryptedPlaceholder, item.body != Self.encryptedPlaceholder
            {
                var updated = item
                updated.opened = items[index].opened
                items[index] = updated
            }
            return false
        }
        backfilledOnlyIDs.insert(item.id)
        return record(item)
    }

    nonisolated static func timelineItem(
        from event: TimelineEvent, roomID: String, roomName: String, ownUserID: String, senderName: String,
        avatarURL: String?, hasMention: Bool, threadRootID: String?, reactionKey: String,
        names: [String: String] = [:], opened: Bool = false, detectEncryptedMention: Bool = false,
        targetEventID: String? = nil, bodyOverride: (body: String, formatted: FormattedBody?)? = nil
    ) -> ActivityItem? {
        guard event.senderId() != ownUserID, !MatrixMapping.isRedacted(event) else { return nil }
        var body = "Message preview unavailable"
        var kind: ActivityItem.Kind = .message
        var resolvedEventID = event.eventId()
        var receiptEventID: String?
        var detectedMention = false
        if let content = try? event.content() {
            guard case .messageLike(let like) = content else { return nil }
            switch like {
            case .roomMessage(let type, let inReplyTo):
                let reply = inReplyTo != nil
                let text: (body: String, formatted: FormattedBody?)? =
                    if let bodyOverride {
                        bodyOverride
                    } else {
                        switch type {
                        case .text(let value): (value.body, value.formatted)
                        case .notice(let value): (value.body, value.formatted)
                        case .emote(let value): (value.body, value.formatted)
                        default: nil
                        }
                    }
                if let text {
                    body = Self.previewBody(text.body, formatted: text.formatted, names: names, reply: reply)
                    // shortcut: pinned matrix-rust-sdk's TimelineEvent does not expose m.mentions; infer encrypted
                    // backfill mentions from HTML mention pills until the SDK exposes mentions directly.
                    if detectEncryptedMention {
                        detectedMention = Self.mentionsUser(ownUserID, formatted: text.formatted)
                    }
                } else {
                    body = "Shared an attachment"
                }
                if let targetEventID, targetEventID != event.eventId() {
                    resolvedEventID = targetEventID
                    receiptEventID = event.eventId()
                }
            case .reactionContent(let relatedEventID):
                kind = .reaction
                resolvedEventID = relatedEventID
                body = reactionKey.isEmpty ? "Reacted to a message" : "Reacted \(reactionKey)"
            case .poll(let question): body = "Poll: " + String(question.prefix(4096))
            case .sticker: body = "Shared a sticker"
            case .roomEncrypted: body = Self.encryptedPlaceholder
            default: return nil
            }
        }
        return ActivityItem(
            id: Self.key(roomID: roomID, eventID: event.eventId()), roomID: roomID, eventID: resolvedEventID,
            receiptEventID: receiptEventID, roomName: roomName, senderID: event.senderId(), senderName: senderName,
            body: String(body.prefix(4096)),
            timestamp: Date(timeIntervalSince1970: Double(event.timestamp()) / 1000),
            hasMention: kind == .message && (hasMention || detectedMention),
            threadRootID: kind == .message ? threadRootID : nil,
            kind: kind, avatarURL: avatarURL, opened: opened)
    }

    nonisolated static func parseServerNotifications(_ data: Data) -> [ServerNotificationEntry] {
        parseServerNotificationsPage(data).entries
    }

    nonisolated static func parseServerNotificationsPage(_ data: Data) -> (
        entries: [ServerNotificationEntry], nextToken: String?, hasRawItems: Bool
    ) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawList = root["notifications"] as? [[String: Any]]
        else { return ([], nil, false) }
        let nextToken = (root["next_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let bounded = rawList.prefix(100)
        var entries: [ServerNotificationEntry] = []
        entries.reserveCapacity(bounded.count)
        for item in bounded {
            guard let event = item["event"] as? [String: Any],
                let eventID = event["event_id"] as? String, UnreadNavigation.isRemoteEventID(eventID),
                let roomID = (item["room_id"] as? String) ?? (event["room_id"] as? String), roomID.hasPrefix("!"),
                let senderID = event["sender"] as? String,
                let eventType = event["type"] as? String,
                let timestampMs = Self.validatedTimestampMs(event["origin_server_ts"])
                    ?? Self.validatedTimestampMs(item["ts"])
            else { continue }
            if let unsigned = event["unsigned"] as? [String: Any], unsigned["redacted_because"] != nil { continue }
            let content = event["content"] as? [String: Any]
            let relatesTo = content?["m.relates_to"] as? [String: Any]
            let relType = relatesTo?["rel_type"] as? String
            let read = item["read"] as? Bool ?? false
            var hasHighlight = false
            if let actions = item["actions"] as? [Any] {
                for action in actions {
                    if let dict = action as? [String: Any], dict["set_tweak"] as? String == "highlight" {
                        if (dict["value"] as? Bool) ?? true { hasHighlight = true }
                    }
                }
            }
            var editedEventID: String?
            var body = content?["body"] as? String
            var formattedBody = content?["formatted_body"] as? String
            if relType == "m.replace" {
                guard let target = relatesTo?["event_id"] as? String, UnreadNavigation.isRemoteEventID(target) else {
                    continue
                }
                // Plaintext edits without a highlight are noise; encrypted edits are checked after decryption.
                if eventType != "m.room.encrypted", !hasHighlight { continue }
                editedEventID = target
                if let newContent = content?["m.new_content"] as? [String: Any] {
                    body = (newContent["body"] as? String) ?? body
                    formattedBody = (newContent["formatted_body"] as? String) ?? formattedBody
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
                    body: body, formattedBody: formattedBody,
                    threadRootID: threadRootID, inReplyToID: inReplyToID, editedEventID: editedEventID,
                    reactionTargetID: reactionTargetID, reactionKey: reactionKey))
        }
        return (entries, nextToken, !rawList.isEmpty)
    }

    private nonisolated static func validatedTimestampMs(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        // Reject negative, non-finite, or absurd values that would trap on Date -> UInt64 ms round-trips.
        guard double.isFinite, double >= 0, double <= 4_102_444_800_000 else { return nil }
        return UInt64(double.rounded(.towardZero))
    }

    private struct RawEventMeta {
        var isEdit = false
        var editedEventID: String?
        var newBody: String?
        var newFormattedBody: FormattedBody?
        var reactionKey = ""
    }

    private nonisolated static func rawEventMeta(_ rawEvent: String) -> RawEventMeta {
        guard let data = rawEvent.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let content = json["content"] as? [String: Any],
            let relatesTo = content["m.relates_to"] as? [String: Any]
        else { return RawEventMeta() }
        var meta = RawEventMeta()
        if relatesTo["rel_type"] as? String == "m.replace" {
            meta.isEdit = true
            if let target = relatesTo["event_id"] as? String, UnreadNavigation.isRemoteEventID(target) {
                meta.editedEventID = target
            }
            if let newContent = content["m.new_content"] as? [String: Any] {
                meta.newBody = newContent["body"] as? String
                if let html = newContent["formatted_body"] as? String,
                    newContent["format"] as? String == "org.matrix.custom.html"
                {
                    meta.newFormattedBody = FormattedBody(format: .html, body: html)
                }
            }
        }
        if let key = relatesTo["key"] as? String { meta.reactionKey = key }
        return meta
    }

    nonisolated static func isEditEvent(_ rawEvent: String) -> Bool { rawEventMeta(rawEvent).isEdit }

    private nonisolated static func mentionsUser(_ userID: String, formatted: FormattedBody?) -> Bool {
        guard let html = MatrixMapping.htmlBody(formatted) else { return false }
        return MessageBodyRenderer.shared.render(body: "", formattedBody: html).runs.contains { $0.mention == userID }
    }

    private nonisolated static func senderName(_ notification: NotificationItem, _ userID: String) -> String {
        DisplayNames.name(
            userID, member: notification.senderInfo.displayName, ambiguous: notification.senderInfo.isNameAmbiguous)
    }

    nonisolated static func key(roomID: String, eventID: String) -> String {
        "\(roomID.utf8.count):\(roomID)\(eventID)"
    }

    nonisolated static func roomID(fromKey key: String) -> String? {
        guard let colon = key.firstIndex(of: ":"), let count = Int(key[..<colon]), count > 0 else { return nil }
        let start = key.utf8.index(after: colon)
        guard let end = key.utf8.index(start, offsetBy: count, limitedBy: key.utf8.endIndex) else { return nil }
        return String(key[start..<end])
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

    private func isRemoved(_ item: ActivityItem) -> Bool {
        if removedIDs.contains(item.id) { return true }
        if item.kind == .message, item.receiptEventID != nil, let targetID = item.eventID,
            removedIDs.contains(Self.key(roomID: item.roomID, eventID: targetID))
        {
            return true
        }
        return false
    }

    /// Drops the rows of deleted messages, by key. They stay tombstoned so an in-flight backfill cannot resurrect them.
    func remove(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            backfilledOnlyIDs.remove(key)
            if removedIDs.insert(key).inserted {
                removed.append(key)
                if removed.count > Self.maximumItems * 4 { removedIDs.remove(removed.removeFirst()) }
            }
        }
        let kept = items.filter { !isRemoved($0) }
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
        guard !isRemoved(item) else { return false }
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
        if seen.count > Self.maximumItems * 4 {
            let evicted = seen.removeFirst()
            seenIDs.remove(evicted)
            backfilledOnlyIDs.remove(evicted)
            evictedMentions.remove(evicted)
        }
        insertRow(item)
        return true
    }

    private func insertRow(_ item: ActivityItem) {
        items.append(item)
        items.sort { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp }
        if items.count > Self.maximumItems {
            // A recovered mention can be older than the whole feed. Keep it until the reader can see it.
            if let oldest = items.last, oldest.hasMention, !oldest.opened,
                let discard = items.lastIndex(where: {
                    $0.opened || (!$0.hasMention && $0.threadRootID == nil && $0.kind != .invite)
                })
            {
                items.remove(at: discard)
            } else {
                // If every row is unread, make room for the requested highlight and keep the
                // displaced mention recoverable in turn.
                let restoring = items.last?.id == item.id && item.hasMention && !item.opened
                let dropped = items.remove(at: items.count - (restoring ? 2 : 1))
                if dropped.hasMention && !dropped.opened { evictedMentions.insert(dropped.id) }
            }
        }
    }
}
