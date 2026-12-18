import Foundation
import MatrixRustSDK

struct AgentMessage: Codable, Sendable {
    let id: String
    let sender: String
    let body: String
}

enum AgentRoom {
    static func read(_ room: Room, limit: Int) async throws -> [AgentMessage] {
        guard limit > 0 else { return [] }
        let configuration = TimelineConfiguration(
            focus: .live(hideThreadedEvents: false), filter: .all, internalIdPrefix: nil,
            dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false)
        let timeline = try await room.timelineWithConfiguration(configuration: configuration)
        let collector = TimelineCollector()
        let handle = await timeline.addListener(listener: collector)
        defer { handle.cancel() }

        let pageSize = UInt16(min(max(limit, 20), 100))
        // Bound work when a busy channel contains mostly media.
        let maxPages = 20
        var messages = extractMessages(from: collector.state.items)
        var pages = 0
        while messages.count < limit, pages < maxPages {
            try Task.checkCancellation()
            let before = collector.state.revision
            let endReached = try await timeline.paginateBackwards(numEvents: pageSize)
            if collector.state.revision == before {
                await collector.waitForDiff(after: before)
            }
            messages = extractMessages(from: collector.state.items)
            pages += 1
            if endReached { break }
        }
        try Task.checkCancellation()
        return Array(messages.suffix(limit))
    }

    static func send(_ text: String, to room: Room) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let content = String(decoding: try encoder.encode(PlainTextContent(body: text)), as: UTF8.self)
        return try await room.sendRaw(eventType: "m.room.message", content: content)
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
    private var revision = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var state: (items: [TimelineItem], revision: Int) {
        lock.withLock { (items, revision) }
    }

    func onUpdate(diff: [TimelineDiff]) {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            items.apply(diff.map(\.change))
            revision += 1
            let current = Array(waiters.values)
            waiters.removeAll()
            return current
        }
        for continuation in pending { continuation.resume() }
    }

    // `paginateBackwards` can return before the SDK's stream task delivers the page's diff.
    func waitForDiff(after previous: Int, timeout: Duration = .milliseconds(120)) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready: Bool = lock.withLock {
                    if revision > previous || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if ready {
                    continuation.resume()
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resumeWaiter(id)
                }
            }
        } onCancel: {
            self.resumeWaiter(id)
        }
    }

    private func resumeWaiter(_ id: UUID) {
        let continuation = lock.withLock { waiters.removeValue(forKey: id) }
        continuation?.resume()
    }
}
