import CoreGraphics
import Foundation
import ImageIO
import MatrixRustSDK
import OSLog
import Observation
import UniformTypeIdentifiers

enum MatrixServiceError: LocalizedError {
    case signedOut, noRoom, invalidHomeserver, emptyName, preview, wrongPassword, awaitingApproval
    case request(String)
    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to continue."
        case .noRoom: return "Open a conversation first."
        case .invalidHomeserver: return "Enter a server address that starts with https://."
        case .emptyName: return "Enter a name."
        case .preview: return "This is a local preview. Sign in to send messages."
        case .wrongPassword: return "Wrong username or password."
        case .awaitingApproval: return "Still waiting for admin approval."
        case .request(let message): return message
        }
    }
}

/// An upload failure thrown after the SDK accepted the file for queueing, so the attachment may have sent.
struct AttachmentDeliveryError: LocalizedError {
    let underlying: Error
    let message: String
    var errorDescription: String? { message }
}

// Read-only links remain useful for deleted remote events. Keep their target
// separate from mutation targets, whose eligibility intentionally excludes them.
struct MessagePermalinkTarget: Identifiable {
    let id = UUID()
    let roomID: String
    let eventID: String
    let surface: MessageActionTarget.Surface
    fileprivate let owner: MessageActionTarget.Context
}

enum MessagePermalinkFormat {
    case web, direct
}

/// A room's channel, or one of its threads.
struct Conversation: Hashable {
    let roomID: String
    var threadRootID: String?
}

struct SendQueueMessageKey: Hashable {
    let roomID: String
    let messageID: String
}

/// Tracks queued and failed local echoes across all rooms so background rooms and the offline banner stay truthful.
private struct SendQueueTracker {
    private var pending: [String: Set<String>] = [:]
    /// Failed transactions by room, storing whether the failure is recoverable.
    private(set) var failures: [String: [String: Bool]] = [:]
    /// Local transactions observed in a room's thread timeline so main-timeline reconciliation keeps them.
    private var threadTransactions: [String: Set<String>] = [:]
    private var replayingInitial = false
    private var initialReplaySeen: [String: Set<String>] = [:]

    mutating func loadPersisted(_ saved: [String: [String: Bool]]) {
        failures = saved
        pending = [:]
        for (roomID, roomFailures) in saved {
            for (txID, isRecoverable) in roomFailures where isRecoverable {
                pending[roomID, default: []].insert(txID)
            }
        }
    }

    mutating func beginInitialReplay() {
        replayingInitial = true
        initialReplaySeen = [:]
    }

    mutating func finishInitialReplay() {
        guard replayingInitial else { return }
        replayingInitial = false
        let seen = initialReplaySeen
        initialReplaySeen = [:]
        for (roomID, roomFailures) in failures {
            let surviving = seen[roomID] ?? []
            let filtered = roomFailures.filter { surviving.contains($0.key) }
            failures[roomID] = filtered.isEmpty ? nil : filtered
        }
        for (roomID, ids) in pending {
            let surviving = seen[roomID] ?? []
            let filtered = ids.intersection(surviving)
            pending[roomID] = filtered.isEmpty ? nil : filtered
        }
    }

    mutating func apply(roomID: String, update: RoomSendQueueUpdate) {
        switch update {
        case .newLocalEvent(let id):
            if replayingInitial { initialReplaySeen[roomID, default: []].insert(id) }
            // Never clear a known failure on .newLocalEvent (e.g., startup replay of persisted local echoes);
            // permanently failed items stay out of `pending` so the offline banner won't promise auto-send.
            if let isRecoverable = failures[roomID]?[id] {
                if isRecoverable { pending[roomID, default: []].insert(id) }
            } else {
                pending[roomID, default: []].insert(id)
            }
        case .replacedLocalEvent(let id):
            if failures[roomID]?[id] != false { pending[roomID, default: []].insert(id) }
        case .retryEvent(let id):
            pending[roomID, default: []].insert(id)
            removeFailure(roomID: roomID, transactionID: id)
        case .sendError(let id, _, let isRecoverable):
            if replayingInitial { initialReplaySeen[roomID, default: []].insert(id) }
            failures[roomID, default: [:]][id] = isRecoverable
            if isRecoverable {
                pending[roomID, default: []].insert(id)
            } else {
                removePending(roomID: roomID, transactionID: id)
            }
        case .sentEvent(let id, _), .cancelledLocalEvent(let id):
            removePending(roomID: roomID, transactionID: id)
            removeFailure(roomID: roomID, transactionID: id)
            removeThreadTransaction(roomID: roomID, transactionID: id)
        case .mediaUpload:
            break
        }
    }

    mutating func markThreadTransaction(roomID: String, transactionID: String) {
        threadTransactions[roomID, default: []].insert(transactionID)
    }

    func hasEntries(in roomID: String) -> Bool {
        !(pending[roomID]?.isEmpty ?? true) || !(failures[roomID]?.isEmpty ?? true)
    }

    /// Prunes entries for `roomID` whose transaction IDs are no longer active local echoes in its live timeline.
    mutating func reconcile(roomID: String, activeLocalTransactionIDs: Set<String>) -> (
        changed: Bool, failuresChanged: Bool
    ) {
        let kept = activeLocalTransactionIDs.union(threadTransactions[roomID] ?? [])
        var changed = false
        var failuresChanged = false
        if let existingPending = pending[roomID] {
            let filtered = existingPending.intersection(kept)
            if filtered != existingPending {
                pending[roomID] = filtered.isEmpty ? nil : filtered
                changed = true
            }
        }
        if let existingFailures = failures[roomID] {
            let filtered = existingFailures.filter { kept.contains($0.key) }
            if filtered != existingFailures {
                failures[roomID] = filtered.isEmpty ? nil : filtered
                changed = true
                failuresChanged = true
            }
        }
        return (changed, failuresChanged)
    }

    mutating func remove(roomID: String, transactionID: String) {
        removePending(roomID: roomID, transactionID: transactionID)
        removeFailure(roomID: roomID, transactionID: transactionID)
        removeThreadTransaction(roomID: roomID, transactionID: transactionID)
    }

    mutating func reset() {
        pending = [:]
        failures = [:]
        threadTransactions = [:]
        replayingInitial = false
        initialReplaySeen = [:]
    }

    func isFailed(roomID: String, transactionID: String) -> Bool {
        failures[roomID]?[transactionID] != nil
    }

    var queuedCount: Int { pending.values.reduce(0) { $0 + $1.count } }

    func failedRoomIDs(
        suppressingRecoverable: Bool, excluding retryingKeys: Set<SendQueueMessageKey> = []
    ) -> Set<String> {
        var rooms = Set<String>()
        for (roomID, roomFailures) in failures {
            if roomFailures.contains(where: { id, isRecoverable in
                !retryingKeys.contains(SendQueueMessageKey(roomID: roomID, messageID: id))
                    && (!suppressingRecoverable || !isRecoverable)
            }) {
                rooms.insert(roomID)
            }
        }
        return rooms
    }

    func hasFailure(
        in roomID: String, excluding excludedIDs: Set<String> = [],
        retryingKeys: Set<SendQueueMessageKey> = [], suppressingRecoverable: Bool
    ) -> Bool {
        guard let roomFailures = failures[roomID] else { return false }
        return roomFailures.contains { id, isRecoverable in
            !excludedIDs.contains(id)
                && !retryingKeys.contains(SendQueueMessageKey(roomID: roomID, messageID: id))
                && (!suppressingRecoverable || !isRecoverable)
        }
    }

    private mutating func removePending(roomID: String, transactionID: String) {
        guard var set = pending[roomID] else { return }
        set.remove(transactionID)
        pending[roomID] = set.isEmpty ? nil : set
    }

    private mutating func removeFailure(roomID: String, transactionID: String) {
        guard var map = failures[roomID] else { return }
        map.removeValue(forKey: transactionID)
        failures[roomID] = map.isEmpty ? nil : map
    }

    private mutating func removeThreadTransaction(roomID: String, transactionID: String) {
        guard var ids = threadTransactions[roomID] else { return }
        ids.remove(transactionID)
        threadTransactions[roomID] = ids.isEmpty ? nil : ids
    }
}

/// Tracks fractional upload progress (0...1) per local media transaction outside `ChatMessage`, so progress ticks
/// redraw only the attachment's overlay bar without diffing `messages` or invalidating timeline row heights.
@MainActor @Observable final class UploadProgressStore {
    private var values: [SendQueueMessageKey: Double] = [:]

    func progress(roomID: String, messageID: String) -> Double? {
        values[SendQueueMessageKey(roomID: roomID, messageID: messageID)]
    }

    func set(_ progress: Double?, roomID: String, messageID: String) {
        let key = SendQueueMessageKey(roomID: roomID, messageID: messageID)
        let clamped = progress.map { min(1, max(0, $0)) }
        if values[key] != clamped { values[key] = clamped }
    }

    func clear(roomID: String, messageID: String) {
        set(nil, roomID: roomID, messageID: messageID)
    }

    func reset() {
        if !values.isEmpty { values = [:] }
    }
}

struct SignOutWarning: Equatable {
    let title: String
    let message: String
    let action: String

    static func agentSession(_ agent: SavedAgent) -> Self {
        Self(
            title: "Sign in again?",
            message: "This starts a new session for the agent. Its unsent messages are cleared"
                + (agent.recoveryKey == nil ? ", and it won’t be able to read older encrypted messages." : "."),
            action: "Sign in again")
    }

    static func forExpiredSession(queuedCount: Int, hasFailedSends: Bool, isSoftLogout: Bool) -> Self? {
        let hasUnsent = queuedCount > 0 || hasFailedSends
        guard hasUnsent || isSoftLogout else { return nil }
        let unsentText: String =
            if queuedCount > 0 {
                "\(queuedCount) unsent \(queuedCount == 1 ? "message" : "messages")"
            } else {
                "unsent messages"
            }
        let message: String =
            if hasUnsent && isSoftLogout {
                "Signing in again clears this device’s local session and \(unsentText). Copy anything unsent first, and have another device or your recovery key ready."
            } else if hasUnsent {
                "Signing in again clears \(unsentText) that haven’t reached the server. Copy anything you want to keep first."
            } else {
                "Your server ended this session softly. Signing in again starts a fresh device session; you’ll need another device or your recovery key to read encrypted history."
            }
        return Self(title: "Sign in again?", message: message, action: "Sign in again")
    }
}

struct SendCancelPrompt: Equatable {
    let title: String
    let message: String
    let action: String
    let cancel: String

    static func copy(failed: Bool, offline: Bool) -> Self {
        if failed {
            return Self(title: "Delete message?", message: "This can’t be undone.", action: "Delete", cancel: "Cancel")
        }
        if offline {
            return Self(
                title: "Cancel sending this message?",
                message:
                    "You’re offline. If it didn’t reach the server earlier, cancelling stops it from sending when you reconnect.",
                action: "Cancel sending", cancel: "Keep sending")
        }
        return Self(
            title: "Cancel sending this message?",
            message: "It may already have been delivered.",
            action: "Cancel sending", cancel: "Keep sending")
    }
}

enum SendWaitStatus: Hashable {
    case sending
    case waitingToReconnect
    case blockedByEarlierFailure
    case savingEdit
    case deleting

    var label: String {
        switch self {
        case .sending: "Sending…"
        case .waitingToReconnect: "Waiting to reconnect"
        case .blockedByEarlierFailure: "Waiting on an earlier message"
        case .savingEdit: "Saving edit…"
        case .deleting: "Deleting…"
        }
    }

    var showsImmediately: Bool {
        self == .waitingToReconnect || self == .blockedByEarlierFailure
    }

    /// A change to a message already sent.
    var isChange: Bool { self == .savingEdit || self == .deleting }

    static func resolve(
        pendingSend: Bool, sendFailure: MessageSendFailure?, pendingChange: ChatMessage.PendingChange?,
        waitingToReconnect: Bool, blockedByEarlierFailure: Bool
    ) -> Self? {
        if pendingSend {
            guard sendFailure == nil else { return nil }
            if waitingToReconnect { return .waitingToReconnect }
            if blockedByEarlierFailure { return .blockedByEarlierFailure }
            return .sending
        }
        guard let pendingChange else { return nil }
        if waitingToReconnect { return .waitingToReconnect }
        switch pendingChange {
        case .editing: return .savingEdit
        case .deleting: return .deleting
        }
    }
}

struct MessageSendFailure: Hashable {
    enum Kind: Hashable { case recoverable, verification, session, missingMedia, invalidMedia, rejected }
    let kind: Kind
    let message: String
    var canRetry: Bool { kind == .recoverable || kind == .verification || kind == .rejected }
    /// Offline, a network failure is only a wait: the message goes out by itself when the connection returns.
    func shown(offline: Bool) -> MessageSendFailure? { offline && kind == .recoverable ? nil : self }

    static func failure(_ state: EventSendState?) -> MessageSendFailure? {
        guard case .sendingFailed(let error, let recoverable) = state else { return nil }
        // Raw SDK errors can carry device maps and IDs, so each reason maps to a fixed message.
        switch error {
        case .insecureDevices, .identityViolations, .crossVerificationRequired:
            return Self(
                kind: .verification,
                message: "Verify the device or person, then retry.")
        case .expiredAccessToken:
            return Self(
                kind: .session,
                message: "Your session expired. Sign in again to send.")
        case .missingMediaContent:
            return Self(
                kind: .missingMedia,
                message: "The file is gone. Delete this and attach it again.")
        case .invalidMimeType:
            return Self(
                kind: .invalidMedia,
                message: "This file type isn’t supported. Delete this and choose another file.")
        // The room holds everything sent after it until it's deleted.
        case .genericApiError(let msg) where msg.contains("media is too large to upload"):
            return Self(
                kind: .invalidMedia,
                message: "This file is bigger than the server accepts. Delete it to send the rest.")
        case .genericApiError:
            return recoverable
                ? Self(
                    kind: .recoverable,
                    message: "Couldn’t send. Retry to resume."
                )
                : Self(
                    kind: .rejected,
                    message: "The server rejected this message."
                )
        }
    }
}

// Recovery resumes the original send instead of creating a new one, so a message is never sent twice.
@MainActor
enum SendQueueActions {
    static func retry(_ failure: MessageSendFailure, itemID: EventOrTransactionId, room: Room, timeline: Timeline)
        async throws -> Bool
    {
        guard case .transactionId = itemID else { return false }
        guard failure.canRetry else { throw MatrixServiceError.request(failure.message) }
        if failure.kind == .recoverable {
            room.enableSendQueue(enable: true)
            return true
        }
        return try await timeline.retrySend(itemId: itemID, target: .event)
    }

    static func cancel(
        itemID: EventOrTransactionId, room: Room? = nil, timeline: Timeline, resumeQueue: Bool = false
    ) async throws -> Bool {
        guard case .transactionId = itemID else { return false }
        // The SDK may queue a compensating redaction if sending was already in
        // flight and succeeds. A remote event ID is never accepted here.
        let cancelled = try await timeline.abortSend(itemId: itemID, target: .event)
        if cancelled, resumeQueue, let room, !room.isSendQueueEnabled() {
            room.enableSendQueue(enable: true)
        }
        return cancelled
    }
}

enum MatrixMapping {
    static let maximumAutomaticPreviewBytes: UInt64 = 10 * 1024 * 1024
    static func permitsAutomaticOriginalPreview(size: UInt64?) -> Bool {
        size.map { $0 <= maximumAutomaticPreviewBytes } ?? false
    }

    static func content(
        _ message: ComposerFormat.Message, card: LinkCard? = nil
    ) throws -> RoomMessageEventContentWithoutRelation {
        try messageEventContentNew(
            msgtype: .text(
                content: TextMessageContent(
                    body: message.body, formatted: message.html.map { FormattedBody(format: .html, body: $0) },
                    urlPreviews: card.map { [$0.preview] } ?? [])))
    }

    /// Fills the shared rich-text cache with the HTML bodies of these items.
    static func renderBodies(of items: [TimelineItem]) {
        for item in items {
            guard let event = item.asEvent(), case .msgLike(let content) = event.content,
                case .message(let message) = content.kind
            else { continue }
            let html: String?
            switch message.msgType {
            case .text(let text): html = htmlBody(text.formatted)
            case .notice(let text): html = htmlBody(text.formatted)
            case .emote(let text): html = htmlBody(text.formatted)
            case .image(let file): html = htmlBody(file.formattedCaption)
            case .file(let file): html = htmlBody(file.formattedCaption)
            default: html = nil
            }
            if let html { _ = MessageBodyRenderer.shared.render(body: message.body, formattedBody: html) }
        }
    }

    /// The event ID of a message `item` shows deleted.
    static func deletedEventID(_ item: TimelineItem) -> String? {
        guard let event = item.asEvent(), case .msgLike(let content) = event.content, case .redacted = content.kind,
            case .eventId(let id) = event.eventOrTransactionId
        else { return nil }
        return id
    }

    /// Whether the event cache or the server holds `event` redacted: the bindings throw this for a redacted message's
    /// content, and something else for a type they can't read.
    static func isRedacted(_ event: TimelineEvent) -> Bool {
        do { _ = try event.content() } catch ClientError.Generic(let message, _) {
            return message == "Failed to get original content"
        } catch {}
        return false
    }

    static func identifier(_ id: EventOrTransactionId) -> String {
        switch id {
        case .eventId(let id), .transactionId(let id): return id
        }
    }

    /// `userID`'s name from the SDK's profile of them in a room; their localpart until it's ready.
    static func profileName(_ profile: ProfileDetails, userID: String) -> String {
        guard case .ready(let name, let ambiguous, _, _, _) = profile else {
            return DisplayNames.name(userID, member: nil)
        }
        return DisplayNames.name(userID, member: name, ambiguous: ambiguous)
    }

    static func htmlBody(_ formatted: FormattedBody?) -> String? {
        guard let formatted, case .html = formatted.format else { return nil }
        return formatted.body
    }

    /// A message summarized as text: mentions read "@Name", never a link or a raw ID, plain-body Markdown markers are
    /// stripped, and a spoiler hides it all.
    static func previewText(_ body: String, formatted: FormattedBody?, names: [String: String] = [:]) -> String {
        let html = htmlBody(formatted)
        if html?.localizedCaseInsensitiveContains("data-mx-spoiler") == true { return "[Spoiler hidden]" }
        let rendered = MessageBodyRenderer.shared.render(body: body, formattedBody: html)
        let text = MessageBodyRenderer.named(MessageTable.asLines(rendered.runs)) { names[$0] }.map(\.text).joined()
        return rendered.usedPlainTextFallback ? DesktopMessageNotification.stripMarkdown(text) : text
    }

    /// Full sanitized text of a `ChatMessage` (without Activity's 4,096-character cap), for search snippets and feeds.
    static func messagePreviewText(_ message: ChatMessage, names: [String: String] = [:]) -> String {
        if message.isRedacted { return ChatMessage.deletedBody }
        let source =
            message.replyToID != nil ? DesktopMessageNotification.withoutReplyFallback(message.body) : message.body
        return previewText(
            source, formatted: message.formattedBody.map { FormattedBody(format: .html, body: $0) }, names: names)
    }

    /// A conversation's newest event, for the DMs page; nil when it has none.
    static func latestMessage(_ value: LatestEventValue) -> LatestMessage? {
        let (timestamp, isOwn, content): (Timestamp, Bool, TimelineItemContent)
        switch value {
        case .remote(let time, _, let own, _, let item): (timestamp, isOwn, content) = (time, own, item)
        case .local(let time, _, _, let item, _): (timestamp, isOwn, content) = (time, true, item)
        case .none, .remoteInvite: return nil
        }
        var body: String?
        if case .msgLike(let like) = content {
            let reply = like.inReplyTo != nil
            switch like.kind {
            case .message(let message):
                func clean(_ formatted: FormattedBody?) -> String {
                    let source = reply ? DesktopMessageNotification.withoutReplyFallback(message.body) : message.body
                    return DesktopMessageNotification.oneLine(previewText(source, formatted: formatted))
                }
                switch message.msgType {
                case .text(let text): body = clean(text.formatted)
                case .notice(let text): body = clean(text.formatted)
                case .emote(let text): body = clean(text.formatted)
                default: body = message.body
                }
            case .sticker(let text, _, _): body = text
            case .poll(let question, _, _, _, _, _, _): body = question
            case .redacted: body = ChatMessage.deletedBody
            case .unableToDecrypt(let encrypted): body = unableToDecrypt(encrypted).body
            case .liveLocation, .other: body = nil
            }
        }
        return LatestMessage(
            body: body, timestamp: Date(timeIntervalSince1970: Double(timestamp) / 1000), isOwn: isOwn)
    }

    static func replyPreview(eventID: String, details: EmbeddedEventDetails) -> ChatReplyPreview {
        switch details {
        case .unavailable: return ChatReplyPreview(state: .unavailable, eventID: eventID)
        case .pending: return ChatReplyPreview(state: .pending, eventID: eventID)
        case .error:
            return ChatReplyPreview(state: .failed, eventID: eventID, body: "Original message unavailable")
        case .ready(let content, let sender, let profile, _, _):
            var preview = ChatReplyPreview(
                state: .ready, eventID: eventID, senderID: sender, senderName: profileName(profile, userID: sender),
                body: "Room event", kind: "m.room.event")
            // A reply preview is a leaf: never traverse this event's own reply or thread details.
            guard case .msgLike(let message) = content else { return preview }
            switch message.kind {
            case .message(let value):
                preview.body = value.body
                switch value.msgType {
                case .text(let text):
                    preview.kind = "m.text"
                    preview.body = previewText(value.body, formatted: text.formatted)
                case .notice(let text):
                    preview.kind = "m.notice"
                    preview.body = previewText(value.body, formatted: text.formatted)
                case .emote(let text):
                    preview.kind = "m.emote"
                    preview.body = previewText(value.body, formatted: text.formatted)
                case .image: preview.kind = "m.image"
                case .file: preview.kind = "m.file"
                case .video: preview.kind = "m.video"
                case .audio: preview.kind = "m.audio"
                case .location: preview.kind = "m.location"
                case .gallery: preview.kind = "m.gallery"
                case .other(let kind, _): preview.kind = kind
                }
            case .redacted:
                preview.body = ChatMessage.deletedBody
                preview.kind = "m.room.message"
                preview.isRedacted = true
            case .unableToDecrypt(let encrypted):
                preview.body = unableToDecrypt(encrypted).body
                preview.kind = "m.room.encrypted"
            case .sticker(let body, _, _):
                preview.body = body
                preview.kind = "m.sticker"
            case .poll(let question, _, _, _, _, _, _):
                preview.body = question
                preview.kind = "m.poll"
            case .liveLocation:
                preview.body = "Live location"
                preview.kind = "m.location"
            case .other:
                preview.body = "Unsupported message"
                preview.kind = "other"
            }
            return preview
        }
    }

    static func project(
        _ content: MsgLikeContent, id: String, roomID: String, senderID: String, senderName: String, timestamp: UInt64
    ) -> ChatMessage {
        var message = ChatMessage(
            id: id, roomID: roomID, senderID: senderID, senderName: senderName, body: "",
            timestamp: Date(timeIntervalSince1970: Double(timestamp) / 1000))
        message.threadRootID = content.threadRoot
        message.replyToID = content.inReplyTo?.eventId()
        if let reply = content.inReplyTo {
            let quoted = reply.event()
            message.replyPreview = replyPreview(eventID: reply.eventId(), details: quoted)
            // Slack's "Also send to #channel" copy quotes its sender's own thread reply word for word.
            if content.threadRoot == nil, case .ready(.msgLike(let original), senderID, _, _, _) = quoted,
                case .message(let copy) = content.kind, case .message(let reply) = original.kind
            {
                message.repliedToThread = copy.body == reply.body
            }
        }
        if let summary = content.threadSummary {
            message.replyCount = Int(summary.numReplies())
            if case .ready(_, let sender, let profile, let timestamp, let eventOrTransactionId) =
                summary.latestEvent()
            {
                var avatar: String?
                if case .ready(_, _, let url, _, _) = profile { avatar = url }
                let replyEventID: String? =
                    if case .eventId(let id) = eventOrTransactionId { id } else { nil }
                message.lastReply = ThreadReply(
                    senderID: sender, senderName: profileName(profile, userID: sender), avatarURL: avatar,
                    timestamp: Date(timeIntervalSince1970: Double(timestamp) / 1000), eventID: replyEventID)
            }
        }
        switch content.kind {
        case .message(let value):
            message.body = value.body
            message.isEdited = value.isEdited
            switch value.msgType {
            case .text(let text):
                message.formattedBody = htmlBody(text.formatted)
                if !text.urlPreviews.isEmpty {
                    message.linkCard = LinkCard(
                        text.urlPreviews,
                        in: MessageBodyRenderer.shared.render(body: value.body, formattedBody: message.formattedBody))
                }
            case .notice(let text):
                message.kind = "m.notice"
                message.formattedBody = htmlBody(text.formatted)
            case .emote(let text):
                message.kind = "m.emote"
                message.formattedBody = htmlBody(text.formatted)
            case .image(let file):
                message.kind = "m.image"
                message.mediaCaption = file.caption
                message.formattedBody = htmlBody(file.formattedCaption)
                message.attachment = MessageAttachment(
                    name: file.filename, url: file.source.url(), mimeType: file.info?.mimetype, size: file.info?.size,
                    width: file.info?.width, height: file.info?.height, blurhash: file.info?.blurhash,
                    animated: file.info?.isAnimated ?? (file.info?.mimetype == "image/gif"))
            case .file(let file):
                message.kind = "m.file"
                message.mediaCaption = file.caption
                message.formattedBody = htmlBody(file.formattedCaption)
                message.attachment = MessageAttachment(
                    name: file.filename, url: file.source.url(), mimeType: file.info?.mimetype, size: file.info?.size)
            case .video(let file):
                message.kind = "m.video"
                message.mediaCaption = file.caption
                message.formattedBody = htmlBody(file.formattedCaption)
                message.attachment = MessageAttachment(
                    name: file.filename, url: file.source.url(), mimeType: file.info?.mimetype, size: file.info?.size,
                    width: file.info?.width, height: file.info?.height, blurhash: file.info?.blurhash,
                    duration: file.info?.duration)
            case .audio(let file):
                message.kind = "m.audio"
                message.mediaCaption = file.caption
                message.formattedBody = htmlBody(file.formattedCaption)
                message.attachment = MessageAttachment(
                    name: file.filename, url: file.source.url(), mimeType: file.info?.mimetype, size: file.info?.size,
                    duration: file.info?.duration ?? file.audio?.duration,
                    waveform: file.audio?.waveform.isEmpty == false ? file.audio?.waveform : nil,
                    isVoice: file.voice != nil)
            case .location: message.kind = "m.location"
            case .gallery: message.kind = "m.gallery"
            case .other(let kind, _): message.kind = kind
            }
        case .redacted:
            message.body = ChatMessage.deletedBody
            message.isRedacted = true
            message.replyToID = nil
            message.replyPreview = nil
            // Keep `replyCount` from the SDK's thread summary so an open thread still counts surviving replies.
            message.lastReply = nil
            message.repliedToThread = false
        case .unableToDecrypt(let encrypted):
            let mapped = unableToDecrypt(encrypted)
            message.body = mapped.body
            message.kind = "m.room.encrypted"
            message.isUnlockable = mapped.unlockable
        case .sticker(let body, let info, let source):
            message.body = body
            message.kind = "m.sticker"
            message.attachment = MessageAttachment(
                name: body.isEmpty ? "Sticker" : body, url: source.url(), mimeType: info.mimetype, size: info.size,
                width: info.width, height: info.height,
                animated: info.isAnimated ?? (info.mimetype == "image/gif"))
        case .poll(let question, _, _, _, _, _, _):
            message.body = question
            message.kind = "m.poll"
        case .liveLocation:
            message.body = "Live location"
            message.kind = "m.location"
        case .other:
            message.body = "Unsupported message"
            message.kind = "other"
        }
        return message
    }

    /// Resolves a file's upload MIME type, falling back to well-known extensions macOS UTType omits (webm, mkv, ogg, opus, flac).
    static func resolvedUploadMIMEType(for url: URL, contentType: UTType?) -> String {
        if let preferred = contentType?.preferredMIMEType, !preferred.isEmpty, preferred != "application/octet-stream" {
            return preferred
        }
        switch url.pathExtension.lowercased() {
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        case "ogg", "opus": return "audio/ogg"
        case "flac": return "audio/flac"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "aac": return "audio/aac"
        case "svg": return "image/svg+xml"
        default: return contentType?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    /// Builds SDK upload parameters with optional formatted caption, mentions, and reply/thread relation.
    static func uploadParameters(
        url: URL, captionDraft: String?, replyToID: String?, threadRootID: String?, mentions: Mentions?
    ) throws -> UploadParameters {
        let formatted = captionDraft.flatMap { draft in
            let parsed = ComposerFormat.message(draft: draft)
            return parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : parsed
        }
        // When replying to a specific event inside a thread, pass `inReplyTo` directly so the SDK's thread timeline
        // constructs the canonical `m.thread` + `m.in_reply_to` relation without overwriting `extraContentJson`.
        let relation: String? =
            if let root = threadRootID, replyToID == nil {
                try {
                    let payload: [String: Any] = [
                        "m.relates_to": [
                            "rel_type": "m.thread",
                            "event_id": root,
                            "is_falling_back": true,
                            "m.in_reply_to": ["event_id": root],
                        ]
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                    return String(decoding: data, as: UTF8.self)
                }()
            } else {
                nil
            }
        return UploadParameters(
            source: .file(filename: url.path),
            caption: formatted?.body,
            formattedCaption: formatted?.html.map { FormattedBody(format: .html, body: $0) },
            mentions: formatted != nil ? mentions : nil,
            inReplyTo: replyToID,
            extraContentJson: relation)
    }

    /// `uniqueID` is the timeline item's own ID, which outlives the switch from a local echo to its remote event.
    static func message(
        _ item: EventTimelineItem, roomID: String, ownUserID: String?, uniqueID: String? = nil,
        includeSystemEvents: Bool = false
    )
        -> ChatMessage?
    {
        let eventID = identifier(item.eventOrTransactionId)
        guard case .msgLike(let content) = item.content else {
            guard includeSystemEvents,
                let system = RoomSystemEvent.from(
                    item.content, senderID: item.sender, senderProfile: item.senderProfile)
            else { return nil }
            var notice = ChatMessage(
                id: uniqueID ?? eventID, roomID: roomID, senderID: item.sender,
                senderName: profileName(item.senderProfile, userID: item.sender),
                body: system.plainText() ?? "",
                timestamp: Date(timeIntervalSince1970: Double(item.timestamp) / 1000),
                kind: ChatMessage.systemKind)
            notice.systemEvent = system
            if uniqueID != nil { notice.timelineEventID = eventID }
            return notice
        }
        var result = project(
            content, id: uniqueID ?? eventID, roomID: roomID, senderID: item.sender,
            senderName: profileName(item.senderProfile, userID: item.sender), timestamp: item.timestamp)
        if uniqueID != nil { result.timelineEventID = eventID }
        if !result.isRedacted {
            result.reactions = item.reactions.map {
                MessageReaction(
                    key: $0.key, count: $0.senders.count, mine: $0.senders.contains { $0.senderId == ownUserID },
                    senders: $0.senders.map(\.senderId))
            }
        }
        if case .ready(_, _, let avatar, _, _) = item.senderProfile { result.avatarURL = avatar }
        result.readBy = Array(item.readReceipts.keys)
        if let state = item.localSendState {
            switch state {
            case .notSentYet: result.sendState = "sending"
            case .sendingFailed: result.sendState = "failed"
            case .sent: result.sendState = "sent"
            }
        }
        result.pendingChange = pendingChange(edit: item.editSendState, redaction: item.redactionSendState)
        return result
    }

    static func uploadProgress(from state: EventSendState?) -> Double? {
        guard case .notSentYet(let progress?) = state, progress.progress.total > 0 else { return nil }
        return min(1, max(0, Double(progress.progress.current) / Double(progress.progress.total)))
    }

    private static func pendingChange(edit: EventSendState?, redaction: EventSendState?) -> ChatMessage.PendingChange? {
        if let redaction, !isSent(redaction) { return .deleting }
        if let edit, !isSent(edit) { return .editing }
        return nil
    }

    private static func isSent(_ state: EventSendState) -> Bool {
        if case .sent = state { return true }
        return false
    }

    static func unableToDecrypt(_ encrypted: EncryptedMessage) -> (body: String, unlockable: Bool) {
        switch encrypted {
        case .megolmV1AesSha2(_, let cause):
            switch cause {
            case .sentBeforeWeJoined:
                return ("Sent before you joined", false)
            case .historicalMessageAndBackupIsDisabled:
                return ("History isn’t available on this device", false)
            case .historicalMessageAndDeviceIsUnverified, .withheldForUnverifiedOrInsecureDevice:
                return ("Verify this device to read", true)
            case .withheldBySender:
                return ("The sender didn’t share this message with this device", false)
            case .verificationViolation:
                return ("Sent by an unverified session", false)
            case .unsignedDevice:
                return ("Sent by an unverified device", false)
            case .unknownDevice:
                return ("Sent by an unknown device", false)
            case .unknown:
                return ("Waiting for keys…", true)
            }
        case .olmV1Curve25519AesSha2, .unknown:
            return ("Waiting for keys…", true)
        }
    }

    static func searchMessages(_ results: [SearchServiceResult], roomID: String?) -> [ChatMessage] {
        var seen = Set<String>()
        return results.compactMap { result in
            guard case .message(let room, let value) = result, roomID == nil || roomID == room,
                case .msgLike(let content) = value.content,
                seen.insert("\(room)|\(value.eventId)").inserted
            else { return nil }
            let name = profileName(value.senderProfile, userID: value.sender)
            var message = project(
                content, id: value.eventId, roomID: room, senderID: value.sender, senderName: name,
                timestamp: value.timestamp)
            if case .ready(_, _, let avatar, _, _) = value.senderProfile { message.avatarURL = avatar }
            return message.isRedacted ? nil : message
        }
    }
}

// Diff callbacks can arrive on Rust worker threads. Apply each batch under the same lock before handing a snapshot to
// SwiftUI.
private final class TimelineObserver: TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TimelineItem] = []
    private var revision = 0
    /// The items, their revision, and the event IDs of the messages this update shows deleted.
    let callback: @Sendable ([TimelineItem], Int, [String]) -> Void
    init(_ callback: @escaping @Sendable ([TimelineItem], Int, [String]) -> Void) { self.callback = callback }
    var snapshot: (items: [TimelineItem], revision: Int) { lock.withLock { (items, revision) } }
    func onUpdate(diff: [TimelineDiff]) {
        let changes = diff.map(\.change)
        lock.lock()
        items.apply(changes)
        revision += 1
        let snapshot = items
        let nextRevision = revision
        lock.unlock()
        let values = changes.flatMap(\.values)
        // Off the main thread, before the rows that show these bodies exist.
        MatrixMapping.renderBodies(of: values)
        callback(snapshot, nextRevision, values.compactMap(MatrixMapping.deletedEventID))
    }
}

/// The items a timeline holds, for a one-time look.
private final class LatestItems: TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TimelineItem] = []
    var values: [TimelineItem] { lock.withLock { items } }
    func onUpdate(diff: [TimelineDiff]) { lock.withLock { items.apply(diff.map(\.change)) } }
}

private final class RoomsObserver: RoomListEntriesListener, @unchecked Sendable {
    let callback: @Sendable ([RoomListEntriesUpdate]) -> Void
    init(_ callback: @escaping @Sendable ([RoomListEntriesUpdate]) -> Void) { self.callback = callback }
    func onUpdate(roomEntriesUpdate: [RoomListEntriesUpdate]) { callback(roomEntriesUpdate) }
}

private final class TypingObserver: TypingNotificationsListener, @unchecked Sendable {
    let callback: @Sendable ([String]) -> Void
    init(_ callback: @escaping @Sendable ([String]) -> Void) { self.callback = callback }
    func call(typingUserIds: [String]) { callback(typingUserIds) }
}

private final class SessionPersistence: ClientSessionDelegate, @unchecked Sendable {
    let storeID: String
    let storeKey: Data
    private let credentials: SecureSessionStore
    private let lock = NSLock()
    private var active = true
    private var cachedSession: StoredSession?
    let failure: @Sendable () -> Void
    init(
        storeID: String, storeKey: Data, credentials: SecureSessionStore, initialSession: StoredSession?,
        failure: @escaping @Sendable () -> Void
    ) {
        self.storeID = storeID
        self.credentials = credentials
        self.storeKey = storeKey
        self.cachedSession = initialSession
        self.failure = failure
    }
    func deactivate() {
        lock.lock()
        active = false
        cachedSession = nil
        lock.unlock()
    }
    func cache(_ session: StoredSession) {
        lock.lock()
        defer { lock.unlock() }
        if active, session.storeID == storeID, session.storeKey == storeKey { cachedSession = session }
    }
    func retrieveSessionFromKeychain(userId: String) throws -> Session {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard active, let stored = cachedSession, stored.userId == userId, stored.storeID == storeID else {
                throw MatrixServiceError.signedOut
            }
            return Session(
                accessToken: stored.accessToken, refreshToken: stored.refreshToken, userId: stored.userId,
                deviceId: stored.deviceId, homeserverUrl: stored.homeserverUrl, oauthData: stored.oidcData,
                slidingSyncVersion: .native)
        } catch {
            throw ClientError.Generic(
                msg: "Stored session is unavailable. Unlock Keychain or sign in again.", details: nil)
        }
    }
    func saveSessionInKeychain(session: Session) {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        let stored = StoredSession(
            accessToken: session.accessToken, refreshToken: session.refreshToken, userId: session.userId,
            deviceId: session.deviceId, homeserverUrl: session.homeserverUrl, oidcData: session.oauthData,
            storeID: storeID, storeKey: storeKey)
        cachedSession = stored
        do { try credentials.save(stored) } catch { failure() }
    }
}

private final class NotificationsObserver: SyncNotificationListener, @unchecked Sendable {
    let callback: @Sendable (NotificationItem, String) -> Void
    init(_ callback: @escaping @Sendable (NotificationItem, String) -> Void) { self.callback = callback }
    func onNotification(notification: NotificationItem, roomId: String) { callback(notification, roomId) }
}

private final class SessionAuthObserver: ClientDelegate, @unchecked Sendable {
    let onAuthError: @Sendable (Bool) -> Void
    init(_ onAuthError: @escaping @Sendable (Bool) -> Void) { self.onAuthError = onAuthError }
    func didReceiveAuthError(isSoftLogout: Bool) { onAuthError(isSoftLogout) }
    func onBackgroundTaskErrorReport(taskName: String, error: BackgroundTaskFailureReason) {}
}

private final class SearchResultsObserver: SearchServiceResultsListener, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [SearchServiceResult] = []
    private var revision = 0
    let callback: @Sendable ([SearchServiceResult], Int) -> Void
    init(_ callback: @escaping @Sendable ([SearchServiceResult], Int) -> Void) { self.callback = callback }
    func onUpdate(updates: [SearchServiceResultsUpdate]) {
        lock.lock()
        results.apply(updates.map(\.change))
        revision += 1
        let snapshot = results
        let nextRevision = revision
        lock.unlock()
        callback(snapshot, nextRevision)
    }
}

