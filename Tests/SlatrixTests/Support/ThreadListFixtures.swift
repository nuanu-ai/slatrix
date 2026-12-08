import Foundation
import MatrixRustSDK

/// A room's thread list: one page of thread summaries that the test can replay.
final class FakeThreadList: ThreadListService, @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [ThreadListItem]
    private var storedFailPaginate = false
    private var storedRemainingPages = 1
    private var storedLoading = false
    var emulateSDKLoadingNoOp = false
    let pages = Recorder<Void>()
    let paginateGate = Gate()
    private var listeners: [ThreadListEntriesListener] = []
    init(_ values: [ThreadListItem] = []) {
        self.storedValues = values
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    var values: [ThreadListItem] {
        get { lock.withLock { storedValues } }
        set { lock.withLock { storedValues = newValue } }
    }
    var failPaginate: Bool {
        get { lock.withLock { storedFailPaginate } }
        set { lock.withLock { storedFailPaginate = newValue } }
    }
    var remainingPages: Int {
        get { lock.withLock { storedRemainingPages } }
        set { lock.withLock { storedRemainingPages = newValue } }
    }
    override func paginate() async throws {
        if emulateSDKLoadingNoOp {
            let alreadyLoading = lock.withLock {
                if storedLoading { return true }
                storedLoading = true
                return false
            }
            if alreadyLoading { return }
        }
        defer {
            if emulateSDKLoadingNoOp { lock.withLock { storedLoading = false } }
        }
        pages.append(())
        await paginateGate.wait()
        let shouldFail = lock.withLock {
            if storedFailPaginate { return true }
            if storedRemainingPages > 0 { storedRemainingPages -= 1 }
            return false
        }
        if shouldFail { throw ClientError.Generic(msg: "pagination failed", details: nil) }
    }
    override func items() -> [ThreadListItem] { values }
    override func paginationState() -> ThreadListPaginationState {
        lock.withLock {
            if storedLoading { return .loading }
            return .idle(endReached: storedRemainingPages == 0)
        }
    }
    override func subscribeToItemsUpdates(listener: ThreadListEntriesListener) -> TaskHandle {
        let current = lock.withLock {
            listeners.append(listener)
            return storedValues
        }
        listener.onUpdate(diff: [.reset(values: current)])
        return FakeCancellableHandle(noHandle: .init())
    }
    override func subscribeToPaginationStateUpdates(listener: ThreadListPaginationStateListener) -> TaskHandle {
        let done = lock.withLock { storedRemainingPages == 0 }
        listener.onUpdate(state: .idle(endReached: done))
        return FakeCancellableHandle(noHandle: .init())
    }
    func replaySnapshot() {
        let (callbacks, current) = lock.withLock { (listeners, storedValues) }
        for listener in callbacks { listener.onUpdate(diff: [.reset(values: current)]) }
    }
    func emit(_ next: [ThreadListItem]) {
        let callbacks = lock.withLock {
            storedValues = next
            return listeners
        }
        for listener in callbacks { listener.onUpdate(diff: [.reset(values: next)]) }
    }
}

