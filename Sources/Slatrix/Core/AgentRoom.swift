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
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        func open() async throws -> Timeline {
            try await room.timelineWithConfiguration(
                configuration: TimelineConfiguration(
                    focus: root.map { .thread(rootEventId: $0) } ?? .live(hideThreadedEvents: false), filter: .all,
                    internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false))
        }
        func messages(in timeline: Timeline) async -> [AgentMessage] {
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
        var timeline = try await open()
        var found = await messages(in: timeline)
        // Bound work when a busy channel contains mostly membership changes.
        var reachedStart = false
        for _ in 0..<20 {
            guard found.count < limit, !reachedStart else { break }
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
        guard reachedStart || found.count >= limit else {
            throw MatrixServiceError.request("History incomplete. Try a smaller limit.")
        }
        return Array(found.suffix(limit))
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

        /// Only punctuation may come between the space before an ID and the ID, so none is found inside a link or an
        /// address like `git@host:path`.
        private static let people = try? NSRegularExpression(
            pattern: #"(?<=(?:^|\s)\p{P}{0,8})"# + MatrixID.userPattern)

        /// The text goes out as written; only the people it names in full are linked and notified.
        init(_ text: String, thread: String?, replyingTo reply: String?) {
            body = text
            var markup = ""
            var people: Set<String> = []
            var end = text.startIndex
            for match in Self.people?.matches(in: text, range: NSRange(end..., in: text)) ?? [] {
                guard let range = Range(match.range, in: text) else { continue }
                let id = String(text[range])
                people.insert(id)
                markup += ComposerFormat.escape(String(text[end..<range.lowerBound]))
                markup += "<a href=\"\(MatrixID.permalink(id))\">\(id)</a>"
                end = range.upperBound
            }
            markup += ComposerFormat.escape(String(text[end...]))
            mentions = Mentions(userIDs: people.sorted())
            if !people.isEmpty {
                format = "org.matrix.custom.html"
                html = markup.replacingOccurrences(of: "\n", with: "<br>")
            }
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
