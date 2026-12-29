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
    var file: File?
    /// The message that started the thread this one is in.
    var thread: String?
    /// Where the message is, when more than one channel was asked about.
    var channel: String?
    var channelName: String?

    init(_ message: ChatMessage) {
        id = message.id
        sender = message.senderID
        name = message.senderName
        time = message.timestamp.formatted(.iso8601)
        type = message.kind
        body = message.body
        file = message.attachment.map { File(name: $0.name, type: $0.mimeType, size: $0.size) }
        thread = message.threadRootID
    }

    /// What it takes up in an answer of 500 KB, so that one holds up to 100 messages and never more than the socket takes.
    var share: Int { max(5_000, (try? JSONEncoder().encode(self).count) ?? 0) }

    struct File: Codable, Equatable, Sendable {
        let name: String
        let type: String?
        let size: UInt64?
    }
}

enum AgentRoom {
    /// The newest messages, or the first ones after the message `after`. Either way the oldest comes first.
    static func read(
        _ room: Room, thread: String? = nil, after: String? = nil, limit: Int
    ) async throws -> [AgentMessage] {
        guard limit > 0 else { return [] }
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        if let after {
            return messages(try await events(after: after, in: room, root: root), in: room).prefix(limit)
                .map(AgentMessage.init)
        }
        let (found, reachedStart) = try await load(room, root: root, pageSize: UInt16(min(max(limit, 20), 100))) {
            messages($0, in: room).count >= limit
        }
        let shown = messages(found, in: room)
        guard reachedStart || shown.count >= limit else {
            throw MatrixServiceError.request("History incomplete. Try a smaller limit.")
        }
        return shown.suffix(limit).map(AgentMessage.init)
    }

    private static func messages(_ events: some Sequence<EventTimelineItem>, in room: Room) -> [ChatMessage] {
        events.compactMap { MatrixMapping.message($0, roomID: room.id(), ownUserID: nil) }.filter { !$0.isRedacted }
    }

    /// Everything that came after an event, which may be deleted by now or no message at all.
    private static func events(
        after id: String, in room: Room, root: String? = nil
    ) async throws -> ArraySlice<EventTimelineItem> {
        let (found, reachedStart) = try await load(room, root: root, pageSize: 100) { $0.contains { $0.id == id } }
        guard let seen = found.firstIndex(where: { $0.id == id }) else {
            throw MatrixServiceError.request(
                reachedStart
                    ? "Couldn’t find the message to read after in this channel."
                    : "The message to read after is too far back. Read without --after.")
        }
        return found[(seen + 1)...]
    }

    private static func open(_ room: Room, root: String? = nil) async throws -> Timeline {
        try await room.timelineWithConfiguration(
            configuration: TimelineConfiguration(
                focus: root.map { .thread(rootEventId: $0) } ?? .live(hideThreadedEvents: false), filter: .all,
                internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false))
    }

    /// The newest events of the channel or of a thread, going back until there are enough or it starts.
    private static func load(
        _ room: Room, root: String?, pageSize: UInt16, until enough: ([EventTimelineItem]) -> Bool
    ) async throws -> (events: [EventTimelineItem], reachedStart: Bool) {
        func events(in timeline: Timeline) async -> [EventTimelineItem] {
            let collector = TimelineCollector()
            let handle = await timeline.addListener(listener: collector)
            defer { handle.cancel() }
            return collector.events
        }
        var timeline = try await open(room, root: root)
        var found = await events(in: timeline)
        // Bound work when a busy channel contains mostly membership changes.
        var reachedStart = false
        for _ in 0..<20 {
            guard !enough(found), !reachedStart else { break }
            try Task.checkCancellation()
            reachedStart = try await timeline.paginateBackwards(numEvents: pageSize)
            if reachedStart {
                // The last page reaches this timeline a moment later. A new one has all of it, once asked for more
                // than the newest items it starts with.
                timeline = try await open(room, root: root)
                reachedStart = try await timeline.paginateBackwards(numEvents: .max)
            }
            found = await events(in: timeline)
        }
        try Task.checkCancellation()
        return (found, reachedStart)
    }