private final class SearchPaginationObserver: SearchServicePaginationStateListener, @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0
    let callback: @Sendable (SearchServicePaginationState, Int) -> Void
    init(_ callback: @escaping @Sendable (SearchServicePaginationState, Int) -> Void) { self.callback = callback }
    func onUpdate(paginationState: SearchServicePaginationState) {
        lock.lock()
        revision += 1
        let nextRevision = revision
        lock.unlock()
        callback(paginationState, nextRevision)
    }
}

@MainActor
@Observable final class MatrixService {
    /// Where the saved session and vault keys live.
    @ObservationIgnored let credentials: SecureSessionStore
    /// Where the SDK stores of the sessions those credentials name live.
    @ObservationIgnored private let storeRoots: [URL]
    convenience init() { self.init(credentials: .shared, storeRoots: SessionStores.roots) }
    init(
        credentials: SecureSessionStore, storeRoots: [URL],
        connectionRecovery: ConnectionRecovery? = nil
    ) {
        self.credentials = credentials
        self.storeRoots = storeRoots
        self.connectionRecovery = connectionRecovery ?? ConnectionRecovery()
    }
    let verification = VerificationService()
    let threadFeed = ThreadFeedService()
    private(set) var isMarkingAllThreadsRead = false
    @ObservationIgnored private var queuedMarkAllThreadsPlans: [MarkAllThreadsPlan] = []
    @ObservationIgnored private var participatedThreadKeys = Set<String>()
    let activity = ActivityService()
    let people = PeopleService()
    let pinnedMessages = PinnedMessagesService()
    let savedMessages = SavedMessagesService()
    let presence = PresenceService()
    let sharedFiles = SharedFilesService()
    let avatarImages = AvatarImageCache()
    let uploadProgress = UploadProgressStore()
    /// Decoded inline images and posters by event and source, so a row that comes back draws its picture at once.
    let mediaImages: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 128 * 1_024 * 1_024
        return cache
    }()
    private let roomSubscriptions = RoomSubscriptionCoordinator()
    private let readDelivery = ReadStateDelivery()
    private(set) var pendingInvitationRoomIDs = Set<String>()
    @ObservationIgnored private lazy var invitationActions = InvitationActions { [weak self] pending in
        self?.pendingInvitationRoomIDs = pending
    }
    private var lastAutomaticReceipt: ReadReceiptTarget?
    /// Bumps when an already-open conversation receives a non-own reaction or server unread count increase, so
    /// ReadTracking re-sends `timeline.markAsRead` even though `latestVisibleEventID` did not change.
    private(set) var unreadAckToken = 0
    /// Same re-arm token for non-own reactions arriving in an already-open thread.
    private(set) var threadAckToken = 0
    @ObservationIgnored private var observedOpenRoomUnread:
        (roomID: String, unread: Int, unreadMessages: Int, mentions: Int)?
    /// Rooms marked unread locally before sync publishes `isMarkedUnread == true`, so re-entering still clears the flag.
    @ObservationIgnored private var locallyMarkedUnreadRooms = Set<String>()
    var timelineSelectionID: UUID { selection }
    var status: ConnectionStatus = .signedOut
    private(set) var connectionErrorMessage: String?
    private(set) var connectionState = MatrixConnectionState.idle
    /// Your own dot goes hollow: the connection dropped or is reconnecting, as opposed to first connecting.
    var connectionLost: Bool {
        sessionExpired || [.offline, .stopped, .failed].contains(connectionState)
            || connectionState == .connecting
                && (connectionErrorMessage == ConnectionHealth.reconnecting.label || offersToTryNow)
    }
    /// Your own presence dot on the sidebar avatar: green only when live (or in preview), hollow once lost or stuck
    /// connecting, and absent during the brief initial handshake so it never claims Connected before sync is live.
    func ownPresence(downLongEnough: Bool = false) -> Presence? {
        if isPreview || connectionState == .running { return .active }
        if connectionLost || downLongEnough { return .away }
        return nil
    }
    /// Human-readable channel state shown in the profile menu and avatar tooltip.
    var connectionStatusLabel: String {
        if isPreview { return "Preview" }
        if sessionExpired { return "Session expired" }
        if connectionState == .running { return ConnectionHealth.connected.label }
        if let notice = connectionErrorMessage { return notice }
        switch connectionState {
        case .idle, .connecting: return ConnectionHealth.connecting.label
        case .offline: return ConnectionHealth.offline.label
        case .stopped: return ConnectionHealth.paused.label
        case .failed: return ConnectionHealth.reconnecting.label
        case .running: return ConnectionHealth.connected.label
        }
    }
    /// The homeserver host for inspection in the profile menu.
    var homeserverHost: String? {
        guard let raw = homeserverURL, !raw.isEmpty else { return nil }
        return URL(string: raw)?.host ?? raw
    }
    /// Suppress red recoverable failures while offline or reconnecting, since those messages will retry automatically.
    var suppressesRecoverableSendFailures: Bool { !sessionExpired && connectionState != .running }
    /// A crossed-out Wi-Fi only when the network itself is gone; reaching the server again turns an arrow.
    var connectionSymbol: String {
        connectionErrorMessage == ConnectionHealth.offline.label ? "wifi.slash" : "arrow.clockwise"
    }
    private(set) var isRetryingConnection = false
    private(set) var canRetryConnection = false
    /// Connecting has gone a full wait without an answer, so the notice says so and offers to try now.
    var offersToTryNow: Bool { connectionErrorMessage == ConnectionHealth.stalled.label }
    private(set) var sessionExpired = false
    private(set) var sessionExpiredIsSoftLogout = false
    /// Increments each time sync transitions back to `.running`, so views can retry failed reads and gates.
    private(set) var reconnectCount = 0
    private var clientDelegateHandle: TaskHandle?
    private let connectionRecovery: ConnectionRecovery
    private static let sessionExpiredError = MatrixServiceError.request("Your session expired. Sign in again.")
    private func assertActiveSession() throws {
        if sessionExpired { throw Self.sessionExpiredError }
    }
    private var refusedChanges: RefusedChanges?
    private var profileLoadTask: Task<Void, Never>?
    private var needsInitialProfileLoad = false
    private var failedSubscriptionRoomID: String?
    private var failedOpen: (roomID: String, eventID: String?)?
    private var profileRevision: UInt64 = 0
    private var avatarRevision: UInt64 = 0
    private var roomDetailsSaves = Set<String>()
    private var connectionStopTask: (id: UUID, task: Task<Void, Never>)?
    private(set) var sessionCleanupPending = false
    /// Sign-in and sign-out exclude each other for the whole of their SDK and Keychain work,
    /// so a late credential delete can never erase a newer sign-in.
    private enum AuthOperation { case signingIn, signingOut }
    private var authOperation: AuthOperation?
    private static let authBusy = MatrixServiceError.request(
        "Still signing in or out. Try again in a moment.")
    var canChangeAuthentication: Bool {
        authOperation == nil && !sessionCleanupPending && connectionStopTask == nil
    }
    var errorMessage: String?
    @ObservationIgnored private var acknowledgedRooms: [String: RoomAcknowledgement] = [:]
    var rooms: [ChatRoom] {
        get { displayedRooms }
        set {
            var next = newValue
            if !acknowledgedRooms.isEmpty {
                var retained: [String: RoomAcknowledgement] = [:]
                for index in next.indices {
                    let id = next[index].id
                    guard var read = acknowledgedRooms[id], read.apply(to: &next[index]) else { continue }
                    retained[id] = read
                }
                acknowledgedRooms = retained
            }
            guard displayedRooms != next else { return }
            let previous = displayedRooms
            displayedRooms = next
            withdrawReadRooms(from: previous, to: next)
        }
    }
    /// Local reads update the display directly. Only synced room changes can acknowledge other Activity items.
    private var displayedRooms: [ChatRoom] = [] {
        didSet { updateSelectedRoom() }
    }
    var workspaces: [Workspace] = []
    /// False until the first read of the room list after signing in, so an empty list is not shown as no rooms.
    var roomsLoaded = false
    var messages: [ChatMessage] = [] {
        didSet {
            updateLockedMessages()
            if messages.first?.id != oldValue.first?.id { blankPages = 0 }
            if Self.hasAddedOtherReaction(from: oldValue, to: messages) {
                lastAutomaticReceipt = nil
                unreadAckToken += 1
            }
            if let root = conversationRoot(), let shown = threadMessages.first,
                root != Self.threadRootCopy(shown, id: root.id)
            {
                threadMessages[0] = root
            }
            countThreadReplies()
            refreshUnreadThreads()
        }
    }
    private struct LocalThreadReadCutoff: Equatable, Sendable {
        var cutoff: Date
        var eventID: String?
    }
    private struct PendingActivityReceipt: Sendable {
        let roomID: String
        let eventID: String
        let itemMs: UInt64
        let timestamp: Date
        let threadRootID: String?
    }
    /// Thread roots in the open conversation with replies newer than the reader's receipt.
    private(set) var unreadThreadRootIDs = Set<String>()
    @ObservationIgnored private var locallyReadThreadRoots: [String: LocalThreadReadCutoff] = [:]
    @ObservationIgnored private var unreadThreadsTask: Task<Void, Never>?
    @ObservationIgnored private var lastUnreadThreadsKey: String?
    @ObservationIgnored private var activeUnreadThreadsFingerprint: String?
    @ObservationIgnored private var pendingUnreadThreadsForce = false
    @ObservationIgnored private var pendingActivityReceipts: [String: PendingActivityReceipt] = [:]
    @ObservationIgnored private var activityBackfillTask: Task<Void, Never>?
    @ObservationIgnored private var lastActivityBackfillAt: Date?
    @ObservationIgnored private var backfilledInitialRooms = false
    /// Whether the open conversation or open thread shows undecryptable messages this device can unlock; apart from
    /// `messages`, so its readers aren't redrawn by every message.
    private(set) var hasLockedMessages = false
    private func updateLockedMessages() {
        let locked =
            messages.contains { $0.kind == "m.room.encrypted" && $0.isUnlockable }
            || threadMessages.contains { $0.kind == "m.room.encrypted" && $0.isUnlockable }
        if locked != hasLockedMessages { hasLockedMessages = locked }
    }
    private(set) var sendFailures: [SendQueueMessageKey: MessageSendFailure] = [:] {
        didSet { publishGlobalSendQueue() }
    }
    private(set) var failedSendRoomIDs = Set<String>()
    private(set) var queuedSendCount = 0
    private(set) var pendingSendActions = Set<SendQueueMessageKey>()
    /// Failed messages currently retrying so the row immediately transitions out of red "Not delivered".
    private(set) var retryingSendKeys = Set<SendQueueMessageKey>()
    /// Messages and files sent from this device so far, by the room and the thread they went to.
    private(set) var sends: [Conversation: Int] = [:]
    private var mainSendFailures: [SendQueueMessageKey: MessageSendFailure] = [:]
    private var threadSendFailures: [SendQueueMessageKey: MessageSendFailure] = [:]
    private var globalSendQueue = SendQueueTracker()
    var threadMessages: [ChatMessage] = [] {
        didSet {
            updateLockedMessages()
            if oldestThreadReplyID(in: threadMessages) != oldestThreadReplyID(in: oldValue) {
                threadBlankPages = 0
            }
            if Self.hasAddedOtherReaction(from: oldValue, to: threadMessages) {
                lastThreadReceipt = nil
                threadAckToken += 1
            }
            countThreadReplies()
        }
    }
    private func oldestThreadReplyID(in items: [ChatMessage]) -> String? {
        items.first { $0.eventID != threadOpening?.rootID }?.id
    }
    private static func hasAddedOtherReaction(from old: [ChatMessage], to next: [ChatMessage]) -> Bool {
        guard !old.isEmpty else { return false }
        var previous: [String: Int] = [:]
        previous.reserveCapacity(old.count)
        for message in old {
            previous[message.eventID] = message.reactions.reduce(0) { $0 + max(0, $1.count - ($1.mine ? 1 : 0)) }
        }
        return next.contains { message in
            guard let before = previous[message.eventID] else { return false }
            let after = message.reactions.reduce(0) { $0 + max(0, $1.count - ($1.mine ? 1 : 0)) }
            return after > before
        }
    }
    /// The open thread's root, and the reply count its opener showed, which stays while the thread shows; nil while no
    /// thread pane shows.
    var threadOpening: (rootID: String, openedWith: Int?)? {
        didSet {
            if threadOpening?.rootID != oldValue?.rootID {
                seenMarks = seenMarks.filter { $0.key.threadRootID == nil }
            }
            countThreadReplies()
            threadPageError = nil
        }
    }
    /// Whether the open thread's own timeline holds its root, which the SDK adds only with the thread's start.
    private var threadHoldsRoot = false {
        didSet { if threadHoldsRoot != oldValue { countThreadReplies() } }
    }
    /// The line under the open thread's root that counts its replies; nil for none.
    private(set) var threadRepliesLine: Int?
    /// Nothing but the shared rule decides the line, from what the thread and its conversation hold now.
    private func countThreadReplies() {
        let line = threadOpening.flatMap { opening in
            ThreadRepliesLine.count(
                loadedToRoot: isPreview || (threadHoldsRoot && !hasMoreThreadHistory),
                replies: threadMessages.lazy.filter { $0.eventID != opening.rootID },
                rootSummary: messages.first { $0.eventID == opening.rootID }?.replyCount,
                openedWith: opening.openedWith)
        }
        if line != threadRepliesLine { threadRepliesLine = line }
    }
    private(set) var hasMoreHistory = true
    /// Older pages asked for since an older message last showed. Joins, topic changes and other events the timeline
    /// hides can fill page after page, so a conversation stops loading history on its own after a few of those.
    private var blankPages = 0
    /// False until the timeline opens: a conversation opened at an older message shows before it does.
    var loadsMoreHistory: Bool { timeline != nil && hasMoreHistory && blankPages < 5 }
    private(set) var hasMoreForwardHistory = false
    private(set) var isLoadingForwardHistory = false
    private(set) var firstUnreadEventID: String?
    private var forwardLoadID: UUID?
    private(set) var hasMoreThreadHistory = true { didSet { countThreadReplies() } }
    /// Older thread pages asked for since an older reply last showed; mirrors `blankPages` on main timelines so
    /// pages of edits, reactions, or redactions never loop auto-pagination indefinitely.
    private var threadBlankPages = 0
    /// False until the thread's timeline opens, so the pane never asks for older replies before it can load them.
    var loadsMoreThreadHistory: Bool {
        threadTimeline != nil && loadedThreadRootID != nil && hasMoreThreadHistory && threadBlankPages < 5
    }
    /// Why the open thread's last page failed, nil once one loads, and gone with the pane. The pane says so, and asks
    /// again only after the reader retries or the connection comes back.
    private(set) var threadPageError: String?
    /// The reader, or the connection coming back, asks for the thread's failed page again, wherever the pane is.
    func retryThreadPage() {
        guard let rootID = threadOpening?.rootID else { return }
        threadBlankPages = 0
        threadRevealedSelection = threadSelection
        threadAnchorSearchDoneSelection = threadSelection
        threadPageError = nil
        Task { _ = try? await loadMoreThread(rootID: rootID) }
    }
    /// Whether the open thread's pane is loading a page, whoever asked for it.
    var isLoadingThreadPage: Bool { threadPage?.selection == threadSelection }
    /// The open thread's pages that landed, whoever asked for them; the pane looks for the next as each lands.
    private(set) var threadPagesLanded = 0
    var members: [ChatUser] = []
    /// Whether your power level lets you notify the whole selected room, read with its members.
    var canMentionRoom = false
    var user: ChatUser?
    /// Emoji this account reacted with, newest first, kept in its account data so Element shares them.
    private(set) var recentEmoji: [String] = []
    var selectedRoomID: String? { didSet { updateSelectedRoom() } }
    /// The open conversation's entry in `rooms`, apart so its readers are not redrawn by changes to other rooms.
    /// Without its unread state or latest-message preview, which change with every message in it; the sidebar shows
    /// those from `rooms`.
    private(set) var selectedRoom: ChatRoom?
    private func updateSelectedRoom() {
        let previousDirect = selectedRoom?.id == selectedRoomID ? selectedRoom?.isDirect : nil
        var room = rooms.first { $0.id == selectedRoomID }
        if let current = room {
            if let previous = observedOpenRoomUnread, previous.roomID == current.id,
                current.unread > previous.unread || current.unreadMessages > previous.unreadMessages
                    || current.mentions > previous.mentions
            {
                lastAutomaticReceipt = nil
                unreadAckToken += 1
            }
            observedOpenRoomUnread = (current.id, current.unread, current.unreadMessages, current.mentions)
        } else {
            observedOpenRoomUnread = nil
        }
        // Accepted elsewhere, an invitation on screen opens as the conversation it now is.
        if let id = room?.id, room?.membership == "join", selectedRoom?.id == id, selectedRoom?.membership == "invite" {
            Task { await selectRoom(id) }
        }
        room?.clearUnread()
        room?.fullyReadEventID = nil
        room?.latest = nil
        if room != selectedRoom { selectedRoom = room }
        if let id = selectedRoomID, shownTimelineRoomID == id, room?.isDirect != previousDirect,
            let observer = timelineObserver
        {
            showTimeline(observer.snapshot, roomID: id, force: true)
        }
    }
    /// Only newly seen mentions count against the current summary. Old opened rows can predate it.
    @discardableResult
    func markActivitySeen(fromReceipt: Bool = false, _ seen: (ActivityItem) -> Bool) -> [ActivityItem] {
        let opened = activity.markSeen(seen)
        let counted = opened.filter { $0.hasMention && (!fromReceipt || !activity.isBackfill($0.id)) }
        for (roomID, mentions) in Dictionary(grouping: counted, by: \.roomID) {
            // Only server receipts can explain a prior server decrease. Local reads are independent.
            var newlyRead = mentions.count
            if fromReceipt, let drop = syncedMentionDrops[roomID] {
                syncedMentionDrops[roomID] = drop > newlyRead ? drop - newlyRead : nil
                newlyRead -= min(drop, newlyRead)
                if newlyRead == 0 { continue }
            }
            guard let index = rooms.firstIndex(where: { $0.id == roomID && $0.mentions > 0 }) else { continue }
            let room = rooms[index]
            let unseen = activity.items.count { $0.roomID == roomID && $0.hasMention && !$0.opened }
            let remaining = max(unseen, room.mentions - newlyRead)
            guard remaining < room.mentions else { continue }
            let previous = acknowledgedRooms[roomID]
            acknowledgedRooms[roomID] = RoomAcknowledgement(
                snapshot: previous?.snapshot ?? RoomUnreadSnapshot(room), wholeRoom: previous?.wholeRoom ?? false,
                through: max(previous?.through ?? .distantPast, mentions.map(\.timestamp).max() ?? .distantPast),
                remainingMentions: remaining)
            displayedRooms[index].mentions = remaining
        }
        return opened
    }

    /// Notifications can arrive on either side of a room write. Only uncovered mentions can restore a badge.
    private func reconcileLocalMentions(in roomID: String) {
        guard var read = acknowledgedRooms[roomID] else { return }
        let unseen = activity.items.count {
            $0.roomID == roomID && $0.hasMention && !$0.opened
                && (read.wholeRoom ? $0.timestamp > read.through : $0.timestamp >= read.through)
        }
        let count = min(read.snapshot.mentions, max(read.wholeRoom ? 0 : read.remainingMentions, unseen))
        guard count != read.remainingMentions, let index = rooms.firstIndex(where: { $0.id == roomID }) else {
            return
        }
        read.remainingMentions = count
        acknowledgedRooms[roomID] = read
        displayedRooms[index].mentions = count
    }

    /// A room count can settle before even the notification arrives. Each decrease accounts for at most
    /// that many receipts, until a fresh count arrives or the room is read.
    @ObservationIgnored private var syncedMentionDrops: [String: Int] = [:]

    private func withdrawReadRooms(from previous: [ChatRoom], to current: [ChatRoom]) {
        guard client != nil, connectionStopTask == nil, !previous.isEmpty else { return }
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var cleared = Set<String>()
        var resolvedInvites = Set<String>()
        var clearedMentions = Set<String>()
        var decreased = Set<String>()
        for old in previous {
            let now = currentByID[old.id]
            let wasUnread = old.membership == "join" && (old.hasUnread || old.mentions > 0)
            let nowReadOrGone =
                now == nil || now?.membership == "leave"
                || (now?.membership == "join" && now?.hasUnread == false && now?.mentions == 0)
            let resolvedInvite = old.membership == "invite" && now?.membership != "invite"
            if wasUnread && nowReadOrGone { cleared.insert(old.id) }
            if resolvedInvite {
                cleared.insert(old.id)
                resolvedInvites.insert(old.id)
            }
            if old.membership == "join", let now, now.membership == "join", now.mentions > 0,
                now.mentions <= old.mentions
            {
                if now.mentions < old.mentions {
                    syncedMentionDrops[old.id, default: 0] += old.mentions - now.mentions
                }
            } else {
                syncedMentionDrops[old.id] = nil
                if old.membership == "join", old.mentions > 0, now?.membership == "join", now?.mentions == 0 {
                    clearedMentions.insert(old.id)
                }
            }
            if old.membership == "join", let now, now.membership == "join",
                now.unread < old.unread || now.unreadMessages < old.unreadMessages || now.mentions < old.mentions
                    || now.fullyReadEventID != old.fullyReadEventID || (old.isMarkedUnread && !now.isMarkedUnread)
            {
                decreased.insert(old.id)
            }
        }
        // Permanently mark non-thread items read (bounded by the room's latest event when known) so a later message
        // never resurrects old items while a newer notification arriving before a stale summary stays unread.
        if !cleared.isEmpty || !clearedMentions.isEmpty {
            let cutoffs: [String: Date] = Dictionary(
                uniqueKeysWithValues: current.compactMap { room in
                    room.latest.map { (room.id, $0.timestamp) }
                })
            activity.markSeen { item in
                if item.kind == .invite { return resolvedInvites.contains(item.roomID) }
                guard item.threadRootID == nil else { return false }
                if let cutoff = cutoffs[item.roomID], item.timestamp > cutoff { return false }
                if cleared.contains(item.roomID) { return true }
                return item.hasMention && clearedMentions.contains(item.roomID)
            }
        }
        if !cleared.isEmpty, let notifications {
            let roomsToWithdraw = cleared
            Task { await notifications.withdrawRooms(roomsToWithdraw) }
        }
        // Check server receipts for any remaining unopened items (thread replies, partial reads, reactions).
        let candidateRooms = cleared.union(clearedMentions).union(decreased)
        if !candidateRooms.isEmpty {
            let roomsWithUnopened = Set(
                activity.items.compactMap { item in
                    !item.opened && item.kind != .invite && candidateRooms.contains(item.roomID) ? item.roomID : nil
                })
            if !roomsWithUnopened.isEmpty { reconcileActivityReceipts(roomIDs: roomsWithUnopened) }
        }
    }
    var typingUsers: [String] = []
    var isPreview = false
    /// Inline images and videos the reader collapsed, by event ID; they stay collapsed until the app quits.
    var collapsedMedia = Set<String>()
    var searchResults: [ChatMessage] = []
    var searchState = "idle"
    var searchErrorMessage: String?
    var searchHasMore = false
    private(set) var searchIndexingState: SearchIndexingState = .idle
    let publicDirectory = PublicRoomDirectoryService()
    /// Set while the main timeline is one loaded around an older message rather than the live one.
    var focusedEventID: String?
    /// The message the open conversation scrolls to and highlights.
    var jump: MessageJump?
    private(set) var homeserverURL: String?
    var notificationHandler: ((DesktopMessageNotification) -> Void)?
    /// The banners a deleted message takes back; the window sets it.
    @ObservationIgnored var notifications: DesktopNotificationDelivery?
    /// Messages a pass is asking about, so another pass doesn't ask again before the answer.
    @ObservationIgnored private var asking = Set<String>()
    /// The pass that last asked about each copy, so a long list is asked about in turns.
    @ObservationIgnored private var askedInPass: [String: Int] = [:]
    @ObservationIgnored private var passes = 0
    /// Serialized receipt reconciliation for unopened Activity items; cancelled on sign-out.
    @ObservationIgnored private var activityReceiptTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReceiptRoomIDs = Set<String>()
    @ObservationIgnored private var pendingReceiptAll = false
    /// Cached server origin timestamps for receipt target events (`"\(roomID)\0\(eventID)"`), cleared on sign-out.
    @ObservationIgnored private var receiptEventTimestamps: [String: UInt64] = [:]
    var notificationSessionID: UUID { sessionGeneration }
    let notificationRetries = NotificationSettingsRetryState()
    private var client: Client?
    private var roomList: RoomListEntriesWithDynamicAdaptersResult?
    private var handles: [TaskHandle] = []
    private var timeline: Timeline?
    private var timelineObserver: TimelineObserver?
    private var timelineHandle: TaskHandle?
    /// The open conversation's live timeline; nil while it shows one opened at an older message.
    private var liveTimeline: KeptTimeline?
    private var recentTimelines = RecentTimelines<KeptTimeline>()
    private var recentThreads = RecentTimelines<KeptThread>()
    /// A jump inside the conversation on screen, prepared aside by its own token while that conversation keeps
    /// `selection`. It goes on while its reader waits for it.
    private var jumping: (token: UUID, isAwaited: () -> Bool)?
    private func isJumping(_ token: UUID) -> Bool { jumping?.token == token && jumping?.isAwaited() == true }
    /// A live timeline opened ahead of a click, reading its first page; at most one, for the room last pointed at.
    private var prepared: (roomID: String, token: UUID, task: Task<PreparedRoom?, Never>)?
    private typealias PreparedRoom = (
        timeline: Timeline, observer: TimelineObserver, listener: TaskHandle, firstPage: Task<Bool, Error>
    )
    /// `page` is how the thread's first page went: whether it reached the start, or why it failed.
    private typealias PreparedTimeline = (
        timeline: Timeline, observer: TimelineObserver, listener: TaskHandle, page: Result<Bool, Error>
    )
    /// The open whose conversation is on screen, which can trail `selection` while the next one reads its cache.
    private var shownSelection: UUID?
    /// The timeline whose rows the conversation pane shows. It changes when another conversation goes up, or when rows
    /// of another timeline replace those on screen, and each gets a table of its own.
    private(set) var shownTimelineID = UUID()
    enum OpenState { case opening, ready, failed }
    /// Where the conversation on screen stands: its open on its way, its timeline in place, or its open failed. Nil
    /// for none, or an invitation.
    private(set) var openState: OpenState?
    /// The conversation on screen is still reading its first rows: it is opening, or it has none to show and older
    /// ones are on their way or still to read.
    var timelineLoading: Bool {
        switch openState {
        case .opening: true
        case .ready: messages.isEmpty && (readingOlder || hasMoreHistory && blankPages < 5)
        case .failed, nil: false
        }
    }
    private var readingOlder: Bool { timeline.map { olderPages[ObjectIdentifier($0)] != nil } ?? false }
    private var typingHandle: TaskHandle?
    private var threadTimeline: Timeline?
    private var threadHandle: TaskHandle?
    private var timelineRevision = 0
    private var threadRevision = 0
    private(set) var threadSelection = UUID()
    private var loadedThreadRootID: String?
    /// Thread selection whose `timelineWithConfiguration` threw, so the pane stops holding back the cached root.
    private var threadBuildFailedSelection: UUID?
    /// Thread selection whose pane already showed its root (e.g. after first-page error or ready), so retrying a
    /// failed page never re-hides an already-visible root.
    private var threadRevealedSelection: UUID?
    /// Thread selection whose bounded search for a remembered reply beyond page 1 has finished.
    private(set) var threadAnchorSearchDoneSelection: UUID?
    /// Thread selection currently awaiting older pages or a concurrent end-of-history diff for a remembered/jumped
    /// target, keeping the pane from opening prematurely when `endReached` beats the listener diff.
    private(set) var searchingThreadTargetSelection: UUID?
    @ObservationIgnored private var threadAnchorSearchTask: Task<Void, Never>?
    @ObservationIgnored private var threadDiffWaiters: [UUID: () -> Void] = [:]
    /// True once the open thread's SDK timeline is loaded for `rootID`, so actions on thread rows are live.
    func hasThreadTimeline(for rootID: String?) -> Bool {
        guard let rootID else { return false }
        return threadTimeline != nil && loadedThreadRootID == rootID
    }
    /// Brief settle window when an empty-cache room reports `endReached == true` before any messages arrive, so a
    /// concurrent SDK diff listener callback lands before `hasMoreHistory` clears.
    var emptyEndReachedSettle: Duration = .milliseconds(120)
    /// True during the brief empty-cache `endReached` settle window so the pane neither flashes `welcome` nor asks for
    /// redundant older pages while waiting for a concurrent diff callback.
    private(set) var settlingEndReached = false
    @ObservationIgnored private var pendingEndReached: (timeline: ObjectIdentifier, roomID: String)?
    @ObservationIgnored private var pendingEndReachedTask: Task<Void, Never>?
    /// True while the open thread is still building its SDK timeline before reading cached replies.
    var isBuildingThreadTimeline: Bool {
        guard !isPreview, let opening = threadOpening, threadBuildFailedSelection != threadSelection else {
            return false
        }
        return threadTimeline == nil || loadedThreadRootID != opening.rootID
    }
    /// True while the open thread is building its timeline or awaiting its first page before enough cached replies exist.
    var isOpeningThread: Bool {
        guard !isPreview, let opening = threadOpening, threadBuildFailedSelection != threadSelection,
            threadRevealedSelection != threadSelection
        else { return false }
        if isBuildingThreadTimeline { return true }
        guard readyThreadReadSelection != threadSelection && threadPageError == nil else { return false }
        let replyCount = threadMessages.reduce(0) { $0 + ($1.eventID == opening.rootID ? 0 : 1) }
        if replyCount == 0 { return true }
        let expected = max(
            opening.openedWith ?? 0,
            messages.first(where: { $0.eventID == opening.rootID })?.replyCount ?? 0)
        return expected > 0 && !threadHoldsRoot && replyCount < expected
    }
    /// True when the open thread is already known to have replies before its own timeline loads them.
    var threadExpectsReplies: Bool {
        guard let opening = threadOpening else { return false }
        if let openedWith = opening.openedWith, openedWith > 0 { return true }
        if let summary = messages.first(where: { $0.eventID == opening.rootID })?.replyCount, summary > 0 {
            return true
        }
        return false
    }
    /// The open thread's listener, whose snapshot holds what its timeline does, shown or not.
    private var threadSnapshot: TimelineObserver?
    private(set) var reach: Task<Void, Never>?
    private var readyThreadReadSelection: UUID?
    private var lastThreadReceipt: ThreadReadReceiptTarget?
    var threadReadIdentity: ThreadReadIdentity? {
        guard connectionStopTask == nil, !isPreview, client != nil, let account = user?.id,
            let roomID = selectedRoomID, selectedRoom?.membership == "join",
            let root = loadedThreadRootID, visibleActionThreadID == root, threadTimeline != nil,
            readyThreadReadSelection == threadSelection
        else { return nil }
        return ThreadReadIdentity(
            accountID: account, sessionID: sessionGeneration, roomID: roomID,
            timelineID: selection, rootID: root, threadSelectionID: threadSelection,
            presentationID: messageActionThreadPresentationID)
    }
    /// What the conversation's pane last showed, and of which timeline; only the read checks read it.
    private var conversationReport: (timeline: UUID, report: PaneReport)?
    /// What the thread's pane last showed, and of which thread; only the read checks read it.
    private var threadReport: (identity: ThreadReadIdentity, report: PaneReport)?
    /// What the pane shows of the conversation on screen.
    var shownConversationReport: PaneReport? {
        conversationReport.flatMap { $0.timeline == shownTimelineID ? $0.report : nil }
    }
    /// What the pane shows of the thread ready to read.
    var shownThreadReport: PaneReport? {
        threadReport.flatMap { $0.identity == threadReadIdentity ? $0.report : nil }
    }
    /// Whether the reader can see the conversation's pane, and the thread's: shown in the active window, uncovered.
    var readsConversation = true
    var readsThread = true
    /// The newest message seen in the conversation on screen and in its open thread, for each table that shows them;
    /// gone once the reader leaves either.
    @ObservationIgnored private(set) var seenMarks: [TimelineMemory.Key: String] = [:]
    /// A table on its way out, of a conversation or thread already left, says nothing.
    func saw(_ eventID: String?, in key: TimelineMemory.Key) {
        guard key.roomID == selectedRoomID, key.threadRootID == nil || key.threadRootID == threadOpening?.rootID
        else { return }
        seenMarks[key] = eventID
    }
    /// A report from a pane on another timeline than the one on screen is dropped.
    func record(_ report: PaneReport, timeline: UUID) {
        guard timeline == shownTimelineID else { return }
        conversationReport = (timeline, report)
    }
    /// A report from a pane on another thread than the one ready to read, or before one is, is dropped.
    func record(_ report: PaneReport, thread identity: ThreadReadIdentity?) {
        guard let identity, identity == threadReadIdentity else { return }
        threadReport = (identity, report)
    }
    private var visibleActionThreadID: String?
    /// Whether the selected room's conversation is on screen, rather than Activity or another list.
    var showsConversation = true
    private(set) var messageActionThreadPresentationID = UUID()

    // Closing a pane invalidates its actions and read acknowledgements without cancelling the SDK's
    // independent read/listener lifetime.
    func setMessageActionThread(rootID: String?) {
        guard visibleActionThreadID != rootID else { return }
        visibleActionThreadID = rootID
        messageActionThreadPresentationID = UUID()
        // A jump reads back through a thread only while its pane shows.
        reach?.cancel()
        reach = rootID.map { root in Task { [weak self] in await self?.reachJump(inThread: root) } }
    }
    /// Whether a signed-in client is active and not stopping.
    var isAuthenticated: Bool { client != nil && connectionStopTask == nil }
    var messageActionContext: MessageActionTarget.Context {
        MessageActionTarget.Context(
            sessionID: sessionGeneration, userID: user?.id, roomID: selectedRoomID,
            timelineID: selection, threadSelectionID: threadSelection,
            threadPresentationID: messageActionThreadPresentationID,
            readyThreadID: threadTimeline != nil && visibleActionThreadID == loadedThreadRootID
                ? loadedThreadRootID : nil,
            authenticated: client != nil && connectionStopTask == nil,
            joined: selectedRoom?.membership == "join", preview: isPreview)
    }
    func captureMessageAction(message: ChatMessage, surface: MessageActionTarget.Surface) -> MessageActionTarget? {
        guard var target = MessageActionTarget(message: message, surface: surface, context: messageActionContext),
            let current = currentActionMessage(target), !current.isRedacted, current.sendState == "sent"
        else { return nil }
        if case .thread(let rootID) = surface, message.eventID == rootID {
            target.inConversation = messages.contains { $0.eventID == rootID && $0.roomID == message.roomID }
        }
        return target
    }
    func isCurrentMessageAction(_ target: MessageActionTarget) -> Bool { target.isCurrent(in: messageActionContext) }
    func captureMessagePermalink(message: ChatMessage, surface: MessageActionTarget.Surface) -> MessagePermalinkTarget?
    {
        let target = MessagePermalinkTarget(
            roomID: message.roomID, eventID: message.eventID, surface: surface, owner: messageActionContext)
        return isCurrentMessagePermalink(target) ? target : nil
    }
    func isCurrentMessagePermalink(_ target: MessagePermalinkTarget) -> Bool {
        let context = messageActionContext
        guard context.authenticated, context.joined, !context.preview, context.userID != nil,
            context.sessionID == target.owner.sessionID, context.userID == target.owner.userID,
            context.roomID == target.roomID, context.timelineID == target.owner.timelineID,
            target.eventID.hasPrefix("$"), let client,
            let room = try? client.getRoom(roomId: target.roomID), room.membership() == .joined
        else { return false }
        let items: [ChatMessage]
        switch target.surface {
        case .conversation: items = messages
        case .thread(let rootID):
            guard context.readyThreadID == rootID, context.threadSelectionID == target.owner.threadSelectionID,
                context.threadPresentationID == target.owner.threadPresentationID
            else { return false }
            items = threadMessages
        }
        guard let message = items.first(where: { $0.eventID == target.eventID && $0.roomID == target.roomID }),
            message.sendState == "sent"
        else { return false }
        if case .thread(let rootID) = target.surface {
            return message.eventID == rootID || message.threadRootID == rootID
        }
        return true
    }
    func roomPermalink(_ roomID: String) async throws -> String {
        try await requireRoom(roomID).matrixToPermalink()
    }
    func messagePermalink(for target: MessagePermalinkTarget, format: MessagePermalinkFormat = .web) async throws
        -> String
    {
        @MainActor func validate() throws {
            try Task.checkCancellation()
            guard isCurrentMessagePermalink(target) else { throw CancellationError() }
        }
        do {
            try validate()
            let room = try requireRoom(target.roomID)
            let link = try await room.matrixToEventPermalink(eventId: target.eventID)
            try validate()
            return format == .direct ? try MatrixLinkService.directMessageLink(for: link) : link
        } catch {
            try validate()
            throw error
        }
    }
    private func currentActionMessage(_ target: MessageActionTarget) -> ChatMessage? {
        let items: [ChatMessage]
        switch target.surface {
        case .conversation: items = messages
        case .thread: items = threadMessages
        }
        // From the newest end, where the rows people act on are.
        return items.last { $0.eventID == target.message.eventID && $0.roomID == target.message.roomID }
    }
    private func validateMessageAction(_ target: MessageActionTarget) throws {
        try Task.checkCancellation()
        guard isCurrentMessageAction(target), try requireRoom(target.message.roomID).membership() == .joined else {
            throw CancellationError()
        }
    }
    private func actionTimeline(_ target: MessageActionTarget) throws -> (Timeline, ChatMessage) {
        try validateMessageAction(target)
        guard let current = currentActionMessage(target), !current.isRedacted, current.sendState == "sent" else {
            throw CancellationError()
        }
        switch target.surface {
        case .conversation: return (try requireTimeline(), current)
        case .thread(let rootID):
            if target.inConversation { return (try requireTimeline(), current) }
            guard loadedThreadRootID == rootID, let threadTimeline else { throw CancellationError() }
            return (threadTimeline, current)
        }
    }
    #if DEBUG
    func configureMessageActionsForChecks(
        client: Client, main: Timeline?, thread: Timeline?, rootID: String?, sessionID: UUID, selectionID: UUID,
        threadID: UUID
    ) {
        self.client = client
        timeline = main
        threadTimeline = thread
        loadedThreadRootID = rootID
        sessionGeneration = sessionID
        selection = selectionID
        threadSelection = threadID
        setMessageActionThread(rootID: rootID)
    }
    /// Starts the session as signing in does, for a client already signed in.
    func startForChecks(_ client: Client) async throws {
        try await start(
            client,
            delegate: SessionPersistence(
                storeID: "", storeKey: Data(), credentials: credentials, initialSession: nil, failure: {}))
    }
    func stopForChecks() async { await stop() }
    func configureRoomOpenForChecks(client: Client, roomList: RoomListService, user: ChatUser, storeID: String? = nil) {
        self.client = client
        self.user = user
        persistence = storeID.map {
            SessionPersistence(
                storeID: $0, storeKey: Data(), credentials: credentials, initialSession: nil, failure: {})
        }
        roomSubscriptions.attach(roomList)
    }
    #endif
    private var captionSaves = Set<UUID>()
    private var forwardingReviews = Set<UUID>()
    private var replyPreviewLoads = Set<MessageActionTarget.ReplyPreviewIdentity>()
    /// Thread replies whose channel copy waits for them to be sent; signing out stops the wait.
    @ObservationIgnored private var pendingCopies: [SentEcho] = []
    /// By reply event ID, so a copy scrolled back into view names its thread at once.
    @ObservationIgnored private var threadOrigins: [String: (root: ChatMessage, preview: String)] = [:]
    private var selection = UUID()
    private var sessionGeneration = UUID()
    @ObservationIgnored private var warmStarredTask: Task<Void, Never>?
    @ObservationIgnored private var warmedStarred = false
    @ObservationIgnored private lazy var roomListRefresher: RoomListRefresher = {
        let refresher = RoomListRefresher()
        refresher.onChange = { [weak self, weak refresher] in
            guard let self, let refresher else { return }
            self.rooms = refresher.rooms
            if self.workspaces != refresher.workspaces { self.workspaces = refresher.workspaces }
            if self.roomsLoaded != refresher.loaded { self.roomsLoaded = refresher.loaded }
            self.threadFeed.updateRooms(self.rooms)
            if self.roomsLoaded, !self.backfilledInitialRooms {
                self.backfilledInitialRooms = true
                self.backfillActivityNotifications(force: true)
            }
            if self.roomsLoaded, !self.warmedStarred,
                self.rooms.contains(where: { $0.favorite && !$0.isSpace && $0.membership == "join" })
            {
                self.scheduleWarmStarredRooms()
            }
        }
        refresher.onRoomsTouched = { [weak self] touched in
            guard let self else { return }
            let roomsWithUnopened = Set(
                self.activity.items.compactMap { item in
                    !item.opened && item.kind != .invite && touched.contains(item.roomID) ? item.roomID : nil
                })
            if !roomsWithUnopened.isEmpty { self.reconcileActivityReceipts(roomIDs: roomsWithUnopened) }
            if let selected = self.selectedRoomID, touched.contains(selected) {
                self.refreshUnreadThreads(force: true)
            }
        }
        refresher.onError = { [weak self] error in self?.errorMessage = Self.safeError(error) }
        return refresher
    }()
    private var eventIDs: [String: EventOrTransactionId] = [:]
    private var mediaSources: [String: MediaSource] = [:]
    private struct ThumbnailSource {
        let source: MediaSource
        let size: UInt64?
    }
    private var thumbnailSources: [String: ThumbnailSource] = [:]
    private var mainForwardMedia: [String: ForwardMediaRevision] = [:]
    private var threadForwardMedia: [String: ForwardMediaRevision] = [:]
    /// Remote, undeleted attachments each open timeline shows, by event ID.
    private struct ShownMedia: Equatable {
        let source: MediaSource
        let attachment: MessageAttachment
        /// The full source, encryption key included; an edit can keep the URL and change the key.
        let identity: String
        static func == (a: Self, b: Self) -> Bool { a.attachment == b.attachment && a.identity == b.identity }
    }
    private var mainMedia: [String: ShownMedia] = [:]
    /// A live timeline with what its conversation last showed, so coming back to it rebuilds nothing.
    @MainActor private final class KeptTimeline {
        let roomID: String
        let token: UUID
        let timeline: Timeline
        let observer: TimelineObserver
        let listener: TaskHandle
        var revision = 0
        var isDirect: Bool?
        var messages: [ChatMessage] = []
        var members: [ChatUser] = []
        var hasMoreHistory = true
        var firstUnreadEventID: String?
        var eventIDs: [String: EventOrTransactionId] = [:]
        var mediaSources: [String: MediaSource] = [:]
        var thumbnailSources: [String: ThumbnailSource] = [:]
        var media: [String: ShownMedia] = [:]
        var forwardMedia: [String: ForwardMediaRevision] = [:]
        var sendFailures: [SendQueueMessageKey: MessageSendFailure] = [:]
        var projections: Projections = [:]
        init(roomID: String, token: UUID, timeline: Timeline, observer: TimelineObserver, listener: TaskHandle) {
            self.roomID = roomID
            self.token = token
            self.timeline = timeline
            self.observer = observer
            self.listener = listener
        }
    }
    /// A thread timeline parked when switching away from its conversation, kept live so returning restores it in one frame.
    @MainActor private final class KeptThread {
        let roomID: String
        let rootID: String
        let token: UUID
        let timeline: Timeline
        let observer: TimelineObserver
        let listener: TaskHandle
        var revision: Int
        var messages: [ChatMessage]
        var hasMoreHistory: Bool
        var holdsRoot: Bool
        var media: [String: ShownMedia]
        var forwardMedia: [String: ForwardMediaRevision]
        var sendFailures: [SendQueueMessageKey: MessageSendFailure]
        var projections: Projections
        var revealed: Bool
        var readReady: Bool
        init(
            roomID: String, rootID: String, token: UUID, timeline: Timeline, observer: TimelineObserver,
            listener: TaskHandle, revision: Int, messages: [ChatMessage], hasMoreHistory: Bool, holdsRoot: Bool,
            media: [String: ShownMedia], forwardMedia: [String: ForwardMediaRevision],
            sendFailures: [SendQueueMessageKey: MessageSendFailure], projections: Projections, revealed: Bool,
            readReady: Bool
        ) {
            self.roomID = roomID
            self.rootID = rootID
            self.token = token
            self.timeline = timeline
            self.observer = observer
            self.listener = listener
            self.revision = revision
            self.messages = messages
            self.hasMoreHistory = hasMoreHistory
            self.holdsRoot = holdsRoot
            self.media = media
            self.forwardMedia = forwardMedia
            self.sendFailures = sendFailures
            self.projections = projections
            self.revealed = revealed
            self.readReady = readReady
        }
    }
    private static func threadKey(roomID: String, rootID: String) -> String { "\(roomID)\0\(rootID)" }
    private var threadMedia: [String: ShownMedia] = [:]
    private let mediaFiles = MediaFileCache()
    private let savedPreviewLimit = ConcurrencyLimit(slots: 2)
    private var persistence: SessionPersistence?
    private var activeSearch: SearchService?
    private var searchHandles: [TaskHandle] = []
    private var searchGeneration = UUID()
    private var searchResultRevision = 0
    private var searchPaginationRevision = 0
    private var searchQueryCompleted = false
    private let searchIndexing = SearchIndexingController()
    private var verificationAttachTask: Task<Void, Never>?

    static func validatedHomeserver(_ input: String) throws -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URLComponents(string: value), let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw MatrixServiceError.invalidHomeserver }
        #if DEBUG
        if url.scheme == "http", host == "127.0.0.1" { return value }
        #endif
        guard url.scheme == "https" else { throw MatrixServiceError.invalidHomeserver }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func buildClient(homeserver: String, storeID: String, storeKey: Data, initialSession: StoredSession? = nil)
        async throws -> (Client, SessionPersistence)
    {
        let folders = try SessionStores.create(storeID, roots: storeRoots)
        let delegate = SessionPersistence(
            storeID: storeID, storeKey: storeKey, credentials: credentials, initialSession: initialSession
        ) {
            [weak self] in
            Task { @MainActor [weak self] in
                self?.errorMessage =
                    "Couldn’t save your session to Keychain. Unlock Keychain before restarting Slatrix."
            }
        }
        let stores = SqliteStoreBuilder(dataPath: folders.data.path, cachePath: folders.cache.path).key(key: storeKey)
        let client = try await Self.clientBuilder(homeserver: homeserver, restoring: initialSession != nil).sqliteStore(
            config: stores
        ).withSearchIndexStore(path: folders.searchIndex.path, password: storeKey.base64EncodedString())
            .enableAutomaticBackPagination(enableAutomaticBackPagination: true).setSessionDelegate(
                sessionDelegate: delegate
            ).threadsEnabled(enabled: true, threadSubscriptions: false).build()
        return (client, delegate)
    }

    /// Restoring reuses the homeserver URL resolved at sign-in, so launch doesn't wait on `.well-known` and
    /// `/versions`; signing in still discovers it from what the person typed.
    static func clientBuilder(homeserver: String, restoring: Bool) -> ClientBuilder {
        restoring
            ? ClientBuilder().homeserverUrl(url: homeserver).slidingSyncVersionBuilder(versionBuilder: .native)
            : ClientBuilder().serverNameOrHomeserverUrl(serverNameOrUrl: homeserver).slidingSyncVersionBuilder(
                versionBuilder: .discoverNative)
    }

    func login(homeserver: String, username: String, password: String, acceptUser: (String) -> Bool = { _ in true })
        async throws
    {
        guard canChangeAuthentication else {
            throw MatrixServiceError.request(
                sessionCleanupPending
                    ? "Clear the saved session before signing in again."
                    : "Still signing in or out. Try again in a moment.")
        }
        authOperation = .signingIn
        defer { authOperation = nil }
        let account = sessionGeneration
        status = .connecting
        errorMessage = nil
        let storeID = UUID().uuidString
        var storeSaved = false
        do {
            let homeserver = try Self.validatedHomeserver(homeserver)
            let storeKey = try SecureSessionStore.generateStoreKey()
            let (newClient, delegate) = try await buildClient(
                homeserver: homeserver, storeID: storeID, storeKey: storeKey)
            try validateAuthentication(account)
            try await newClient.login(
                username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password,
                initialDeviceName: "Slatrix · macOS", deviceId: nil)
            let session = try newClient.session()
            guard acceptUser(session.userId) else {
                try? await newClient.logout()
                throw MatrixServiceError.request("The server signed in a different account.")
            }
            let stored = StoredSession(
                accessToken: session.accessToken, refreshToken: session.refreshToken, userId: session.userId,
                deviceId: session.deviceId, homeserverUrl: session.homeserverUrl, oidcData: session.oauthData,
                storeID: storeID, storeKey: storeKey)
            try validateAuthentication(account)
            let credentials = credentials
            do {
                try await Task.detached(priority: .userInitiated) {
                    delegate.cache(stored)
                    try credentials.save(stored)
                }.value
            } catch {
                delegate.deactivate()
                try? await newClient.logout()
                throw error
            }
            storeSaved = true
            try validateAuthentication(account)
            try await start(newClient, delegate: delegate)
        } catch {
            // Once Keychain points at this store it holds the device's keys; only an unsaved one is disposable.
            if !storeSaved { SessionStores.remove(storeID, roots: storeRoots) }
            status = .error
            let failure = Self.signInError(error)
            errorMessage = failure.localizedDescription
            throw failure
        }
    }

    private static func signInError(_ error: Error) -> MatrixServiceError {
        let raw = String(describing: error).lowercased()
        if raw.contains("awaiting_approval") || raw.contains("awaiting approval") || raw.contains("not been approved") {
            return .awaitingApproval
        }
        if case .MatrixApi(let kind, _, _, _)? = error as? ClientError, case .forbidden = kind { return .wrongPassword }
        return .request(safeError(error))
    }

    func restore() async {
        guard status == .signedOut, canChangeAuthentication else { return }
        authOperation = .signingIn
        defer { authOperation = nil }
        let account = sessionGeneration
        do {
            status = .connecting
            let credentials = credentials
            let saved = try await Task.detached(priority: .userInitiated) { try credentials.load() }.value
            try validateAuthentication(account)
            guard let stored = saved else {
                status = .signedOut
                return
            }
            let (newClient, delegate) = try await buildClient(
                homeserver: stored.homeserverUrl, storeID: stored.storeID, storeKey: stored.storeKey,
                initialSession: stored)
            try validateAuthentication(account)
            try await newClient.restoreSession(
                session: Session(
                    accessToken: stored.accessToken, refreshToken: stored.refreshToken, userId: stored.userId,
                    deviceId: stored.deviceId, homeserverUrl: stored.homeserverUrl, oauthData: stored.oidcData,
                    slidingSyncVersion: .native))
            try validateAuthentication(account)
            try await start(newClient, delegate: delegate)
        } catch {
            status = .error
            errorMessage = Self.safeError(error)
        }
    }

    private func validateAuthentication(_ account: UUID) throws {
        try Task.checkCancellation()
        guard sessionGeneration == account else { throw CancellationError() }
    }

    /// The names `roomID` knows `ids` by, for a notification's text. It waits a second at most, then shows IDs.
    private func memberNames(roomID: String, ids: Set<String>) async -> [String: String] {
        guard !ids.isEmpty, let room = try? client?.getRoom(roomId: roomID) else { return [:] }
        // The SDK's lookups don't stop when cancelled, so whichever finishes first wins and the other is ignored.
        let (first, finished) = AsyncStream.makeStream(of: [String: String].self)
        Task {
            var names: [String: String] = [:]
            for id in ids {
                guard let member = try? await room.member(userId: id) else { continue }
                names[id] = DisplayNames.name(id, member: member.displayName, ambiguous: member.isNameAmbiguous)
            }
            finished.yield(names)
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            finished.yield([:])
        }
        for await names in first {
            finished.finish()
            return names
        }
        return [:]
    }

    private func start(_ newClient: Client, delegate: SessionPersistence) async throws {
        await stop()
        client = newClient
        persistence = delegate
        isPreview = false
        status = .syncing
        roomListRefresher.attach(newClient)
        people.attach(newClient)
        pinnedMessages.attach(newClient)
        sharedFiles.attach(newClient)
        homeserverURL = try newClient.session().homeserverUrl
        newClient.enableSendQueueUploadProgress(enable: true)
        let generation = sessionGeneration
        clientDelegateHandle = try? newClient.setDelegate(
            delegate: SessionAuthObserver { [weak self] isSoftLogout in
                Task { @MainActor [weak self] in
                    self?.handleAuthError(isSoftLogout: isSoftLogout, generation: generation)
                }
            })
        let id = try newClient.userId()
        user = ChatUser(id: id, name: DisplayNames.own(id, profile: nil))
        savedMessages.attach(newClient, accountID: id)
        verificationAttachTask = Task { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            await self.verification.attach(client: newClient)
        }
        let startedAt = UInt64(Date().timeIntervalSince1970 * 1000)
        await newClient.registerNotificationHandler(
            listener: NotificationsObserver { [weak self] notification, roomID in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == generation else { return }
                    let mentionedIDs = ActivityService.mentionedIDs(notification)
                    let names = await self.memberNames(roomID: roomID, ids: mentionedIDs)
                    guard self.sessionGeneration == generation,
                        let item = self.activity.receive(notification, roomID: roomID, ownUserID: id, names: names)
                    else { return }
                    if item.hasMention { self.reconcileLocalMentions(in: roomID) }
                    if !mentionedIDs.isEmpty, item.kind != .invite, !item.opened {
                        self.reconcileActivityReceipts(roomIDs: [roomID])
                    }
                    if item.hasMention, item.threadRootID != nil {
                        self.threadFeed.updateNotifiedThreads(self.threadParticipationKeys())
                        if roomID == self.selectedRoomID { self.refreshUnreadThreads() }
                    }
                    // The feed records notifications received this session, before native preference filters.
                    guard item.allowsNativeNotification else { return }
                    if item.kind != .invite, item.timestamp.timeIntervalSince1970 * 1000 < Double(startedAt) {
                        return
                    }
                    if let target = MatrixNotificationTarget(accountID: id, roomID: roomID, eventID: item.eventID) {
                        var (title, body) = (item.roomName, item.body)
                        if item.kind != .invite {
                            (title, body) = DesktopMessageNotification.message(
                                room: item.roomName, sender: item.senderName,
                                direct: notification.roomInfo.isDirect, body: item.body)
                        }
                        self.notificationHandler?(
                            DesktopMessageNotification(
                                target: target, title: title, body: body, playSound: notification.isNoisy == true,
                                threadRootID: item.threadRootID, isReaction: item.kind == .reaction))
                    }
                }
            })
        guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
        guard !sessionExpired else { return }
        let service = try await newClient.syncService().withOfflineMode().finish()
        guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
        guard !sessionExpired else { return }
        roomSubscriptions.attach(service.roomListService())
        loadPersistedSendFailures(accountID: id)
        loadPersistedParticipatedThreads(accountID: id)
        beginInitialSendQueueReplay()
        do {
            try await connectionRecovery.attach(
                service, client: newClient, homeserverURL: homeserverURL,
                onSendingResumed: { [weak self] in self?.refusedChanges?.cancel() },
                onSendQueueUpdate: { [weak self] roomID, update in
                    guard let self, self.sessionGeneration == generation, self.connectionStopTask == nil else { return }
                    self.handleSendQueueUpdate(roomID: roomID, update: update)
                },
                onUpdate: { [weak self] feedback in
                    guard let self, self.sessionGeneration == generation, self.connectionStopTask == nil else { return }
                    self.applyConnection(feedback)
                })
        } catch is CancellationError where sessionExpired {
            // The server revoked the session meanwhile, which stopped recovery under this.
        }
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.finishInitialSendQueueReplay()
        }
        guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
        if sessionExpired {
            await connectionRecovery.stop()
            return
        }
        try await watchRefusedChanges(newClient)
        guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
        if sessionExpired {
            await connectionRecovery.stop()
            return
        }
        let allRooms = try await service.roomListService().allRooms()
        guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
        if sessionExpired {
            await connectionRecovery.stop()
            return
        }
        roomList = Self.observeAllRooms(
            allRooms,
            listener: RoomsObserver { [weak self] updates in
                Task { @MainActor [weak self] in
                    // The updates carry this account's rooms; a late batch must not list them under another.
                    guard let self, self.sessionGeneration == generation else { return }
                    self.roomListRefresher.request(updates)
                }
            })
        guard roomList != nil else {
            throw MatrixServiceError.request("Couldn’t load your conversations. Sign in again.")
        }
        if sessionExpired {
            await connectionRecovery.stop()
            return
        }
        do {
            try await connectionRecovery.retry()
        } catch {
            if sessionExpired {
                await connectionRecovery.stop()
                return
            }
            throw error
        }
        guard sessionGeneration == generation else { throw CancellationError() }
        if sessionExpired {
            await connectionRecovery.stop()
            return
        }
        requestRefresh()
        // Cached rooms and sync can become usable without waiting on profile
        // HTTP requests. A late profile response belongs only to this account.
        Task { [weak self] in await self?.loadRecentEmoji() }
        needsInitialProfileLoad = true
        loadInitialProfile()
    }

    private func loadInitialProfile() {
        guard needsInitialProfileLoad, profileLoadTask == nil, let activeClient = client, let id = user?.id
        else { return }
        let generation = sessionGeneration
        let loadedProfileRevision = profileRevision
        let loadedAvatarRevision = avatarRevision
        profileLoadTask = Task { [weak self] in
            defer { if let self, self.sessionGeneration == generation { self.profileLoadTask = nil } }
            do {
                // The SDK's displayName() fails for a profile without a name.
                let profile = try await activeClient.getProfile(userId: id)
                let avatar = profile.avatarUrl
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                if let avatar {
                    // Warm the own avatar before publishing `user.avatarURL` so the sidebar footer Menu label draws
                    // the photo on its first render instead of sticking on initials.
                    _ = await self.avatarImages.image(for: avatar, pixels: 128) {
                        try await self.avatarThumbnail(avatar, side: 128)
                    }
                    guard self.sessionGeneration == generation, !Task.isCancelled else { return }
                }
                self.needsInitialProfileLoad = false
                if self.profileRevision == loadedProfileRevision {
                    self.user?.name = DisplayNames.own(id, profile: profile.displayName)
                }
                if self.avatarRevision == loadedAvatarRevision { self.user?.avatarURL = avatar }
            } catch {
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                if self.connectionState == .running, self.errorMessage == nil {
                    self.errorMessage = "Couldn’t load your profile."
                }
            }
        }
    }

    func retryConnection() async throws {
        guard connectionStopTask == nil else { throw CancellationError() }
        if sessionExpired { throw MatrixServiceError.request("Your session expired. Sign in again.") }
        _ = try requireClient()
        let generation = sessionGeneration
        do {
            try await connectionRecovery.retryNow()
            guard sessionGeneration == generation else { throw CancellationError() }
        } catch {
            guard sessionGeneration == generation else { throw CancellationError() }
            throw error
        }
    }

    private func stop() async {
        if let pending = connectionStopTask {
            await pending.task.value
            return
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stopCurrentSession()
        }
        // Caller cancellation does not interrupt teardown; replacements await
        // this same cleanup, including any noncancellable SDK start in flight.
        connectionStopTask = (id, task)
        await task.value
        if connectionStopTask?.id == id { connectionStopTask = nil }
    }

    private func stopCurrentSession() async {
        mediaFiles.removeAll()
        mainMedia = [:]
        threadMedia = [:]
        mainForwardMedia = [:]
        threadForwardMedia = [:]
        people.attach(nil)
        pinnedMessages.attach(nil)
        savedMessages.attach(nil, accountID: nil)
        presence.stop()
        sharedFiles.attach(nil)
        threadFeed.reset()
        isMarkingAllThreadsRead = false
        queuedMarkAllThreadsPlans = []
        participatedThreadKeys = []
        acknowledgedRooms = [:]
        syncedMentionDrops = [:]
        locallyMarkedUnreadRooms = []
        activity.clear()
        roomSubscriptions.attach(nil)
        avatarImages.clear()
        mediaImages.removeAllObjects()
        replyPreviewLoads.removeAll()
        verificationAttachTask?.cancel()
        verificationAttachTask = nil
        verification.detach()
        cancelSearch()
        publicDirectory.close()
        searchIndexing.reset()
        searchIndexingState = .idle
        focusedEventID = nil
        jump = nil
        jumping = nil
        for copy in pendingCopies { copy.cancel() }
        threadOrigins = [:]
        TimelineMemory.positions = TimelineMemory.positions.filter { $0.key.sessionID != sessionGeneration }
        TimelineMemory.heights.removeAll { $0.key.sessionID == sessionGeneration }
        sessionGeneration = UUID()
        asking = []
        askedInPass = [:]
        activityReceiptTask?.cancel()
        activityReceiptTask = nil
        pendingReceiptRoomIDs = []
        pendingReceiptAll = false
        receiptEventTimestamps = [:]
        unreadThreadsTask?.cancel()
        unreadThreadsTask = nil
        lastUnreadThreadsKey = nil
        activeUnreadThreadsFingerprint = nil
        pendingUnreadThreadsForce = false
        pendingActivityReceipts = [:]
        locallyReadThreadRoots = [:]
        if !unreadThreadRootIDs.isEmpty { unreadThreadRootIDs = [] }
        activityBackfillTask?.cancel()
        activityBackfillTask = nil
        lastActivityBackfillAt = nil
        backfilledInitialRooms = false
        selection = UUID()
        notificationRetries.reset()
        profileLoadTask?.cancel()
        profileLoadTask = nil
        needsInitialProfileLoad = false
        failedSubscriptionRoomID = nil
        failedOpen = nil
        reconnectCount = 0
        connectionErrorMessage = nil
        connectionState = .idle
        isRetryingConnection = false
        canRetryConnection = false
        sessionExpired = false
        sessionExpiredIsSoftLogout = false
        clientDelegateHandle?.cancel()
        clientDelegateHandle = nil
        readDelivery.reset()
        lastAutomaticReceipt = nil
        readyThreadReadSelection = nil
        lastThreadReceipt = nil
        captionSaves.removeAll()
        forwardingReviews.removeAll()
        invitationActions.reset()
        roomDetailsSaves.removeAll()
        firstUnreadEventID = nil
        hasMoreForwardHistory = false
        isLoadingForwardHistory = false
        forwardLoadID = nil
        recentEmoji = []
        await connectionRecovery.stop()
        refusedChanges?.stop()
        refusedChanges = nil
        globalSendQueue.reset()
        mainSendFailures = [:]
        threadSendFailures = [:]
        sendFailures = [:]
        failedSendRoomIDs = []
        queuedSendCount = 0
        pendingSendActions = []
        retryingSendKeys = []
        uploadProgress.reset()
        let oldPersistence = persistence
        persistence = nil
        await Task.detached(priority: .userInitiated) { oldPersistence?.deactivate() }.value
        roomListRefresher.attach(nil)
        timelineHandle?.cancel()
        typingHandle?.cancel()
        threadHandle?.cancel()
        for kept in recentTimelines.removeAll() { kept.listener.cancel() }
        for kept in recentThreads.removeAll() { kept.listener.cancel() }
        dropPrepared()
        dropPreparedThread()
        warmStarredTask?.cancel()
        warmStarredTask = nil
        warmedStarred = false
        liveTimeline = nil
        clearPendingEndReached()
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        wakeThreadDiffWaiters()
        mainProjections = [:]
        threadProjections = [:]
        projectedLiveRoomID = nil
        timelineHandle = nil
        typingHandle = nil
        threadHandle = nil
        for handle in handles { handle.cancel() }
        handles.removeAll()
        roomList?.entriesStream().cancel()
        roomList = nil
        timeline = nil
        threadTimeline = nil
        client = nil
        MessageBodyRenderer.shared.clearCache()
        eventIDs.removeAll()
        mediaSources.removeAll()
        thumbnailSources.removeAll()
    }

    private func beginLogout() throws {
        guard authOperation == nil, connectionStopTask == nil else { throw Self.authBusy }
        authOperation = .signingOut
    }

    private var logoutOwner: LogoutOwner {
        LogoutOwner(sessionID: sessionGeneration, userID: user?.id, isPreview: isPreview)
    }

    private func validateLogout(_ owner: LogoutOwner) throws {
        guard logoutOwner == owner else { throw CancellationError() }
    }

    func logout() async throws {
        try beginLogout()
        let owner = logoutOwner
        defer { authOperation = nil }
        // The sample workspace never signed in, so whatever client a failed start left belongs to no one here.
        if !owner.isPreview, !sessionExpired, let originalClient = client {
            do { try await originalClient.logout() } catch {
                try validateLogout(owner)
                if error is CancellationError { throw error }
                if !Self.isRevokedSession(error) { throw ServerLogoutFailure(message: Self.safeError(error)) }
            }
        }
        try validateLogout(owner)
        try await clearLocalSession(owner)
    }

    func logoutLocally() async throws {
        try beginLogout()
        let owner = logoutOwner
        defer { authOperation = nil }
        try await clearLocalSession(owner)
    }

    private func clearLocalSession(_ owner: LogoutOwner) async throws {
        try validateLogout(owner)
        let storeID = persistence?.storeID
        await stop()
        // Our own stop rotates sessionGeneration. Authentication is excluded
        // until deletion finishes, so a delayed delete cannot erase a new login.
        let stoppedOwner = LogoutOwner(sessionID: sessionGeneration, userID: owner.userID, isPreview: owner.isPreview)
        try validateLogout(stoppedOwner)
        guard client == nil else { throw CancellationError() }
        var deletionError: Error?
        let credentials = credentials
        if !owner.isPreview {
            do { try await Task.detached(priority: .userInitiated) { try credentials.delete() }.value } catch {
                deletionError = error
            }
            // While Keychain still holds the session it can restore into this store, so keep it.
            if deletionError == nil, let storeID { SessionStores.remove(storeID, roots: storeRoots) }
            if deletionError == nil, let accountID = owner.userID {
                clearPersistedSendFailures(accountID: accountID)
                clearPersistedParticipatedThreads(accountID: accountID)
            }
        }
        try validateLogout(stoppedOwner)
        sessionCleanupPending = deletionError != nil
        // Keep the old account published through credential deletion; exposing
        // LoginView earlier would allow overlapping new-session persistence.
        rooms = []
        workspaces = []
        roomsLoaded = false
        messages = []
        threadMessages = []
        threadOpening = nil
        members = []
        canMentionRoom = false
        user = nil
        selectedRoomID = nil
        openState = nil
        typingUsers = []
        homeserverURL = nil
        isPreview = false
        status = .signedOut
        errorMessage = nil
        if deletionError != nil {
            let message =
                "Signed out, but couldn’t remove the saved session from Keychain. Unlock Keychain and finish signing out."
            errorMessage = message
            throw MatrixServiceError.request(message)
        }
    }

    static func isRevokedSession(_ error: Error) -> Bool {
        if let error = error as? ClientError, case .MatrixApi(let kind, _, _, _) = error, case .unknownToken = kind {
            return true
        }
        return false
    }

    private func requireClient() throws -> Client {
        if isPreview { throw MatrixServiceError.preview }
        guard let client else { throw MatrixServiceError.signedOut }
        return client
    }
    var agentStoreID: String? {
        guard !isPreview, user != nil, !sessionExpired, canChangeAuthentication,
            let id = persistence?.storeID, UUID(uuidString: id) != nil
        else { return nil }
        return id
    }

    func agentRoom(_ id: String) throws -> Room {
        guard agentStoreID != nil else { throw MatrixServiceError.signedOut }
        let room = try requireRoom(id)
        guard room.membership() == .joined else { throw MatrixServiceError.noRoom }
        return room
    }

    /// Puts the file of a message into `folder` and says where.
    func agentDownload(
        _ file: AgentRoom.Attachment, to folder: URL, validate: () throws -> Void
    ) async throws -> URL {
        let name = SharedContentMapping.safeFilename(file.name)
        let handle = try await requireClient().getMediaFile(
            mediaSource: file.source, filename: name, mimeType: file.type ?? "application/octet-stream",
            useCache: false,
            tempDir: nil)
        try validate()
        let copy = folder.appendingPathComponent(name)
        // The SDK removes its own copy once it lets go of the handle.
        try FileManager.default.copyItem(at: URL(filePath: handle.path()), to: copy)
        return copy
    }

    /// A search of its own, which leaves the window's alone, once the history it looks through is indexed.
    func agentSearch() async throws -> SearchService {
        if searchIndexingState != .completed, !searchIndexingState.isBusy { try await startSearchBackfill() }
        let deadline = ContinuousClock.now + .seconds(60)
        while searchIndexingState.isBusy {
            guard ContinuousClock.now < deadline else {
                throw MatrixServiceError.request("Still going through older messages. Search again in a minute.")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard searchIndexingState == .completed else {
            throw MatrixServiceError.request("Older messages aren’t all indexed yet. Search again.")
        }
        return try requireClient().searchService()
    }

    private func requireRoom(_ id: String? = nil) throws -> Room {
        let client = try requireClient()
        guard let id = id ?? selectedRoomID, let room = try client.getRoom(roomId: id) else {
            throw MatrixServiceError.noRoom
        }
        return room
    }
    private func requireTimeline() throws -> Timeline {
        _ = try requireClient()
        guard let timeline else { throw MatrixServiceError.noRoom }
        return timeline
    }
    private func assertDestination(_ roomID: String?) throws {
        if let roomID, roomID != selectedRoomID {
            throw MatrixServiceError.request("You switched conversations, so the rest wasn’t sent.")
        }
    }

    private func requestRefresh() { roomListRefresher.request() }

    func selectRoom(_ id: String) async {
        jump = nil
        jumping = nil
        let key = TimelineMemory.Key(sessionID: notificationSessionID, roomID: id)
        let remembered = selectedRoomID == id ? nil : TimelineMemory.positions[key]?.eventID
        let anchor = remembered.flatMap { $0.hasPrefix("$") ? $0 : nil }
        if showRecentRoom(id, containing: anchor) { return }
        if let anchor {
            await open(id, at: anchor)
        } else {
            await setupRoom(id, focus: .live(hideThreadedEvents: true), eventID: nil)
        }
    }

    /// Opens a conversation with unread messages at its unread line.
    func resumeRoom(_ id: String, at anchor: String) async {
        jump = nil
        jumping = nil
        await open(id, at: anchor, resuming: true)
    }

    /// Opens a conversation scrolled to a message, which it highlights. A thread reply opens the conversation at its
    /// thread's root, which it returns for the thread to open at the reply. One navigation from the click until that
    /// root is at hand: a newer one drops all of it. Inside the conversation on screen, that conversation stays as it
    /// is, taking its updates, until a timeline that holds the message takes its place; if none can, it stays, with
    /// the error. `opened` runs once the conversation is ready for use, its thread's root perhaps still to load.
    @discardableResult
    func jumpToMessage(
        roomID id: String, eventID: String, threadRootHint: String? = nil, way: WayBack.Way = .other,
        isAwaited: @escaping () -> Bool = { true }, opened: () -> Void = {}
    ) async -> ChatMessage? {
        let token = UUID()
        defer { if jumping?.token == token { jumping = nil } }
        jumping = (token, isAwaited)
        do {
            let rootID: String?
            if selectedRoomID == id, !isPreview, eventID.hasPrefix("$") {
                rootID = try await jumpInside(id, to: eventID, threadRootHint: threadRootHint, way: way, token: token)
            } else {
                jump = MessageJump(roomID: id, eventID: eventID, threadRootID: threadRootHint)
                rootID = await open(id, at: eventID, threadRootHint: threadRootHint)
            }
            opened()
            guard let rootID else { return nil }
            let root = try await ThreadRootResolver.resolve(
                roomID: id, rootID: rootID, candidates: messages.filter { !$0.isSystem },
                load: { try await messagePreview(roomID: $0, eventID: $1) },
                validate: { guard isJumping(token) else { throw CancellationError() } })
            jump?.opensThread = true
            return root
        } catch {
            guard isJumping(token) else { return nil }
            errorMessage =
                error is ThreadRootResolver.Failure ? "Couldn’t find that message." : Self.safeError(error)
            return nil
        }
    }

    /// `jumpToMessage` in the conversation on screen, up to its thread's root's ID.
    private func jumpInside(
        _ id: String, to eventID: String, threadRootHint: String?, way: WayBack.Way, token: UUID
    ) async throws -> String? {
        if threadRootHint == nil,
            try await land(MessageJump(roomID: id, eventID: eventID, way: way), holding: eventID, token: token)
        {
            return nil
        }
        let root =
            (try? await requireRoom(id).loadOrFetchEvent(eventId: eventID))?.threadRootEventId() ?? threadRootHint
        var jump = MessageJump(roomID: id, eventID: eventID, threadRootID: root, way: way)
        if let root, try await land(jump, holding: root, token: token) { return root }
        let target = root ?? eventID
        if try await land(jump, holding: target, around: target, token: token) { return root }
        guard let root else { throw MatrixServiceError.request("Couldn’t find that message.") }
        // Only the thread has somewhere to go; the conversation stays, its ways back with it.
        jump.landed = [nil]
        arrive(jump)
        return root
    }

    /// The panes go to `jump`, which carries on the ways back; they change once the conversation lands on it.
    private func arrive(_ jump: MessageJump) {
        var jump = jump
        jump.back = self.jump?.back ?? []
        self.jump = jump
    }

    /// The conversation's pane shows these messages, which ends the ways back to them.
    func showed(_ onScreen: Set<String>, newest: Bool, since jump: UUID) {
        guard let current = self.jump, current.id == jump else { return }
        self.jump?.back = WayBack.showed(current.back, onScreen: onScreen, newest: newest)
    }

    /// Swaps in a timeline of the conversation that holds `target`: the live one, still open or else built aside, or
    /// one loaded around `eventID`. False when it doesn't hold it. A jump dropped by a newer click throws, so nothing
    /// after it runs.
    private func land(_ jump: MessageJump, holding target: String, around eventID: String? = nil, token: UUID)
        async throws -> Bool
    {
        guard isJumping(token) else { throw CancellationError() }
        let id = jump.roomID
        func landed() {
            dropPrepared()
            arrive(jump)
        }
        if eventID == nil, showRecentRoom(id, containing: target) {
            landed()
            return true
        }
        let room = try requireRoom(id)
        // An invitation on screen stays as it is.
        guard room.membership() != .invited else { return true }
        let focus =
            eventID.map {
                TimelineFocus.event(eventId: $0, numContextEvents: 30, threadMode: .automatic(hideThreadedEvents: true))
            } ?? .live(hideThreadedEvents: true)
        guard
            let (next, observer, listener) = try await openTimeline(
                room, focus: focus, eventID: eventID, token: token, while: { self.isJumping(token) })
        else { throw CancellationError() }
        guard Self.contains(observer.snapshot.items, target) else {
            listener.cancel()
            return false
        }
        landed()
        selection = token
        updateSubscriptions(id)
        install(room, timeline: next, observer: observer, listener: listener, eventID: eventID, token: token)
        return true
    }

    /// Live, as Slack does, when the live timeline open or in the cache holds `eventID`; else loaded around it. The
    /// live timeline never holds a thread reply, and around one the SDK shows only its thread, so a reply opens at its
    /// root, which it returns; a read marker on one opens the conversation live.
    @discardableResult
    private func open(_ id: String, at eventID: String, resuming: Bool = false, threadRootHint: String? = nil)
        async -> String?
    {
        guard eventID.hasPrefix("$") else {
            errorMessage = "This message hasn’t been sent yet."
            return nil
        }
        let navigation = jumping?.token
        if threadRootHint == nil, await openLive(id, holding: eventID) { return nil }
        let token = selection
        let root =
            (try? await requireRoom(id).loadOrFetchEvent(eventId: eventID))?.threadRootEventId() ?? threadRootHint
        guard selection == token, jumping?.token == navigation else { return nil }
        if root != nil, resuming {
            await setupRoom(id, focus: .live(hideThreadedEvents: true), eventID: nil)
            return nil
        }
        if let root {
            jump = MessageJump(roomID: id, eventID: eventID, threadRootID: root)
            if await openLive(id, holding: root) { return root }
        }
        let target = root ?? eventID
        let focus = TimelineFocus.event(
            eventId: target, numContextEvents: 30, threadMode: .automatic(hideThreadedEvents: true))
        await setupRoom(id, focus: focus, eventID: target)
        return root
    }

    private func openLive(_ id: String, holding eventID: String) async -> Bool {
        if showRecentRoom(id, containing: eventID) { return true }
        return await setupRoom(id, focus: .live(hideThreadedEvents: true), eventID: nil, containing: eventID)
    }

    /// The reader went to the newest message: the ways back end, the conversation has no message left to go to, and a
    /// jump still opening is dropped. Whether one was.
    func leaveJump() -> Bool {
        defer { jumping = nil }
        jump?.landed.insert(nil)
        jump?.back = []
        return jumping != nil
    }

    /// Clears any in-flight or remembered message jump on a plain conversation visit.
    func clearJump() {
        jump = nil
        jumping = nil
    }

    /// Shows a conversation whose live timeline is still open, rows and all, in the frame of the click. False when
    /// none is open, or when it does not hold `anchor`.
    func showRecentRoom(_ id: String, containing anchor: String? = nil) -> Bool {
        guard connectionStopTask == nil, client != nil, !isPreview else { return false }
        func holds(_ kept: KeptTimeline) -> Bool {
            anchor.map { Self.contains(kept.observer.snapshot.items, $0) } ?? true
        }
        if let live = liveTimeline, live.roomID == id, holds(live) {
            // Already on screen; this drops any other conversation that was still opening.
            if anchor == nil { jump = nil }
            selection = live.token
            let currentRoom = rooms.first(where: { $0.id == id })
            if currentRoom?.hasUnread == true || (currentRoom?.mentions ?? 0) > 0
                || locallyMarkedUnreadRooms.contains(id)
            {
                lastAutomaticReceipt = nil
                unreadAckToken += 1
            }
            showTimeline(live.observer.snapshot, roomID: id)
            return true
        }
        guard let kept = recentTimelines.entry(id), holds(kept) else { return false }
        if anchor == nil { jump = nil }
        _ = recentTimelines.take(id)
        selection = kept.token
        showConversation(id, eventID: nil, token: kept.token)
        liveTimeline = kept
        timeline = kept.timeline
        timelineObserver = kept.observer
        timelineHandle = kept.listener
        openState = .ready
        failedOpen = nil
        let currentDirect = rooms.first(where: { $0.id == id })?.isDirect
        messages = currentDirect == false ? kept.messages : kept.messages.filter { !$0.isSystem }
        members = kept.members
        canMentionRoom = false
        hasMoreHistory = kept.hasMoreHistory
        firstUnreadEventID = kept.firstUnreadEventID
        eventIDs = kept.eventIDs
        mediaSources = kept.mediaSources
        thumbnailSources = kept.thumbnailSources
        mainMedia = kept.media
        mainForwardMedia = kept.forwardMedia
        mainSendFailures = kept.sendFailures
        sendFailures = kept.sendFailures
        mainProjections = kept.projections
        timelineRevision = kept.revision
        projectedLiveRoomID = id
        shownTimelineRoomID = id
        // What arrived while the reader was away, or if room classification changed between channel and DM.
        showTimeline(kept.observer.snapshot, roomID: id, force: kept.isDirect != currentDirect)
        if connectionState == .running { reconcileLiveTimelineSendQueue(roomID: id) }
        if !messages.isEmpty { Performance.finish(.roomTimeline, ["messages": messages.count]) }
        updateSubscriptions(id)
        if let room = try? client?.getRoom(roomId: id) { watchTyping(room, token: kept.token) }
        Task { [weak self] in await self?.loadMembers() }
        return true
    }

    func isLiveTimelineReady(roomID: String) -> Bool {
        guard connectionStopTask == nil, let client, selectedRoomID == roomID,
            focusedEventID == nil, timeline != nil, timelineHandle != nil,
            let room = try? client.getRoom(roomId: roomID)
        else { return false }
        return room.membership() == .joined
    }

    private static func contains(_ items: [TimelineItem], _ eventID: String) -> Bool {
        items.contains { $0.asEvent().map { MatrixMapping.identifier($0.eventOrTransactionId) } == eventID }
    }

    /// Opens a conversation's live timeline before it is chosen, as the pointer rests on it, so choosing it shows
    /// its first page in the frame of the click. Building one reads the event cache, which takes a few frames.
    func prepareRoom(_ id: String) {
        guard connectionStopTask == nil, let client, !isPreview, prepared?.roomID != id,
            liveTimeline?.roomID != id, recentTimelines.entry(id) == nil, selectedRoomID != id
        else { return }
        dropPrepared()
        let token = UUID()
        let observer = mainObserver(roomID: id, token: token, focus: nil)
        let task = Task { () -> PreparedRoom? in
            // A pointer passing over rows on its way elsewhere opens nothing.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let room = try? client.getRoom(roomId: id),
                room.membership() == .joined,
                let timeline = try? await room.timelineWithConfiguration(
                    configuration: Self.liveConfiguration)
            else { return nil }
            let listener = await timeline.addListener(listener: observer)
            // Taken by a click, it stays open; dropped for another room, it closes.
            guard !Task.isCancelled else {
                listener.cancel()
                return nil
            }
            // A click takes the cached rows at once and the page when it comes.
            return (timeline, observer, listener, self.readOlder(timeline))
        }
        prepared = (id, token, task)
    }

    private func dropPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        prepared.task.cancel()
        Task { await prepared.task.value?.listener.cancel() }
    }

    /// Schedules a one-shot background warmup of top starred rooms once the initial room list lands, after a brief
    /// settle so the opening conversation never competes with it.
    private func scheduleWarmStarredRooms() {
        guard !warmedStarred, warmStarredTask == nil, !isPreview else { return }
        warmedStarred = true
        let generation = sessionGeneration
        warmStarredTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
            await self.warmStarredRooms()
        }
    }

    /// Pre-builds live timelines for up to five starred joined conversations into `recentTimelines`, so switching
    /// between favourite channels after launch is instant from warm cache.
    func warmStarredRooms(limit: Int = 5) async {
        guard connectionStopTask == nil, let client, !isPreview, limit > 0 else { return }
        let generation = sessionGeneration
        let targets =
            rooms
            .filter {
                $0.favorite && !$0.isSpace && $0.membership == "join"
                    && $0.id != selectedRoomID && $0.id != liveTimeline?.roomID && recentTimelines.entry($0.id) == nil
            }
            .prefix(limit)
            .map(\.id)
        guard !targets.isEmpty else { return }
        var warmedAny = false
        for id in targets {
            guard !Task.isCancelled, sessionGeneration == generation, connectionStopTask == nil else { return }
            guard id != selectedRoomID, id != liveTimeline?.roomID, recentTimelines.entry(id) == nil,
                let room = try? client.getRoom(roomId: id), room.membership() == .joined
            else { continue }
            let token = UUID()
            let observer = mainObserver(roomID: id, token: token, focus: nil)
            guard
                let timeline = try? await room.timelineWithConfiguration(
                    configuration: Self.liveConfiguration)
            else { continue }
            let listener = await timeline.addListener(listener: observer)
            guard !Task.isCancelled, sessionGeneration == generation, connectionStopTask == nil,
                id != selectedRoomID, id != liveTimeline?.roomID, recentTimelines.entry(id) == nil
            else {
                listener.cancel()
                continue
            }
            var hasMore = true
            if observer.snapshot.items.count < 20,
                let reachedStart = try? await timeline.paginateBackwards(numEvents: 30)
            {
                hasMore = !reachedStart
            }
            guard !Task.isCancelled, sessionGeneration == generation, connectionStopTask == nil,
                id != selectedRoomID, id != liveTimeline?.roomID, recentTimelines.entry(id) == nil
            else {
                listener.cancel()
                continue
            }
            let kept = KeptTimeline(
                roomID: id, token: token, timeline: timeline, observer: observer, listener: listener)
            kept.hasMoreHistory = hasMore
            for closed in recentTimelines.keep(kept, for: id) { closed.listener.cancel() }
            warmedAny = true
            await Task.yield()
        }
        if warmedAny, let active = selectedRoomID, sessionGeneration == generation {
            updateSubscriptions(active)
        }
    }

    /// False, without showing the room, when its live timeline does not hold `anchor`.
    @discardableResult
    private func setupRoom(
        _ id: String, focus: TimelineFocus, eventID: String?, containing anchor: String? = nil,
        autoRetried: Bool = false
    )
        async -> Bool
    {
        let startedReconnect = reconnectCount
        let startedOffline = connectionState != .running
        let ahead: (token: UUID, task: Task<PreparedRoom?, Never>)?
        if case .live = focus, eventID == nil, let prepared, prepared.roomID == id {
            ahead = (prepared.token, prepared.task)
            self.prepared = nil
        } else {
            ahead = nil
            dropPrepared()
        }
        let token = ahead?.token ?? UUID()
        selection = token
        // A conversation goes up as it is chosen and its rows follow, so the one being left is never redrawn in
        // between. Checking whether the conversation on screen holds a message changes nothing on screen.
        if anchor == nil || selectedRoomID != id { showConversation(id, eventID: eventID, token: token) }
        updateSubscriptions(id)
        do {
            let client = try requireClient()
            var pendingRoom = try client.getRoom(roomId: id)
            for _ in 0..<50 where pendingRoom == nil {
                try await Task.sleep(nanoseconds: 200_000_000)
                guard selection == token else { return true }
                pendingRoom = try client.getRoom(roomId: id)
            }
            guard let room = pendingRoom else {
                throw MatrixServiceError.request("This conversation is still loading. Try again in a moment.")
            }
            if room.membership() == .invited {
                showConversation(id, eventID: eventID, token: token)
                if shownSelection == token { openState = nil }
                return true
            }
            let opened: (Timeline, TimelineObserver, TaskHandle)?
            var firstPage: Task<Bool, Error>?
            if let ready = await ahead?.task.value {
                opened = (ready.timeline, ready.observer, ready.listener)
                firstPage = ready.firstPage
            } else {
                opened = try await openTimeline(
                    room, focus: focus, eventID: eventID, token: token, while: { self.selection == token })
            }
            guard let (next, observer, listenerHandle) = opened else { return true }
            guard selection == token else {
                listenerHandle.cancel()
                return true
            }
            if let anchor, !Self.contains(observer.snapshot.items, anchor) {
                listenerHandle.cancel()
                return false
            }
            install(
                room, timeline: next, observer: observer, listener: listenerHandle, firstPage: firstPage,
                eventID: eventID, token: token)
        } catch {
            guard selection == token else { return true }
            if !autoRetried, connectionState == .running, startedOffline || reconnectCount != startedReconnect {
                return await setupRoom(id, focus: focus, eventID: eventID, containing: anchor, autoRetried: true)
            }
            showConversation(id, eventID: eventID, token: token)
            openState = .failed
            failedOpen = (id, eventID)
            errorMessage = Self.safeError(error)
        }
        return true
    }

    func retryOpenRoom() async {
        guard openState == .failed, let failed = failedOpen, selectedRoomID == failed.roomID else { return }
        failedOpen = nil
        if let eventID = failed.eventID {
            await open(failed.roomID, at: eventID)
        } else {
            await selectRoom(failed.roomID)
        }
    }

    /// A timeline of `room` and its listener, whose updates show once `token` is on screen; nil, with nothing left
    /// open, once `current` turns false on the way.
    private func openTimeline(
        _ room: Room, focus: TimelineFocus, eventID: String?, token: UUID, while current: () -> Bool
    ) async throws -> (Timeline, TimelineObserver, TaskHandle)? {
        let next = try await room.timelineWithConfiguration(configuration: Self.timelineConfiguration(focus))
        guard current() else { return nil }
        let observer = mainObserver(roomID: room.id(), token: token, focus: eventID)
        let listener = await next.addListener(listener: observer)
        guard current() else {
            listener.cancel()
            return nil
        }
        return (next, observer, listener)
    }

    /// Puts `room`'s timeline on screen in place of the conversation there, in the turn `token` was selected. A
    /// timeline opened ahead of the click is already reading its `firstPage`.
    private func install(
        _ room: Room, timeline next: Timeline, observer: TimelineObserver, listener: TaskHandle,
        firstPage: Task<Bool, Error>? = nil, eventID: String?, token: UUID
    ) {
        let id = room.id()
        showConversation(id, eventID: eventID, token: token)
        timeline = next
        timelineObserver = observer
        timelineHandle = listener
        openState = .ready
        failedOpen = nil
        hasMoreForwardHistory = eventID != nil
        if eventID == nil {
            liveTimeline = KeptTimeline(
                roomID: id, token: token, timeline: next, observer: observer, listener: listener)
        }
        // The cached rows arrived with the listener; they go up in this same turn.
        showTimeline(observer.snapshot, roomID: id)
        watchTyping(room, token: token)
        Task { [weak self] in
            guard let self, self.selection == token else { return }
            await self.loadMembers()
        }
        guard eventID == nil else { return }
        // The conversation is open without waiting for its first page.
        let page = firstPage ?? readOlder(next)
        Task { [weak self] in
            do {
                let endReached = try await page.value
                // Project any items the page just delivered before flipping hasMoreHistory so the timeline never
                // flashes TimelineWelcomeRow alone for a frame while messages are still queued on the main actor.
                if let self, self.timeline === next { self.showTimeline(observer.snapshot, roomID: id) }
                self?.finishEndReached(endReached, in: next, roomID: id)
            } catch {
                guard let self, self.timeline === next else { return }
                self.errorMessage = Self.safeError(error)
            }
        }
        // Loading or restoring a timeline does not mean the user has seen it.
        // The visible live viewport submits an exact-event receipt separately.
    }

    /// Shows the open conversation's timeline as it changes, once it is on screen and until another conversation or
    /// timeline takes its place.
    private func mainObserver(roomID id: String, token: UUID, focus eventID: String?) -> TimelineObserver {
        TimelineObserver { [weak self] items, revision, deleted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Kept timelines too, though nothing shows them.
                self.messagesGone(Set(deleted.map { ActivityService.key(roomID: id, eventID: $0) }))
                // Until its timeline is in place, which shows the rows it has read so far.
                guard self.selection == token, self.shownSelection == token, self.timeline != nil,
                    self.focusedEventID == eventID
                else { return }
                self.showTimeline((items, revision), roomID: id)
            }
        }
    }

    /// Read down to its newest message, a conversation opened at an older one turns live where it is, as Slack's does:
    /// new messages arrive and it can be marked read again. It keeps its selection, so the thread pane and a reply or
    /// edit in progress stay. It turns only when the live timeline holds `anchor`, the oldest message on screen, which
    /// the screen gives only while the reader is at the newest one and which is read again just before the swap.
    func goLive(anchor: () -> String?) async {
        guard let focused = focusedEventID, timeline != nil, !hasMoreForwardHistory, let id = selectedRoomID,
            let room = try? requireRoom(id)
        else { return }
        let token = selection
        func unchanged() -> Bool { selection == token && focusedEventID == focused }
        guard
            let next = try? await room.timelineWithConfiguration(
                configuration: Self.liveConfiguration),
            unchanged()
        else { return }
        let observer = mainObserver(roomID: id, token: token, focus: nil)
        let listener = await next.addListener(listener: observer)
        func holds(_ eventID: String?) -> Bool { eventID.map { Self.contains(observer.snapshot.items, $0) } ?? false }
        // The screen ends at the newest message, so a page or two back reaches it unless the reader is offline.
        for _ in 0..<3 where unchanged() && anchor() != nil && !holds(anchor()) {
            guard (try? await next.paginateBackwards(numEvents: 100)) == false else { break }
        }
        guard unchanged(), holds(anchor()) else {
            listener.cancel()
            return
        }
        // Loaded back to its start, the conversation keeps its intro if the live timeline holds its first message.
        hasMoreHistory = hasMoreHistory || !holds(messages.first?.eventID)
        timelineHandle?.cancel()
        clearPendingEndReached()
        focusedEventID = nil
        timeline = next
        timelineObserver = observer
        timelineHandle = listener
        liveTimeline = KeptTimeline(roomID: id, token: token, timeline: next, observer: observer, listener: listener)
        timelineRevision = 0
        showTimeline(observer.snapshot, roomID: id)
    }

    private func showTimeline(
        _ snapshot: (items: [TimelineItem], revision: Int), roomID: String, force: Bool = false
    ) {
        guard force || snapshot.revision > timelineRevision else { return }
        timelineRevision = max(timelineRevision, snapshot.revision)
        shownTimelineRoomID = roomID
        let projected = Performance.measure(.timelineProject, ["items": snapshot.items.count]) {
            project(snapshot.items, roomID: roomID)
        }
        if projected != messages { messages = projected }
        if !messages.isEmpty, let pending = pendingEndReached, let current = timeline,
            ObjectIdentifier(current) == pending.timeline
        {
            clearPendingEndReached()
            reached(true, in: current, roomID: pending.roomID)
        }
        if !messages.isEmpty { Performance.finish(.roomTimeline, ["messages": messages.count]) }
    }

    private func watchTyping(_ room: Room, token: UUID) {
        typingHandle?.cancel()
        typingHandle = room.subscribeToTypingNotifications(
            listener: TypingObserver { [weak self] ids in
                Task { @MainActor [weak self] in
                    guard let self, self.selection == token else { return }
                    let typing = ids.filter { $0 != self.user?.id }.map { id in
                        self.members.first { $0.id == id }?.name ?? id
                    }
                    if typing != self.typingUsers { self.typingUsers = typing }
                }
            })
    }

    /// Recent conversations stay subscribed: sync keeps their timelines whole, and their member lists stay loaded.
    private func updateSubscriptions(_ id: String) {
        let recent = recentTimelines.roomIDs + (liveTimeline.map { [$0.roomID] } ?? [])
        let startedReconnect = reconnectCount
        if failedSubscriptionRoomID == id { failedSubscriptionRoomID = nil }
        Task { [weak self] in
            do {
                try await self?.roomSubscriptions.setActiveRoom(id, recent: recent)
                guard let self, self.failedSubscriptionRoomID == id else { return }
                self.failedSubscriptionRoomID = nil
            } catch is CancellationError {
            } catch {
                guard let self, self.selectedRoomID == id else { return }
                if self.connectionState == .running, self.reconnectCount != startedReconnect {
                    self.updateSubscriptions(id)
                    return
                }
                self.failedSubscriptionRoomID = id
                if self.connectionState == .running { self.errorMessage = Self.safeError(error) }
            }
        }
    }

    /// Puts `id` on screen in place of the previous conversation, once per open. A live timeline being left stays
    /// open among the recent ones.
    private func showConversation(_ id: String, eventID: String?, token: UUID) {
        guard selection == token, shownSelection != token else { return }
        shownSelection = token
        openState = .opening
        failedOpen = nil
        if selectedRoomID != id { seenMarks = [:] }
        if selectedRoomID != id || !messages.isEmpty { shownTimelineID = token }
        if let live = liveTimeline {
            live.revision = timelineRevision
            live.isDirect = rooms.first(where: { $0.id == live.roomID })?.isDirect
            live.messages = messages
            live.members = members
            live.hasMoreHistory =
                pendingEndReached?.timeline == ObjectIdentifier(live.timeline) ? false : hasMoreHistory
            live.firstUnreadEventID = firstUnreadEventID
            live.eventIDs = eventIDs
            live.mediaSources = mediaSources
            live.thumbnailSources = thumbnailSources
            live.media = mainMedia
            live.forwardMedia = mainForwardMedia
            live.sendFailures = mainSendFailures
            live.projections = mainProjections
            for closed in recentTimelines.keep(live, for: live.roomID) { closed.listener.cancel() }
        } else {
            timelineHandle?.cancel()
        }
        liveTimeline = nil
        clearPendingEndReached()
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        wakeThreadDiffWaiters()
        mainProjections = [:]
        threadProjections = [:]
        projectedLiveRoomID = nil
        mediaFiles.removeAll()
        if !mainMedia.isEmpty { mainMedia = [:] }
        if !threadMedia.isEmpty { threadMedia = [:] }
        mainForwardMedia = [:]
        threadForwardMedia = [:]
        unreadThreadsTask?.cancel()
        unreadThreadsTask = nil
        lastUnreadThreadsKey = nil
        activeUnreadThreadsFingerprint = nil
        pendingUnreadThreadsForce = false
        if !unreadThreadRootIDs.isEmpty { unreadThreadRootIDs = [] }
        replyPreviewLoads.removeAll()
        // Per-item lookups belong to the open timelines only; without this they grow with every room visited.
        eventIDs.removeAll()
        mediaSources.removeAll()
        thumbnailSources.removeAll()
        mainSendFailures = [:]
        threadSendFailures = [:]
        if !sendFailures.isEmpty { sendFailures = [:] }
        selectedRoomID = id
        focusedEventID = eventID
        if !messages.isEmpty { messages = [] }
        if !threadMessages.isEmpty { threadMessages = [] }
        threadOpening = nil
        if !members.isEmpty { members = [] }
        if canMentionRoom { canMentionRoom = false }
        if !typingUsers.isEmpty { typingUsers = [] }
        errorMessage = nil
        hasMoreHistory = true
        blankPages = 0
        hasMoreThreadHistory = true
        if firstUnreadEventID != nil { firstUnreadEventID = nil }
        lastAutomaticReceipt = nil
        readyThreadReadSelection = nil
        lastThreadReceipt = nil
        hasMoreForwardHistory = false
        isLoadingForwardHistory = false
        forwardLoadID = nil
        timelineRevision = 0
        threadRevision = 0
        timelineHandle = nil
        typingHandle?.cancel()
        threadHandle?.cancel()
        threadHandle = nil
        threadSelection = UUID()
        timeline = nil
        timelineObserver = nil
        shownTimelineRoomID = nil
        threadTimeline = nil
        threadSnapshot = nil
        loadedThreadRootID = nil
    }

    /// A conversation without the replies in its threads, as it shows.
    static var liveConfiguration: TimelineConfiguration { timelineConfiguration(.live(hideThreadedEvents: true)) }
    private static func timelineConfiguration(_ focus: TimelineFocus) -> TimelineConfiguration {
        TimelineConfiguration(
            focus: focus, filter: .all, internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .allEvents,
            reportUtds: false)
    }

    /// What one timeline item contributes to its timeline's rows and lookups, worked out once: the SDK hands an
    /// unchanged item back as the same object, so an update maps only the items it changed.
    private struct ItemProjection {
        /// Held so its identity, the cache key, stays unique.
        let item: TimelineItem
        var unread = UnreadMapping.Mark()
        var id: String?
        var eventOrTransactionId: EventOrTransactionId?
        var isRemote = false
        var hasPendingDependentChange = false
        var failure: MessageSendFailure?
        var uploadProgress: Double?
        var forwardMedia: ForwardMediaRevision?
        var media: MediaSource?
        /// Images, files and videos say whether they have a thumbnail; other kinds leave the lookup alone.
        var thumbnail: ThumbnailSource??
        var message: ChatMessage?
    }
    private typealias Projections = [ObjectIdentifier: ItemProjection]
    private var mainProjections: Projections = [:]
    private var threadProjections: Projections = [:]
    @ObservationIgnored private var projectedLiveRoomID: String?
    @ObservationIgnored private var shownTimelineRoomID: String?
    @ObservationIgnored var prepareVideo: @Sendable (URL, String, UInt64) async -> (VideoInfo, URL?) = {
        await VideoUpload.prepare($0, mimetype: $1, size: $2)
    }

    private func projection(of item: TimelineItem, roomID: String) -> ItemProjection {
        var result = ItemProjection(item: item)
        let event = item.asEvent()
        guard let event else {
            result.unread = UnreadMapping.mark(virtual: item.asVirtual(), event: nil, shown: false)
            return result
        }
        let id = MatrixMapping.identifier(event.eventOrTransactionId)
        result.id = id
        result.eventOrTransactionId = event.eventOrTransactionId
        result.isRemote = event.isRemote
        result.hasPendingDependentChange = event.editSendState != nil || event.redactionSendState != nil
        result.failure = MessageSendFailure.failure(event.localSendState)
        result.uploadProgress = MatrixMapping.uploadProgress(from: event.localSendState)
        if case .msgLike(let content) = event.content {
            switch content.kind {
            case .message(let message):
                result.forwardMedia = (try? ForwardMessageContent(message))?.mediaRevision
                switch message.msgType {
                case .image(let value):
                    result.media = value.source
                    result.thumbnail = .some(
                        value.info?.thumbnailSource.map {
                            ThumbnailSource(source: $0, size: value.info?.thumbnailInfo?.size)
                        })
                case .file(let value):
                    result.media = value.source
                    result.thumbnail = .some(
                        value.info?.thumbnailSource.map {
                            ThumbnailSource(source: $0, size: value.info?.thumbnailInfo?.size)
                        })
                case .video(let value):
                    result.media = value.source
                    result.thumbnail = .some(
                        value.info?.thumbnailSource.map {
                            ThumbnailSource(source: $0, size: value.info?.thumbnailInfo?.size)
                        })
                case .audio(let value): result.media = value.source
                default: break
                }
            case .sticker(_, let info, let source):
                result.media = source
                result.thumbnail = .some(
                    info.thumbnailSource.map {
                        ThumbnailSource(source: $0, size: info.thumbnailInfo?.size)
                    })
            default: break
            }
        }
        result.message = MatrixMapping.message(
            event, roomID: roomID, ownUserID: user?.id, uniqueID: item.uniqueId().id, includeSystemEvents: true)
        result.unread = UnreadMapping.mark(
            virtual: nil, event: event, shown: result.message.map { !$0.isSystem } ?? false)
        return result
    }

    private func project(_ items: [TimelineItem], roomID: String, inThread: Bool = false) -> [ChatMessage] {
        var failures: [SendQueueMessageKey: MessageSendFailure] = [:]
        var shownMedia: [String: ShownMedia] = [:]
        var forwardMedia: [String: ForwardMediaRevision] = [:]
        let cached = inThread ? threadProjections : mainProjections
        // Hide system notices in threads, DMs, and while room classification is unknown so a DM never flashes them.
        let hideSystemEvents = inThread || rooms.first(where: { $0.id == roomID })?.isDirect != false
        var projections = Projections(minimumCapacity: items.count)
        var marks: [UnreadMapping.Mark] = []
        marks.reserveCapacity(items.count)
        var projected: [ChatMessage] = []
        projected.reserveCapacity(items.count)
        for item in items {
            let key = ObjectIdentifier(item)
            let projection = cached[key] ?? projection(of: item, roomID: roomID)
            projections[key] = projection
            marks.append(projection.unread)
            guard let id = projection.id, let eventOrTransactionId = projection.eventOrTransactionId else { continue }
            eventIDs[id] = eventOrTransactionId
            if let failure = projection.failure {
                failures[SendQueueMessageKey(roomID: roomID, messageID: id)] = failure
                uploadProgress.clear(roomID: roomID, messageID: id)
            } else if let progress = projection.uploadProgress {
                uploadProgress.set(progress, roomID: roomID, messageID: id)
            } else if projection.isRemote {
                uploadProgress.clear(roomID: roomID, messageID: id)
            }
            forwardMedia[id] = projection.forwardMedia
            if let media = projection.media { mediaSources[id] = media }
            if let thumbnail = projection.thumbnail { thumbnailSources[id] = thumbnail }
            guard let mapped = projection.message else { continue }
            if hideSystemEvents && mapped.isSystem { continue }
            if projection.isRemote, id.hasPrefix("$"), !mapped.isRedacted, let attachment = mapped.attachment,
                let source = mediaSources[id]
            {
                shownMedia[id] = ShownMedia(source: source, attachment: attachment, identity: source.toJson())
            }
            projected.append(mapped)
        }
        if inThread {
            threadProjections = projections
            if shownMedia != threadMedia { threadMedia = shownMedia }
            threadForwardMedia = forwardMedia
            threadSendFailures = failures
            for projection in projections.values {
                if !projection.isRemote, case .transactionId(let txID) = projection.eventOrTransactionId,
                    projection.message?.sendState != "sent"
                {
                    globalSendQueue.markThreadTransaction(roomID: roomID, transactionID: txID)
                }
            }
        } else {
            mainProjections = projections
            if shownMedia != mainMedia { mainMedia = shownMedia }
            mainForwardMedia = forwardMedia
            mainSendFailures = failures
            let unread = UnreadMapping.firstUnreadEventID(in: marks)
            if unread != firstUnreadEventID { firstUnreadEventID = unread }
            if focusedEventID == nil {
                projectedLiveRoomID = roomID
                if connectionState == .running { reconcileLiveTimelineSendQueue(roomID: roomID) }
            }
        }
        let mergedFailures = mainSendFailures.merging(threadSendFailures) { _, latest in latest }
        if mergedFailures != sendFailures { sendFailures = mergedFailures }
        if !retryingSendKeys.isEmpty {
            let remaining = retryingSendKeys.filter { $0.roomID != roomID || sendFailures[$0] != nil }
            if remaining != retryingSendKeys {
                retryingSendKeys = remaining
                publishGlobalSendQueue()
            }
        }
        return projected
    }

    private func reconcileLiveTimelineSendQueue(roomID: String) {
        guard globalSendQueue.hasEntries(in: roomID) else { return }
        var activeLocalTxIDs = Set<String>()
        for projection in mainProjections.values {
            // Dependent edits/redactions travel through the send queue without exposing their transaction IDs here.
            if projection.hasPendingDependentChange { return }
            if !projection.isRemote, case .transactionId(let txID) = projection.eventOrTransactionId,
                projection.message?.sendState != "sent"
            {
                activeLocalTxIDs.insert(txID)
            }
        }
        if loadedThreadRootID != nil {
            for projection in threadProjections.values {
                if !projection.isRemote, case .transactionId(let txID) = projection.eventOrTransactionId,
                    projection.message?.sendState != "sent"
                {
                    activeLocalTxIDs.insert(txID)
                }
            }
        }
        let outcome = globalSendQueue.reconcile(roomID: roomID, activeLocalTransactionIDs: activeLocalTxIDs)
        if outcome.failuresChanged { persistSendQueueFailures() }
        if outcome.changed { publishGlobalSendQueue() }
    }

    /// As Slack keeps a message it couldn't delete or edit: it goes back to how the server has it, and you hear why
    /// if its conversation is the one on screen. Deleting or editing it again is the retry.
    private func watchRefusedChanges(_ client: Client) async throws {
        let session = sessionGeneration
        let watcher = RefusedChanges(client: client) { [weak self] undone in
            guard let self, session == sessionGeneration, showsConversation else { return }
            let thread = visibleActionThreadID != nil && visibleActionThreadID == loadedThreadRootID
            let shown = Set((messages + (thread ? threadMessages : [])).compactMap(\.eventID))
            let room = selectedRoomID
            // A reaction goes back quietly.
            guard
                let change = undone.last(where: {
                    $0.kind != .reaction && $0.roomId == room && shown.contains($0.eventId)
                })
            else { return }
            errorMessage =
                change.kind == .redaction ? "Couldn’t delete this message." : "Couldn’t edit this message."
        }
        refusedChanges?.stop()
        refusedChanges = watcher
        try await watcher.start()
    }

    /// The card of a link, from what the homeserver reads there; nil when that is nothing to show. An encrypted room's
    /// is made only when the sender `asked`, and without the picture, which nobody would see there.
    func linkCard(for link: URL, roomID: String, asked: Bool) async -> LinkCard? {
        guard let client = try? requireClient(), let room = try? requireRoom(roomID) else { return nil }
        // The first asks the server when it isn't known here yet, but takes a failure for an open room.
        let open = await !room.isEncrypted() && room.encryptionState() == .notEncrypted
        guard open || asked, let found = try? await client.getUrlPreview(url: link.absoluteString, ts: nil),
            let card = LinkCard(link: link, openGraph: found)
        else { return nil }
        return open ? card : card.withoutImage
    }

    /// `draft` is the composer's Matrix HTML. `card` may take a moment; the message goes where it was written, even if
    /// the reader moves on meanwhile. `alsoToChannel` copies a thread reply to the channel once it's sent.
    func sendMessage(
        _ draft: String, card: () async -> LinkCard? = { nil }, threadRootID: String? = nil, replyToID: String? = nil,
        roomID: String? = nil, alsoToChannel: Bool = false
    ) async throws {
        try assertActiveSession()
        try assertDestination(roomID)
        let destination = roomID ?? selectedRoomID
        let message = ComposerFormat.message(draft: draft)
        guard !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let token = selection
        let session = sessionGeneration
        let target: Timeline
        if let threadRootID {
            _ = try requireClient()
            guard threadRootID == loadedThreadRootID, let threadTimeline else {
                throw MatrixServiceError.request("Reopen the thread to reply.")
            }
            target = threadTimeline
        } else {
            target = try requireTimeline()
        }
        let room = try requireRoom(roomID)
        let mentioned = mentions(message)
        let linkCard = await card()
        let content = try MatrixMapping.content(message, card: linkCard).withMentions(mentions: mentioned)
        let echo = alsoToChannel && threadRootID != nil ? try await SentEcho(room) : nil
        // Thread timelines infer their own relation. Extra JSON cannot override
        // that fallback relation, so an explicit quote must use sendReply.
        do {
            try assertActiveSession()
            let handle =
                if let reply = replyToID {
                    try await target.sendReply(msg: content, eventId: reply)
                } else {
                    try await target.send(msg: content)
                }
            echo?.follow(handle.transactionId())
        } catch {
            echo?.cancel()
            throw error
        }
        if let destination {
            sends[Conversation(roomID: destination, threadRootID: threadRootID), default: 0] += 1
            if session == sessionGeneration, let threadRootID {
                recordParticipatedThread(roomID: destination, rootID: threadRootID)
            }
        }
        if let echo {
            // A session that ended while the send was out has already let go of its copies.
            if session == sessionGeneration {
                copyToChannel(message, card: linkCard, once: echo, room: room, session: session)
            } else {
                echo.cancel()
            }
        }
        await returnToLive(after: token, threadRootID: threadRootID)
    }

    /// The first message of the thread `replyID` is in, and its text on one line, which a channel's copy of that reply
    /// names; nil when the reply isn't in a thread.
    func threadOrigin(roomID: String, replyID: String) async -> (root: ChatMessage, preview: String)? {
        if let known = threadOrigins[replyID] { return known }
        guard let room = try? requireRoom(roomID),
            let rootID = try? await room.loadOrFetchEvent(eventId: replyID).threadRootEventId()
        else { return nil }
        var root = messages.first { $0.roomID == roomID && $0.eventID == rootID }
        if root == nil { root = try? await messagePreview(roomID: roomID, eventID: rootID) }
        guard let root else { return nil }
        let origin = (
            root,
            MatrixMapping.previewText(
                root.body, formatted: root.formattedBody.map { FormattedBody(format: .html, body: $0) })
        )
        threadOrigins[replyID] = origin
        return origin
    }

    /// The channel's copy of a thread reply, sent once the reply has an event ID to quote. The send queue only takes
    /// replies that stay in the replied-to event's thread, so the copy goes out directly.
    /// `session` is the one the reply was sent in: a copy never goes out through a session that has since ended.
    private func copyToChannel(
        _ message: ComposerFormat.Message, card: LinkCard?, once echo: SentEcho, room: Room, session: UUID
    ) {
        pendingCopies.append(echo)
        Task {
            let replyID = await echo.sentEventID()
            pendingCopies.removeAll { $0 === echo }
            guard let replyID, session == sessionGeneration else { return }
            do {
                _ = try await room.sendRaw(
                    eventType: "m.room.message", content: ChannelCopy.content(message, card: card, replyTo: replyID))
            } catch {
                guard session == sessionGeneration else { return }
                errorMessage = "Your reply is in the thread, but it couldn’t also be sent to the conversation."
            }
        }
    }

    /// Any timeline sends into the room's queue; a message sent from one loaded around an older message then shows
    /// in the live timeline, as sending in Slack takes you to the present.
    private func returnToLive(after token: UUID, threadRootID: String?) async {
        guard threadRootID == nil, focusedEventID != nil, selection == token, let id = selectedRoomID else { return }
        await selectRoom(id)
    }

    func loadMore() async throws -> Bool {
        let target = try requireTimeline()
        let id = selectedRoomID
        let endReached = try await readOlder(target).value
        if timeline === target, let id, let observer = timelineObserver { showTimeline(observer.snapshot, roomID: id) }
        finishEndReached(endReached, in: target, roomID: id)
        return endReached
    }

    private func clearPendingEndReached() {
        pendingEndReachedTask?.cancel()
        pendingEndReachedTask = nil
        pendingEndReached = nil
        if settlingEndReached { settlingEndReached = false }
    }

    /// Defers clearing `hasMoreHistory` briefly when an empty-cache room reports `endReached == true` with no messages
    /// yet, so a concurrent SDK diff listener callback lands before `TimelineWelcomeRow` can flash alone.
    private func finishEndReached(_ endReached: Bool, in target: Timeline, roomID: String?) {
        if endReached, target === timeline, messages.isEmpty, let roomID {
            let key = ObjectIdentifier(target)
            guard pendingEndReached?.timeline != key else { return }
            pendingEndReached = (key, roomID)
            if !settlingEndReached { settlingEndReached = true }
            pendingEndReachedTask?.cancel()
            let token = selection
            let delay = emptyEndReachedSettle
            pendingEndReachedTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.selection == token, self.timeline === target,
                    self.pendingEndReached?.timeline == key
                else { return }
                if let observer = self.timelineObserver { self.showTimeline(observer.snapshot, roomID: roomID) }
                guard self.pendingEndReached?.timeline == key else { return }
                self.clearPendingEndReached()
                self.reached(true, in: target, roomID: roomID)
            }
            return
        }
        if target === timeline, pendingEndReached?.timeline == ObjectIdentifier(target) {
            clearPendingEndReached()
        }
        reached(endReached, in: target, roomID: roomID)
    }

    /// The timeline asks for older history as the reader nears the top, possibly while the room's first page is still
    /// loading; a request then joins the page in flight instead of starting a second one.
    private func readOlder(_ target: Timeline) -> Task<Bool, Error> {
        let key = ObjectIdentifier(target)
        if pendingEndReached?.timeline == key { return Task { true } }
        if let current = olderPages[key] { return current }
        let task = Task { [weak self] in
            defer { self?.olderPages[key] = nil }
            let endReached = try await target.paginateBackwards(numEvents: 100)
            if let self, target === self.timeline { self.blankPages += 1 }
            return endReached
        }
        olderPages[key] = task
        return task
    }
    /// Older pages on their way, by timeline.
    private var olderPages: [ObjectIdentifier: Task<Bool, Error>] = [:]

    /// Whether a page found the start lands with its timeline, on screen or kept open, wherever the reader went since;
    /// a timeline turned live meanwhile learns nothing from the one it replaced.
    private func reached(_ endReached: Bool, in target: Timeline, roomID: String?) {
        if target === timeline {
            hasMoreHistory = !endReached
        } else if let roomID, let kept = recentTimelines.entry(roomID), kept.timeline === target {
            kept.hasMoreHistory = !endReached
        }
    }

    func loadMoreForward() async throws -> Bool {
        guard let focused = focusedEventID else {
            throw MatrixServiceError.request("Open a message from history before loading newer context.")
        }
        guard hasMoreForwardHistory else { return true }
        guard forwardLoadID == nil else { throw MatrixServiceError.request("Newer messages are already loading.") }
        let target = try requireTimeline()
        let room = try requireRoom()
        let account = sessionGeneration
        let token = selection
        let operation = UUID()
        forwardLoadID = operation
        isLoadingForwardHistory = true
        defer {
            if forwardLoadID == operation {
                forwardLoadID = nil
                isLoadingForwardHistory = false
            }
        }
        let validate = {
            try Task.checkCancellation()
            guard self.sessionGeneration == account, self.selection == token, self.focusedEventID == focused,
                self.connectionStopTask == nil, room.membership() == .joined
            else { throw CancellationError() }
        }
        do {
            let endReached = try await UnreadSDKActions.loadForward(timeline: target, validate: validate)
            hasMoreForwardHistory = !endReached
            return endReached
        } catch {
            try validate()
            throw error
        }
    }

    /// The page a thread is loading, shared by the pane's first page and its history row.
    private var threadPage: (selection: UUID, task: Task<Bool, Error>)?
    /// A thread timeline opened ahead of a click, with its first page read; at most one, for the thread last
    /// pointed at in the open conversation.
    private var preparedThread:
        (rootID: String, selection: UUID, threadToken: UUID, task: Task<PreparedTimeline?, Never>)?

    /// Opens a thread's timeline as the pointer rests on its replies, so the pane opens with them. The SDK reads a
    /// thread's replies from the server, which takes a few hundred milliseconds.
    func prepareThread(_ root: ChatMessage) {
        guard !root.isSystem, connectionStopTask == nil, !isPreview, selectedRoomID == root.roomID,
            preparedThread?.rootID != root.eventID, loadedThreadRootID != root.eventID,
            let room = try? requireRoom(root.roomID)
        else { return }
        dropPreparedThread()
        let token = selection
        let threadToken = UUID()
        let observer = threadObserver(root, token: token, threadToken: threadToken)
        let task = Task { () -> PreparedTimeline? in
            // A pointer passing over a row on its way elsewhere opens nothing.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled,
                let timeline = try? await room.timelineWithConfiguration(
                    configuration: Self.timelineConfiguration(.thread(rootEventId: root.eventID)))
            else { return nil }
            let listener = await timeline.addListener(listener: observer)
            let page: Result<Bool, Error>
            do { page = .success(try await timeline.paginateBackwards(numEvents: 50)) } catch { page = .failure(error) }
            guard !Task.isCancelled else {
                listener.cancel()
                return nil
            }
            return (timeline, observer, listener, page)
        }
        preparedThread = (root.eventID, token, threadToken, task)
    }

    private func dropPreparedThread() {
        guard let preparedThread else { return }
        self.preparedThread = nil
        preparedThread.task.cancel()
        Task { await preparedThread.task.value?.listener.cancel() }
    }

    private func threadObserver(_ root: ChatMessage, token: UUID, threadToken: UUID) -> TimelineObserver {
        let session = sessionGeneration
        return TimelineObserver { [weak self] items, revision, deleted in
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == session else { return }
                self.messagesGone(Set(deleted.map { ActivityService.key(roomID: root.roomID, eventID: $0) }))
                guard self.selectedRoomID == root.roomID, self.loadedThreadRootID == root.eventID,
                    threadToken == self.threadSelection, revision > self.threadRevision
                else { return }
                self.threadRevision = revision
                self.showThread(items, root: root)
                self.wakeThreadDiffWaiters()
            }
        }
    }

    private func wakeThreadDiffWaiters() {
        guard !threadDiffWaiters.isEmpty else { return }
        let waiters = Array(threadDiffWaiters.values)
        for wake in waiters { wake() }
    }

    /// Waits briefly for a concurrent SDK thread listener diff to advance past `revision`, waking immediately
    /// when `threadObserver` delivers an update or after `emptyEndReachedSettle` if none arrives.
    private func waitForThreadDiff(after revision: Int, token: UUID, rootID: String) async {
        guard !Task.isCancelled, threadSelection == token, loadedThreadRootID == rootID,
            (threadSnapshot?.snapshot.revision ?? threadRevision) <= revision
        else { return }
        let waiterID = UUID()
        let delay = emptyEndReachedSettle
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var resumed = false
                @MainActor func finish() {
                    guard !resumed else { return }
                    resumed = true
                    self.threadDiffWaiters[waiterID] = nil
                    continuation.resume()
                }
                self.threadDiffWaiters[waiterID] = finish
                if (self.threadSnapshot?.snapshot.revision ?? self.threadRevision) > revision {
                    finish()
                    return
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: delay)
                    if let self {
                        self.threadDiffWaiters[waiterID]?()
                    } else {
                        finish()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.threadDiffWaiters[waiterID]?() }
        }
    }
    /// The pane's rows: its root, then the replies the thread's own timeline holds. The root shows the conversation's
    /// row while the conversation holds it, else the thread's own while the thread holds it, else stays as it is.
    private func showThread(_ items: [TimelineItem], root: ChatMessage) {
        var replies = Performance.measure(.timelineProject, ["items": items.count]) {
            project(items, roomID: root.roomID, inThread: true)
        }
        let own = replies.last { $0.eventID == root.eventID }.map { Self.threadRootCopy($0, id: root.eventID) }
        replies.removeAll { $0.eventID == root.eventID }
        threadHoldsRoot = own != nil
        let shown =
            threadMessages.first { $0.eventID == root.eventID }.map { Self.threadRootCopy($0, id: root.eventID) }
            ?? Self.threadRootCopy(root, id: root.eventID)
        let next = [conversationRoot() ?? own ?? shown] + replies
        if next != threadMessages { threadMessages = next }
        if let ownID = user?.id, next.contains(where: { $0.senderID == ownID }) {
            recordParticipatedThread(roomID: root.roomID, rootID: root.eventID)
        }
    }
    /// A thread pane never renders the channel's replies bar, so reply-summary churn on the channel copy must not
    /// rewrite `threadMessages[0]` or invalidate the thread pane.
    private static func threadRootCopy(_ message: ChatMessage, id: String) -> ChatMessage {
        var copy = message
        copy.id = id
        copy.replyCount = nil
        copy.lastReply = nil
        return copy
    }
    /// The open thread's root as the conversation shows it, while the conversation holds it.
    private func conversationRoot() -> ChatMessage? {
        guard let rootID = threadOpening?.rootID, let shown = threadMessages.first,
            let root = messages.last(where: { !$0.isSystem && $0.eventID == rootID && $0.roomID == shown.roomID })
        else { return nil }
        return Self.threadRootCopy(root, id: rootID)
    }

    func loadMoreThread(rootID: String) async throws -> Bool {
        // The pane asks as soon as it shows, often before its thread has opened; the opening loads the first page.
        guard loadedThreadRootID == rootID, let threadTimeline else { return false }
        let token = threadSelection
        let asked = threadPage?.selection != token
        let previousOldest = oldestThreadReplyID(in: threadMessages)
        let page = asked ? Task { try await threadTimeline.paginateBackwards(numEvents: 50) } : threadPage!.task
        threadPage = (token, page)
        defer { if threadPage?.task == page { threadPage = nil } }
        let current = { self.threadSelection == token && self.loadedThreadRootID == rootID }
        let endReached: Bool
        do {
            endReached = try await page.value
        } catch {
            if current(), !(error is CancellationError) {
                threadRevealedSelection = token
                threadPageError = Self.safeError(error)
            }
            throw error
        }
        if current() {
            if let snapshot = threadSnapshot?.snapshot, snapshot.revision > threadRevision,
                let root = threadMessages.first
            {
                threadRevision = snapshot.revision
                showThread(snapshot.items, root: root)
            }
            if asked {
                if endReached || oldestThreadReplyID(in: threadMessages) != previousOldest {
                    threadBlankPages = 0
                } else {
                    threadBlankPages += 1
                }
            }
            hasMoreThreadHistory = !endReached
            threadPageError = nil
            threadRevealedSelection = token
            readyThreadReadSelection = token
            if asked && searchingThreadTargetSelection != token { threadPagesLanded += 1 }
        }
        return endReached
    }
    /// Synchronously prepares the thread's opening state before `RootView` mounts the thread pane, so `loadThread`
    /// reuses the same `threadSelection` instead of tearing down and remounting `TimelineView`.
    @ObservationIgnored private var stagedThreadSelection: (roomID: String, rootID: String, token: UUID)?
    func beginThreadOpening(_ root: ChatMessage, openedWith: Int? = nil) {
        guard !root.isSystem else { return }
        let token =
            if let preparedThread, preparedThread.rootID == root.eventID, preparedThread.selection == selection {
                preparedThread.threadToken
            } else {
                UUID()
            }
        threadOpening = (root.eventID, openedWith)
        let opening = Self.threadRootCopy(root, id: root.eventID)
        let initialThread = [conversationRoot() ?? opening]
        if initialThread != threadMessages { threadMessages = initialThread }
        threadTimeline = nil
        threadSnapshot = nil
        loadedThreadRootID = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        readyThreadReadSelection = nil
        threadBlankPages = 0
        hasMoreThreadHistory = true
        threadSelection = token
        stagedThreadSelection = (root.roomID, root.eventID, token)
    }
    func loadThread(_ root: ChatMessage, openedWith: Int? = nil) async throws {
        guard !root.isSystem else { return }
        let staged = stagedThreadSelection
        stagedThreadSelection = nil
        try assertDestination(root.roomID)
        if showRecentThread(root, openedWith: openedWith) { return }
        threadProjections = [:]
        if !threadMedia.isEmpty { threadMedia = [:] }
        threadForwardMedia = [:]
        readyThreadReadSelection = nil
        lastThreadReceipt = nil
        threadHandle?.cancel()
        threadHandle = nil
        // The root keeps one identity in the pane from the moment it opens, whichever timeline it came from.
        let opening = Self.threadRootCopy(root, id: root.eventID)
        threadHoldsRoot = false
        threadOpening = (root.eventID, openedWith)
        let initialThread = [conversationRoot() ?? opening]
        if initialThread != threadMessages { threadMessages = initialThread }
        threadRevision = 0
        threadTimeline = nil
        threadSnapshot = nil
        loadedThreadRootID = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        wakeThreadDiffWaiters()
        threadBlankPages = 0
        hasMoreThreadHistory = true
        let token = selection
        var ahead: Task<PreparedTimeline?, Never>?
        if let preparedThread, preparedThread.rootID == root.eventID, preparedThread.selection == token {
            ahead = preparedThread.task
            threadSelection = preparedThread.threadToken
            self.preparedThread = nil
        } else if let staged, staged.roomID == root.roomID, staged.rootID == root.eventID,
            threadSelection == staged.token
        {
            dropPreparedThread()
        } else {
            dropPreparedThread()
            threadSelection = UUID()
        }
        let threadToken = threadSelection
        threadSendFailures = [:]
        if mainSendFailures != sendFailures { sendFailures = mainSendFailures }
        if let ready = await ahead?.value {
            guard token == selection, threadToken == threadSelection else { return ready.listener.cancel() }
            threadTimeline = ready.timeline
            loadedThreadRootID = root.eventID
            threadHandle = ready.listener
            threadSnapshot = ready.observer
            switch ready.page {
            case .success(let endReached):
                hasMoreThreadHistory = !endReached
                threadRevealedSelection = threadToken
                readyThreadReadSelection = threadToken
            case .failure(let error):
                threadRevealedSelection = threadToken
                threadAnchorSearchDoneSelection = threadToken
                threadPageError = Self.safeError(error)
            }
            // Updates that came before the pane opened were dropped; its snapshot holds them.
            let snapshot = ready.observer.snapshot
            threadRevision = snapshot.revision
            showThread(snapshot.items, root: root)
            return
        }
        let next: Timeline
        do {
            next = try await requireRoom(root.roomID).timelineWithConfiguration(
                configuration: Self.timelineConfiguration(.thread(rootEventId: root.eventID)))
        } catch {
            if token == selection, threadToken == threadSelection { threadBuildFailedSelection = threadToken }
            throw error
        }
        guard token == selection, threadToken == threadSelection else { return }
        threadTimeline = next
        loadedThreadRootID = root.eventID
        let observer = threadObserver(root, token: token, threadToken: threadToken)
        threadSnapshot = observer
        let listenerHandle = await next.addListener(listener: observer)
        guard token == selection, threadToken == threadSelection else {
            listenerHandle.cancel()
            return
        }
        threadHandle = listenerHandle
        let snapshot = observer.snapshot
        if snapshot.revision > threadRevision {
            threadRevision = snapshot.revision
            showThread(snapshot.items, root: root)
        }
        // The pane shows what the SDK has cached now; the first page arrives whenever the network allows.
        Task { _ = try? await loadMoreThread(rootID: root.eventID) }
    }

    /// Fetches one older thread page and, if `endReached` returns before the listener diff advances the snapshot,
    /// waits briefly so a late final-page diff containing the target is never missed.
    private func loadThreadPageForTarget(
        inThread rootID: String, token: UUID, holds: @MainActor () -> Bool
    ) async -> Bool? {
        let beforeRevision = threadSnapshot?.snapshot.revision ?? threadRevision
        guard let endReached = try? await loadMoreThread(rootID: rootID) else { return nil }
        if endReached, threadSelection == token, loadedThreadRootID == rootID, !holds(),
            (threadSnapshot?.snapshot.revision ?? threadRevision) <= beforeRevision
        {
            await waitForThreadDiff(after: beforeRevision, token: token, rootID: rootID)
            if threadSelection == token, loadedThreadRootID == rootID,
                let snapshot = threadSnapshot?.snapshot, snapshot.revision > threadRevision,
                let root = threadMessages.first
            {
                threadRevision = snapshot.revision
                showThread(snapshot.items, root: root)
            }
        }
        return endReached
    }

    /// A jump to a reply beyond its thread's first page reads back to it while the thread's pane shows, ten pages past
    /// the first at most. Out of reach, the thread opens as it would, with nothing highlighted.
    private func reachJump(inThread rootID: String) async {
        guard let jumpID = jump?.id, let target = jump?.eventID(inThread: rootID), loadedThreadRootID == rootID,
            let observer = threadSnapshot
        else { return }
        let token = threadSelection
        searchingThreadTargetSelection = token
        defer { if searchingThreadTargetSelection == token { searchingThreadTargetSelection = nil } }
        @MainActor func current() -> Bool { !Task.isCancelled && threadSelection == token && jump?.id == jumpID }
        // What the timeline holds, whether or not the pane has shown it yet.
        @MainActor func holds() -> Bool {
            threadMessages.contains { $0.eventID == target } || Self.contains(observer.snapshot.items, target)
        }
        // The first page, which the thread asks for as it opens.
        if readyThreadReadSelection != token, threadPageError == nil {
            _ = await loadThreadPageForTarget(inThread: rootID, token: token, holds: holds)
        }
        for _ in 0..<10 where current() && !holds() && hasMoreThreadHistory && threadPageError == nil {
            guard await loadThreadPageForTarget(inThread: rootID, token: token, holds: holds) == false else { break }
        }
        guard current(), !holds() else { return }
        jump?.landed.insert(rootID)
    }

    /// Reads back up to `maxPages` older pages past the first in the open thread until `eventID` lands, history ends,
    /// or a page fails, so reopening a tall thread restores a remembered position beyond page 1.
    func reachThreadAnchor(_ eventID: String, inThread rootID: String, maxPages: Int = 5) {
        guard !isPreview, let opening = threadOpening, opening.rootID == rootID,
            loadedThreadRootID == rootID, threadTimeline != nil, threadPageError == nil,
            threadAnchorSearchDoneSelection != threadSelection
        else { return }
        let token = threadSelection
        if threadMessages.contains(where: { $0.eventID == eventID }) {
            threadAnchorSearchDoneSelection = token
            return
        }
        threadAnchorSearchTask?.cancel()
        searchingThreadTargetSelection = token
        threadAnchorSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.searchingThreadTargetSelection == token { self.searchingThreadTargetSelection = nil } }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.threadSelection == token && self.loadedThreadRootID == rootID
            }
            @MainActor func holds() -> Bool {
                self.threadMessages.contains { $0.eventID == eventID }
                    || self.threadSnapshot.map { Self.contains($0.snapshot.items, eventID) } == true
            }
            if readyThreadReadSelection != token, threadPageError == nil {
                _ = await loadThreadPageForTarget(inThread: rootID, token: token, holds: holds)
            }
            for _ in 0..<maxPages where current() && !holds() && hasMoreThreadHistory && threadPageError == nil {
                guard await loadThreadPageForTarget(inThread: rootID, token: token, holds: holds) == false else {
                    break
                }
            }
            if current() {
                if let snapshot = threadSnapshot?.snapshot, snapshot.revision > threadRevision,
                    let root = threadMessages.first
                {
                    threadRevision = snapshot.revision
                    showThread(snapshot.items, root: root)
                }
                if !holds(), threadPageError == nil, let roomID = selectedRoomID {
                    let key = TimelineMemory.Key(
                        sessionID: notificationSessionID, roomID: roomID, threadRootID: rootID)
                    if TimelineMemory.positions[key]?.eventID == eventID {
                        TimelineMemory.positions[key] = nil
                    }
                }
                threadAnchorSearchDoneSelection = token
            }
        }
    }

    /// The pane showing `thread`, or the conversation's for nil, landed on the jump, which has nowhere left to go there.
    func landed(_ jump: UUID, inThread thread: String?) {
        guard var landed = self.jump, landed.id == jump, landed.landed.insert(thread).inserted else { return }
        if thread == nil { landed.back = WayBack.opened(landed.way, landed.back) }
        self.jump = landed
    }

    private func actionMedia(_ target: MessageActionTarget) throws -> ShownMedia {
        let (_, message) = try actionTimeline(target)
        let shown = target.inConversation ? mainMedia[message.eventID] : threadMedia[message.eventID]
        guard let shown, shown.attachment == message.attachment else {
            throw MatrixServiceError.request("This attachment is updating. Reload the message and try again.")
        }
        return shown
    }
    func mediaCaptionSourceRevision(_ target: MessageActionTarget) -> MediaCaptionRevision? {
        guard let media = try? actionMedia(target), let current = currentActionMessage(target) else {
            return nil
        }
        return MediaCaptionRevision(
            attachment: media.attachment, source: media.identity, kind: current.kind, caption: current.mediaCaption,
            formattedCaption: current.formattedBody.map { FormattedBody(format: .html, body: $0) })
    }
    func loadMediaCaption(_ target: MessageActionTarget) async throws -> MediaCaptionSnapshot {
        let (timeline, _) = try actionTimeline(target)
        _ = try actionMedia(target)
        do {
            let event = try await timeline.getEventTimelineItemByEventId(eventId: target.message.eventID)
            _ = try actionTimeline(target)
            guard event.isRemote, event.isEditable, event.isOwn, event.sender == user?.id,
                event.sender == target.message.senderID,
                MatrixMapping.identifier(event.eventOrTransactionId) == target.message.eventID,
                case .msgLike(let value) = event.content, case .message(let content) = value.kind
            else { throw MediaCaptionError.unsupported }
            if case .thread(let rootID) = target.surface {
                guard target.message.eventID == rootID || value.threadRoot == rootID else { throw CancellationError() }
            }
            if let state = event.editSendState { if case .sent = state {} else { throw MediaCaptionError.unconfirmed } }
            guard event.redactionSendState == nil else { throw MediaCaptionError.unconfirmed }
            let media = try MediaCaptionContent(content)
            let shown = try actionMedia(target)
            guard let mapped = MatrixMapping.message(event, roomID: target.message.roomID, ownUserID: user?.id),
                !mapped.isRedacted, mapped.attachment == shown.attachment, media.source.toJson() == shown.identity
            else { throw MediaCaptionError.sourceUpdating }
            return MediaCaptionSnapshot(
                target: target, message: mapped, media: media,
                revision: MediaCaptionRevision(
                    attachment: shown.attachment, source: shown.identity, kind: mapped.kind, caption: media.caption,
                    formattedCaption: media.formattedCaption))
        } catch {
            _ = try actionTimeline(target)
            throw error
        }
    }
    func saveMediaCaption(_ snapshot: MediaCaptionSnapshot, caption: String?) async throws -> MediaCaptionSavedResult {
        try assertActiveSession()
        try validateMessageAction(snapshot.target)
        guard captionSaves.insert(snapshot.id).inserted else { throw MediaCaptionError.busy }
        defer { captionSaves.remove(snapshot.id) }
        do {
            let current = try await loadMediaCaption(snapshot.target)
            guard current.revision == snapshot.revision else { throw MediaCaptionReviewChanged(snapshot: current) }
            guard caption != current.caption else {
                return MediaCaptionSavedResult(snapshotID: snapshot.id, queued: false)
            }
            let (timeline, _) = try actionTimeline(snapshot.target)
            _ = try actionMedia(snapshot.target)
            let payload = try current.media.payload(caption: caption)
            try await timeline.edit(
                eventOrTransactionId: .eventId(eventId: snapshot.message.eventID),
                newContent: .roomMessage(content: payload)
            )
            // The edit has entered the SDK queue. A later scope change must not
            // turn acceptance into an error that invites a duplicate edit.
            return MediaCaptionSavedResult(snapshotID: snapshot.id, queued: true)
        } catch {
            try validateMessageAction(snapshot.target)
            throw error
        }
    }
    #if DEBUG
    func projectMediaCaptionForChecks(_ items: [TimelineItem], roomID: String, inThread: Bool) {
        if inThread {
            threadMessages = project(items, roomID: roomID, inThread: true)
        } else {
            messages = project(items, roomID: roomID)
        }
    }
    #endif

    func forwardMessageSourceRevision(_ target: MessageActionTarget) -> ForwardMessageSourceRevision? {
        guard isCurrentMessageAction(target), let current = currentActionMessage(target) else { return nil }
        return ForwardMessageSourceRevision(
            kind: current.kind, body: current.body, formattedBody: current.formattedBody,
            redacted: current.isRedacted, sendState: current.sendState,
            media: target.inConversation
                ? mainForwardMedia[current.eventID] : threadForwardMedia[current.eventID])
    }
    func loadForwardMessage(_ target: MessageActionTarget) async throws -> ForwardMessageReview {
        let (source, mapped) = try actionTimeline(target)
        if mapped.isMedia { _ = try actionMedia(target) }
        do {
            let event = try await source.getEventTimelineItemByEventId(eventId: target.message.eventID)
            _ = try actionTimeline(target)
            guard event.isRemote, MatrixMapping.identifier(event.eventOrTransactionId) == target.message.eventID,
                event.sender == target.message.senderID,
                case .msgLike(let value) = event.content, case .message(let content) = value.kind
            else { throw ForwardMessageError.unsupported }
            if case .thread(let rootID) = target.surface {
                guard target.message.eventID == rootID || value.threadRoot == rootID else { throw CancellationError() }
            }
            if let state = event.editSendState {
                if case .sent = state {} else { throw ForwardMessageError.unconfirmed }
            }
            if event.redactionSendState != nil { throw ForwardMessageError.unconfirmed }
            let copied = try ForwardMessageContent(content)
            guard let message = MatrixMapping.message(event, roomID: target.message.roomID, ownUserID: user?.id),
                ForwardMessageContent.supports(message)
            else { throw ForwardMessageError.unsupported }
            if let mediaRevision = copied.mediaRevision {
                let shown = try actionMedia(target)
                guard message.attachment == shown.attachment,
                    try MediaCaptionContent(content).source.toJson() == shown.identity,
                    mediaRevision
                        == (target.inConversation
                            ? mainForwardMedia[message.eventID] : threadForwardMedia[message.eventID])
                else { throw ForwardMessageError.sourceUpdating }
            }
            return ForwardMessageReview(target: target, message: message, value: copied, content: content)
        } catch {
            _ = try actionTimeline(target)
            throw error
        }
    }
    func forwardMessage(
        _ review: ForwardMessageReview, to roomID: String, note: String = ""
    ) async throws -> ForwardMessageQueuedResult {
        try assertActiveSession()
        try validateMessageAction(review.target)
        guard forwardingReviews.insert(review.id).inserted else { throw ForwardMessageError.busy }
        defer { forwardingReviews.remove(review.id) }
        do {
            let initial = try await loadForwardMessage(review.target)
            guard initial.value == review.value else { throw ForwardMessageReviewChanged(review: initial) }
            let client = try requireClient()
            guard rooms.contains(where: { $0.id == roomID && $0.membership == "join" && !$0.isSpace }),
                let destination = try client.getRoom(roomId: roomID), destination.membership() == .joined
            else { throw ForwardMessageError.unavailableDestination }
            @MainActor func validate() throws {
                try self.validateMessageAction(review.target)
                guard self.client === client, destination.membership() == .joined,
                    self.rooms.contains(where: { $0.id == roomID && $0.membership == "join" && !$0.isSpace })
                else { throw ForwardMessageError.unavailableDestination }
            }
            let configuration = TimelineConfiguration(
                focus: .live(hideThreadedEvents: true), filter: .all,
                internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false)
            let destinationTimeline = try await destination.timelineWithConfiguration(configuration: configuration)
            try validate()
            // An encrypted message must not reach the server in plaintext, attachment keys included.
            if try await destination.latestEncryptionState() != .encrypted {
                try validate()
                let source = try requireRoom(review.target.message.roomID)
                guard try await source.latestEncryptionState() == .notEncrypted else {
                    throw ForwardMessageError.unencryptedDestination
                }
            }
            try validate()
            let powers = try await destination.getPowerLevels()
            try validate()
            guard powers.canOwnUserSendMessage(message: .roomMessage) else { throw ForwardMessageError.forbidden }
            // Re-read the original pane after destination setup. The reviewed
            // text, formatting and media must still be the exact SDK payload sent.
            let current = try await loadForwardMessage(review.target)
            guard current.value == review.value else { throw ForwardMessageReviewChanged(review: current) }
            try validate()
            let content = try current.payload()
            let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let noteContent =
                trimmedNote.isEmpty
                ? nil
                : try messageEventContentNew(
                    msgtype: .text(content: TextMessageContent(body: trimmedNote, formatted: nil)))
            // Send the validated forwarded payload immediately (no await gap where the source could be redacted),
            // then queue the optional follow-up note once the forward is safely accepted.
            _ = try await destinationTimeline.send(msg: content)
            // Queued: a failure reported after this point would invite a duplicate resend.
            if let noteContent {
                _ = try? await destinationTimeline.send(msg: noteContent)
            }
            return ForwardMessageQueuedResult(reviewID: review.id, destinationRoomID: roomID)
        } catch {
            try validateMessageAction(review.target)
            throw error
        }
    }

    func loadReplyPreview(for target: MessageActionTarget) async {
        guard let request = target.replyPreviewIdentity else { return }
        do {
            let (timeline, current) = try actionTimeline(target)
            guard current.replyToID == request.replyID, current.replyPreview?.state != .ready,
                replyPreviewLoads.insert(request).inserted
            else { return }
            defer { replyPreviewLoads.remove(request) }
            try await timeline.fetchDetailsForEvent(eventId: current.eventID)
            // The fetched details arrive through each timeline's own listener.
            let (_, latest) = try actionTimeline(target)
            guard latest.replyToID == request.replyID else { return }
        } catch {
            guard !Task.isCancelled, isCurrentMessageAction(target) else { return }
            updateReplyPreview(
                for: target,
                preview: ChatReplyPreview(
                    state: .failed, eventID: request.replyID,
                    body: "Original message unavailable"))
        }
    }

    private func updateReplyPreview(for target: MessageActionTarget, preview: ChatReplyPreview) {
        do { try validateMessageAction(target) } catch { return }
        guard let current = currentActionMessage(target), current.sendState == "sent", !current.isRedacted,
            current.replyToID == preview.eventID,
            current.replyToID == target.message.replyToID, current.replyPreview?.state != .ready
        else { return }
        if target.inConversation {
            guard
                let index = messages.firstIndex(where: { $0.eventID == current.eventID && $0.roomID == current.roomID })
            else {
                return
            }
            messages[index].replyPreview = preview
        } else {
            guard
                let index = threadMessages.firstIndex(where: {
                    $0.eventID == current.eventID && $0.roomID == current.roomID
                })
            else { return }
            threadMessages[index].replyPreview = preview
        }
    }

    func editMessage(
        _ target: MessageActionTarget, body: String, card: () async -> LinkCard? = { nil }
    ) async throws {
        try assertActiveSession()
        let (timeline, current) = try actionTimeline(target)
        guard current.supportsTextEditing, current.senderID == user?.id else {
            throw MatrixServiceError.request("This message can’t be edited.")
        }
        let message = ComposerFormat.message(draft: body)
        let mentioned = mentions(message)
        let content = try MatrixMapping.content(message, card: await card()).withMentions(mentions: mentioned)
        do {
            try await timeline.edit(
                eventOrTransactionId: .eventId(eventId: target.message.eventID),
                newContent: .roomMessage(content: content))
            try validateMessageAction(target)
        } catch {
            try validateMessageAction(target)
            throw error
        }
    }
    func deleteMessage(_ target: MessageActionTarget) async throws {
        try assertActiveSession()
        let (timeline, current) = try actionTimeline(target)
        guard current.senderID == user?.id else {
            throw MatrixServiceError.request("You can only delete your own messages.")
        }
        do {
            try await timeline.redactEvent(eventOrTransactionId: .eventId(eventId: target.message.eventID), reason: nil)
            try validateMessageAction(target)
        } catch {
            try validateMessageAction(target)
            throw error
        }
    }
    func toggleReaction(_ target: MessageActionTarget, key: String) async throws {
        try assertActiveSession()
        let (timeline, current) = try actionTimeline(target)
        do {
            _ = try await timeline.toggleReaction(itemId: .eventId(eventId: target.message.eventID), key: key)
            try validateMessageAction(target)
        } catch {
            try validateMessageAction(target)
            throw error
        }
        if !current.reactions.contains(where: { $0.key == key && $0.mine }) { useEmoji(key) }
    }

    func loadRecentEmoji() async {
        let generation = sessionGeneration
        guard let client, let recent = try? await client.getRecentEmojis(), sessionGeneration == generation else {
            return
        }
        recentEmoji = recent.map(\.emoji)
    }

    /// Shown at once; the account data follows, and losing that write only loses the order elsewhere.
    private func useEmoji(_ emoji: String) {
        recentEmoji = EmojiRecents.adding(emoji, to: recentEmoji)
        guard let client else { return }
        Task { try? await client.addRecentEmoji(emoji: emoji) }
    }

    func uploadFile(
        _ url: URL, threadRootID: String? = nil, roomID: String? = nil, captionDraft: String? = nil,
        replyToID: String? = nil
    ) async throws {
        try assertActiveSession()
        try assertDestination(roomID)
        let destination = roomID ?? selectedRoomID
        let token = selection
        let session = sessionGeneration
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let captionMentions: Mentions? = captionDraft.flatMap { draft in
            let parsed = ComposerFormat.message(draft: draft)
            return parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : mentions(parsed)
        }
        let parameters = try MatrixMapping.uploadParameters(
            url: url, captionDraft: captionDraft, replyToID: replyToID, threadRootID: threadRootID,
            mentions: captionMentions)
        let (kind, poster) = try await attachment(at: url)
        defer { if let poster { try? FileManager.default.removeItem(at: poster) } }
        try assertActiveSession()
        try assertDestination(roomID)
        let target: Timeline
        if let threadRootID {
            _ = try requireClient()
            // A thread closed while the file was prepared fails the send; the file never goes anywhere else.
            guard threadRootID == loadedThreadRootID, let threadTimeline else {
                throw MatrixServiceError.request("Reopen the thread to reply.")
            }
            target = threadTimeline
        } else {
            target = try requireTimeline()
        }
        try FileHandle(forReadingFrom: url).close()
        let handle = try target.sendAttachment(params: parameters, attachment: kind)
        do {
            try await handle.join()
        } catch {
            if Self.isPreEnqueueAttachmentError(error) { throw error }
            throw AttachmentDeliveryError(underlying: error, message: Self.safeError(error))
        }
        if let destination {
            sends[Conversation(roomID: destination, threadRootID: threadRootID), default: 0] += 1
            if session == sessionGeneration, let threadRootID {
                recordParticipatedThread(roomID: destination, rootID: threadRootID)
            }
        }
        await returnToLive(after: token, threadRootID: threadRootID)
    }

    /// What a file is sent as, and its poster or thumbnail if it needs one, which the SDK reads as the file is queued.
    /// Whoever sends the file removes that after.
    func attachment(at url: URL) async throws -> (kind: AttachmentKind, poster: URL?) {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let mime = MatrixMapping.resolvedUploadMIMEType(for: url, contentType: values.contentType)
        let fileBytes = values.fileSize.map(UInt64.init)
        if mime.hasPrefix("video/") {
            let (info, poster) = await prepareVideo(url, mime, fileBytes ?? 0)
            return (.video(videoInfo: info, thumbnailSource: poster.map { .file(filename: $0.path) }), poster)
        }
        if mime.hasPrefix("audio/") {
            let duration = await VideoUpload.audioDuration(url)
            return (.audio(audioInfo: AudioInfo(duration: duration, size: fileBytes, mimetype: mime)), nil)
        }
        if mime.hasPrefix("image/") {
            let shape = Self.displayedSize(url)
            let animated = mime == "image/gif" || MediaImageDecoder.isAnimatedImage(url)
            let needsThumb =
                (fileBytes ?? 0) > 1_048_576 || mime == "image/heic" || mime == "image/heif" || mime == "image/tiff"
            let thumb =
                needsThumb
                ? await Task.detached(priority: .userInitiated) { MediaImageDecoder.imageThumbnail(of: url) }.value
                : nil
            let blurhash = await Task.detached(priority: .userInitiated) { BlurHash.of(url) }.value
            let info = ImageInfo(
                height: shape?.height, width: shape?.width, mimetype: mime, size: fileBytes, thumbnailInfo: thumb?.info,
                thumbnailSource: nil, blurhash: blurhash, isAnimated: animated ? true : nil)
            return (
                .image(imageInfo: info, thumbnailSource: thumb.map { .file(filename: $0.url.path) }), thumb?.url
            )
        }
        return (
            .file(fileInfo: FileInfo(mimetype: mime, size: fileBytes, thumbnailInfo: nil, thumbnailSource: nil)), nil
        )
    }

    /// Distinguishes unambiguous local validation or file-read errors that failed before queueing from uncertain
    /// delivery/queue failures that might already have reached the server.
    private static func isPreEnqueueAttachmentError(_ error: Error) -> Bool {
        if let roomError = error as? RoomError {
            switch roomError {
            case .InvalidAttachmentData, .InvalidAttachmentMimeType, .InvalidMediaInfo, .TimelineUnavailable,
                .InvalidThumbnailData, .InvalidRepliedToEventId:
                return true
            case .FailedSendingAttachment:
                return false
            }
        }
        if let cocoa = error as? CocoaError {
            return cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile
                || cocoa.code == .fileReadNoPermission || cocoa.code == .fileReadUnknown
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
            nsError.code == Int(ENOENT) || nsError.code == Int(EACCES) || nsError.code == Int(EPERM)
        {
            return true
        }
        return false
    }

    /// An image's size upright, from its header alone: EXIF orientations 5 to 8 turn it a quarter, swapping the sides.
    private static func displayedSize(_ url: URL) -> (width: UInt64, height: UInt64)? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? UInt64,
            let height = properties[kCGImagePropertyPixelHeight] as? UInt64
        {
            let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return orientation >= 5 ? (height, width) : (width, height)
        }
        return MediaImageDecoder.svgDimensions(url)
    }

    /// The attachment as an open timeline shows it now, or nil once it was deleted, replaced or left the view.
    private func shownMedia(_ message: ChatMessage) -> (media: ShownMedia, inThread: Bool)? {
        guard !isPreview, message.roomID == selectedRoomID, !message.isRedacted else { return nil }
        if let main = mainMedia[message.eventID], main.attachment == message.attachment { return (main, false) }
        if let reply = threadMedia[message.eventID], reply.attachment == message.attachment { return (reply, true) }
        return nil
    }
    func attachmentSourceRevision(_ message: ChatMessage) -> Data? {
        if isPreview { return message.attachment.map { Data($0.url.utf8) } }
        return shownMedia(message).map { Data($0.media.identity.utf8) }
            ?? sharedFiles.item(for: message)?.mediaRevision
    }
    func prepareAttachmentPreview(_ message: ChatMessage) async throws -> AttachmentPreviewLease {
        if isPreview {
            guard let url = message.attachment.flatMap(PreviewMedia.file) else { throw MatrixServiceError.preview }
            return AttachmentPreviewLease(url: url, handle: nil) { true }
        }
        // A file opened from Files, whose conversation may be closed, comes through Files' own timeline.
        if shownMedia(message) == nil, let item = sharedFiles.item(for: message) {
            return try await sharedFiles.preparePreview(item)
        }
        let client = try requireClient()
        guard connectionStopTask == nil, let shown = shownMedia(message),
            let room = try client.getRoom(roomId: message.roomID), room.membership() == .joined
        else { throw CancellationError() }
        let session = sessionGeneration
        let timeline = selection
        let thread = shown.inThread ? threadSelection : nil
        let identity = shown.media.identity
        return try await mediaFiles.file(
            source: shown.media.source, identity: identity, attachment: shown.media.attachment, client: client
        ) { [weak self] in
            guard let self, self.client != nil, self.connectionStopTask == nil, self.sessionGeneration == session,
                self.selection == timeline, thread == nil || self.threadSelection == thread,
                room.membership() == .joined
            else { return false }
            return self.shownMedia(message)?.media.identity == identity
        }
    }

    func avatarThumbnail(_ source: String, side: UInt64 = 128) async throws -> Data {
        guard source.utf8.count <= 2048, source.rangeOfCharacter(from: .controlCharacters) == nil,
            let url = URLComponents(string: source), url.scheme == "mxc", let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.hasPrefix("/"), !url.path.dropFirst().isEmpty, !url.path.dropFirst().contains("/")
        else { throw MatrixServiceError.invalidHomeserver }
        let client = try requireClient()
        let token = sessionGeneration
        let data = try await client.getMediaThumbnail(
            mediaSource: MediaSource.fromUrl(url: source), width: side, height: side)
        guard token == sessionGeneration else { throw CancellationError() }
        guard data.count <= 2 * 1024 * 1024 else {
            throw MatrixServiceError.request("This avatar thumbnail is too large to display.")
        }
        return data
    }

    private func mentionedThreadKeys() -> Set<String> {
        Set(
            activity.items.compactMap { item in
                guard item.hasMention, let rootID = item.threadRootID else { return nil }
                return ActivityService.key(roomID: item.roomID, eventID: rootID)
            })
    }

    private func threadParticipationKeys() -> Set<String> {
        let mentioned = mentionedThreadKeys()
        return participatedThreadKeys.isEmpty ? mentioned : participatedThreadKeys.union(mentioned)
    }

    /// Remembers a channel thread the user replied in so it stays visible in Threads even if someone else replies next.
    /// shortcut: replies sent on another client that sends no thread receipt still wait on SDK `IncludeThreads.participated`.
    private func recordParticipatedThread(roomID: String, rootID: String) {
        guard UnreadNavigation.isRemoteEventID(rootID) else { return }
        let key = ActivityService.key(roomID: roomID, eventID: rootID)
        guard !participatedThreadKeys.contains(key) else { return }
        if participatedThreadKeys.count >= 2_000 { participatedThreadKeys.removeFirst() }
        participatedThreadKeys.insert(key)
        persistParticipatedThreads()
        threadFeed.updateNotifiedThreads(threadParticipationKeys())
        if roomID == selectedRoomID { refreshUnreadThreads() }
    }

    func openThreads(workspaceID: String?) async {
        do {
            let client = try requireClient()
            let token = sessionGeneration
            await threadFeed.open(
                client: client, rooms: rooms, workspaceID: workspaceID, ownUserID: user?.id,
                notifiedThreadKeys: threadParticipationKeys(),
                knownReceiptTimestamps: receiptEventTimestamps,
                onReceiptTimestamps: { [weak self] discovered in
                    guard let self, self.sessionGeneration == token else { return }
                    self.recordReceiptEventTimestamps(discovered)
                },
                subscriptions: { [weak self] ids in
                    guard let self, self.sessionGeneration == token else { throw CancellationError() }
                    try await self.roomSubscriptions.setFeedRooms(ids)
                })
        } catch { threadFeed.unavailable(Self.safeError(error)) }
    }

    /// Parks a settled, live thread timeline in `recentThreads` when switching away from its room so returning
    /// restores it synchronously without a blank frame or incremental re-pagination. Threads still loading or with
    /// a failed first page close cleanly instead so returning retries them normally.
    func parkThread() {
        guard let timeline = threadTimeline, let rootID = loadedThreadRootID, let roomID = selectedRoomID,
            let observer = threadSnapshot, let listener = threadHandle,
            readyThreadReadSelection == threadSelection, threadPageError == nil
        else {
            closeThread()
            return
        }
        let kept = KeptThread(
            roomID: roomID, rootID: rootID, token: threadSelection, timeline: timeline, observer: observer,
            listener: listener, revision: threadRevision, messages: threadMessages,
            hasMoreHistory: hasMoreThreadHistory, holdsRoot: threadHoldsRoot, media: threadMedia,
            forwardMedia: threadForwardMedia, sendFailures: threadSendFailures, projections: threadProjections,
            revealed: threadRevealedSelection == threadSelection, readReady: true
        )
        for closed in recentThreads.keep(kept, for: Self.threadKey(roomID: roomID, rootID: rootID)) {
            closed.listener.cancel()
        }
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        readyThreadReadSelection = nil
        lastThreadReceipt = nil
        wakeThreadDiffWaiters()
        threadOpening = nil
        threadPage = nil
        threadPageError = nil
        threadTimeline = nil
        threadSnapshot = nil
        threadHandle = nil
        loadedThreadRootID = nil
        threadRevision = 0
        threadHoldsRoot = false
        threadBlankPages = 0
        hasMoreThreadHistory = true
        stagedThreadSelection = nil
        threadProjections = [:]
        if !threadMedia.isEmpty { threadMedia = [:] }
        threadForwardMedia = [:]
        threadSendFailures = [:]
        if mainSendFailures != sendFailures { sendFailures = mainSendFailures }
        threadSelection = UUID()
    }

    /// Restores a parked thread timeline synchronously on the click frame, applying any replies that arrived while away.
    @discardableResult
    func showRecentThread(_ root: ChatMessage, openedWith: Int? = nil) -> Bool {
        guard connectionStopTask == nil, client != nil, !isPreview, selectedRoomID == root.roomID,
            let kept = recentThreads.take(Self.threadKey(roomID: root.roomID, rootID: root.eventID))
        else { return false }
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        wakeThreadDiffWaiters()
        threadHandle?.cancel()
        dropPreparedThread()
        threadTimeline = kept.timeline
        threadSnapshot = kept.observer
        threadHandle = kept.listener
        loadedThreadRootID = kept.rootID
        threadSelection = kept.token
        threadOpening = (kept.rootID, openedWith)
        threadHoldsRoot = kept.holdsRoot
        threadBlankPages = 0
        hasMoreThreadHistory = kept.hasMoreHistory
        stagedThreadSelection = nil
        var restored = kept.messages
        if !kept.holdsRoot {
            let freshRoot = conversationRoot() ?? Self.threadRootCopy(root, id: root.eventID)
            if restored.isEmpty { restored = [freshRoot] } else { restored[0] = freshRoot }
        } else if let currentRoot = conversationRoot(), restored.first != currentRoot {
            if restored.isEmpty { restored = [currentRoot] } else { restored[0] = currentRoot }
        }
        threadMessages = restored
        threadMedia = kept.media
        threadForwardMedia = kept.forwardMedia
        threadProjections = kept.projections
        threadSendFailures = kept.sendFailures
        for item in kept.projections.values {
            if let id = item.id, let key = item.eventOrTransactionId { eventIDs[id] = key }
            if let id = item.id, let media = item.media { mediaSources[id] = media }
            if let id = item.id, let thumb = item.thumbnail { thumbnailSources[id] = thumb }
        }
        let mergedFailures = mainSendFailures.merging(threadSendFailures) { _, thread in thread }
        if mergedFailures != sendFailures { sendFailures = mergedFailures }
        threadRevision = kept.revision
        threadRevealedSelection = kept.revealed ? kept.token : nil
        readyThreadReadSelection = kept.readReady ? kept.token : nil
        threadBuildFailedSelection = nil
        threadPageError = nil
        threadPage = nil
        lastThreadReceipt = nil
        let snapshot = kept.observer.snapshot
        if snapshot.revision > threadRevision {
            threadRevision = snapshot.revision
            showThread(snapshot.items, root: root)
        }
        return true
    }

    /// The thread pane closed: nothing counts its replies, and nothing started for it lands, until another opens.
    func closeThread() {
        if let roomID = selectedRoomID, let rootID = loadedThreadRootID ?? threadOpening?.rootID {
            recentThreads.take(Self.threadKey(roomID: roomID, rootID: rootID))?.listener.cancel()
        }
        guard threadOpening != nil || threadTimeline != nil || loadedThreadRootID != nil || threadPage != nil else {
            return
        }
        threadAnchorSearchTask?.cancel()
        threadAnchorSearchTask = nil
        threadBuildFailedSelection = nil
        threadRevealedSelection = nil
        threadAnchorSearchDoneSelection = nil
        searchingThreadTargetSelection = nil
        wakeThreadDiffWaiters()
        threadOpening = nil
        threadBlankPages = 0
        stagedThreadSelection = nil
        threadSelection = UUID()
    }

    func prepareThreads(workspaceID: String?) { threadFeed.prepare(workspaceID: workspaceID) }
    func checkMoreThreads() async { await threadFeed.checkMore() }
    func loadOlderThreads() async { await threadFeed.loadOlder() }
    func loadOlderThreads(roomID: String) async { await threadFeed.loadOlder(roomID: roomID) }
    func retryFailedThreads() async { await threadFeed.retryFailed() }
    func retryThreads(roomID: String) async { await threadFeed.retry(roomID: roomID) }
    func closeThreads() {
        threadFeed.close()
        let token = sessionGeneration
        Task { [weak self] in
            guard let self, self.sessionGeneration == token, self.client != nil, !self.threadFeed.isActive else {
                return
            }
            do { try await self.roomSubscriptions.setFeedRooms([]) } catch {
                if self.sessionGeneration == token { self.errorMessage = Self.safeError(error) }
            }
        }
    }

    private struct ThreadReadTarget: Sendable {
        let roomID: String
        let rootID: String
        let eventID: String
        let cutoff: Date
    }

    private struct MarkAllThreadsPlan {
        var targets: [ThreadReadTarget]
        var localOnlyActivityIDs: Set<String>
        var openRoomID: String?
        var localOnlyOpenRoots: [(rootID: String, cutoff: Date, eventID: String?)]
    }

    private func sendThreadedReadReceipt(
        _ target: ThreadReadTarget, deferBatchRefresh: Bool = false
    ) async throws -> Bool {
        guard !isPreview, connectionStopTask == nil, let ownUserID = user?.id,
            UnreadNavigation.isRemoteEventID(target.eventID), target.eventID != target.rootID
        else { return false }
        let session = sessionGeneration
        let itemMs = ActivityBadge.milliseconds(for: target.cutoff)
        let pendingKey = Self.pendingReceiptKey(roomID: target.roomID, threadRootID: target.rootID)
        var withdrawKeys = Set<String>()
        var cleared = false
        try await readDelivery.perform(roomID: target.roomID) { [weak self] in
            guard let self, self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                let activeClient = self.client, !Task.isCancelled
            else { throw CancellationError() }
            let room = try self.requireRoom(target.roomID)
            guard room.membership() == .joined else { throw CancellationError() }
            let check = await Self.shouldSendTargetedReceipt(
                client: activeClient, roomID: target.roomID, ownUserID: ownUserID, eventID: target.eventID,
                itemMs: itemMs, threadRootID: target.rootID, timelineOrder: [],
                knownTimestamps: self.receiptEventTimestamps)
            guard self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview, !Task.isCancelled
            else { throw CancellationError() }
            self.recordReceiptEventTimestamps(check.timestamps)
            var serverReceiptCovered = true
            if check.decision != .alreadyCovered {
                do {
                    try await room.sendSingleReceipt(
                        receiptType: .read, thread: .thread(threadRootEventId: target.rootID), eventId: target.eventID)
                } catch {
                    // Synapse rejects threaded receipts on redacted replies (`M_INVALID_PARAM`); if confirmed redacted,
                    // clear ONLY that exact redacted reply locally so earlier valid replies stay eligible for receipts.
                    if let fetched = try? await room.loadOrFetchEvent(eventId: target.eventID),
                        MatrixMapping.isRedacted(fetched)
                    {
                        serverReceiptCovered = false
                    } else {
                        throw error
                    }
                }
                guard self.sessionGeneration == session, !Task.isCancelled else { throw CancellationError() }
            }
            self.threadFeed.markThreadRead(
                roomID: target.roomID, rootID: target.rootID, eventID: target.eventID,
                acknowledgedAt: serverReceiptCovered ? target.cutoff : nil,
                deferPublish: deferBatchRefresh)
            let openedItems = self.markActivitySeen { item in
                guard item.roomID == target.roomID, item.threadRootID == target.rootID else { return false }
                let effectiveID = item.receiptEventID ?? item.eventID
                if let effectiveID {
                    if effectiveID == target.eventID { return true }
                    return serverReceiptCovered && item.timestamp < target.cutoff
                }
                return serverReceiptCovered && item.timestamp <= target.cutoff
            }
            withdrawKeys.insert(ActivityService.key(roomID: target.roomID, eventID: target.eventID))
            for item in openedItems {
                withdrawKeys.insert(item.id)
                if let eventID = item.eventID {
                    withdrawKeys.insert(ActivityService.key(roomID: item.roomID, eventID: eventID))
                }
                if let receiptID = item.receiptEventID {
                    withdrawKeys.insert(ActivityService.key(roomID: item.roomID, eventID: receiptID))
                }
            }
            if let pending = self.pendingActivityReceipts[pendingKey],
                pending.eventID == target.eventID || (serverReceiptCovered && pending.timestamp < target.cutoff)
            {
                self.pendingActivityReceipts.removeValue(forKey: pendingKey)
            }
            self.markLocalThreadRootsRead(
                roomID: target.roomID, roots: [(target.rootID, target.cutoff, target.eventID)], clearVisibleRoots: true)
            cleared = true
            if !deferBatchRefresh { self.requestRefresh() }
        }
        guard cleared else { return false }
        if !withdrawKeys.isEmpty { await notifications?.withdraw(withdrawKeys) }
        return true
    }

    /// Marks one thread card read using a strictly thread-scoped receipt without touching main-channel unread state.
    func markThreadFeedItemRead(_ item: ThreadFeedItem) async {
        guard !isPreview, let latest = item.latest, UnreadNavigation.isRemoteEventID(latest.eventID),
            latest.eventID != item.root.eventID
        else { return }
        let target = ThreadReadTarget(
            roomID: item.roomID, rootID: item.root.eventID, eventID: latest.eventID, cutoff: item.lastActivityAt)
        do {
            _ = try await sendThreadedReadReceipt(target)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = Self.safeError(error)
        }
    }

    /// Marks a single Activity thread item read, sending a threaded receipt for participated threads without enrolling
    /// unjoined "All messages" channel threads on the server.
    func markActivityThreadItemRead(_ item: ActivityItem) async {
        guard !isPreview, item.kind != .invite else { return }
        guard let rootID = item.threadRootID else {
            activity.markSeen { $0.id == item.id }
            return
        }
        let key = ActivityService.key(roomID: item.roomID, eventID: rootID)
        let isDirect = rooms.first(where: { $0.id == item.roomID })?.isDirect ?? false
        let participated =
            isDirect || threadParticipationKeys().contains(key)
            || threadFeed.isKnownParticipated(roomID: item.roomID, rootID: rootID)
            || (selectedRoomID == item.roomID && unreadThreadRootIDs.contains(rootID))
        let eventID = item.receiptEventID ?? item.eventID
        guard participated, let eventID, UnreadNavigation.isRemoteEventID(eventID), eventID != rootID else {
            activity.markSeen { $0.id == item.id }
            return
        }
        let target = ThreadReadTarget(roomID: item.roomID, rootID: rootID, eventID: eventID, cutoff: item.timestamp)
        do {
            _ = try await sendThreadedReadReceipt(target)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = Self.safeError(error)
        }
    }

    /// Captures the exact unread thread targets visible at click/keypress time so queued bulk reads never swallow
    /// replies that arrive later.
    private func snapshotMarkAllThreadsPlan(
        inWorkspace workspaceID: String?, excludingRooms: Set<String>
    ) -> MarkAllThreadsPlan {
        let inScopeRooms = rooms.filter {
            ThreadFeedMapping.isInScope($0, workspaceID: workspaceID) && !excludingRooms.contains($0.id)
        }
        let inScopeRoomIDs = Set(inScopeRooms.map(\.id))
        guard !inScopeRoomIDs.isEmpty else {
            return MarkAllThreadsPlan(targets: [], localOnlyActivityIDs: [], openRoomID: nil, localOnlyOpenRoots: [])
        }
        let directByRoom = Dictionary(uniqueKeysWithValues: inScopeRooms.map { ($0.id, $0.isDirect) })
        let knownParticipated = threadParticipationKeys()

        var targetsByThread: [String: ThreadReadTarget] = [:]
        func mergeTarget(_ candidate: ThreadReadTarget) {
            let key = ActivityService.key(roomID: candidate.roomID, eventID: candidate.rootID)
            if targetsByThread[key].map({ candidate.cutoff > $0.cutoff }) ?? true {
                targetsByThread[key] = candidate
            }
        }

        for item in threadFeed.unreadItems(inWorkspace: workspaceID, rooms: rooms)
        where inScopeRoomIDs.contains(item.roomID) {
            guard let latest = item.latest, UnreadNavigation.isRemoteEventID(latest.eventID),
                latest.eventID != item.root.eventID
            else { continue }
            mergeTarget(
                ThreadReadTarget(
                    roomID: item.roomID, rootID: item.root.eventID, eventID: latest.eventID,
                    cutoff: item.lastActivityAt))
        }

        var localOnlyOpenRoots: [(rootID: String, cutoff: Date, eventID: String?)] = []
        let activeOpenRoomID = selectedRoomID.flatMap { inScopeRoomIDs.contains($0) ? $0 : nil }
        if let openRoomID = activeOpenRoomID, !unreadThreadRootIDs.isEmpty {
            for rootID in unreadThreadRootIDs {
                guard let reply = messages.first(where: { $0.eventID == rootID })?.lastReply else { continue }
                if let eventID = reply.eventID, UnreadNavigation.isRemoteEventID(eventID), eventID != rootID {
                    mergeTarget(
                        ThreadReadTarget(roomID: openRoomID, rootID: rootID, eventID: eventID, cutoff: reply.timestamp))
                } else {
                    localOnlyOpenRoots.append((rootID, reply.timestamp, nil))
                }
            }
        }

        var localOnlyActivityIDs = Set<String>()
        for item in activity.items
        where item.kind != .invite && !item.opened && inScopeRoomIDs.contains(item.roomID) {
            guard let rootID = item.threadRootID else { continue }
            let threadKey = ActivityService.key(roomID: item.roomID, eventID: rootID)
            let participated =
                targetsByThread[threadKey] != nil || (directByRoom[item.roomID] ?? false)
                || knownParticipated.contains(threadKey)
                || threadFeed.isKnownParticipated(roomID: item.roomID, rootID: rootID)
                || (selectedRoomID == item.roomID && unreadThreadRootIDs.contains(rootID))
            let eventID = item.receiptEventID ?? item.eventID
            if participated, let eventID, UnreadNavigation.isRemoteEventID(eventID), eventID != rootID {
                mergeTarget(
                    ThreadReadTarget(roomID: item.roomID, rootID: rootID, eventID: eventID, cutoff: item.timestamp))
            } else {
                // Ordinary "All messages" channel thread notifications stay local-only so we never enroll unjoined
                // threads with a server thread receipt.
                localOnlyActivityIDs.insert(item.id)
            }
        }

        return MarkAllThreadsPlan(
            targets: Array(targetsByThread.values), localOnlyActivityIDs: localOnlyActivityIDs,
            openRoomID: activeOpenRoomID, localOnlyOpenRoots: localOnlyOpenRoots)
    }

    /// Marks every unread thread in `workspaceID` (feed, unopened thread Activity, and open-room unread thread bars)
    /// read via threaded read receipts, leaving main-channel unread state untouched. Overlapping requests snapshot their
    /// targets immediately and queue cleanly so a global `⇧Esc` during a workspace pass is never dropped or broadened.
    func markAllThreadsRead(inWorkspace workspaceID: String?, excludingRooms: Set<String> = []) async {
        guard !isPreview, connectionStopTask == nil, client != nil else { return }
        let plan = snapshotMarkAllThreadsPlan(inWorkspace: workspaceID, excludingRooms: excludingRooms)
        if isMarkingAllThreadsRead {
            queuedMarkAllThreadsPlans.append(plan)
            return
        }
        let session = sessionGeneration
        isMarkingAllThreadsRead = true
        defer {
            if sessionGeneration == session {
                isMarkingAllThreadsRead = false
                queuedMarkAllThreadsPlans = []
            }
        }
        var nextPlan: MarkAllThreadsPlan? = plan
        while let current = nextPlan, sessionGeneration == session, connectionStopTask == nil, client != nil {
            await executeMarkAllThreadsPlan(current, session: session)
            guard sessionGeneration == session, !queuedMarkAllThreadsPlans.isEmpty else {
                nextPlan = nil
                break
            }
            nextPlan = queuedMarkAllThreadsPlans.removeFirst()
        }
    }

    private func executeMarkAllThreadsPlan(_ plan: MarkAllThreadsPlan, session: UUID) async {
        if !plan.localOnlyActivityIDs.isEmpty { activity.markSeen { plan.localOnlyActivityIDs.contains($0.id) } }
        if let openRoomID = plan.openRoomID, !plan.localOnlyOpenRoots.isEmpty {
            markLocalThreadRootsRead(roomID: openRoomID, roots: plan.localOnlyOpenRoots, clearVisibleRoots: true)
        }

        let byRoom = Dictionary(grouping: plan.targets, by: \.roomID)
        let roomGroups = Array(byRoom.values)
        guard !roomGroups.isEmpty else { return }

        var firstError: Error?
        var touchedRooms = Set<String>()
        await withTaskGroup(of: (String?, Error?).self) { group in
            var cursor = 0
            func addNext() {
                guard cursor < roomGroups.count, !Task.isCancelled else { return }
                let roomTargets = roomGroups[cursor]
                cursor += 1
                group.addTask { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == session else { return (nil, CancellationError()) }
                    var roomError: Error?
                    var clearedAny = false
                    for target in roomTargets {
                        guard self.sessionGeneration == session, !Task.isCancelled else {
                            return (clearedAny ? target.roomID : nil, CancellationError())
                        }
                        do {
                            if try await self.sendThreadedReadReceipt(target, deferBatchRefresh: true) {
                                clearedAny = true
                            }
                        } catch is CancellationError {
                            return (clearedAny ? target.roomID : nil, CancellationError())
                        } catch {
                            if roomError == nil { roomError = error }
                        }
                    }
                    return (clearedAny ? roomTargets.first?.roomID : nil, roomError)
                }
            }
            for _ in 0..<min(6, roomGroups.count) { addNext() }
            for await (roomID, result) in group {
                if let roomID { touchedRooms.insert(roomID) }
                if let result, !(result is CancellationError), firstError == nil { firstError = result }
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
        }
        guard sessionGeneration == session else { return }
        if !touchedRooms.isEmpty {
            threadFeed.finishBulkThreadReads(roomIDs: touchedRooms)
            requestRefresh()
        }
        if let firstError { errorMessage = Self.safeError(firstError) }
    }

    func thumbnailData(_ message: ChatMessage, width: UInt64 = 840, height: UInt64 = 520) async throws -> Data {
        if isPreview {
            guard let data = message.attachment.flatMap(PreviewMedia.thumbnail) else {
                throw MatrixServiceError.preview
            }
            return data
        }
        if mediaSources[message.eventID] == nil, let item = sharedFiles.item(for: message) {
            return try await sharedFiles.thumbnailData(item)
        }
        let client = try requireClient()
        guard let original = mediaSources[message.eventID] else { throw MatrixServiceError.noRoom }
        // A video's own file is no picture, so it has a poster only when the sender attached one.
        guard message.kind != "m.video" || thumbnailSources[message.eventID] != nil else {
            throw MatrixServiceError.request("This video has no poster.")
        }
        // The send queue keeps what you send in the media store as whole files; the server has no thumbnail yet.
        if message.sendState != "sent" {
            return try await client.getMediaContent(
                mediaSource: thumbnailSources[message.eventID]?.source ?? original)
        }
        let limit = MatrixMapping.maximumAutomaticPreviewBytes
        let source: MediaSource
        if let thumbnail = thumbnailSources[message.eventID], thumbnail.source.url() != original.url() {
            guard MatrixMapping.permitsAutomaticOriginalPreview(size: thumbnail.size) else {
                throw MatrixServiceError.request(
                    "A small thumbnail is unavailable. Download the attachment to view it.")
            }
            source = thumbnail.source
        } else {
            // Encrypted media is fully downloaded by the SDK even through its thumbnail API. Unknown original sizes are
            // unsafe to preview automatically.
            guard MatrixMapping.permitsAutomaticOriginalPreview(size: message.attachment?.size) else {
                throw MatrixServiceError.request(
                    "A small thumbnail is unavailable. Download the attachment to view the original.")
            }
            source = original
        }
        let data: Data
        do {
            data = try await client.getMediaThumbnail(
                mediaSource: source, width: min(max(width, 1), 2048), height: min(max(height, 1), 2048))
        } catch {
            // Unencrypted homeservers often refuse to thumbnail SVG; fall back to the size-checked original.
            guard let attachment = message.attachment, source.url() == original.url(),
                MediaImageDecoder.isSVGAttachment(name: attachment.name, mimeType: attachment.mimeType)
            else { throw error }
            data = try await client.getMediaContent(mediaSource: source)
        }
        guard data.count <= Int(limit) else {
            throw MatrixServiceError.request(
                "This thumbnail is too large to preview. Download the attachment to view it.")
        }
        return data
    }

    func markVisibleThreadRead(
        _ target: ThreadReadReceiptTarget, retries: [Duration] = receiptRetries,
        isVisible: @escaping @MainActor () -> Bool
    ) async throws {
        guard isVisible() else { throw CancellationError() }
        let original = try validatedThreadReadTimeline(target)
        var marked = false
        do {
            try await retryingReceipt(retries) {
                try await readDelivery.perform(roomID: target.identity.roomID) { [weak self] in
                    guard let self else { throw CancellationError() }
                    guard isVisible() else { throw CancellationError() }
                    _ = try self.validatedThreadReadTimeline(target)
                    guard self.lastThreadReceipt != target else { return }
                    // The thread timeline adds the thread ID to the receipt, on its latest event as a channel's is.
                    try await original.markAsRead(receiptType: .read)
                    guard isVisible() else { throw CancellationError() }
                    _ = try self.validatedThreadReadTimeline(target)
                    self.lastThreadReceipt = target
                    marked = true
                    let acknowledgedAt = self.threadMessages.last(where: { $0.eventID == target.eventID })?.timestamp
                    let loadedEvents = Set(self.threadMessages.map(\.eventID))
                    self.markActivitySeen { item in
                        guard item.roomID == target.identity.roomID, item.threadRootID == target.identity.rootID else {
                            return false
                        }
                        if let eventID = item.eventID, loadedEvents.contains(eventID) { return true }
                        return acknowledgedAt.map { item.timestamp <= $0 } ?? false
                    }
                    let cutoff = acknowledgedAt ?? Date()
                    self.threadFeed.markThreadRead(
                        roomID: target.identity.roomID, rootID: target.identity.rootID, eventID: target.eventID,
                        acknowledgedAt: cutoff)
                    self.pendingActivityReceipts.removeValue(
                        forKey: Self.pendingReceiptKey(
                            roomID: target.identity.roomID, threadRootID: target.identity.rootID))
                    self.markLocalThreadRootsRead(
                        roomID: target.identity.roomID,
                        roots: [(target.identity.rootID, cutoff, target.eventID)], clearVisibleRoots: true)
                    self.requestRefresh()
                }
            }
        } catch {
            if marked, let notifications {
                Task {
                    await notifications.withdrawThread(
                        roomID: target.identity.roomID, rootID: target.identity.rootID)
                }
            }
            throw error
        }
        guard marked else { return }
        await notifications?.withdrawThread(roomID: target.identity.roomID, rootID: target.identity.rootID)
    }

    private nonisolated static func pendingReceiptKey(roomID: String, threadRootID: String?) -> String {
        "\(roomID)\0\(threadRootID ?? "")"
    }

    private func recordReceiptEventTimestamps(_ discovered: [String: UInt64]) {
        guard !discovered.isEmpty else { return }
        if receiptEventTimestamps.count + discovered.count > 4_000 {
            receiptEventTimestamps.removeAll(keepingCapacity: true)
        }
        for (cacheKey, ts) in discovered { receiptEventTimestamps[cacheKey] = ts }
    }

    /// Updates local thread read cutoffs and clears covered dots immediately, cancelling any stale in-flight scan so
    /// it cannot restore a just-read dot.
    private func markLocalThreadRootsRead(
        roomID: String, roots: [(rootID: String, cutoff: Date, eventID: String?)], clearVisibleRoots: Bool
    ) {
        guard !roots.isEmpty else { return }
        if locallyReadThreadRoots.count + roots.count > 4_000 {
            let newest = locallyReadThreadRoots.sorted { $0.value.cutoff > $1.value.cutoff }.prefix(2_000)
            locallyReadThreadRoots = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        var clearedInOpenRoom = false
        for entry in roots {
            let rootKey = ActivityService.key(roomID: roomID, eventID: entry.rootID)
            let existing = locallyReadThreadRoots[rootKey]
            if existing == nil || entry.cutoff > existing!.cutoff
                || (entry.cutoff == existing!.cutoff && entry.eventID != nil)
            {
                locallyReadThreadRoots[rootKey] = LocalThreadReadCutoff(cutoff: entry.cutoff, eventID: entry.eventID)
            }
            if clearVisibleRoots, selectedRoomID == roomID {
                let currentReply = messages.first { $0.eventID == entry.rootID }?.lastReply
                let covered =
                    currentReply == nil
                    || (entry.eventID != nil && currentReply?.eventID == entry.eventID)
                    || (currentReply.map { entry.cutoff > $0.timestamp } ?? false)
                    || (currentReply?.eventID == nil && (currentReply.map { entry.cutoff >= $0.timestamp } ?? false))
                if covered {
                    unreadThreadRootIDs.remove(entry.rootID)
                    clearedInOpenRoom = true
                }
            }
        }
        if selectedRoomID == roomID, clearVisibleRoots || clearedInOpenRoom {
            unreadThreadsTask?.cancel()
            unreadThreadsTask = nil
            lastUnreadThreadsKey = nil
            activeUnreadThreadsFingerprint = nil
            pendingUnreadThreadsForce = false
            refreshUnreadThreads()
        }
    }

    private func isDisplayedMessageEncrypted(
        eventID: String?, threadRootID: String?, fallbackBody: String? = nil
    ) -> Bool {
        let list = threadRootID == nil ? messages : threadMessages
        if let eventID, let shown = list.last(where: { $0.eventID == eventID }) {
            return shown.kind == "m.room.encrypted"
        }
        return fallbackBody == ActivityService.encryptedPlaceholder
    }

    /// Sends a targeted server read receipt for Activity messages the reader just saw on screen (even on a focused
    /// timeline, mid-scroll above the bottom, or before the 350 ms settle delay), never moving an existing receipt
    /// backwards, never sending on an undecrypted placeholder, and never sending a threaded receipt on the root itself.
    @discardableResult func acknowledgeSeenActivity(
        _ items: [ActivityItem], retries: [Duration] = receiptRetries,
        canSend: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never> {
        guard !isPreview, connectionStopTask == nil, client != nil, let ownUserID = user?.id,
            let roomID = selectedRoomID, !locallyMarkedUnreadRooms.contains(roomID), canSend()
        else { return Task {} }
        let room = rooms.first { $0.id == roomID }
        let isJoined = room?.membership == "join"
        let roomUnread = isJoined && (room?.hasUnread == true || (room?.mentions ?? 0) > 0)
        var mainOrder: [String: Int] = [:]
        for (idx, msg) in messages.enumerated() { mainOrder[msg.eventID] = idx }
        var threadOrder: [String: Int] = [:]
        for (idx, msg) in threadMessages.enumerated() { threadOrder[msg.eventID] = idx }
        func isLater(_ candidate: ActivityItem, than current: ActivityItem, order: [String: Int]) -> Bool {
            if let a = candidate.eventID.flatMap({ order[$0] }), let b = current.eventID.flatMap({ order[$0] }) {
                return a > b
            }
            return candidate.timestamp > current.timestamp
        }
        var newestMain: ActivityItem?
        var newestByThread: [String: ActivityItem] = [:]
        for item in items where item.kind == .message && item.roomID == roomID {
            // Do not send a targeted receipt on an edit event (`receiptEventID != nil`): its event sits after
            // intervening newer messages, which would be marked read when viewing the older edited message mid-scroll.
            guard item.receiptEventID == nil,
                let eventID = item.eventID, UnreadNavigation.isRemoteEventID(eventID),
                !isDisplayedMessageEncrypted(
                    eventID: eventID, threadRootID: item.threadRootID, fallbackBody: item.body)
            else { continue }
            if let rootID = item.threadRootID {
                guard eventID != rootID, loadedThreadRootID == rootID, threadTimeline != nil else { continue }
                if newestByThread[rootID].map({ isLater(item, than: $0, order: threadOrder) }) ?? true {
                    newestByThread[rootID] = item
                }
            } else if isJoined, roomUnread || item.hasMention, timeline != nil {
                if newestMain.map({ isLater(item, than: $0, order: mainOrder) }) ?? true { newestMain = item }
            }
        }
        struct Target {
            let timeline: Timeline
            let eventID: String
            let fallbackBody: String
            let timestamp: Date
            let threadRootID: String?
        }
        var targets: [Target] = []
        if let main = newestMain, let eventID = main.eventID, let timeline {
            targets.append(
                Target(
                    timeline: timeline, eventID: eventID, fallbackBody: main.body, timestamp: main.timestamp,
                    threadRootID: nil))
        }
        if let threadTimeline {
            for (rootID, item) in newestByThread {
                guard let eventID = item.eventID else { continue }
                targets.append(
                    Target(
                        timeline: threadTimeline, eventID: eventID, fallbackBody: item.body, timestamp: item.timestamp,
                        threadRootID: rootID))
            }
        }
        guard !targets.isEmpty else { return Task {} }
        let session = sessionGeneration
        return Task { @MainActor [weak self] in
            guard let self else { return }
            for target in targets {
                guard self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                    !self.locallyMarkedUnreadRooms.contains(roomID), canSend(), !Task.isCancelled
                else { return }
                let itemMs = ActivityBadge.milliseconds(for: target.timestamp)
                let pendingKey = Self.pendingReceiptKey(roomID: roomID, threadRootID: target.threadRootID)
                @MainActor func rememberPending() {
                    guard self.sessionGeneration == session, !self.locallyMarkedUnreadRooms.contains(roomID),
                        canSend()
                    else { return }
                    let pending = PendingActivityReceipt(
                        roomID: roomID, eventID: target.eventID, itemMs: itemMs,
                        timestamp: target.timestamp, threadRootID: target.threadRootID)
                    if self.pendingActivityReceipts[pendingKey].map({ pending.itemMs >= $0.itemMs }) ?? true {
                        self.pendingActivityReceipts[pendingKey] = pending
                    }
                }
                do {
                    try await self.retryingReceipt(retries) {
                        try await self.readDelivery.perform(roomID: roomID) { [weak self] in
                            guard let self, self.sessionGeneration == session, self.connectionStopTask == nil,
                                !self.isPreview, !self.locallyMarkedUnreadRooms.contains(roomID), canSend(),
                                !self.isDisplayedMessageEncrypted(
                                    eventID: target.eventID, threadRootID: target.threadRootID,
                                    fallbackBody: target.fallbackBody),
                                let activeClient = self.client,
                                try self.requireRoom(roomID).membership() == .joined
                            else { throw CancellationError() }
                            let currentOrder: [String] =
                                if self.selectedRoomID == roomID {
                                    target.threadRootID == nil
                                        ? self.messages.map(\.eventID)
                                        : (self.loadedThreadRootID == target.threadRootID
                                            ? self.threadMessages.map(\.eventID) : [])
                                } else {
                                    []
                                }
                            let check = await Self.shouldSendTargetedReceipt(
                                client: activeClient, roomID: roomID, ownUserID: ownUserID,
                                eventID: target.eventID, itemMs: itemMs, threadRootID: target.threadRootID,
                                timelineOrder: currentOrder, knownTimestamps: self.receiptEventTimestamps)
                            guard self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                                !self.locallyMarkedUnreadRooms.contains(roomID), canSend(), !Task.isCancelled
                            else { throw CancellationError() }
                            self.recordReceiptEventTimestamps(check.timestamps)
                            switch check.decision {
                            case .alreadyCovered:
                                break
                            case .unknownOrder:
                                // Receipt timestamp lookup failed (e.g. offline): keep pending for reconnect rather than
                                // rewinding a receipt or discarding the acknowledgement.
                                rememberPending()
                                return
                            case .send:
                                try await target.timeline.sendReadReceipt(receiptType: .read, eventId: target.eventID)
                            }
                            guard self.sessionGeneration == session, !Task.isCancelled else {
                                throw CancellationError()
                            }
                            self.pendingActivityReceipts.removeValue(forKey: pendingKey)
                            if let rootID = target.threadRootID {
                                let latestThreadEvent =
                                    self.threadMessages.last(where: { $0.eventID.hasPrefix("$") })?.eventID
                                if latestThreadEvent == target.eventID {
                                    self.threadFeed.markThreadRead(
                                        roomID: roomID, rootID: rootID, eventID: target.eventID,
                                        acknowledgedAt: target.timestamp)
                                }
                                self.markLocalThreadRootsRead(
                                    roomID: roomID,
                                    roots: [(rootID, target.timestamp, target.eventID)],
                                    clearVisibleRoots: true)
                            }
                            self.requestRefresh()
                        }
                    }
                } catch is CancellationError {
                    continue
                } catch {
                    rememberPending()
                }
            }
        }
    }

    /// Retries targeted Activity receipts that timed out while offline once the connection returns.
    private func flushPendingActivityReceipts() {
        guard !pendingActivityReceipts.isEmpty, !isPreview, connectionStopTask == nil, client != nil,
            let ownUserID = user?.id
        else { return }
        let pending = Array(pendingActivityReceipts.values)
        let session = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            for entry in pending {
                guard self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                    !self.locallyMarkedUnreadRooms.contains(entry.roomID), !Task.isCancelled
                else { continue }
                let pendingKey = Self.pendingReceiptKey(roomID: entry.roomID, threadRootID: entry.threadRootID)
                try? await self.readDelivery.perform(roomID: entry.roomID) { [weak self] in
                    guard let self, self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                        !self.locallyMarkedUnreadRooms.contains(entry.roomID), let activeClient = self.client
                    else { throw CancellationError() }
                    let room = try self.requireRoom(entry.roomID)
                    guard room.membership() == .joined else { throw CancellationError() }
                    let check = await Self.shouldSendTargetedReceipt(
                        client: activeClient, roomID: entry.roomID, ownUserID: ownUserID, eventID: entry.eventID,
                        itemMs: entry.itemMs, threadRootID: entry.threadRootID, timelineOrder: [],
                        knownTimestamps: self.receiptEventTimestamps)
                    guard self.sessionGeneration == session, self.connectionStopTask == nil, !self.isPreview,
                        !self.locallyMarkedUnreadRooms.contains(entry.roomID), !Task.isCancelled
                    else { throw CancellationError() }
                    self.recordReceiptEventTimestamps(check.timestamps)
                    switch check.decision {
                    case .alreadyCovered:
                        break
                    case .unknownOrder:
                        return
                    case .send:
                        let thread: ReceiptThread = entry.threadRootID.map { .thread(threadRootEventId: $0) } ?? .main
                        try await room.sendSingleReceipt(receiptType: .read, thread: thread, eventId: entry.eventID)
                    }
                    guard self.sessionGeneration == session, !Task.isCancelled else { throw CancellationError() }
                    self.pendingActivityReceipts.removeValue(forKey: pendingKey)
                    if let rootID = entry.threadRootID {
                        self.threadFeed.markThreadRead(
                            roomID: entry.roomID, rootID: rootID, eventID: entry.eventID,
                            acknowledgedAt: entry.timestamp)
                        self.markLocalThreadRootsRead(
                            roomID: entry.roomID, roots: [(rootID, entry.timestamp, entry.eventID)],
                            clearVisibleRoots: true)
                    }
                    self.requestRefresh()
                }
            }
        }
    }

    private struct ResolvedReceipt: Sendable {
        let eventID: String
        let timestamp: UInt64?
    }

    private enum TargetedReceiptDecision: Sendable {
        case send
        case alreadyCovered
        case unknownOrder
    }

    /// Loads public and private receipts for `thread`, resolving server origin timestamps only — never falling back to
    /// client send time (`receipt.receipt.timestamp`), which can exceed unread events that arrived earlier.
    private nonisolated static func loadResolvedReceipts(
        room: Room, roomID: String, thread: ReceiptThread, ownUserID: String,
        knownTimestamps: [String: UInt64], discovered: inout [String: UInt64], attempted: inout Set<String>
    ) async -> [ResolvedReceipt] {
        let pub = try? await room.loadUserReceipt(receiptType: .read, thread: thread, userId: ownUserID)
        let priv = try? await room.loadUserReceipt(receiptType: .readPrivate, thread: thread, userId: ownUserID)
        var result: [ResolvedReceipt] = []
        for receipt in [pub, priv].compactMap({ $0 }) {
            let cacheKey = "\(roomID)\0\(receipt.eventId)"
            let ts: UInt64?
            if let cached = discovered[cacheKey] ?? knownTimestamps[cacheKey] {
                ts = cached
            } else if attempted.insert(receipt.eventId).inserted,
                let eventTs = try? await room.loadOrFetchEvent(eventId: receipt.eventId).timestamp()
            {
                discovered[cacheKey] = eventTs
                ts = eventTs
            } else {
                ts = nil
            }
            result.append(ResolvedReceipt(eventID: receipt.eventId, timestamp: ts))
        }
        return result
    }

    private nonisolated static func shouldSendTargetedReceipt(
        client: Client, roomID: String, ownUserID: String, eventID: String, itemMs: UInt64, threadRootID: String?,
        timelineOrder: [String], knownTimestamps: [String: UInt64]
    ) async -> (decision: TargetedReceiptDecision, timestamps: [String: UInt64]) {
        guard let room = try? client.getRoom(roomId: roomID), room.membership() == .joined else {
            return (.alreadyCovered, [:])
        }
        var discovered: [String: UInt64] = [:]
        var attempted = Set<String>()
        var indexByEventID: [String: Int] = [:]
        indexByEventID.reserveCapacity(timelineOrder.count)
        for (idx, id) in timelineOrder.enumerated() { indexByEventID[id] = idx }
        let targetIndex = indexByEventID[eventID]
        let scopes: [ReceiptThread] =
            threadRootID.map { [.unthreaded, .thread(threadRootEventId: $0)] } ?? [.unthreaded, .main]
        var hadUnknownOrder = false
        for scope in scopes {
            let receipts = await loadResolvedReceipts(
                room: room, roomID: roomID, thread: scope, ownUserID: ownUserID,
                knownTimestamps: knownTimestamps, discovered: &discovered, attempted: &attempted)
            for receipt in receipts {
                if receipt.eventID == eventID { return (.alreadyCovered, discovered) }
                if let targetIndex, let receiptIndex = indexByEventID[receipt.eventID] {
                    if receiptIndex >= targetIndex { return (.alreadyCovered, discovered) }
                    continue
                }
                guard let ts = receipt.timestamp else {
                    hadUnknownOrder = true
                    continue
                }
                if ts > itemMs { return (.alreadyCovered, discovered) }
                if ts == itemMs { hadUnknownOrder = true }
            }
        }
        return (hadUnknownOrder ? .unknownOrder : .send, discovered)
    }
    /// A receipt the server turns down goes again after each of these, while the read policy still sends it.
    nonisolated static let receiptRetries: [Duration] = [.seconds(1), .seconds(5), .seconds(25)]
    /// Each attempt asks the caller's policy first and throws CancellationError once it no longer sends the receipt,
    /// which ends the retries, as leaving the view does.
    private func retryingReceipt(_ delays: [Duration], _ send: () async throws -> Void) async throws {
        for delay in delays {
            do { return try await send() } catch let error as CancellationError { throw error } catch {
                try await Task.sleep(for: delay)
            }
        }
        try await send()
    }
    private func validatedThreadReadTimeline(_ target: ThreadReadReceiptTarget) throws -> Timeline {
        try Task.checkCancellation()
        guard threadReadIdentity == target.identity, let threadTimeline,
            let last = threadMessages.last(where: { $0.eventID.hasPrefix("$") }),
            last.roomID == target.identity.roomID, last.eventID == target.eventID, last.sendState == "sent",
            last.kind != "m.room.encrypted",
            last.eventID == target.identity.rootID || last.threadRootID == target.identity.rootID,
            ThreadReadPolicy.hasReadableReply(
                in: threadMessages, rootID: target.identity.rootID, ownUserID: target.identity.accountID),
            try requireRoom(target.identity.roomID).membership() == .joined
        else { throw CancellationError() }
        return threadTimeline
    }
    #if DEBUG
    func configureThreadReadForChecks(
        client: Client, main: Timeline, thread: Timeline?, rootID: String?, sessionID: UUID, selectionID: UUID,
        threadID: UUID, ready: Bool
    ) {
        configureMessageActionsForChecks(
            client: client, main: main, thread: thread, rootID: rootID, sessionID: sessionID, selectionID: selectionID,
            threadID: threadID)
        readyThreadReadSelection = ready ? threadID : nil
    }
    #endif

    func markVisibleRead(
        _ target: ReadReceiptTarget, retries: [Duration] = receiptRetries, isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        guard lastAutomaticReceipt != target else { return }
        let originalTimeline = try validatedReadTimeline(target)
        let originalRoom = try requireRoom(target.roomID)
        var marked = false
        do {
            try await retryingReceipt(retries) {
                try await readDelivery.perform(roomID: target.roomID) { [weak self] in
                    guard let self else { throw CancellationError() }
                    // Asked before each write, as when the attempt starts, so Mark unread meanwhile stops the rest.
                    let check = {
                        _ = try self.validatedReadTimeline(target)
                        guard isCurrent() else { throw CancellationError() }
                    }
                    try await UnreadSDKActions.acknowledge(
                        timeline: originalTimeline, eventID: target.eventID, validate: check)
                    try await self.lowerUnreadFlag(of: originalRoom)
                    try check()
                    self.lastAutomaticReceipt = target
                    marked = true
                    self.requestRefresh()
                }
            }
        } catch {
            if marked, let notifications {
                Task { await notifications.withdrawRooms([target.roomID], includeThreads: false) }
            }
            throw error
        }
        if marked { await notifications?.withdrawRooms([target.roomID], includeThreads: false) }
    }

    /// Reads a conversation the reader opened, as Slack does: all it held by then, wherever it opened, and nothing that
    /// came later. `opening` keeps how far that was for an attempt after this one.
    func readOpened(
        _ opening: ConversationOpening, retries: [Duration] = receiptRetries,
        reaches: @escaping @MainActor (ReadEnd) -> Void, isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        guard let account = user?.id else { throw CancellationError() }
        let room = try requireRoom(opening.roomID)
        let session = sessionGeneration
        var end = opening.end
        try await retryingReceipt(retries) {
            try await readDelivery.perform(roomID: opening.roomID) { [weak self] in
                guard let self else { throw CancellationError() }
                let check = {
                    try Task.checkCancellation()
                    guard !self.isPreview, self.connectionStopTask == nil, self.sessionGeneration == session,
                        self.selectedRoomID == opening.roomID, room.membership() == .joined, isCurrent()
                    else { throw CancellationError() }
                }
                try check()
                let (timeline, newest) = try await self.liveEnd(of: room)
                try check()
                if end == nil {
                    end = newest
                    reaches(newest)
                    // Before anything newer can alert.
                    await self.notifications?.withdrawRooms([opening.roomID], includeThreads: false)
                }
                let through = end ?? newest
                let target = ReadReceiptTarget(
                    accountID: account, sessionGeneration: session, timelineGeneration: self.selection,
                    roomID: opening.roomID, eventID: through.messageID)
                guard self.lastAutomaticReceipt != target else { return }
                try await UnreadSDKActions.acknowledge(
                    timeline: timeline, eventID: through.messageID, latestEventID: through.latestEventID,
                    validate: check)
                try await self.lowerUnreadFlag(of: room)
                try check()
                // What came since is still to be read.
                if self.unreadAckToken == through.ackToken { self.lastAutomaticReceipt = target }
                self.requestRefresh()
            }
        }
    }

    private func lowerUnreadFlag(of room: Room) async throws {
        let id = room.id()
        guard rooms.first(where: { $0.id == id })?.isMarkedUnread == true || locallyMarkedUnreadRooms.contains(id)
        else { return }
        try await room.setUnreadFlag(newValue: false)
        locallyMarkedUnreadRooms.remove(id)
    }

    /// The live timeline of the conversation on screen and how far it goes, also when it is opened around an older
    /// message, whose rows may end before the conversation does.
    private func liveEnd(of room: Room) async throws -> (Timeline, ReadEnd) {
        let ackToken = unreadAckToken
        func end(_ timeline: Timeline, _ message: String) async -> ReadEnd {
            ReadEnd(messageID: message, latestEventID: await timeline.latestEventId() ?? message, ackToken: ackToken)
        }
        func newest(_ messages: some Sequence<ChatMessage>) throws -> String {
            guard let newest = messages.first(where: { !$0.isSystem && $0.eventID.hasPrefix("$") }) else {
                throw MatrixServiceError.noRoom
            }
            return newest.eventID
        }
        if focusedEventID == nil {
            let timeline = try requireTimeline()
            return (timeline, await end(timeline, try newest(messages.reversed())))
        }
        let live = try await room.timelineWithConfiguration(configuration: Self.liveConfiguration)
        let items = LatestItems()
        let listener = await live.addListener(listener: items)
        defer { listener.cancel() }
        let message = try newest(
            items.values.reversed().lazy.compactMap { item in
                item.asEvent().flatMap { MatrixMapping.message($0, roomID: room.id(), ownUserID: self.user?.id) }
            })
        return (live, await end(live, message))
    }

    private func validatedReadTimeline(_ target: ReadReceiptTarget) throws -> Timeline {
        try Task.checkCancellation()
        guard !isPreview, connectionStopTask == nil, target.accountID == user?.id,
            target.sessionGeneration == sessionGeneration,
            target.timelineGeneration == selection, target.roomID == selectedRoomID, focusedEventID == nil,
            target.eventID.hasPrefix("$"),
            messages.last(where: { !$0.isSystem && $0.eventID.hasPrefix("$") })?.eventID == target.eventID,
            try requireRoom(target.roomID).membership() == .joined
        else { throw CancellationError() }
        return try requireTimeline()
    }

    func setMarkedUnread(_ roomID: String, value: Bool) async throws {
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        guard room.membership() == .joined else {
            throw MatrixServiceError.request("Join this conversation before changing its read state.")
        }
        lastAutomaticReceipt = nil
        lastThreadReceipt = nil
        let snapshot = rooms.first { $0.id == roomID }.map(RoomUnreadSnapshot.init)
        let latestActivity = activity.items.first { $0.roomID == roomID }?.timestamp
        var markedRead = false
        do {
            try await readDelivery.perform(roomID: roomID) { [weak self] in
                guard let self, self.sessionGeneration == account, self.connectionStopTask == nil, !self.isPreview
                else {
                    throw CancellationError()
                }
                try Task.checkCancellation()
                guard room.membership() == .joined else { throw MatrixServiceError.noRoom }
                let threadSnapshot = !value ? self.threadFeed.snapshotLatestEventIDs(roomID: roomID) : [:]
                let visibleThreadCutoffs: [(rootID: String, cutoff: Date, eventID: String?)] =
                    (!value && self.selectedRoomID == roomID)
                    ? self.messages.compactMap { message in
                        guard (message.replyCount ?? 0) > 0 else { return nil }
                        return (message.eventID, message.lastReply?.timestamp ?? Date(), message.lastReply?.eventID)
                    }
                    : []
                if !value {
                    try await UnreadSDKActions.markRoomRead(room: room) {
                        try Task.checkCancellation()
                        guard self.sessionGeneration == account, self.connectionStopTask == nil, !self.isPreview,
                            room.membership() == .joined
                        else { throw CancellationError() }
                    }
                }
                try await room.setUnreadFlag(newValue: value)
                guard self.sessionGeneration == account, self.connectionStopTask == nil else {
                    throw CancellationError()
                }
                for key in self.pendingActivityReceipts.keys where key.hasPrefix("\(roomID)\0") {
                    self.pendingActivityReceipts.removeValue(forKey: key)
                }
                if value {
                    self.acknowledgedRooms[roomID] = nil
                    self.locallyMarkedUnreadRooms.insert(roomID)
                } else {
                    self.locallyMarkedUnreadRooms.remove(roomID)
                    self.syncedMentionDrops[roomID] = nil
                    if let snapshot, let index = self.rooms.firstIndex(where: { $0.id == roomID }),
                        RoomUnreadSnapshot(self.rooms[index]) == snapshot
                    {
                        self.acknowledgedRooms[roomID] = RoomAcknowledgement(
                            snapshot: self.acknowledgedRooms[roomID]?.snapshot ?? snapshot, wholeRoom: true,
                            through: max(snapshot.latest ?? .distantPast, latestActivity ?? .distantPast),
                            remainingMentions: 0)
                        self.displayedRooms[index].clearUnread()
                        self.reconcileLocalMentions(in: roomID)
                    }
                    self.threadFeed.markRoomRead(roomID: roomID, snapshot: threadSnapshot)
                    self.markLocalThreadRootsRead(
                        roomID: roomID, roots: visibleThreadCutoffs, clearVisibleRoots: true)
                    markedRead = true
                }
                self.requestRefresh()
            }
        } catch {
            if markedRead, let notifications {
                Task { await notifications.withdrawRooms([roomID], includeThreads: true) }
            }
            throw error
        }
        if markedRead { await notifications?.withdrawRooms([roomID], includeThreads: true) }
    }

    func setFavorite(_ room: ChatRoom, value: Bool) async throws {
        try await requireRoom(room.id).setIsFavourite(isFavourite: value, tagOrder: nil)
        requestRefresh()
    }
    func loadRoomNotificationSettings(roomID: String) async throws -> RoomNotificationSnapshot {
        let client = try requireClient()
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        try validateRoomMutation(account)
        do {
            let snapshot = try await RoomNotificationSettingsService.load(client: client, room: room) {
                try self.validateRoomMutation(account)
            }
            try validateRoomMutation(account)
            return notificationRetries.decorate(snapshot)
        } catch {
            try validateRoomMutation(account)
            throw error
        }
    }
    func loadAccountNotificationDefaults() async throws -> AccountNotificationDefaultsSnapshot {
        let client = try requireClient()
        let account = sessionGeneration
        try validateRoomMutation(account)
        do {
            let snapshot = try await AccountNotificationDefaultsService.load(client: client) {
                try self.validateRoomMutation(account)
            }
            try validateRoomMutation(account)
            return notificationRetries.decorate(snapshot)
        } catch {
            try validateRoomMutation(account)
            throw error
        }
    }
    func saveAccountNotificationDefault(category: AccountNotificationCategory, mode: AccountNotificationMode)
        async throws -> AccountNotificationDefaultsSaveResult
    {
        let client = try requireClient()
        let account = sessionGeneration
        try validateRoomMutation(account)
        let ticket = try notificationRetries.begin(.account(category: category, mode: mode))
        defer { notificationRetries.end(ticket) }
        do {
            let result = try await AccountNotificationDefaultsService.save(
                client: client, category: category, mode: mode
            ) { try self.validateRoomMutation(account) }
            try validateRoomMutation(account)
            notificationRetries.accepted(ticket)
            requestRefresh()
            return result
        } catch {
            try validateRoomMutation(account)
            if error is AccountNotificationDefaultsSaveFailure { notificationRetries.recordFailure(ticket) }
            requestRefresh()
            throw error
        }
    }
    func saveRoomNotificationSettings(roomID: String, choice: RoomNotificationChoice) async throws
        -> RoomNotificationSaveResult
    {
        let client = try requireClient()
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        try validateRoomMutation(account)
        let ticket = try notificationRetries.begin(.room(id: roomID, choice: choice))
        defer { notificationRetries.end(ticket) }
        do {
            let result = try await RoomNotificationSettingsService.save(client: client, room: room, choice: choice) {
                try self.validateRoomMutation(account)
            }
            try validateRoomMutation(account)
            notificationRetries.accepted(ticket)
            requestRefresh()
            return result
        } catch {
            try validateRoomMutation(account)
            if error is RoomNotificationSaveFailure { notificationRetries.recordFailure(ticket) }
            requestRefresh()
            throw error
        }
    }
    func createRoom(name: String, topic: String, workspaceID: String?) async throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MatrixServiceError.emptyName }
        let client = try requireClient()
        let account = sessionGeneration
        let workspace = try workspaceID.map { try requireRoom($0) }
        do {
            let id = try await RoomManagementActions.createRoom(
                client: client, name: name, topic: topic, workspace: workspace,
                validate: { try self.validateRoomMutation(account) },
                link: { id in
                    if let workspaceID {
                        try self.validateRoomMutation(account)
                        guard let child = try client.getRoom(roomId: id) else { throw MatrixServiceError.noRoom }
                        let ownUserID = try client.userId()
                        try await self.roomSubscriptions.withMutationRoom(roomID: id) {
                            try await RoomReadiness.waitUntilReady(room: child, ownUserID: ownUserID) {
                                try self.validateRoomMutation(account)
                            }
                            try self.validateRoomMutation(account)
                            try await self.addRoomToWorkspace(spaceID: workspaceID, roomID: id)
                        }
                        try self.validateRoomMutation(account)
                    }
                })
            requestRefresh()
            return id
        } catch let partial as RoomCreationPartialFailure {
            requestRefresh()
            throw partial
        }
    }
    func createWorkspace(name: String, topic: String) async throws -> String {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MatrixServiceError.emptyName }
        let client = try requireClient()
        let account = sessionGeneration
        let id = try await client.createRoom(
            request: CreateRoomParameters(
                name: name, topic: topic, isEncrypted: false, visibility: .private, preset: .privateChat, isSpace: true)
        )
        guard sessionGeneration == account, connectionStopTask == nil else { throw CancellationError() }
        requestRefresh()
        return id
    }
    func addRoomToWorkspace(spaceID: String, roomID: String) async throws {
        try await updateWorkspaceLink(spaceID: spaceID, roomID: roomID, adding: true)
    }
    func removeRoomFromWorkspace(spaceID: String, roomID: String) async throws {
        try await updateWorkspaceLink(spaceID: spaceID, roomID: roomID, adding: false)
    }
    private func updateWorkspaceLink(spaceID: String, roomID: String, adding: Bool) async throws {
        let client = try requireClient()
        let account = sessionGeneration
        let space = try requireRoom(spaceID)
        let child = try requireRoom(roomID)
        let spaces = await client.spaceService()
        try await InvitationPermissions.updateSpaceLink(space: space, child: child, spaces: spaces, adding: adding) {
            try Task.checkCancellation()
            guard self.sessionGeneration == account, self.connectionStopTask == nil, !self.isPreview else {
                throw CancellationError()
            }
        }
        requestRefresh()
    }
    /// The direct message this person invited the account to and it hasn't answered, if there is one.
    func directInvitation(from userID: String) async -> String? {
        for room in rooms where room.membership == "invite" && room.isDirect && !room.isSpace {
            if let invited = try? requireRoom(room.id), (try? await invited.inviter())?.userId == userID {
                return room.id
            }
        }
        return nil
    }
    func createDM(userID: String) async throws -> String {
        _ = try requireClient()
        let token = sessionGeneration
        let id = try await people.directRoom(userID: userID)
        guard sessionGeneration == token else { throw CancellationError() }
        requestRefresh()
        return id
    }
    /// A new conversation with this person, for a caller that has looked and found none: nothing there is reused or
    /// changed. Says whether this call made it, since one being started this moment comes back instead.
    func startDM(userID: String) async throws -> (id: String, created: Bool) {
        _ = try requireClient()
        let token = sessionGeneration
        let room = try await people.startDirectRoom(userID: userID, reusing: false)
        guard sessionGeneration == token else { throw CancellationError() }
        requestRefresh()
        return room
    }
    /// The conversation with just this person the account is in. The account is asked, since its list fills in later.
    func existingDM(userID: String) async throws -> String? {
        _ = try requireClient()
        let token = sessionGeneration
        let id = try await people.existingDirectRoom(userID: userID)
        guard sessionGeneration == token else { throw CancellationError() }
        return id
    }

    func messagePreview(roomID: String, eventID: String) async throws -> ChatMessage {
        guard eventID.hasPrefix("$"), eventID.utf8.count <= 1024 else {
            throw MatrixServiceError.request("Still sending; try again in a moment.")
        }
        let client = try requireClient()
        let token = sessionGeneration
        guard let room = try client.getRoom(roomId: roomID), room.membership() == .joined else {
            throw MatrixServiceError.request("Join this conversation to load its saved message.")
        }
        let configuration = TimelineConfiguration(
            focus: .event(eventId: eventID, numContextEvents: 0, threadMode: .automatic(hideThreadedEvents: false)),
            filter: .all, internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled,
            reportUtds: false)
        let preview = try await savedPreviewLimit.run {
            try await MainActor.run {
                guard token == self.sessionGeneration, room.membership() == .joined else { throw CancellationError() }
            }
            return try await room.timelineWithConfiguration(configuration: configuration)
        }
        guard token == sessionGeneration, room.membership() == .joined, !Task.isCancelled else {
            throw CancellationError()
        }
        let event = try await preview.getEventTimelineItemByEventId(eventId: eventID)
        guard token == sessionGeneration, room.membership() == .joined, !Task.isCancelled else {
            throw CancellationError()
        }
        guard MatrixMapping.identifier(event.eventOrTransactionId) == eventID,
            let message = MatrixMapping.message(event, roomID: roomID, ownUserID: user?.id)
        else { throw MatrixServiceError.request("This message can’t be previewed.") }
        return message
    }
    func joinRoom(_ alias: String) async throws -> String {
        let client = try requireClient()
        let account = sessionGeneration
        let id = try await RoomManagementActions.joinRoom(client: client, address: alias) {
            try self.validateRoomMutation(account)
        }
        requestRefresh()
        return id
    }
    func resolveMatrixLink(_ url: URL) async throws -> MatrixLinkResolution? {
        guard let entity = try MatrixLinkService.parse(url) else { return nil }
        let client = try requireClient()
        let account = sessionGeneration
        let accountID = try client.userId()
        return try await MatrixLinkService.resolve(
            client: client, entity: entity, accountID: accountID, sessionID: account
        ) { try self.validateRoomMutation(account) }
    }
    /// The server's public directory, or one workspace's channels when `spaceID` is set.
    func openPublicDirectory(spaceID: String? = nil) throws {
        let client = try requireClient()
        let account = sessionGeneration
        try validateRoomMutation(account)
        publicDirectory.open(client: client, spaceID: spaceID) { [weak self] in
            guard let self else { throw CancellationError() }
            try self.validateRoomMutation(account)
        }
    }
    func resolvePublicDirectoryEntry(roomID: String, scopeID: UUID) async throws -> MatrixLinkResolution {
        let client = try requireClient()
        let account = sessionGeneration
        let accountID = try client.userId()
        func validate() throws {
            try validateRoomMutation(account)
            guard publicDirectory.scopeID == scopeID,
                let entry = publicDirectory.entries.first(where: { $0.id == roomID })
            else { throw CancellationError() }
            let joined = try client.getRoom(roomId: roomID)?.membership() == .joined
            guard joined || entry.canJoin else {
                throw MatrixServiceError.request("You need an invitation to join this channel.")
            }
        }
        try validate()
        let via = publicDirectory.entries.first { $0.id == roomID }?.via ?? []
        // Directory aliases are display metadata. Resolve the validated canonical
        // ID directly through the same read-only preview used for native links.
        return try await MatrixLinkService.resolve(
            client: client, entity: MatrixEntity(id: .room(id: roomID), via: via), accountID: accountID,
            sessionID: account, validate: validate)
    }
    func joinMatrixRoom(_ request: MatrixRoomJoinRequest) async throws -> MatrixRoomJoinDestination {
        try validateRoomMutation(request.sessionID)
        let client = try requireClient()
        guard try client.userId() == request.accountID else { throw CancellationError() }
        do {
            let result = try await MatrixLinkService.join(client: client, request: request) {
                try self.validateRoomMutation(request.sessionID)
            }
            try validateRoomMutation(request.sessionID)
            requestRefresh()
            return result
        } catch {
            try validateRoomMutation(request.sessionID)
            requestRefresh()
            throw error
        }
    }
    func invite(userID: String, roomID: String) async throws {
        let userID = try PeopleMapping.validatedID(userID)
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        try await InvitationPermissions.invite(room: room, userID: userID) {
            try Task.checkCancellation()
            guard self.sessionGeneration == account, self.connectionStopTask == nil, !self.isPreview else {
                throw CancellationError()
            }
        }
        requestRefresh()
    }
    func leaveRoom(_ roomID: String) async throws {
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        try await RoomManagementActions.leaveRoom(room: room) { try self.validateRoomMutation(account) }
        requestRefresh()
    }
    private func validateRoomMutation(_ account: UUID) throws {
        try Task.checkCancellation()
        guard sessionGeneration == account, connectionStopTask == nil, !isPreview else { throw CancellationError() }
    }
    func loadRoomDetails(roomID: String) async throws -> RoomDetailsSnapshot {
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        return try await RoomDetailsService.load(room: room) { try self.validateRoomMutation(account) }
    }
    func saveRoomDetails(roomID: String, name: String?, topic: String?) async throws -> RoomDetailsSaveResult {
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        try validateRoomMutation(account)
        guard roomDetailsSaves.insert(roomID).inserted else {
            throw MatrixServiceError.request("This conversation’s details are already being saved.")
        }
        defer { if sessionGeneration == account { roomDetailsSaves.remove(roomID) } }
        do {
            let result = try await RoomDetailsService.save(room: room, name: name, topic: topic) {
                try self.validateRoomMutation(account)
            }
            requestRefresh()
            return result
        } catch let partial as RoomDetailsPartialFailure {
            requestRefresh()
            throw partial
        }
    }
    func acceptInvitation(_ roomID: String) async throws -> InvitationDestination {
        try await invitation(roomID, action: .accept)
    }
    func declineInvitation(_ roomID: String) async throws { _ = try await invitation(roomID, action: .decline) }
    private func invitation(_ roomID: String, action: InvitationAction) async throws -> InvitationDestination {
        let room = try requireRoom(roomID)
        let account = sessionGeneration
        let destination = try await invitationActions.perform(room: room, action: action) { [weak self] in
            guard let self else { return false }
            return self.sessionGeneration == account && self.connectionStopTask == nil && !self.isPreview
        }
        requestRefresh()
        return destination
    }
    private func handleAuthError(isSoftLogout: Bool, generation: UUID) {
        guard sessionGeneration == generation, connectionStopTask == nil, !sessionExpired else { return }
        sessionExpired = true
        sessionExpiredIsSoftLogout = isSoftLogout
        connectionErrorMessage = nil
        connectionState = .stopped
        isRetryingConnection = false
        canRetryConnection = false
        status = .error
        publishGlobalSendQueue()
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            await self.connectionRecovery.stop()
        }
    }
    #if DEBUG
    func expireSessionForChecks(isSoftLogout: Bool = false) {
        handleAuthError(isSoftLogout: isSoftLogout, generation: sessionGeneration)
    }
    #endif
    private var persistedParticipatedThreadsURL: URL? {
        storeRoots.first?.appendingPathComponent("participated-threads.json")
    }
    private func loadPersistedParticipatedThreads(accountID: String) {
        guard let url = persistedParticipatedThreadsURL, let data = try? Data(contentsOf: url),
            let all = try? JSONDecoder().decode([String: [String]].self, from: data),
            let saved = all[accountID]
        else { return }
        participatedThreadKeys.formUnion(saved)
    }
    private func persistParticipatedThreads() {
        guard !isPreview, let accountID = user?.id, let url = persistedParticipatedThreadsURL else { return }
        var all =
            (try? Data(contentsOf: url)).flatMap {
                try? JSONDecoder().decode([String: [String]].self, from: $0)
            } ?? [:]
        all[accountID] = participatedThreadKeys.isEmpty ? nil : Array(participatedThreadKeys)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(all) {
            try? encoded.write(to: url, options: .atomic)
        }
    }
    private func clearPersistedParticipatedThreads(accountID: String) {
        guard let url = persistedParticipatedThreadsURL, let data = try? Data(contentsOf: url),
            var all = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return }
        all.removeValue(forKey: accountID)
        if let encoded = try? JSONEncoder().encode(all) { try? encoded.write(to: url, options: .atomic) }
    }
    private var persistedSendFailuresURL: URL? {
        storeRoots.first?.appendingPathComponent("send-queue-failures.json")
    }
    func loadPersistedSendFailures(accountID: String) {
        guard let url = persistedSendFailuresURL, let data = try? Data(contentsOf: url),
            let all = try? JSONDecoder().decode([String: [String: [String: Bool]]].self, from: data),
            let saved = all[accountID]
        else { return }
        globalSendQueue.loadPersisted(saved)
        publishGlobalSendQueue()
    }
    func beginInitialSendQueueReplay() { globalSendQueue.beginInitialReplay() }
    func finishInitialSendQueueReplay() {
        globalSendQueue.finishInitialReplay()
        persistSendQueueFailures()
        publishGlobalSendQueue()
    }
    private func persistSendQueueFailures() {
        guard !isPreview, let accountID = user?.id, let url = persistedSendFailuresURL else { return }
        var all =
            (try? Data(contentsOf: url)).flatMap {
                try? JSONDecoder().decode([String: [String: [String: Bool]]].self, from: $0)
            } ?? [:]
        all[accountID] = globalSendQueue.failures.isEmpty ? nil : globalSendQueue.failures
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(all) {
            try? encoded.write(to: url, options: .atomic)
        }
    }
    private func clearPersistedSendFailures(accountID: String) {
        guard let url = persistedSendFailuresURL, let data = try? Data(contentsOf: url),
            var all = try? JSONDecoder().decode([String: [String: [String: Bool]]].self, from: data)
        else { return }
        all.removeValue(forKey: accountID)
        if let encoded = try? JSONEncoder().encode(all) { try? encoded.write(to: url, options: .atomic) }
    }
    func handleSendQueueUpdate(roomID: String, update: RoomSendQueueUpdate) {
        if case .mediaUpload(let relatedTo, _, _, let progress) = update {
            if progress.total > 0 {
                uploadProgress.set(
                    Double(progress.current) / Double(progress.total), roomID: roomID, messageID: relatedTo)
            }
            return
        }
        let previousFailures = globalSendQueue.failures
        globalSendQueue.apply(roomID: roomID, update: update)
        switch update {
        case .sendError(let id, _, _):
            retryingSendKeys.remove(SendQueueMessageKey(roomID: roomID, messageID: id))
            uploadProgress.clear(roomID: roomID, messageID: id)
        case .sentEvent(let id, _), .cancelledLocalEvent(let id):
            let key = SendQueueMessageKey(roomID: roomID, messageID: id)
            retryingSendKeys.remove(key)
            mainSendFailures.removeValue(forKey: key)
            threadSendFailures.removeValue(forKey: key)
            sendFailures.removeValue(forKey: key)
            uploadProgress.clear(roomID: roomID, messageID: id)
        case .newLocalEvent, .replacedLocalEvent, .retryEvent, .mediaUpload:
            break
        }
        if globalSendQueue.failures != previousFailures { persistSendQueueFailures() }
        publishGlobalSendQueue()
    }
    func displayedSendFailure(for key: SendQueueMessageKey) -> MessageSendFailure? {
        guard !retryingSendKeys.contains(key), let failure = sendFailures[key] else { return nil }
        return failure.shown(offline: suppressesRecoverableSendFailures)
    }
    func displayedSendFailures() -> [SendQueueMessageKey: MessageSendFailure] {
        let suppressing = suppressesRecoverableSendFailures
        var result: [SendQueueMessageKey: MessageSendFailure] = [:]
        for (key, failure) in sendFailures where !retryingSendKeys.contains(key) {
            if let shown = failure.shown(offline: suppressing) { result[key] = shown }
        }
        return result
    }
    /// Whether `roomID` has a displayed send failure outside `visibleIDs` (e.g., scrolled away or on the other surface).
    func hasExternalSendFailure(in roomID: String, visibleIDs: Set<String>) -> Bool {
        guard failedSendRoomIDs.contains(roomID) else { return false }
        let suppressing = suppressesRecoverableSendFailures
        if globalSendQueue.hasFailure(
            in: roomID, excluding: visibleIDs, retryingKeys: retryingSendKeys, suppressingRecoverable: suppressing)
        {
            return true
        }
        return sendFailures.contains { key, failure in
            key.roomID == roomID && !visibleIDs.contains(key.messageID) && !retryingSendKeys.contains(key)
                && failure.shown(offline: suppressing) != nil
        }
    }
    private func publishGlobalSendQueue() {
        let suppressing = suppressesRecoverableSendFailures
        var failed = globalSendQueue.failedRoomIDs(
            suppressingRecoverable: suppressing, excluding: retryingSendKeys)
        for (key, failure) in sendFailures
        where !retryingSendKeys.contains(key) && (!suppressing || failure.kind != .recoverable) {
            failed.insert(key.roomID)
        }
        if failed != failedSendRoomIDs { failedSendRoomIDs = failed }
        let queued = globalSendQueue.queuedCount
        if queued != queuedSendCount { queuedSendCount = queued }
    }
    func applyConnection(_ feedback: MatrixConnectionFeedback) {
        guard !sessionExpired else { return }
        connectionErrorMessage = feedback.errorMessage
        let returned = connectionState != .running
        connectionState = feedback.state
        isRetryingConnection = feedback.isRetrying
        canRetryConnection = feedback.canRetry
        publishGlobalSendQueue()
        switch feedback.state {
        case .running:
            status = .ready
            // Every sync's answer comes through here; only the first one after a gap means the connection is back.
            if returned {
                savedMessages.resume()
                watchPresence()
                reconnectCount &+= 1
                if errorMessage == Self.connectionErrorText { errorMessage = nil }
                // A thread page, room open, subscription or initial profile that failed while down retries now.
                if threadPageError != nil { retryThreadPage() }
                if openState == .failed { Task { [weak self] in await self?.retryOpenRoom() } }
                if let id = failedSubscriptionRoomID, id == selectedRoomID { updateSubscriptions(id) }
                reconcileActivityReceipts()
                refreshUnreadThreads(force: true)
                backfillActivityNotifications(force: true)
                flushPendingActivityReceipts()
                if needsInitialProfileLoad { loadInitialProfile() }
                if let liveRoom = projectedLiveRoomID, liveRoom == selectedRoomID, focusedEventID == nil {
                    reconcileLiveTimelineSendQueue(roomID: liveRoom)
                }
            } else {
                savedMessages.retry()
            }
        case .failed: status = .error
        case .idle, .connecting, .offline, .stopped: status = .syncing
        }
        requestRefresh()
    }
    /// Asks again on every reconnect, so dots catch up at once.
    private func watchPresence() {
        guard let client, let me = user?.id else { return }
        presence.start(
            me: me, fetch: { await Self.presenceState(of: $0, client: client) },
            // Recent ones first, as the sidebar lists them.
            people: { [weak self] in Array((self?.rooms ?? []).compactMap(\.partnerID).prefix(50)) })
    }

    private nonisolated static func presenceState(of userID: String, client: Client) async -> String? {
        struct Status: Decodable { let presence: String }
        guard let session = try? client.session(), var url = URL(string: session.homeserverUrl) else { return nil }
        url.append(path: "_matrix/client/v3/presence/\(userID)/status")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data).presence
    }

    /// Servers honor a room mention only from someone with the power level for it; for anyone else "@room" is text.
    func mentions(_ message: ComposerFormat.Message) -> Mentions {
        Mentions(userIds: message.mentions, room: message.mentionsRoom && canMentionRoom)
    }

    private nonisolated static func membership(_ state: MembershipState) -> String {
        switch state {
        case .join: "join"
        case .invite: "invite"
        case .leave: "leave"
        case .ban: "ban"
        case .knock: "knock"
        case .custom(let value): value
        }
    }

    func loadMembers() async {
        let token = selection
        do {
            let room = try requireRoom()
            let iterator = try await room.members()
            // nextChunk is a synchronous FFI call; a large room must not stall the main thread.
            let result = await Task.detached(priority: .userInitiated) {
                var result: [ChatUser] = []
                while !Task.isCancelled, let chunk = iterator.nextChunk(chunkSize: 500), !chunk.isEmpty {
                    result += chunk.map {
                        ChatUser(
                            id: $0.userId,
                            name: DisplayNames.name($0.userId, member: $0.displayName, ambiguous: $0.isNameAmbiguous),
                            avatarURL: $0.avatarUrl,
                            membership: Self.membership($0.membership))
                    }
                }
                return result
            }.value
            let canNotify = (try? await room.getPowerLevels().canOwnUserTriggerRoomNotification()) ?? false
            if token == selection {
                if result != members { members = result }
                if canNotify != canMentionRoom { canMentionRoom = canNotify }
            }
        } catch { if token == selection { errorMessage = Self.safeError(error) } }
    }
    func searchMessages(query: String, roomID: String? = nil, previewQuery: MessageSearchQuery? = nil) async throws {
        cancelSearch()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        if isPreview {
            searchResults = previewSearch(previewQuery ?? MessageSearchQuery(term, roomID: roomID))
            searchState = "ready"
            return
        }
        let client: Client
        do { client = try requireClient() } catch {
            failSearch(error)
            throw MatrixServiceError.request(Self.safeError(error))
        }
        let token = searchGeneration
        let session = sessionGeneration
        // Automatically index recent history on the first search of a session so search finds messages across rooms
        // that haven't been opened yet, without requiring a manual button click.
        if searchIndexingState == .idle, connectionStopTask == nil {
            try? await startSearchBackfill()
        }
        guard token == searchGeneration, session == sessionGeneration else { return }
        let service = client.searchService()
        activeSearch = service
        searchState = "loading"
        do {
            let observer = SearchResultsObserver { [weak self] results, revision in
                Task { @MainActor [weak self] in
                    guard let self, token == self.searchGeneration, session == self.sessionGeneration,
                        revision > self.searchResultRevision
                    else { return }
                    self.searchResultRevision = revision
                    let mapped = MatrixMapping.searchMessages(results, roomID: roomID)
                    self.searchResults = mapped
                }
            }
            let resultHandle = await service.subscribeToResults(listener: observer)
            guard token == searchGeneration, session == sessionGeneration else {
                resultHandle.cancel()
                return
            }
            searchHandles.append(resultHandle)
            searchHandles.append(
                service.subscribeToPaginationStateUpdates(
                    listener: SearchPaginationObserver { [weak self] state, revision in
                        Task { @MainActor [weak self] in
                            guard let self, token == self.searchGeneration, session == self.sessionGeneration,
                                revision > self.searchPaginationRevision
                            else { return }
                            self.searchPaginationRevision = revision
                            if self.searchQueryCompleted { self.updateSearchPagination(state) }
                        }
                    }))
            try await service.setQuery(query: term)
            guard token == searchGeneration, session == sessionGeneration else { return }
            searchQueryCompleted = true
            updateSearchPagination(service.paginationState())
        } catch {
            guard token == searchGeneration, session == sessionGeneration else { return }
            failSearch(error)
            throw MatrixServiceError.request(Self.safeError(error))
        }
    }

    func loadMoreSearch() async throws {
        guard searchHasMore, searchState != "loading", let service = activeSearch else { return }
        let token = searchGeneration
        let session = sessionGeneration
        searchState = "loading"
        searchErrorMessage = nil
        do {
            try await service.paginate()
            guard token == searchGeneration, session == sessionGeneration else { return }
            updateSearchPagination(service.paginationState())
        } catch {
            guard token == searchGeneration, session == sessionGeneration else { return }
            failSearch(error)
            throw MatrixServiceError.request(Self.safeError(error))
        }
    }

    private func updateSearchPagination(_ state: SearchServicePaginationState) {
        switch state {
        case .loading: searchState = "loading"
        case .idle(let endReached):
            searchState = "ready"
            searchHasMore = !endReached
        }
    }

    private func failSearch(_ error: Error) {
        searchGeneration = UUID()
        for handle in searchHandles { handle.cancel() }
        searchHandles.removeAll()
        activeSearch = nil
        searchHasMore = false
        searchErrorMessage = Self.safeError(error)
        searchState = "error"
    }

    func cancelSearch() {
        // The SDK exposes no query-abort method. Cancel subscriptions, drop its service, and ignore any in-flight
        // completion.
        searchGeneration = UUID()
        for handle in searchHandles { handle.cancel() }
        searchHandles.removeAll()
        activeSearch = nil
        searchResultRevision = 0
        searchPaginationRevision = 0
        searchQueryCompleted = false
        searchResults = []
        searchHasMore = false
        searchState = "idle"
        searchErrorMessage = nil
    }

    func startSearchBackfill() async throws {
        let client = try requireClient()
        let account = sessionGeneration
        try validateRoomMutation(account)
        searchIndexing.start(
            makeHandle: {
                let handle = client.runSearchBackfill(strategy: .foreground)
                return SearchIndexingController.Handle(cancel: { handle.cancel() }, isFinished: { handle.isFinished() })
            },
            onUpdate: { [weak self] state in
                guard let self, self.sessionGeneration == account, self.connectionStopTask == nil else { return }
                self.searchIndexingState = state
            })
    }

    func cancelSearchBackfill(sessionID: UUID) {
        guard sessionGeneration == sessionID, connectionStopTask == nil, !isPreview else { return }
        searchIndexing.cancel()
    }

    func setTyping(_ typing: Bool, roomID: String, sessionID: UUID) async {
        guard sessionGeneration == sessionID, connectionStopTask == nil, !isPreview, !Task.isCancelled,
            connectionState == .running, !typing || selectedRoomID == roomID, let client
        else { return }
        guard let room = try? client.getRoom(roomId: roomID), room.membership() == .joined else { return }
        // Capture the room before suspension. A late stop notice may clean
        // up its original room, but must never address the newly selected one.
        try? await room.typingNotice(isTyping: typing)
    }
    func setProfile(name: String) async throws {
        guard connectionStopTask == nil else { throw CancellationError() }
        let client = try requireClient()
        let generation = sessionGeneration
        do {
            try await client.setDisplayName(name: name)
            guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
            profileRevision &+= 1
            user?.name = name
        } catch {
            guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
            throw error
        }
    }
    /// Reads your profile again, for a name or photo changed on another device. On failure what's shown stays.
    func refreshOwnProfile() async {
        guard !isPreview, connectionStopTask == nil, let client, let id = user?.id else { return }
        let generation = sessionGeneration
        let names = profileRevision
        let avatars = avatarRevision
        guard let profile = try? await client.getProfile(userId: id),
            sessionGeneration == generation, user?.id == id
        else { return }
        // An edit saved here meanwhile is newer than what the server just said.
        if profileRevision == names { user?.name = DisplayNames.own(id, profile: profile.displayName) }
        if avatarRevision == avatars { user?.avatarURL = profile.avatarUrl }
    }
    /// Uploads `photo` as your profile photo, or removes yours when nil.
    func setProfilePhoto(_ photo: ProfilePhoto?) async throws {
        guard connectionStopTask == nil else { throw CancellationError() }
        let client = try requireClient()
        let generation = sessionGeneration
        do {
            var avatar: String?
            if let photo {
                try await client.uploadAvatar(mimeType: photo.mimeType, data: photo.data)
                // The upload doesn't say where the photo landed.
                avatar = try await client.avatarUrl()
            } else {
                try await client.removeAvatar()
            }
            guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
            avatarRevision &+= 1
            user?.avatarURL = avatar
        } catch {
            guard sessionGeneration == generation, connectionStopTask == nil else { throw CancellationError() }
            throw error
        }
    }
    /// Whether the account already has a cross-signing identity that another device or the recovery key can vouch
    /// for this one with. A brand-new account has nothing to confirm; a failed lookup stays unknown.
    func accountHasIdentity() async -> Bool? {
        guard let userID = user?.id, let client = try? requireClient() else { return nil }
        do {
            return try await client.encryption().userIdentity(userId: userID, fallbackToServer: true) != nil
        } catch {
            return nil
        }
    }
    @ObservationIgnored private var signingSession: UUID?
    /// Signs this device with the account's own identity, since Element exchanges encrypted messages only with signed
    /// devices. Returns the recovery key that brings the identity to the next device, when it made one.
    func signDevice(password: String, recoveryKey: String?) async throws -> String? {
        let session = sessionGeneration
        guard signingSession != session, let id = user?.id else { return nil }
        let encryption = try requireClient().encryption()
        signingSession = session
        defer { if signingSession == session { signingSession = nil } }
        // Startup reads the saved device first; asking sooner would reset an identity that is already good.
        await encryption.waitForE2eeInitializationTasks()
        switch (encryption.verificationState(), recoveryKey) {
        case (.unknown, _), (.verified, .some): return nil
        case (.unverified, let recoveryKey?):
            // Other devices use this identity, so it's never reset here, even if the key fails to open it.
            try await encryption.recover(recoveryKey: recoveryKey)
            return nil
        // Without a recovery key no device can bring back an identity this one lost.
        case (.unverified, nil):
            if let reset = try await encryption.resetIdentity() {
                try await reset.reset(auth: .password(passwordDetails: .init(identifier: id, password: password)))
            }
        case (.verified, nil): break
        }
        return try await encryption.enableRecovery(
            waitForBackupsToUpload: false, passphrase: nil, progressListener: RecoveryProgress())
    }
    private final class RecoveryProgress: EnableRecoveryProgressListener {
        func onUpdate(status: EnableRecoveryProgress) {}
    }
    func recoverEncryption(recoveryKey: String) async throws {
        try await requireClient().encryption().recover(recoveryKey: recoveryKey)
    }
    func sendFailure(for message: ChatMessage) -> MessageSendFailure? {
        sendFailures[SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID)]
    }

    func isSendActionPending(for message: ChatMessage) -> Bool {
        pendingSendActions.contains(SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID))
    }

    func retryMessage(_ message: ChatMessage) async throws {
        try assertActiveSession()
        guard let context = try pendingSendContext(message) else { return }
        guard let failure = sendFailure(for: message) else {
            throw MatrixServiceError.request("This message is not waiting for a manual retry.")
        }
        let key = SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID)
        try await performSendAction(context, message: message) {
            self.retryingSendKeys.insert(key)
            self.publishGlobalSendQueue()
            do {
                let retried = try await SendQueueActions.retry(
                    failure, itemID: context.itemID, room: context.room, timeline: context.timeline)
                if !retried {
                    self.retryingSendKeys.remove(key)
                    self.publishGlobalSendQueue()
                }
            } catch {
                self.retryingSendKeys.remove(key)
                self.publishGlobalSendQueue()
                throw error
            }
        }
    }

    // Cancels only a currently loaded own local echo. SDK cancellation can
    // remove an in-flight message after delivery; it is not a remote delete API.
    func cancelMessage(_ message: ChatMessage) async throws -> Bool {
        guard let context = try pendingSendContext(message) else { return false }
        let key = SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID)
        let transactionID: String? = if case .transactionId(let id) = context.itemID { id } else { nil }
        let cancelledWasFailure =
            sendFailures[key] != nil
            || transactionID.map { globalSendQueue.isFailed(roomID: message.roomID, transactionID: $0) } == true
        let excludedIDs = Set([message.eventID, transactionID].compactMap(\.self))
        let otherFailureRemains =
            globalSendQueue.hasFailure(
                in: message.roomID, excluding: excludedIDs, suppressingRecoverable: false)
            || sendFailures.keys.contains { $0.roomID == message.roomID && !excludedIDs.contains($0.messageID) }
        let shouldUnblockQueue = cancelledWasFailure && !otherFailureRemains
        var cancelled = false
        try await performSendAction(context, message: message) {
            cancelled = try await SendQueueActions.cancel(
                itemID: context.itemID, room: context.room, timeline: context.timeline,
                resumeQueue: self.connectionState == .running && shouldUnblockQueue)
        }
        if cancelled {
            if shouldUnblockQueue { connectionRecovery.cancelRoomResume(roomID: message.roomID) }
            retryingSendKeys.remove(key)
            if let transactionID {
                globalSendQueue.remove(roomID: message.roomID, transactionID: transactionID)
                persistSendQueueFailures()
            }
            publishGlobalSendQueue()
        }
        return cancelled
    }

    private struct PendingSendContext {
        let itemID: EventOrTransactionId
        let room: Room
        let timeline: Timeline
        let session: UUID
        let selection: UUID
        let threadSelection: UUID?
    }

    private func pendingSendContext(_ message: ChatMessage) throws -> PendingSendContext? {
        try assertDestination(message.roomID)
        _ = try requireClient()
        guard
            let current = (messages + threadMessages).first(where: {
                $0.roomID == message.roomID && $0.eventID == message.eventID
            }), current.sendState != "sent"
        else { return nil }
        guard current.senderID == user?.id else {
            throw MatrixServiceError.request("Only your own queued messages can be retried or cancelled.")
        }
        guard let itemID = eventIDs[message.eventID], case .transactionId = itemID else { return nil }
        let target: Timeline
        let threadToken: UUID?
        if let root = current.threadRootID {
            guard root == loadedThreadRootID, let threadTimeline else {
                throw MatrixServiceError.request("Open this message’s thread before changing its queued send.")
            }
            target = threadTimeline
            threadToken = threadSelection
        } else {
            target = try requireTimeline()
            threadToken = nil
        }
        let room = try requireRoom(message.roomID)
        guard room.membership() == .joined else {
            throw MatrixServiceError.request("Join this conversation before changing its queued messages.")
        }
        return PendingSendContext(
            itemID: itemID, room: room, timeline: target, session: sessionGeneration, selection: selection,
            threadSelection: threadToken)
    }

    private func performSendAction(_ context: PendingSendContext, message: ChatMessage, action: () async throws -> Void)
        async throws
    {
        let key = SendQueueMessageKey(roomID: message.roomID, messageID: message.eventID)
        guard pendingSendActions.insert(key).inserted else {
            throw MatrixServiceError.request("This queued message is already being updated.")
        }
        defer { if sessionGeneration == context.session { pendingSendActions.remove(key) } }
        do {
            try validateSendAction(context)
            try await action()
            try validateSendAction(context)
        } catch {
            try validateSendAction(context)
            throw error
        }
    }

    private func validateSendAction(_ context: PendingSendContext) throws {
        try Task.checkCancellation()
        guard sessionGeneration == context.session, selection == context.selection,
            context.threadSelection == nil || threadSelection == context.threadSelection
        else { throw CancellationError() }
        guard context.room.membership() == .joined else {
            throw MatrixServiceError.request("You are no longer a member of this conversation.")
        }
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
    private static let errorLogger = Logger(subsystem: "ai.nuanu.slatrix", category: "errors")
    static let connectionErrorText = "Can’t reach the server. Check your connection."

    static func safeError(_ error: Error) -> String {
        if let error = error as? AttachmentDeliveryError { return safeError(error.underlying) }
        if let error = error as? MatrixServiceError { return error.localizedDescription }
        if let error = error as? ForwardMessageError { return error.localizedDescription }
        if let error = error as? ForwardMessageReviewChanged { return error.localizedDescription }
        if let error = error as? ServerLogoutFailure { return error.message }
        if let error = error as? RoomCreationPartialFailure { return error.warning }
        if let error = error as? RoomDetailsPartialFailure { return error.warning }
        if let error = error as? SecureSessionStore.StoreError { return error.localizedDescription }
        if let error = error as? AttachmentDraftError { return error.localizedDescription }
        if let error = error as? MediaCaptionError { return error.localizedDescription }
        if let error = error as? RoomNotificationSaveFailure { return error.warning }
        if let error = error as? AccountNotificationDefaultsSaveFailure { return error.warning }
        if let error = error as? MatrixLinkError { return error.localizedDescription }
        if case .FailedSendingAttachment? = error as? RoomError {
            return "Couldn’t send the file. It’s still attached, so send again."
        }
        if (error as? URLError)?.code == .timedOut { return Self.connectionErrorText }
        let raw = String(describing: error).lowercased()
        if raw.contains("forbidden") { return "You don’t have permission to do that." }
        if raw.contains("unknown_token") || raw.contains("unknowntoken") || raw.contains("softlogout") {
            return "Your session expired. Sign in again."
        }
        if raw.contains("recovery") { return "That recovery key didn’t work. Check it and try again." }
        if raw.contains("connection") || raw.contains("network") || raw.contains("dns")
            || raw.contains("timedout") || raw.contains("timed out") || raw.contains("timeout")
        {
            return Self.connectionErrorText
        }
        Self.errorLogger.error(
            "Unexpected error: \(String(describing: type(of: error)), privacy: .public) — \(String(describing: error), privacy: .private)"
        )
        return "Something went wrong. Try again."
    }
}

