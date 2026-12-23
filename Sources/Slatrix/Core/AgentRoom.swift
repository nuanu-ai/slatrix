import Foundation
import MatrixRustSDK

struct AgentMessage: Codable, Sendable {
    let id: String
    let sender: String
    let name: String
    let time: String
    /// The Matrix message type, such as `m.image`, or `m.room.encrypted` when this account can't read the message.
    let type: String
    let body: String
    /// The message that started the thread this one is in.
    var thread: String?

    init(_ message: ChatMessage) {
        id = message.id
        sender = message.senderID
        name = message.senderName
        time = message.timestamp.formatted(.iso8601)
        type = message.kind
        body = message.body
        thread = message.threadRootID
    }
}

enum AgentRoom {
    /// The newest messages, or the first ones after the message `after`. Either way the oldest comes first.
    static func read(
        _ room: Room, thread: String? = nil, after: String? = nil, limit: Int
    ) async throws -> [AgentMessage] {
        guard limit > 0 else { return [] }
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        func open() async throws -> Timeline {
            try await room.timelineWithConfiguration(
                configuration: TimelineConfiguration(
                    focus: root.map { .thread(rootEventId: $0) } ?? .live(hideThreadedEvents: false), filter: .all,
                    internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false))
        }
        func messages(in timeline: Timeline) async -> [ChatMessage] {
            let collector = TimelineCollector()
            let handle = await timeline.addListener(listener: collector)
            defer { handle.cancel() }
            return collector.snapshot.compactMap { item in
                guard let event = item.asEvent(), event.isRemote else { return nil }
                return MatrixMapping.message(event, roomID: room.id(), ownUserID: nil)
            }
        }
        // A deleted message isn't listed, but reading can still go on from it.
        func enough(_ found: [ChatMessage]) -> Bool {
            if let after { return found.contains { $0.id == after } }
            return found.count { !$0.isRedacted } >= limit
        }

        let pageSize = UInt16(after == nil ? min(max(limit, 20), 100) : 100)
        var timeline = try await open()
        var found = await messages(in: timeline)
        // Bound work when a busy channel contains mostly membership changes.
        var reachedStart = false
        for _ in 0..<20 {
            guard !enough(found), !reachedStart else { break }
            try Task.checkCancellation()
            reachedStart = try await timeline.paginateBackwards(numEvents: pageSize)
            if reachedStart {
                // The last page reaches this timeline a moment later. A new one has all of it, once asked for more
                // than the newest items it starts with.
                timeline = try await open()
                reachedStart = try await timeline.paginateBackwards(numEvents: .max)
            }
            found = await messages(in: timeline)
        }
        try Task.checkCancellation()
        if let after {
            guard let seen = found.firstIndex(where: { $0.id == after }) else {
                throw MatrixServiceError.request(
                    reachedStart
                        ? "Couldn’t find the message to read after in this channel."
                        : "The message to read after is too far back. Read without --after.")
            }
            return found[(seen + 1)...].filter { !$0.isRedacted }.suffix(limit).map(AgentMessage.init)
        }
        guard reachedStart || enough(found) else {
            throw MatrixServiceError.request("History incomplete. Try a smaller limit.")
        }
        return found.filter { !$0.isRedacted }.suffix(limit).map(AgentMessage.init)
    }

    /// The thread a message is in or can start. Matrix ignores a reply to another channel's message and shows it on
    /// its own, so the message has to be here.
    private static func threadRoot(_ id: String, in room: Room) async throws -> String {
        guard let event = try? await room.loadOrFetchEvent(eventId: id) else {
            throw MatrixServiceError.request("Couldn’t find that thread in this channel.")
        }
        return event.threadRootEventId() ?? id
    }

    /// `validate` runs once the thread is found, right before the message goes out.
    static func send(
        _ text: String, thread: String? = nil, to room: Room, validate: @MainActor () throws -> Void = {}
    ) async throws -> String {
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        try await validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let content = String(
            decoding: try encoder.encode(Content(text, thread: root, replyingTo: thread)), as: UTF8.self)
        do {
            return try await room.sendRaw(eventType: "m.room.message", content: content)
        } catch {
            // Only these say the server turned the message down. After anything else it may still have arrived.
            if case .MatrixApi(let kind, _, _, _)? = error as? ClientError {
                switch kind {
                case .forbidden: throw MatrixServiceError.request("Not sent. This account can’t post here.")
                case .tooLarge: throw MatrixServiceError.request("Not sent. The message is too long.")
                case .limitExceeded:
                    throw MatrixServiceError.request("Not sent. Too many messages at once. Try again in a moment.")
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

        init(_ text: String, thread: String?, replyingTo reply: String?) {
            let message = AgentMarkdown(text)
            body = text
            html = message.html
            format = html == nil ? nil : "org.matrix.custom.html"
            mentions = Mentions(userIDs: message.mentions)
            relation = thread.map { Relation(root: $0, reply: Reply(id: reply ?? $0)) }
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
