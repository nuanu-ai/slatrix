import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

private final class ReceiptTimeline: Timeline, @unchecked Sendable {
    let writes = Recorder<String>()
    let readGate = Gate()
    let forwardGate = Gate()
    var failure: ReceiptType?
    var forwardEnd = false
    /// The timeline's latest event, which may be one it shows no row for, such as a reaction.
    var latest = "$visible"
    override func latestEventId() async -> String? { latest }
    override func markAsRead(receiptType: ReceiptType) async throws {
        try await sendReadReceipt(receiptType: receiptType, eventId: latest)
    }
    override func sendReadReceipt(receiptType: ReceiptType, eventId: String) async throws {
        writes.append("\(receiptType == .read ? "read" : "fully"):\(eventId)")
        if receiptType == .read { await readGate.wait() }
        if failure == receiptType { throw MatrixServiceError.request("receipt failed") }
    }
    override func paginateForwards(numEvents: UInt16) async throws -> Bool {
        await forwardGate.wait()
        return forwardEnd
    }
}

private final class ReceiptRoom: Room, @unchecked Sendable {
    /// The channel's own messages, without the replies in its threads.
    let channel = ReceiptTimeline(noHandle: .init())
    /// The channel with the replies in its threads.
    let whole = ReceiptTimeline(noHandle: .init())
    override func timeline() async throws -> Timeline { whole }
    override func timelineWithConfiguration(configuration: TimelineConfiguration) async throws -> Timeline {
        guard configuration.focus == .live(hideThreadedEvents: true) else { throw URLError(.unsupportedURL) }
        return channel
    }
    override func markAsRead(receiptType: ReceiptType) async throws {
        try await whole.markAsRead(receiptType: receiptType)
    }
}

private let roomID = "!unread:example.org"
private let marker = FakeTimelineItem(virtual: .readMarker)

private func remote(_ id: String) -> FakeTimelineItem { FakeTimelineItem(textEvent(id, body: "Message")) }

/// The shared cases in `spec/unread-line.json`.
struct UnreadLineSpec: Decodable {
    struct Line: Decodable, CustomTestStringConvertible {
        var name: String
        var items: [String]
        var line: String?
        var testDescription: String { name }
    }
    struct Room: Decodable {
        var messages, notifications: Int?
        var markedUnread: Bool?
        var membership, fullyRead: String?
    }
    struct Resume: Decodable, CustomTestStringConvertible {
        var name: String
        var room: Room
        var anchor: String?
        var testDescription: String { name }
    }
    var line: [Line]
    var resume: [Resume]
}

struct UnreadMappingTests {
    // capability: conversation.unread-line
    @Test("The first unread message is the next remote message after the SDK's read marker")
    func firstAfterMarker() {
        var local = textEvent("$misleading-local", body: "Local")
        local.isRemote = false
        local.eventOrTransactionId = .transactionId(transactionId: "local")
        var state = textEvent("$state", body: "")
        state.content = .roomMembership(userId: "@member:example.org", userDisplayName: nil, change: nil, reason: nil)
        let items = [
            remote("$read"), marker, FakeTimelineItem(virtual: .dateDivider(ts: 0)), FakeTimelineItem(local),
            FakeTimelineItem(state),
            remote("$first"),
        ]
        #expect(UnreadMapping.firstUnreadEventID(in: items, roomID: roomID, ownUserID: nil) == "$first")
    }

    @Test(
        "Where the New line goes",
        arguments: try SharedSpec.decode("spec/unread-line.json", as: UnreadLineSpec.self).line)
    func line(spec: UnreadLineSpec.Line) {
        let marks = spec.items.map { item in
            switch item {
            case "marker": UnreadMapping.Mark(isReadMarker: true)
            case "hidden": UnreadMapping.Mark()
            default:
                UnreadMapping.Mark(
                    shownEventID: item.hasPrefix("own:") ? String(item.dropFirst(4)) : item,
                    isOwn: item.hasPrefix("own:"))
            }
        }
        #expect(UnreadMapping.firstUnreadEventID(in: marks) == spec.line)
    }

    @Test("A deleted message after the marker is still the boundary")
    func deletedMessageIsBoundary() {
        let items = [marker, FakeTimelineItem(textEvent("$deleted", body: "", redacted: true))]
        #expect(UnreadMapping.firstUnreadEventID(in: items, roomID: roomID, ownUserID: nil) == "$deleted")
    }
}