extension MatrixService {
    /// Lists every room the account has through `listener`; nil when the list is already gone. One page of all of
    /// them, as Android asks for: a first page alone leaves out the older direct messages and channels of a busy
    /// account, though the sidebar lists them all.
    nonisolated static func observeAllRooms(_ rooms: RoomList, listener: RoomListEntriesListener)
        -> RoomListEntriesWithDynamicAdaptersResult?
    {
        let list = rooms.entriesWithDynamicAdapters(pageSize: .max, listener: listener)
        // The dynamic list emits nothing until a filter is set; false means the list is already gone.
        return list.controller().setFilter(kind: .all(filters: [])) ? list : nil
    }
}

extension MatrixService {
    /// Whether a message still exists. The SDK's event cache holds a message redacted once the redaction syncs, and the
    /// server answers with the redacted form; only that answer says no. A failed or unreadable answer keeps it.
    func messageExists(roomID: String, eventID: String) async -> Bool {
        guard let event = try? await requireRoom(roomID).loadOrFetchEvent(eventId: eventID) else { return true }
        return !MatrixMapping.isRedacted(event)
    }

    /// About a window of Activity rows. A question the event cache answers costs under a millisecond, one the server
    /// answers a round trip, and a pass asks one at a time, newest first.
    static let recheckLimit = 20