    /// The first messages from others to come to any of the channels, and the event to go on from once they are
    /// delivered; nil when the time runs out. `place` says where each channel was heard up to, unless `after` says so
    /// for the only one. `move` changes that when what came is for no one here. In a direct message every message is
    /// addressed to the account, as Slack notifies of each; `isDirect` is asked about each one, since a conversation
    /// just joined is marked a moment later.
    static func wait(
        in rooms: [Room], isDirect: @MainActor @Sendable (String) -> Bool = { _ in false }, root: String?,
        after: String?, mentionsOnly: Bool, user: String, until deadline: ContinuousClock.Instant,
        place: @MainActor @Sendable (String) throws -> String?,
        move: @MainActor @Sendable (String, String) throws -> Void
    ) async throws -> [(roomID: String, messages: [AgentMessage], place: String)] {
        func newest(in room: Room) async throws -> String? {
            try await load(room, root: nil, pageSize: 20) { !$0.isEmpty }.events.last?.id
        }
        // Changes that pile up during a look are one reason for the next.
        let (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        var listening: [(timeline: Timeline, handle: TaskHandle)] = []
        defer { for (_, handle) in listening { handle.cancel() } }
        // One channel's trouble hides nothing of the others: it is told once there is nothing else to tell.
        var failed: (room: Room, error: Error)?
        func listen(to room: Room) async throws {
            let timeline = try await open(room)
            let collector = TimelineCollector { _ in changed.yield() }
            listening.append((timeline, await timeline.addListener(listener: collector)))
            // Each channel gets its place before any answers, so what comes to it meanwhile is news the next time.
            guard after == nil, try await place(room.id()) == nil else { return }
            var last = collector.events.last?.id
            if last == nil { last = try await newest(in: room) }
            if let last { try await move(room.id(), last) }
        }
        for room in rooms {
            do { try await listen(to: room) } catch {
                // With no place to go on from, what comes to it before the next wait would never be told.
                guard try await place(room.id()) != nil else { throw error }
                failed = failed ?? (room, error)
            }
        }
        let end = Task {
            try await Task.sleep(until: deadline)
            changed.finish()
        }
        defer { end.cancel() }
        var after = after
        /// What is new in a channel, and the place after it.
        func look(in room: Room) async throws -> (news: [AgentMessage], heard: String)? {
            var start = after
            if start == nil { start = try await place(room.id()) }
            guard let start else { return nil }
            let events = try await self.events(after: start, in: room)
            after = nil
            var (news, heard) = ([AgentMessage](), start)
            for event in events {
                if event.sender != user, let message = messages([event], in: room).first {
                    // A key often comes just after its message.
                    let patience = 10 + message.timestamp.timeIntervalSinceNow
                    if message.isLocked, patience > 0, patience < 20 {
                        Task {
                            try? await Task.sleep(for: .seconds(patience))
                            changed.yield()
                        }
                        break
                    }
                    var isNews = root == nil || message.threadRootID == root
                    // The timeline doesn't tell the thread of a message it can't read, but the event itself does.
                    if !isNews, message.isLocked { isNews = (try? await threadRoot(event.id, in: room)) == root }
                    if isNews, mentionsOnly, await !isDirect(room.id()) {
                        isNews = await isAddressed(event, to: user, in: room)
                    }
                    if isNews { news.append(AgentMessage(message)) }
                }
                heard = event.id
                if news.count == 100 { break }
            }
            // The place before the news stands until they are delivered.
            try await move(room.id(), news.isEmpty ? heard : start)
            return news.isEmpty ? nil : (news, heard)
        }
        var next = changes.makeAsyncIterator()
        // What is there already is looked at however long getting here took.
        repeat {
            var found: [(roomID: String, news: [AgentMessage], shares: [Int], heard: String)] = []
            for room in rooms {
                do {
                    if let (news, heard) = try await look(in: room) {
                        found.append((room.id(), news, news.map(\.share), heard))
                    }
                } catch { failed = failed ?? (room, error) }
            }
            try Task.checkCancellation()
            // The quietest channels come first, so a busy one can't crowd them out of what one answer holds.
            var left = 500_000
            let answer = found.sorted { $0.shares.reduce(0, +) < $1.shares.reduce(0, +) }.compactMap { part in
                let fits = zip(part.news, part.shares).prefix { _, share in
                    defer { left -= share }
                    return left > 0
                }.map(\.0)
                return fits.last.map { last in
                    (part.roomID, fits, fits.count == part.news.count ? part.heard : last.id)
                }
            }
            if !answer.isEmpty { return answer }
            if let failed {
                // Too much has come since the last wait, so the next one starts from now. A wrong ID changes nothing.
                if after == nil, failed.error is MatrixServiceError, let last = try? await newest(in: failed.room) {
                    try await move(failed.room.id(), last)
                }
                throw failed.error
            }
        } while await next.next() != nil
        try Task.checkCancellation()
        return []
    }

    /// Whether a message mentions the account, quotes it or continues a thread it wrote in, as Slack notifies people.
    /// One it can't tell about counts, since nobody would hear of it otherwise.
    private static func isAddressed(_ event: EventTimelineItem, to user: String, in room: Room) async -> Bool {
        guard case .msgLike(let content) = event.content else { return false }
        if case .unableToDecrypt = content.kind { return true }
        if case .message(let message) = content.kind, let mentions = message.mentions,
            mentions.room || mentions.userIds.contains(user)
        {
            return true
        }
        if let quoted = content.inReplyTo?.eventId() {
            guard let sender = try? await room.loadOrFetchEvent(eventId: quoted).senderId() else { return true }
            if sender == user { return true }
        }
        guard let root = content.threadRoot else { return false }
        let wrote = { (events: [EventTimelineItem]) in events.contains { $0.sender == user } }
        guard let thread = try? await load(room, root: root, pageSize: 100, until: wrote) else { return true }
        return wrote(thread.events) || !thread.reachedStart
    }

    /// The thread a message is in or can start. Matrix ignores a reply to another channel's message and shows it on
    /// its own, so the message has to be here.
    static func threadRoot(_ id: String, in room: Room) async throws -> String {
        guard let event = try? await room.loadOrFetchEvent(eventId: id) else {
            throw MatrixServiceError.request("Couldn’t find that thread in this channel.")
        }
        return event.threadRootEventId() ?? id
    }

    /// `validate` runs once the thread is found, right before the message goes out.
    static func send(
        _ text: String, thread: String? = nil, notice: Bool = false, to room: Room,
        validate: @MainActor () throws -> Void = {}
    ) async throws -> String {
        let message = AgentMarkdown(text)
        guard !notice || message.mentions.isEmpty else {
            throw MatrixServiceError.request(
                "Not sent. A notice notifies nobody, so send it without --notice to mention someone.")
        }
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        try await validate()
        return try await post(
            Content(text, message, notice: notice, thread: root, replyingTo: thread), as: "m.room.message", to: room)
    }

    /// `emoji` may be one of Slack's shortcodes. Reacting twice with the same one leaves a single reaction.
    static func react(
        _ emoji: String, to id: String, in room: Room, validate: @MainActor () throws -> Void = {}
    ) async throws {
        guard let key = EmojiCatalog.value(of: emoji) else {
            throw MatrixServiceError.request("“\(emoji)” isn’t an emoji. Use one such as 👀 or :eyes:.")
        }
        guard (try? await room.loadOrFetchEvent(eventId: id)) != nil else {
            throw MatrixServiceError.request("Couldn’t find that message in this channel.")
        }
        try await validate()
        _ = try await post(
            ["m.relates_to": ["rel_type": "m.annotation", "event_id": id, "key": key]], as: "m.reaction", to: room)
    }

    /// Sends a file with a caption in Markdown, and returns once the server has it.
    static func upload(
        _ file: URL, as kind: AttachmentKind, caption: String?, thread: String?, to room: Room,
        validate: @MainActor () throws -> Void = {}
    ) async throws -> String {
        let root = if let thread { try await threadRoot(thread, in: room) } else { String?.none }
        var parameters = try MatrixMapping.uploadParameters(
            url: file, captionDraft: nil, replyToID: nil, threadRootID: root, mentions: nil)
        if let caption {
            let message = AgentMarkdown(caption)
            parameters.caption = caption
            parameters.formattedCaption = message.html.map { FormattedBody(format: .html, body: $0) }
            parameters.mentions = Mentions(userIds: message.mentions, room: false)
        }
        let timeline = try await open(room)
        let (changes, changed) = AsyncStream.makeStream(of: [TimelineItem].self)
        let collector = TimelineCollector { for items in $0 { changed.yield(items) } }
        let handle = await timeline.addListener(listener: collector)
        defer { handle.cancel() }
        let known = Set(collector.items.map { $0.uniqueId().id })
        try await validate()
        try await timeline.sendAttachment(params: parameters, attachment: kind).join()
        // The queue doesn't say which message it made: it's the new one with the file's name that isn't sent yet. Every
        // change is looked at in turn, so that state isn't missed.
        var mine: String?
        for await items in changes {
            let item = items.first { item in
                if let mine { return item.uniqueId().id == mine }
                guard !known.contains(item.uniqueId().id), let event = item.asEvent(), !event.isRemote else {
                    return false
                }
                return MatrixMapping.message(event, roomID: room.id(), ownUserID: nil)?.attachment?.name
                    == file.lastPathComponent
            }
            guard let item, let event = item.asEvent() else {
                if mine == nil { continue }
                throw MatrixServiceError.request("Not sent. The upload was cancelled in Slatrix.")
            }
            mine = item.uniqueId().id
            if case .eventId(let id) = event.eventOrTransactionId { return id }
            if case .sent(let id) = event.localSendState { return id }
            if let failure = MessageSendFailure.failure(event.localSendState) {
                // Left there, it would go out later or hold up everything after it.
                _ = try? await timeline.abortSend(itemId: event.eventOrTransactionId, target: .event)
                throw failure.kind == .recoverable
                    ? AgentCommand.unknownDelivery
                    : MatrixServiceError.request("Not sent. The server didn’t take the file. It may be too big.")
            }
        }
        throw CancellationError()
    }

    struct Attachment {
        let name: String
        let type: String?
        let source: MediaSource
    }

    static func attachment(of id: String, in room: Room) async throws -> Attachment {
        guard let event = try? await room.loadOrFetchEvent(eventId: id) else {
            throw MatrixServiceError.request("Couldn’t find that message in this channel.")
        }
        if case .messageLike(.roomMessage(let message, _)) = try event.content() {
            switch message {
            case .file(let file): return Attachment(name: file.filename, type: file.info?.mimetype, source: file.source)
            case .image(let file):
                return Attachment(name: file.filename, type: file.info?.mimetype, source: file.source)
            case .video(let file):
                return Attachment(name: file.filename, type: file.info?.mimetype, source: file.source)
            case .audio(let file):
                return Attachment(name: file.filename, type: file.info?.mimetype, source: file.source)
            default: break
            }
        }
        throw MatrixServiceError.request("That message has no file.")
    }

    /// The best matches among the messages of these channels.
    static func search(
        _ query: String, in rooms: Set<String>, limit: Int, with service: SearchService
    ) async throws -> [ChatMessage] {
        try await service.setQuery(query: query)
        while true {
            // A new listener gets all that was found so far at once.
            let found = SearchCollector()
            await service.subscribeToResults(listener: found).cancel()
            let hits = MatrixMapping.searchMessages(found.results, roomID: nil).filter { rooms.contains($0.roomID) }
            if hits.count >= limit || service.paginationState() == .idle(endReached: true) {
                return Array(hits.prefix(limit))
            }
            try Task.checkCancellation()
            try await service.paginate()
        }
    }

    /// Who is in the channel, by name.
    static func members(of room: Room) async throws -> [ChatUser] {
        let iterator = try await room.members()
        var members: [ChatUser] = []
        while let chunk = iterator.nextChunk(chunkSize: 500), !chunk.isEmpty {
            members += chunk.filter { $0.membership == .join }.map {
                ChatUser(
                    id: $0.userId,
                    name: DisplayNames.name($0.userId, member: $0.displayName, ambiguous: $0.isNameAmbiguous))
            }
        }
        return members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func post(_ content: some Encodable, as type: String, to room: Room) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let content = String(decoding: try encoder.encode(content), as: UTF8.self)
        do {
            return try await room.sendRaw(eventType: type, content: content)
        } catch {
            // Only these say the server turned the message down. After anything else it may still have arrived.
            if case .MatrixApi(let kind, _, _, _)? = error as? ClientError {
                switch kind {
                case .duplicateAnnotation: return ""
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
        let msgtype: String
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

        init(_ text: String, _ message: AgentMarkdown, notice: Bool, thread: String?, replyingTo reply: String?) {
            msgtype = notice ? "m.notice" : "m.text"
            body = text
            html = message.html
            format = html == nil ? nil : "org.matrix.custom.html"
            mentions = Mentions(userIDs: message.mentions)
            relation = thread.map { Relation(root: $0, reply: Reply(id: reply ?? $0)) }
        }
    }
}

extension EventTimelineItem {
    fileprivate var id: String { MatrixMapping.identifier(eventOrTransactionId) }
}

extension ChatMessage {
    fileprivate var isLocked: Bool { kind == "m.room.encrypted" && isUnlockable }
}

private final class TimelineCollector: TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TimelineItem] = []
    private let changed: @Sendable ([[TimelineItem]]) -> Void
    /// `changed` gets what the timeline held after each change, since several can come at once.
    init(_ changed: @escaping @Sendable ([[TimelineItem]]) -> Void = { _ in }) { self.changed = changed }
    var items: [TimelineItem] { lock.withLock { stored } }
    /// What reached the server, oldest first.
    var events: [EventTimelineItem] { items.compactMap { $0.asEvent() }.filter(\.isRemote) }

    func onUpdate(diff: [TimelineDiff]) {
        changed(
            lock.withLock {
                diff.map {
                    stored.apply([$0.change])
                    return stored
                }
            })
    }
}

private final class SearchCollector: SearchServiceResultsListener, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SearchServiceResult] = []
    var results: [SearchServiceResult] { lock.withLock { stored } }

    func onUpdate(updates: [SearchServiceResultsUpdate]) {
        _ = lock.withLock { stored.apply(updates.map(\.change)) }
    }
}