struct UnreadNavigationTests {
    private let room = ChatRoom(id: roomID, name: "Room", unreadMessages: 4, fullyReadEventID: "$anchor")

    private func anchor(
        _ room: ChatRoom?, selected: String? = nil, explicit: String? = nil, thread: Bool = false
    ) -> String? {
        UnreadNavigation.resumeAnchor(
            for: room, selectedRoomID: selected, explicitEventID: explicit, opensThread: thread)
    }

    @Test(
        "Where an unread conversation opens",
        arguments: try SharedSpec.decode("spec/unread-line.json", as: UnreadLineSpec.self).resume)
    func resume(spec: UnreadLineSpec.Resume) {
        var room = ChatRoom(id: roomID, name: "Room")
        room.unreadMessages = spec.room.messages ?? 0
        room.unread = spec.room.notifications ?? 0
        room.isMarkedUnread = spec.room.markedUnread ?? false
        room.membership = spec.room.membership ?? "join"
        room.fullyReadEventID = spec.room.fullyRead
        #expect(anchor(room) == spec.anchor)
    }

    @Test("Re-selecting the room, a search target or a thread overrides the resume point")
    func overrides() {
        #expect(anchor(room, selected: roomID) == nil)
        #expect(anchor(room, explicit: "$target") == nil)
        #expect(anchor(room, thread: true) == nil)
    }

    @Test("An anchor too long to be an event ID is never replaced by a guess")
    func overlongAnchor() {
        let id = String(repeating: "$", count: 2_049)
        var broken = room
        broken.fullyReadEventID = id
        #expect(anchor(broken) == nil)
    }

    @Test("No room means no anchor")
    func noRoom() {
        #expect(anchor(nil) == nil)
    }
}

@MainActor
struct UnreadSDKActionsTests {
    private let timeline = ReceiptTimeline(noHandle: .init())

    // capability: conversation.read
    @Test("Reading a message sends the read receipt, then moves the fully-read marker to the same event")
    func acknowledgeOrder() async throws {
        try await UnreadSDKActions.acknowledge(timeline: timeline, eventID: "$visible") {}
        #expect(timeline.writes.all == ["read:$visible", "fully:$visible"])
    }

    @Test("Reading your own newest message reads what others added after it, such as a reaction to it")
    func readsPastYourOwnMessage() async throws {
        timeline.latest = "$reaction"
        try await UnreadSDKActions.acknowledge(timeline: timeline, eventID: "$mine") {}
        #expect(timeline.writes.all.first == "read:$reaction")
    }