    /// Starts a pass over the copies of messages outside their timelines: Activity's unopened rows and the banners in
    /// Notification Center. Each message is asked about once, newest first, at most `recheckLimit` of them; a longer
    /// list is asked about in turns, those never asked about first, then those asked about longest ago. A message
    /// another pass is asking about is skipped. The pass ends at its bound, and its answers apply while the account
    /// stays the same.
    @discardableResult func recheckCopies() -> Task<Void, Never> {
        let session = sessionGeneration
        return Task {
            var copies: [(key: String, roomID: String, eventID: String, date: Date)] = []
            for banner in await notifications?.shown() ?? [] {
                let target = banner.target
                guard let eventID = target.eventID else { continue }
                copies.append((DesktopNotificationDelivery.key(target), target.roomID, eventID, banner.date))
            }
            guard session == sessionGeneration else { return }
            for row in activity.items where row.kind == .message && !row.opened {
                guard let eventID = row.eventID else { continue }
                copies.append((row.id, row.roomID, eventID, row.timestamp))
            }
            var seen = Set<String>()
            copies = copies.sorted { $0.date > $1.date }.filter { seen.insert($0.key).inserted }
            askedInPass = askedInPass.filter { seen.contains($0.key) }
            passes += 1
            let pass = passes
            // Never asked first, then those asked longest ago; newest first within each.
            let turn = copies.enumerated().sorted {
                (askedInPass[$0.element.key] ?? 0, $0.offset) < (askedInPass[$1.element.key] ?? 0, $1.offset)
            }
            for copy in turn.map(\.element).prefix(Self.recheckLimit) {
                guard asking.insert(copy.key).inserted else { continue }
                askedInPass[copy.key] = pass
                let exists = await messageExists(roomID: copy.roomID, eventID: copy.eventID)
                guard session == sessionGeneration else { return }
                asking.remove(copy.key)
                if !exists { messagesGone([copy.key]) }
            }
        }
    }

