import Foundation
import MatrixRustSDK

struct AgentMessage: Codable, Sendable {
    let id: String
    let sender: String
    let body: String
}

enum AgentRoom {
    /// Whether an invitation could get past a failed join. A server that isn't in the room says it doesn't know it.
    static func needsInvitation(_ error: Error) -> Bool {
        guard case .MatrixApi(let kind, _, _, _)? = error as? ClientError else { return false }
        switch kind {
        case .forbidden, .notFound, .unknown: return true
        default: return false
        }
    }

    static func read(_ room: Room, limit: Int) async throws -> [AgentMessage] {
        guard limit > 0 else { return [] }
        let configuration = TimelineConfiguration(
            focus: .live(hideThreadedEvents: false), filter: .all, internalIdPrefix: nil,
            dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false)
        let timeline = try await room.timelineWithConfiguration(configuration: configuration)
        // A new subscription starts with a snapshot. The old subscription may still be delivering the page's diffs.
        func snapshot() async -> [AgentMessage] {
            let collector = TimelineCollector()
            let handle = await timeline.addListener(listener: collector)
            defer { handle.cancel() }
            return extractMessages(from: collector.snapshot)
        }

        let pageSize = UInt16(min(max(limit, 20), 100))
        var messages = await snapshot()
        // Bound work when a busy channel contains mostly media.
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

    static func send(_ text: String, to room: Room) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let content = String(decoding: try encoder.encode(PlainTextContent(body: text)), as: UTF8.self)
        do {
            return try await room.sendRaw(eventType: "m.room.message", content: content)
        } catch {
            throw AgentCommand.unknownDelivery
        }
    }

    private static func extractMessages(from items: [TimelineItem]) -> [AgentMessage] {
        items.compactMap { item in
            guard let event = item.asEvent(), event.isRemote,
                case .eventId(let id) = event.eventOrTransactionId,
                case .msgLike(let content) = event.content,
                case .message(let message) = content.kind,
                let body = textBody(of: message.msgType)
            else { return nil }
            return AgentMessage(id: id, sender: event.sender, body: body)
        }
    }

    private static func textBody(of msgType: MessageType) -> String? {
        switch msgType {
        case .text(let content): content.body
        case .notice(let content): content.body
        case .emote(let content): content.body
        default: nil
        }
    }

    private struct PlainTextContent: Encodable {
        let msgtype = "m.text"
        let body: String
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