    @Test("A failed read receipt fails and never moves the fully-read marker")
    func failedRead() async {
        timeline.failure = .read
        await #expect(throws: MatrixServiceError.self) {
            try await UnreadSDKActions.acknowledge(timeline: timeline, eventID: "$visible") {}
        }
        #expect(timeline.writes.all == ["read:$visible"])
    }

    @Test("A failed fully-read update fails so it can be retried")
    func failedFullyRead() async {
        timeline.failure = .fullyRead
        await #expect(throws: MatrixServiceError.self) {
            try await UnreadSDKActions.acknowledge(timeline: timeline, eventID: "$visible") {}
        }
    }

    @Test("If the account or selection changes during the read receipt, the fully-read marker stays put")
    func staleAcknowledge() async {
        timeline.readGate.arm()
        var current = true
        let old = Task {
            try await UnreadSDKActions.acknowledge(timeline: timeline, eventID: "$old") {
                guard current else { throw CancellationError() }
            }
        }
        #expect(await eventually { timeline.readGate.isWaiting })
        current = false
        timeline.readGate.release()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(timeline.writes.all == ["read:$visible"])
    }

    // capability: conversation.mark-read
    @Test("Mark read sends the room's latest read receipt and fully-read marker")
    func markRoomRead() async throws {
        let room = ReceiptRoom(noHandle: .init())
        try await UnreadSDKActions.markRoomRead(room: room) {}
        #expect(room.whole.writes.all == ["read:$visible", "fully:$visible"])
    }

    // capability: conversation.mark-read
    @Test("What comes while Mark read is on its way stays unread")
    func markRoomReadMeanwhile() async throws {
        let room = ReceiptRoom(noHandle: .init())
        room.channel.readGate.arm()
        let marking = Task { try await UnreadSDKActions.markRoomRead(room: room) {} }
        #expect(await eventually { room.channel.readGate.isWaiting })
        room.whole.latest = "$later"
        room.channel.readGate.release()
        try await marking.value
        #expect(room.whole.writes.all == ["read:$visible", "fully:$visible"])
    }

    /// The SDK leaves thread replies out of a channel's unread count, and a receipt on one out of reckoning it.
    // capability: conversation.mark-read
    @Test("Mark read reads the channel's own newest message first, as the room's newest may be a reply in a thread")
    func markRoomReadUnderReply() async throws {
        let room = ReceiptRoom(noHandle: .init())
        room.whole.readGate.arm()
        let marking = Task { try await UnreadSDKActions.markRoomRead(room: room) {} }
        #expect(await eventually { room.whole.readGate.isWaiting })
        #expect(room.channel.writes.all == ["read:$visible"])
        room.whole.readGate.release()
        try await marking.value
    }

    @Test("Mark read stops before the fully-read marker if the account changed in between")
    func staleMarkRoomRead() async {
        let room = ReceiptRoom(noHandle: .init())
        room.whole.readGate.arm()
        var current = true
        let marking = Task {
            try await UnreadSDKActions.markRoomRead(room: room) { guard current else { throw CancellationError() } }
        }
        #expect(await eventually { room.whole.readGate.isWaiting })
        current = false
        room.whole.readGate.release()
        await #expect(throws: CancellationError.self) { try await marking.value }
        #expect(room.whole.writes.all == ["read:$visible"])
    }

    @Test("Loading newer history reports whether the end was reached and sends no receipts", arguments: [false, true])
    func loadForward(end: Bool) async throws {
        timeline.forwardEnd = end
        #expect(try await UnreadSDKActions.loadForward(timeline: timeline) {} == end)
        #expect(timeline.writes.all.isEmpty)
    }

    @Test("A newer-history page that finishes after the focus changed is rejected")
    func staleForwardPage() async {
        timeline.forwardGate.arm()
        var current = true
        let page = Task {
            try await UnreadSDKActions.loadForward(timeline: timeline) {
                guard current else { throw CancellationError() }
            }
        }
        #expect(await eventually { timeline.forwardGate.isWaiting })
        current = false
        timeline.forwardGate.release()
        await #expect(throws: CancellationError.self) { _ = try await page.value }
    }
}

/// The shared cases in `spec/read-state.json`.
struct ReadStateSpec: Decodable {
    struct Seen: Decodable, CustomTestStringConvertible {
        var name: String
        var message, screen: [CGFloat]
        var seen: Bool
        var testDescription: String { name }
    }
    struct Reads: Decodable, CustomTestStringConvertible {
        var name: String
        var opening, seen, reads: Bool
        var encrypted, markedUnread: Bool?
        var testDescription: String { name }
    }
    var seen: [Seen]
    var reads: [Reads]
}

struct ReadStateSpecTests {
    // capability: conversation.read
    @Test(
        "When the newest message counts as seen",
        arguments: try SharedSpec.decode("spec/read-state.json", as: ReadStateSpec.self).seen)
    func seen(spec: ReadStateSpec.Seen) {
        #expect(
            ReadStatePolicy.isSeen(
                top: spec.message[0], bottom: spec.message[1], screenTop: spec.screen[0], screenBottom: spec.screen[1])
                == spec.seen)
    }
    // capability: conversation.read
    @Test(
        "What reads a conversation the reader looks at",
        arguments: try SharedSpec.decode("spec/read-state.json", as: ReadStateSpec.self).reads)
    func reads(spec: ReadStateSpec.Reads) {
        #expect(
            ReadStatePolicy.reads(
                opening: spec.opening, seen: spec.seen, encrypted: spec.encrypted ?? false,
                markedUnread: spec.markedUnread ?? false) == spec.reads)
    }
}

/// Reading a conversation the reader opened, by the service against SDK fakes.
@MainActor
struct ReadOpenedTests {
    private let room = FakeOpenRoom("!opened:example.org", cached: [remote("$m1"), remote("$m2")])
    private let service = MatrixService.scratch()

    init() {
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
    }