    /// Reconciles unopened Activity items (including thread replies and reactions) against the SDK's synced read
    /// receipts so messages read on another device clear automatically without manual intervention.
    @discardableResult func reconcileActivityReceipts(roomIDs: Set<String>? = nil) -> Task<Void, Never> {
        guard client != nil, user?.id != nil else { return Task {} }
        if let roomIDs {
            pendingReceiptRoomIDs.formUnion(roomIDs)
        } else {
            pendingReceiptAll = true
        }
        if let running = activityReceiptTask { return running }
        let session = sessionGeneration
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.sessionGeneration == session { self.activityReceiptTask = nil }
            }
            while let self, self.sessionGeneration == session, !Task.isCancelled,
                self.pendingReceiptAll || !self.pendingReceiptRoomIDs.isEmpty
            {
                let targetRoomIDs: Set<String>? = self.pendingReceiptAll ? nil : self.pendingReceiptRoomIDs
                self.pendingReceiptAll = false
                self.pendingReceiptRoomIDs = []
                guard let client = self.client, let ownUserID = self.user?.id else { return }
                let pending = self.activity.items.filter { item in
                    !item.opened && item.kind != .invite && (targetRoomIDs?.contains(item.roomID) ?? true)
                }
                guard !pending.isEmpty else { continue }
                let byRoom = Dictionary(grouping: pending, by: \.roomID)
                let knownTimestamps = self.receiptEventTimestamps
                let result = await Self.scanActivityReceipts(
                    client: client, ownUserID: ownUserID, byRoom: byRoom, knownTimestamps: knownTimestamps)
                guard self.sessionGeneration == session, !Task.isCancelled else { return }
                self.recordReceiptEventTimestamps(result.timestamps)
                if !result.seenIDs.isEmpty {
                    let seenIDs = result.seenIDs
                    let withdrawKeys = result.withdrawKeys
                    let openedNow = self.markActivitySeen(fromReceipt: true) { seenIDs.contains($0.id) }
                    let replies = Dictionary(grouping: openedNow.filter { $0.threadRootID != nil }, by: \.roomID)
                    for (roomID, items) in replies {
                        var roots: [(rootID: String, cutoff: Date, eventID: String?)] = []
                        for item in items {
                            guard let rootID = item.threadRootID else { continue }
                            let eventID = item.receiptEventID ?? item.eventID
                            self.threadFeed.markThreadRead(
                                roomID: roomID, rootID: rootID, eventID: eventID,
                                acknowledgedAt: item.timestamp, deferPublish: true)
                            roots.append((rootID, item.timestamp, eventID))
                        }
                        self.markLocalThreadRootsRead(roomID: roomID, roots: roots, clearVisibleRoots: true)
                    }
                    if !replies.isEmpty { self.threadFeed.finishBulkThreadReads(roomIDs: Set(replies.keys)) }
                    if let notifications = self.notifications {
                        Task { await notifications.withdraw(withdrawKeys) }
                    }
                }
                for roomID in byRoom.keys { self.reconcileLocalMentions(in: roomID) }
            }
        }
        activityReceiptTask = task
        return task
    }

    private nonisolated static func scanActivityReceipts(
        client: Client, ownUserID: String, byRoom: [String: [ActivityItem]], knownTimestamps: [String: UInt64]
    ) async -> (seenIDs: Set<String>, withdrawKeys: Set<String>, timestamps: [String: UInt64]) {
        var covered = Set<String>()
        var withdrawKeys = Set<String>()
        var discoveredTimestamps: [String: UInt64] = [:]
        for (roomID, items) in byRoom {
            guard !Task.isCancelled else { break }
            guard let room = try? client.getRoom(roomId: roomID) else { continue }
            var attempted = Set<String>()
            let unthreaded = await loadResolvedReceipts(
                room: room, roomID: roomID, thread: .unthreaded, ownUserID: ownUserID,
                knownTimestamps: knownTimestamps, discovered: &discoveredTimestamps, attempted: &attempted)
            let needsMain = items.contains { $0.threadRootID == nil }
            let main =
                needsMain
                ? await loadResolvedReceipts(
                    room: room, roomID: roomID, thread: .main, ownUserID: ownUserID,
                    knownTimestamps: knownTimestamps, discovered: &discoveredTimestamps, attempted: &attempted)
                : []
            var threads: [String: [ResolvedReceipt]] = [:]
            for rootID in Set(items.compactMap(\.threadRootID)) {
                threads[rootID] = await loadResolvedReceipts(
                    room: room, roomID: roomID, thread: .thread(threadRootEventId: rootID), ownUserID: ownUserID,
                    knownTimestamps: knownTimestamps, discovered: &discoveredTimestamps, attempted: &attempted)
            }
            for item in items {
                let specific = item.threadRootID.flatMap { threads[$0] } ?? (item.threadRootID == nil ? main : [])
                let coveredByAny = (unthreaded + specific).contains {
                    ActivityBadge.isCoveredByReceipt(
                        item, receiptEventID: $0.eventID, receiptTimestampMs: $0.timestamp)
                }
                if coveredByAny {
                    covered.insert(item.id)
                    withdrawKeys.insert(item.id)
                    if let eventID = item.eventID {
                        withdrawKeys.insert(ActivityService.key(roomID: item.roomID, eventID: eventID))
                    }
                }
            }
        }
        return (covered, withdrawKeys, discoveredTimestamps)
    }

    private struct ThreadSummaryCandidate: Sendable {
        let rootID: String
        let rootIsOwn: Bool
        let hasNotifiedActivity: Bool
        let lastReply: ThreadReply
        let localRead: LocalThreadReadCutoff?
    }

    /// Computes which participated thread summaries in the open conversation have replies newer than stored receipts.
    func refreshUnreadThreads(force: Bool = false) {
        guard let roomID = selectedRoomID, let ownUserID = user?.id, let client, !isPreview, connectionStopTask == nil
        else {
            unreadThreadsTask?.cancel()
            unreadThreadsTask = nil
            lastUnreadThreadsKey = nil
            activeUnreadThreadsFingerprint = nil
            pendingUnreadThreadsForce = false
            if !unreadThreadRootIDs.isEmpty { unreadThreadRootIDs = [] }
            return
        }
        let isDirect = rooms.first(where: { $0.id == roomID })?.isDirect ?? false
        let knownParticipated = threadParticipationKeys()
        var candidates: [ThreadSummaryCandidate] = []
        var keyParts: [String] = [roomID, ownUserID, isDirect ? "dm" : "ch"]
        for message in messages {
            guard (message.replyCount ?? 0) > 0, let reply = message.lastReply,
                UnreadNavigation.isRemoteEventID(message.eventID), reply.senderID != ownUserID
            else { continue }
            let rootKey = ActivityService.key(roomID: roomID, eventID: message.eventID)
            let localRead = locallyReadThreadRoots[rootKey]
            let rootIsOwn = message.senderID == ownUserID
            let hasNotified = knownParticipated.contains(rootKey)
            candidates.append(
                ThreadSummaryCandidate(
                    rootID: message.eventID, rootIsOwn: rootIsOwn, hasNotifiedActivity: hasNotified, lastReply: reply,
                    localRead: localRead))
            let replyMs = ActivityBadge.milliseconds(for: reply.timestamp)
            let localMs = localRead.map { String(ActivityBadge.milliseconds(for: $0.cutoff)) } ?? "-"
            let replyID = reply.eventID ?? ""
            let localID = localRead?.eventID ?? ""
            keyParts.append(
                "\(message.eventID):\(rootIsOwn ? 1 : 0):\(hasNotified ? 1 : 0):\(replyID):\(replyMs):\(localMs):\(localID)"
            )
        }
        guard !candidates.isEmpty else {
            unreadThreadsTask?.cancel()
            unreadThreadsTask = nil
            lastUnreadThreadsKey = nil
            activeUnreadThreadsFingerprint = nil
            pendingUnreadThreadsForce = false
            if !unreadThreadRootIDs.isEmpty { unreadThreadRootIDs = [] }
            return
        }
        let fingerprint = keyParts.joined(separator: "|")
        if !force, fingerprint == lastUnreadThreadsKey { return }
        if unreadThreadsTask != nil {
            if activeUnreadThreadsFingerprint == fingerprint {
                // Coalesce repeated room-info bursts behind the running scan instead of restarting it.
                if force { pendingUnreadThreadsForce = true }
                return
            }
            unreadThreadsTask?.cancel()
        }
        lastUnreadThreadsKey = fingerprint
        activeUnreadThreadsFingerprint = fingerprint
        pendingUnreadThreadsForce = false
        let session = sessionGeneration
        let knownTimestamps = receiptEventTimestamps
        unreadThreadsTask = Task { @MainActor [weak self] in
            let result = await Self.scanUnreadThreadRoots(
                client: client, roomID: roomID, isDirect: isDirect, ownUserID: ownUserID, candidates: candidates,
                knownTimestamps: knownTimestamps)
            guard let self, self.sessionGeneration == session, !Task.isCancelled, self.selectedRoomID == roomID,
                self.lastUnreadThreadsKey == fingerprint
            else { return }
            self.unreadThreadsTask = nil
            self.activeUnreadThreadsFingerprint = nil
            self.recordReceiptEventTimestamps(result.timestamps)
            if result.unread != self.unreadThreadRootIDs { self.unreadThreadRootIDs = result.unread }
            if self.pendingUnreadThreadsForce {
                self.pendingUnreadThreadsForce = false
                self.refreshUnreadThreads(force: true)
            }
        }
    }

    private nonisolated static func scanUnreadThreadRoots(
        client: Client, roomID: String, isDirect: Bool, ownUserID: String, candidates: [ThreadSummaryCandidate],
        knownTimestamps: [String: UInt64]
    ) async -> (unread: Set<String>, timestamps: [String: UInt64]) {
        guard let room = try? client.getRoom(roomId: roomID) else { return ([], [:]) }
        let unthreadedPub = try? await room.loadUserReceipt(
            receiptType: .read, thread: .unthreaded, userId: ownUserID)
        let unthreadedPriv = try? await room.loadUserReceipt(
            receiptType: .readPrivate, thread: .unthreaded, userId: ownUserID)
        let unthreadedIDs = [unthreadedPub?.eventId, unthreadedPriv?.eventId].compactMap { $0 }

        // Fetch per-thread receipts concurrently in bounded batches, then resolve unknown receipt event timestamps once.
        let threadReceiptsByRoot = await withTaskGroup(
            of: (String, [String]).self, returning: [String: [String]].self
        ) { group in
            var cursor = 0
            func addNext() {
                guard cursor < candidates.count, !Task.isCancelled else { return }
                let rootID = candidates[cursor].rootID
                cursor += 1
                group.addTask {
                    guard !Task.isCancelled else { return (rootID, []) }
                    let thread = ReceiptThread.thread(threadRootEventId: rootID)
                    let pub = try? await room.loadUserReceipt(receiptType: .read, thread: thread, userId: ownUserID)
                    let priv = try? await room.loadUserReceipt(
                        receiptType: .readPrivate, thread: thread, userId: ownUserID)
                    return (rootID, [pub?.eventId, priv?.eventId].compactMap { $0 })
                }
            }
            for _ in 0..<min(6, candidates.count) { addNext() }
            var collected: [String: [String]] = [:]
            collected.reserveCapacity(candidates.count)
            for await (rootID, ids) in group {
                if !ids.isEmpty { collected[rootID] = ids }
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
            return collected
        }
        guard !Task.isCancelled else { return ([], [:]) }

        var unknownEventIDs = Set<String>()
        for id in unthreadedIDs where knownTimestamps["\(roomID)\0\(id)"] == nil { unknownEventIDs.insert(id) }
        for ids in threadReceiptsByRoot.values {
            for id in ids where knownTimestamps["\(roomID)\0\(id)"] == nil { unknownEventIDs.insert(id) }
        }
        let discoveredTimestamps: [String: UInt64]
        if unknownEventIDs.isEmpty {
            discoveredTimestamps = [:]
        } else {
            let list = Array(unknownEventIDs)
            discoveredTimestamps = await withTaskGroup(
                of: (String, UInt64?).self, returning: [String: UInt64].self
            ) { group in
                var cursor = 0
                func addNext() {
                    guard cursor < list.count, !Task.isCancelled else { return }
                    let eventID = list[cursor]
                    cursor += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (eventID, nil) }
                        let ts = try? await room.loadOrFetchEvent(eventId: eventID).timestamp()
                        return (eventID, ts)
                    }
                }
                for _ in 0..<min(6, list.count) { addNext() }
                var resolved: [String: UInt64] = [:]
                for await (eventID, ts) in group {
                    if let ts { resolved["\(roomID)\0\(eventID)"] = ts }
                    if Task.isCancelled { group.cancelAll() } else { addNext() }
                }
                return resolved
            }
        }
        func maxTimestamp(for eventIDs: [String]) -> UInt64? {
            eventIDs.compactMap { id in
                let cacheKey = "\(roomID)\0\(id)"
                return discoveredTimestamps[cacheKey] ?? knownTimestamps[cacheKey]
            }.max()
        }
        let unthreadedMs = maxTimestamp(for: unthreadedIDs)
        var unread = Set<String>()
        for candidate in candidates {
            let threadIDs = threadReceiptsByRoot[candidate.rootID] ?? []
            let participated = ThreadFeedMapping.isParticipated(
                roomID: roomID, isDirect: isDirect, rootID: candidate.rootID, rootIsOwn: candidate.rootIsOwn,
                latestIsOwn: false, hasThreadReceipt: !threadIDs.isEmpty,
                knownParticipated: candidate.hasNotifiedActivity
                    ? [ActivityService.key(roomID: roomID, eventID: candidate.rootID)] : [])
            guard participated else { continue }
            let threadMs = maxTimestamp(for: threadIDs)
            let receiptEventIDs = Set(unthreadedIDs).union(threadIDs)
            if ThreadReadPolicy.isSummaryUnread(
                lastReply: candidate.lastReply, ownUserID: ownUserID, threadReceiptMs: threadMs,
                unthreadedReceiptMs: unthreadedMs, locallyReadAt: candidate.localRead?.cutoff,
                receiptEventIDs: receiptEventIDs, locallyReadEventID: candidate.localRead?.eventID)
            {
                unread.insert(candidate.rootID)
            }
        }
        return (unread, discoveredTimestamps)
    }

    /// Deleted messages, by Activity key, leave Activity and Notification Center.
    func messagesGone(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        activity.remove(keys)
        guard let notifications else { return }
        Task { await notifications.withdraw(keys) }
    }

    private nonisolated static let activityBackfillCooldown: TimeInterval = 30
    /// Ephemeral session with no URL cache or cookies so `/notifications` previews and tokens never persist to disk.
    private nonisolated static let ephemeralNotificationSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    /// Backfills Activity from `/_matrix/client/v3/notifications` so messages received while offline, before launch,
    /// or dropped by Sliding Sync's timeline limit still appear with decrypted previews and thread context.
    func backfillActivityNotifications(force: Bool = false) {
        guard let client, user?.id != nil, roomsLoaded, !isPreview, connectionStopTask == nil else { return }
        if !force, let last = lastActivityBackfillAt,
            Date().timeIntervalSince(last) < Self.activityBackfillCooldown
        {
            return
        }
        if force {
            activityBackfillTask?.cancel()
            activityBackfillTask = nil
        } else if activityBackfillTask != nil {
            return
        }
        let session = sessionGeneration
        let knownIDs = Set(activity.items.filter { $0.body != ActivityService.encryptedPlaceholder }.map(\.id))
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.sessionGeneration == session { self.activityBackfillTask = nil }
            }
            guard let entries = await Self.fetchServerNotifications(client: client, knownIDs: knownIDs),
                let self, self.sessionGeneration == session, !Task.isCancelled
            else { return }
            self.lastActivityBackfillAt = Date()
            await self.ingestServerNotifications(entries)
        }
        activityBackfillTask = task
    }

    /// Hydrates parsed server notification entries through the room event cache (decrypting E2EE events) and records
    /// them into Activity without firing desktop banners.
    func ingestServerNotifications(_ entries: [ServerNotificationEntry]) async {
        guard let client, let ownUserID = user?.id, !entries.isEmpty else { return }
        let session = sessionGeneration
        let joinedRooms = Dictionary(
            rooms.filter { $0.membership == "join" && !$0.isSpace }.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first })
        let unseen = entries.filter { entry in
            entry.senderID != ownUserID && joinedRooms[entry.roomID] != nil
                && activity.needsHydration(id: ActivityService.key(roomID: entry.roomID, eventID: entry.eventID))
        }
        guard !unseen.isEmpty else { return }
        let hydrated = await Self.hydrateServerNotifications(
            entries: unseen, client: client, roomNames: joinedRooms, ownUserID: ownUserID)
        guard sessionGeneration == session, !Task.isCancelled, !hydrated.isEmpty else { return }
        var reconcileRooms = Set<String>()
        let beforeKeys = threadParticipationKeys()
        for var item in hydrated {
            item.allowsNativeNotification = false
            if activity.recordBackfilled(item), !item.opened { reconcileRooms.insert(item.roomID) }
        }
        let afterKeys = threadParticipationKeys()
        if afterKeys != beforeKeys {
            threadFeed.updateNotifiedThreads(afterKeys)
            refreshUnreadThreads()
        }
        if !reconcileRooms.isEmpty { await reconcileActivityReceipts(roomIDs: reconcileRooms).value }
    }

    /// Busy rooms can push a mention out of the general notification pages before Activity opens.
    func unreadMention(in roomID: String) async -> ActivityItem? {
        func known() -> ActivityItem? {
            // Reading to a message also covers earlier messages in its timeline. Start at the oldest known one.
            activity.items.last { $0.roomID == roomID && $0.hasMention && !$0.opened && $0.eventID != nil }
        }
        if let item = known() { return item }
        let session = sessionGeneration
        guard let client, !isPreview else { return nil }
        var cursor: String?
        var visited = Set<String>()
        // A jump may need to look past the entire deduplication window. Stop once hydration actually
        // produces an unread target, not just when the server returns a candidate.
        for _ in 0..<24 {
            guard let page = await Self.notificationPage(client: client, cursor: cursor, highlightsOnly: true),
                session == sessionGeneration, !Task.isCancelled,
                rooms.contains(where: { $0.id == roomID && $0.membership == "join" && $0.mentions > 0 })
            else { return nil }
            await ingestServerNotifications(page.entries.filter { $0.roomID == roomID && $0.hasHighlight })
            guard session == sessionGeneration, !Task.isCancelled else { return nil }
            if let item = known() { return item }
            guard let token = page.nextToken, page.hasRawItems, visited.insert(token).inserted else { break }
            cursor = token
        }
        return nil
    }

    private nonisolated static func fetchServerNotifications(
        client: Client, knownIDs: Set<String>
    ) async -> [ServerNotificationEntry]? {
        var allEntries: [ServerNotificationEntry] = []
        var cursor: String?
        // Keep automatic backfill bounded to the latest 150 notifications.
        for _ in 0..<3 {
            guard let page = await notificationPage(client: client, cursor: cursor, highlightsOnly: false)
            else { return allEntries.isEmpty ? nil : allEntries }
            allEntries.append(contentsOf: page.entries)
            let allPageKnown =
                !page.entries.isEmpty
                && page.entries.allSatisfy {
                    knownIDs.contains(ActivityService.key(roomID: $0.roomID, eventID: $0.eventID))
                }
            guard let token = page.nextToken, page.hasRawItems, !allPageKnown else { break }
            cursor = token
        }
        return allEntries
    }

    private nonisolated static func notificationPage(client: Client, cursor: String?, highlightsOnly: Bool) async
        -> (entries: [ServerNotificationEntry], nextToken: String?, hasRawItems: Bool)?
    {
        guard let session = try? client.session(), var baseURL = URL(string: session.homeserverUrl) else { return nil }
        baseURL.append(path: "_matrix/client/v3/notifications")
        guard !Task.isCancelled else { return nil }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var query = [URLQueryItem(name: "limit", value: "50")]
        if highlightsOnly { query.append(URLQueryItem(name: "only", value: "highlight")) }
        if let nextToken = cursor { query.append(URLQueryItem(name: "from", value: nextToken)) }
        components.queryItems = query
        guard let targetURL = components.url else { return nil }
        var request = URLRequest(url: targetURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 15
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await ephemeralNotificationSession.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return ActivityService.parseServerNotificationsPage(data)
    }

    private actor HydrationMemberCache {
        private var cache: [String: (name: String, avatar: String?)] = [:]
        func lookup(room: Room, roomID: String, userID: String) async -> (name: String, avatar: String?) {
            let cacheKey = "\(roomID)\0\(userID)"
            if let cached = cache[cacheKey] { return cached }
            let info: (name: String, avatar: String?)
            if let member = try? await room.member(userId: userID) {
                info = (
                    DisplayNames.name(userID, member: member.displayName, ambiguous: member.isNameAmbiguous),
                    member.avatarUrl
                )
            } else {
                info = (DisplayNames.name(userID, member: nil, ambiguous: false), nil)
            }
            cache[cacheKey] = info
            return info
        }
    }

    private nonisolated static func hydrateServerNotifications(
        entries: [ServerNotificationEntry], client: Client, roomNames: [String: String], ownUserID: String
    ) async -> [ActivityItem] {
        let memberCache = HydrationMemberCache()
        return await withTaskGroup(of: (Int, ActivityItem?).self, returning: [ActivityItem].self) { group in
            var cursor = 0
            func addNext() {
                guard cursor < entries.count, !Task.isCancelled else { return }
                let index = cursor
                let entry = entries[index]
                cursor += 1
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil) }
                    let item = await Self.hydrateOneServerNotification(
                        entry: entry, client: client, roomNames: roomNames, ownUserID: ownUserID,
                        memberCache: memberCache)
                    return (index, item)
                }
            }
            for _ in 0..<min(6, entries.count) { addNext() }
            var indexed: [(Int, ActivityItem)] = []
            indexed.reserveCapacity(entries.count)
            for await (index, item) in group {
                if let item { indexed.append((index, item)) }
                if Task.isCancelled { group.cancelAll() } else { addNext() }
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private nonisolated static func hydrateOneServerNotification(
        entry: ServerNotificationEntry, client: Client, roomNames: [String: String], ownUserID: String,
        memberCache: HydrationMemberCache
    ) async -> ActivityItem? {
        guard let roomName = roomNames[entry.roomID],
            let room = try? client.getRoom(roomId: entry.roomID),
            room.membership() == .joined
        else { return nil }
        let sender = await memberCache.lookup(room: room, roomID: entry.roomID, userID: entry.senderID)
        let isEncrypted = entry.eventType == "m.room.encrypted"
        var editedOriginalRoot: String?
        if let editedEventID = entry.editedEventID,
            let original = try? await room.loadOrFetchEvent(eventId: editedEventID)
        {
            // Never restore text of a redacted message through its edit event.
            if MatrixMapping.isRedacted(original) { return nil }
            editedOriginalRoot = original.threadRootEventId()
        }
        if let event = try? await room.loadOrFetchEvent(eventId: entry.eventID) {
            let mentioned = ActivityService.mentionedIDs(event)
            var names: [String: String] = [:]
            for mentionedID in mentioned {
                let member = await memberCache.lookup(room: room, roomID: entry.roomID, userID: mentionedID)
                names[mentionedID] = member.name
            }
            let editBodyOverride: (body: String, formatted: FormattedBody?)? =
                entry.editedEventID != nil
                ? entry.body.map { ($0, entry.formattedBody.map { FormattedBody(format: .html, body: $0) }) }
                : nil
            let resolvedThreadRoot = event.threadRootEventId() ?? editedOriginalRoot ?? entry.threadRootID
            // Synapse's `/notifications` `read` flag is room-level; let thread-specific receipt reconciliation decide
            // thread replies so reading another thread never hides this one.
            let initialOpened = resolvedThreadRoot == nil ? entry.read : false
            guard
                let built = ActivityService.timelineItem(
                    from: event, roomID: entry.roomID, roomName: roomName, ownUserID: ownUserID,
                    senderName: sender.name, avatarURL: sender.avatar, hasMention: entry.hasHighlight,
                    threadRootID: resolvedThreadRoot,
                    reactionKey: entry.reactionKey ?? "", names: names, opened: initialOpened,
                    detectEncryptedMention: isEncrypted, targetEventID: entry.editedEventID,
                    bodyOverride: editBodyOverride)
            else { return nil }
            // Encrypted edits are kept only if decryption revealed a mention.
            if entry.editedEventID != nil, isEncrypted, !built.hasMention { return nil }
            return built
        }
        // Fall back to plaintext fields from the server notification only when the event wasn't encrypted.
        guard !isEncrypted else { return nil }
        let timestamp = Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000)
        if entry.eventType == "m.reaction", let targetID = entry.reactionTargetID {
            let reactionBody =
                entry.reactionKey.map { $0.isEmpty ? "Reacted to a message" : "Reacted \($0)" }
                ?? "Reacted to a message"
            return ActivityItem(
                id: ActivityService.key(roomID: entry.roomID, eventID: entry.eventID), roomID: entry.roomID,
                eventID: targetID, roomName: roomName, senderID: entry.senderID, senderName: sender.name,
                body: reactionBody, timestamp: timestamp, hasMention: false, threadRootID: nil,
                kind: .reaction, avatarURL: sender.avatar, allowsNativeNotification: false, opened: entry.read)
        }
        if entry.eventType == "m.room.message", let rawBody = entry.body {
            let formatted = entry.formattedBody.map { FormattedBody(format: .html, body: $0) }
            let preview = ActivityService.previewBody(
                rawBody, formatted: formatted, reply: entry.inReplyToID != nil)
            let resolvedEventID = entry.editedEventID ?? entry.eventID
            let receiptEventID = entry.editedEventID != nil ? entry.eventID : nil
            let resolvedThreadRoot = editedOriginalRoot ?? entry.threadRootID
            let initialOpened = resolvedThreadRoot == nil ? entry.read : false
            return ActivityItem(
                id: ActivityService.key(roomID: entry.roomID, eventID: entry.eventID), roomID: entry.roomID,
                eventID: resolvedEventID, receiptEventID: receiptEventID, roomName: roomName,
                senderID: entry.senderID, senderName: sender.name, body: preview, timestamp: timestamp,
                hasMention: entry.hasHighlight, threadRootID: resolvedThreadRoot, kind: .message,
                avatarURL: sender.avatar, allowsNativeNotification: false, opened: initialOpened)
        }
        return nil
    }
}
