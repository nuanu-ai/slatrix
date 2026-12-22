import Foundation
import MatrixRustSDK

struct AgentMessage: Codable, Sendable {
    let id: String
    let sender: String
    let time: String
    /// The Matrix message type, such as `m.image`, or `m.room.encrypted` when this account can't read the message.
    let type: String
    let body: String
    /// The message that started the thread this one is in.
    var thread: String?

    init(_ message: ChatMessage) {
        id = message.id
        sender = message.senderID
        time = message.timestamp.formatted(.iso8601)
        type = message.kind
        body = message.body
        thread = message.threadRootID
    }
}

enum AgentRoom {
    static func read(_ room: Room, thread: String? = nil, limit: Int) async throws -> [AgentMessage] {
        guard limit > 0 else { return [] }
        let configuration = TimelineConfiguration(
            focus: thread.map { .thread(rootEventId: $0) } ?? .live(hideThreadedEvents: false), filter: .all,
            internalIdPrefix: nil,
            dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false)
        let timeline = try await room.timelineWithConfiguration(configuration: configuration)
        // A new subscription starts with a snapshot. The old subscription may still be delivering the page's diffs.
        func snapshot() async -> [AgentMessage] {
            let collector = TimelineCollector()
            let handle = await timeline.addListener(listener: collector)
            defer { handle.cancel() }
            return collector.snapshot.compactMap { item in
                guard let event = item.asEvent(), event.isRemote,
                    let message = MatrixMapping.message(event, roomID: room.id(), ownUserID: nil), !message.isRedacted
                else { return nil }
                return AgentMessage(message)
            }
        }

        let pageSize = UInt16(min(max(limit, 20), 100))
        var messages = await snapshot()
        // Bound work when a busy channel contains mostly membership changes.
        var reachedStart = false
        for _ in 0..<20 {
            guard messages.count < limit, !reachedStart else { break }
            try Task.checkCancellation()
            reachedStart = try await timeline.paginateBackwards(numEvents: pageSize)
            messages = await snapshot()
        }
        try Task.checkCancellation()
        guard reachedStart || messages.count >= limit else {
            throw MatrixServiceError.request("History incomplete. Try a smaller limit.")
        }
        return Array(messages.suffix(limit))
    }

    static func send(_ text: String, thread: String? = nil, to room: Room) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let content = String(decoding: try encoder.encode(Content(text, thread: thread)), as: UTF8.self)
        do {
            return try await room.sendRaw(eventType: "m.room.message", content: content)
        } catch {
            // Only these say the server turned the message down. After anything else it may still have arrived.
            if case .MatrixApi(let kind, _, _, _)? = error as? ClientError {
                switch kind {
                case .forbidden, .tooLarge, .limitExceeded, .unknownToken:
                    throw MatrixServiceError.request(await MatrixService.safeError(error))
                default: break
                }
            }
            throw AgentCommand.unknownDelivery
        }
    }

    private struct Content: Encodable {
        struct Mentions: Encodable {
            let userIDs: [String]
            enum CodingKeys: String, CodingKey { case userIDs = "user_ids" }
        }
        struct Reply: Encodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "event_id" }
        }
        struct Relation: Encodable {
            let type = "m.thread"
            let root: String
            let fallback = true
            let reply: Reply
            enum CodingKeys: String, CodingKey {
                case type = "rel_type"
                case root = "event_id"
                case fallback = "is_falling_back"
                case reply = "m.in_reply_to"
            }
        }
        let msgtype = "m.text"
        let body: String
        var format: String?
        var html: String?
        let mentions: Mentions
        let relation: Relation?
        enum CodingKeys: String, CodingKey {
            case msgtype, body, format
            case html = "formatted_body"
            case mentions = "m.mentions"
            case relation = "m.relates_to"
        }

        /// The text goes out as written; only the people it names in full are linked and notified.
        init(_ text: String, thread: String?) {
            let message = ComposerFormat.message(draft: ComposerFormat.draft(plain: text))
            body = text
            mentions = Mentions(userIDs: message.mentions.filter(MatrixID.isUser))
            if !mentions.userIDs.isEmpty {
                format = "org.matrix.custom.html"
                html = message.html
            }
            relation = thread.map { Relation(root: $0, reply: Reply(id: $0)) }
        }
    }
}

private final class TimelineCollector: TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TimelineItem] = []
    var snapshot: [TimelineItem] { lock.withLock { items } }

    func onUpdate(diff: [TimelineDiff]) {
        _ = lock.withLock { items.apply(diff.map(\.change)) }
    }
}