    // capability: conversation.read
    @Test("A receipt that failed goes out again for the newest event the conversation opened with, not for a later one")
    func retryReadsNoFurther() async throws {
        await service.selectRoom(room.id())
        let timeline = try #require(room.timelines.all.first)
        timeline.unshownLatest = "$reaction"
        timeline.receiptGate.arm()
        timeline.receiptFailure = URLError(.networkConnectionLost)
        var end: ReadEnd?
        let reading = Task {
            try await service.readOpened(
                ConversationOpening(roomID: room.id()), retries: [.zero], reaches: { end = $0 }, isCurrent: { true })
        }
        #expect(await eventually { timeline.receiptGate.isWaiting })
        timeline.unshownLatest = "$laterReaction"
        timeline.receiptGate.release()
        try await reading.value
        #expect(timeline.receipts.all == ["read:$reaction", "fully:$m2"])
        #expect(end?.messageID == "$m2" && end?.latestEventID == "$reaction")
    }

    // capability: conversation.read
    @Test("After a new connection the read goes as far as it was to go before it")
    func laterAttemptReadsNoFurther() async throws {
        await service.selectRoom(room.id())
        try await service.readOpened(
            ConversationOpening(
                roomID: room.id(), end: ReadEnd(messageID: "$m1", latestEventID: "$m1", ackToken: 0)), retries: [],
            reaches: { _ in }, isCurrent: { true })
        #expect(room.timelines.all.first?.receipts.all == ["read:$m1", "fully:$m1"])
    }

    // capability: conversation.read
    @Test("A reaction that comes while the opening is read is read with the message it is on, once that is seen")
    func reactionMeanwhile() async throws {
        service.rooms = [ChatRoom(id: room.id(), name: "Opened")]
        await service.selectRoom(room.id())
        let timeline = try #require(room.timelines.all.first)
        timeline.receiptGate.arm()
        let reading = Task {
            try await service.readOpened(
                ConversationOpening(roomID: room.id()), retries: [], reaches: { _ in }, isCurrent: { true })
        }
        #expect(await eventually { timeline.receiptGate.isWaiting })
        timeline.unshownLatest = "$reaction"
        service.rooms = [ChatRoom(id: room.id(), name: "Opened", unread: 1)]
        timeline.receiptGate.release()
        try await reading.value
        let seen = ReadReceiptTarget(
            accountID: "@me:example.org", sessionGeneration: service.notificationSessionID,
            timelineGeneration: service.timelineSelectionID, roomID: room.id(), eventID: "$m2")
        try await service.markVisibleRead(seen, retries: []) { true }
        #expect(timeline.receipts.all == ["read:$m2", "fully:$m2", "read:$reaction", "fully:$m2"])
    }

    // capability: conversation.read
    @Test("Opened around an older message, a conversation whose newest ones aren't here yet is read once they are")
    func newestNotHereYet() async throws {
        room.focusedItems = [remote("$old")]
        room.cached = []
        await service.resumeRoom(room.id(), at: "$old")
        #expect(service.focusedEventID == "$old")
        let built = room.timelines.all.count
        let reading = Task {
            try await service.readOpened(
                ConversationOpening(roomID: room.id()), retries: Array(repeating: .milliseconds(5), count: 1_000),
                reaches: { _ in }, isCurrent: { true })
        }
        #expect(await eventually { room.timelines.all.count > built })
        room.cached = [remote("$new")]
        try await reading.value
        #expect(room.timelines.all.last?.receipts.all == ["read:$new", "fully:$new"])
    }

    // capability: notifications.alert
    @Test("Opening a conversation reads it and takes back its banners, but not for a message that came after")
    func bannersOfWhatItOpenedWith() async throws {
        let center = FakeNotificationCenter()
        let delivery = DesktopNotificationDelivery(transport: center)
        delivery.useAccount("@me:example.org")
        service.notifications = delivery
        func alert(_ eventID: String) async throws {
            let target = try #require(
                MatrixNotificationTarget(accountID: "@me:example.org", roomID: room.id(), eventID: eventID))
            _ = try await delivery.deliver(
                DesktopMessageNotification(target: target, title: "Room", body: "Hello", playSound: false))
        }
        await service.selectRoom(room.id())
        try await alert("$m2")
        let timeline = try #require(room.timelines.all.first)
        center.shownGate.arm()
        let reading = Task {
            try await service.readOpened(
                ConversationOpening(roomID: room.id()), retries: [], reaches: { _ in }, isCurrent: { true })
        }
        #expect(await eventually { center.shownGate.isWaiting })
        timeline.emit([.pushBack(value: remote("$later"))])
        try await alert("$later")
        center.shownGate.release()
        try await reading.value
        #expect(center.shown.compactMap(\.target.eventID) == ["$later"])
        #expect(timeline.receipts.all == ["read:$m2", "fully:$m2"])
    }
}