/// An event-focused timeline holding one event; `emit` replaces it and notifies listeners.
final class FakeEventTimeline: Timeline, @unchecked Sendable {
    private let lock = NSLock()
    private var value: EventTimelineItem
    private var listeners: [TimelineListener] = []
    private var handles: [FakeCancellableHandle] = []
    let sideEffects = Recorder<String>()
    var allListenersCancelled: Bool { lock.withLock { handles.allSatisfy(\.isCancelled) } }
    init(_ value: EventTimelineItem) {
        self.value = value
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func addListener(listener: TimelineListener) async -> TaskHandle {
        let handle = FakeCancellableHandle(noHandle: .init())
        lock.withLock {
            listeners.append(listener)
            handles.append(handle)
        }
        listener.onUpdate(diff: [])
        return handle
    }
    override func getEventTimelineItemByEventId(eventId: String) async throws -> EventTimelineItem {
        lock.withLock { value }
    }
    override func markAsRead(receiptType: ReceiptType) async throws { sideEffects.append("read") }
    override func paginateBackwards(numEvents: UInt16) async throws -> Bool {
        sideEffects.append("paginate")
        return true
    }
    func emit(_ value: EventTimelineItem) {
        let callbacks = lock.withLock {
            self.value = value
            return listeners
        }
        for callback in callbacks { callback.onUpdate(diff: []) }
    }
}

/// A joined room with a thread list and event-focused timelines keyed by event ID.
final class FakeThreadRoom: Room, @unchecked Sendable {
    let threads: FakeThreadList
    var nextThreadLists: [FakeThreadList] = []
    let timelines: [String: FakeEventTimeline]
    let configurations = Recorder<TimelineConfiguration>()
    let sentSingleReceipts = Recorder<(type: ReceiptType, thread: ReceiptThread, eventID: String)>()
    let markedRoomReceipts = Recorder<ReceiptType>()
    let receiptGate = Gate()
    let singleReceiptGate = Gate()
    let timelineGate = Gate()
    private let lock = NSLock()
    private var storedReceipts: [ReceiptThread: UserReceipt]
    private var storedPrivateReceipts: [ReceiptThread: UserReceipt]
    var eventTimestamps: [String: UInt64]
    var redactedEventIDs = Set<String>()
    var fail = false
    var failSingleReceipt = false
    init(
        threads: FakeThreadList = FakeThreadList(), timelines: [String: FakeEventTimeline] = [:],
        receipts: [ReceiptThread: UserReceipt] = [:], privateReceipts: [ReceiptThread: UserReceipt] = [:],
        eventTimestamps: [String: UInt64] = [:]
    ) {
        self.threads = threads
        self.timelines = timelines
        self.storedReceipts = receipts
        self.storedPrivateReceipts = privateReceipts
        self.eventTimestamps = eventTimestamps
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    var receipts: [ReceiptThread: UserReceipt] {
        get { lock.withLock { storedReceipts } }
        set { lock.withLock { storedReceipts = newValue } }
    }
    var privateReceipts: [ReceiptThread: UserReceipt] {
        get { lock.withLock { storedPrivateReceipts } }
        set { lock.withLock { storedPrivateReceipts = newValue } }
    }
    override func membership() -> Membership { .joined }
    override func threadListService() -> ThreadListService {
        lock.withLock {
            nextThreadLists.isEmpty ? threads : nextThreadLists.removeFirst()
        }
    }
    override func loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String) async throws
        -> UserReceipt?
    {
        await receiptGate.wait()
        switch receiptType {
        case .read: return lock.withLock { storedReceipts[thread] }
        case .readPrivate: return lock.withLock { storedPrivateReceipts[thread] }
        case .fullyRead: return nil
        }
    }
    override func loadOrFetchEvent(eventId: String) async throws -> TimelineEvent {
        let (isRedacted, ts) = lock.withLock { (redactedEventIDs.contains(eventId), eventTimestamps[eventId]) }
        if isRedacted {
            return FakeRedactedTimelineEvent(eventID: eventId, ts: ts ?? 0)
        }
        if let ts {
            return FakeThreadReply(eventID: eventId, root: nil, ts: ts, body: "Event")
        }
        throw URLError(.resourceUnavailable)
    }
    override func sendSingleReceipt(receiptType: ReceiptType, thread: ReceiptThread, eventId: String) async throws {
        await singleReceiptGate.wait()
        if failSingleReceipt { throw ClientError.Generic(msg: "receipt failed", details: nil) }
        sentSingleReceipts.append((receiptType, thread, eventId))
    }
    override func markAsRead(receiptType: ReceiptType) async throws {
        markedRoomReceipts.append(receiptType)
    }
    override func timelineWithConfiguration(configuration: TimelineConfiguration) async throws -> Timeline {
        configurations.append(configuration)
        await timelineGate.wait()
        guard !fail, case .event(let eventID, _, _) = configuration.focus, let timeline = timelines[eventID] else {
            throw ClientError.Generic(msg: "preview unavailable", details: nil)
        }
        return timeline
    }
}

/// Answers a room lookup with that room in `rooms`, or else with `room`.
final class FakeThreadClient: Client, @unchecked Sendable {
    let room: FakeThreadRoom
    let rooms: [String: FakeThreadRoom]
    init(_ room: FakeThreadRoom, rooms: [String: FakeThreadRoom] = [:]) {
        self.room = room
        self.rooms = rooms
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func getRoom(roomId: String) throws -> Room? { rooms[roomId] ?? room }
}

func threadEvent(
    _ id: String, timestamp: UInt64 = 1_000, sender: String = "@alice:example.org", isOwn: Bool = false,
    content: TimelineItemContent? = nil
) -> ThreadListItemEvent {
    ThreadListItemEvent(
        eventId: id, timestamp: timestamp, sender: sender, senderProfile: .unavailable, isOwn: isOwn,
        content: content ?? textEvent(id, body: "Original snapshot").content)
}

private final class FakeRedactedTimelineEvent: TimelineEvent, @unchecked Sendable {
    let id: String
    let ts: UInt64
    init(eventID: String, ts: UInt64) {
        self.id = eventID
        self.ts = ts
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func eventId() -> String { id }
    override func timestamp() -> UInt64 { ts }
    override func senderId() -> String { "@alice:example.org" }
    override func content() throws -> TimelineEventContent {
        throw ClientError.Generic(msg: "Failed to get original content", details: nil)
    }
}
