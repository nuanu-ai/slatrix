import Foundation
import MatrixRustSDK
import Observation

/// A thread as the thread list last reported it; `root` and `latest` are placeholders until their previews hydrate.
struct ThreadFeedItem: Identifiable, Hashable {
    var id: String
    var roomID: String
    var roomName: String
    var isDirect = false
    var isPrivate = false
    var root: ChatMessage
    var latest: ChatMessage?
    var replyCount: Int
    var isUnread = false
    var lastActivityAt: Date { latest?.timestamp ?? root.timestamp }
}

/// One thread message's current content. Hydration changes only this, so only the row showing it redraws.
@MainActor
@Observable final class ThreadPreview {
    enum State: String, Hashable { case snapshot, loading, ready, failed }
    fileprivate(set) var state = State.snapshot
    fileprivate(set) var message: ChatMessage?
    fileprivate(set) var error: String?

    fileprivate init(state: State, message: ChatMessage?, error: String?) {
        self.state = state
        self.message = message
        self.error = error
    }

    /// What a row shows for `snapshot`, the thread list's placeholder for this message.
    func shown(_ snapshot: ChatMessage) -> ChatMessage {
        guard var message else { return ThreadFeedService.placeholder(snapshot, failed: state == .failed) }
        message.replyCount = snapshot.replyCount
        return message
    }
}

struct ThreadFeedRoomState: Identifiable, Hashable {
    enum State: String, Hashable { case unloaded, loading, ready, error }
    var id: String
    var name: String
    var state: State = .unloaded
    var hasMore = true
    var errorMessage: String? = nil
}

struct ThreadFeedReceipt: Equatable, Hashable, Sendable {
    var eventID: String
    var timestamp: UInt64?
}

struct LocalThreadAck: Equatable, Hashable, Sendable {
    var eventID: String
    var cutoffMs: UInt64?
}

enum ThreadFeedMapping {
    static func isInScope(_ room: ChatRoom, workspaceID: String?) -> Bool {
        room.membership == "join" && !room.isSpace
            && WorkspaceMembership.includes(direct: room.isDirect, spaceIDs: room.spaceIDs, spaceID: workspaceID)
    }

    static func roomPriorityBefore(_ lhs: ChatRoom, _ rhs: ChatRoom) -> Bool {
        if (lhs.mentions > 0) != (rhs.mentions > 0) { return lhs.mentions > 0 }
        if lhs.favorite != rhs.favorite { return lhs.favorite }
        if lhs.hasUnread != rhs.hasUnread { return lhs.hasUnread }
        if lhs.latest?.timestamp != rhs.latest?.timestamp {
            switch (lhs.latest?.timestamp, rhs.latest?.timestamp) {
            case (let l?, let r?): return l > r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): break
            }
        }
        let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }

    static func message(_ event: ThreadListItemEvent, roomID: String) -> ChatMessage {
        let name = MatrixMapping.profileName(event.senderProfile, userID: event.sender)
        var message: ChatMessage
        if case .msgLike(let content) = event.content {
            message = MatrixMapping.project(
                content, id: event.eventId, roomID: roomID, senderID: event.sender, senderName: name,
                timestamp: event.timestamp)
        } else {
            message = ChatMessage(
                id: event.eventId, roomID: roomID, senderID: event.sender, senderName: name,
                body: "Thread message is not available yet",
                timestamp: Date(timeIntervalSince1970: Double(event.timestamp) / 1000), kind: "unavailable")
        }
        if message.formattedBody?.localizedCaseInsensitiveContains("data-mx-spoiler") == true {
            message.body = "[Spoiler hidden]"
        }
        if case .ready(_, _, let avatar, _, _) = event.senderProfile { message.avatarURL = avatar }
        return message
    }

    static func isParticipated(
        roomID: String, isDirect: Bool, rootID: String, rootIsOwn: Bool, latestIsOwn: Bool, hasThreadReceipt: Bool,
        knownParticipated: Set<String>
    ) -> Bool {
        if isDirect || rootIsOwn || latestIsOwn || hasThreadReceipt { return true }
        return knownParticipated.contains(ActivityService.key(roomID: roomID, eventID: rootID))
    }

    static func isParticipated(
        _ value: ThreadListItem, room: ChatRoom, ownUserID: String?,
        threadReceipts: [String: [ThreadFeedReceipt]], notifiedThreadKeys: Set<String> = []
    ) -> Bool {
        guard let ownUserID else { return true }
        let root = value.rootEvent
        let latestIsOwn = value.latestEvent.map { $0.isOwn || $0.sender == ownUserID } ?? false
        return isParticipated(
            roomID: room.id, isDirect: room.isDirect, rootID: root.eventId,
            rootIsOwn: root.isOwn || root.sender == ownUserID, latestIsOwn: latestIsOwn,
            hasThreadReceipt: !(threadReceipts[root.eventId]?.isEmpty ?? true),
            knownParticipated: notifiedThreadKeys)
    }

    static func isRead(_ latest: ThreadListItemEvent, by receipts: [ThreadFeedReceipt]) -> Bool {
        receipts.contains { receipt in
            receipt.eventID == latest.eventId || receipt.timestamp.map { $0 > latest.timestamp } == true
        }
    }

    static func isUnread(
        latest: ThreadListItemEvent?, ownUserID: String?, threadReceipts: [ThreadFeedReceipt],
        unthreadedReceipts: [ThreadFeedReceipt]
    ) -> Bool {
        guard let latest, let ownUserID, !latest.isOwn, latest.sender != ownUserID else { return false }
        return !isRead(latest, by: threadReceipts) && !isRead(latest, by: unthreadedReceipts)
    }

    static func isLocallyRead(_ latest: ThreadListItemEvent?, ack: LocalThreadAck?) -> Bool {
        guard let latest, let ack else { return false }
        return ack.eventID == latest.eventId || ack.cutoffMs.map { $0 > latest.timestamp } == true
    }

    static func project(
        _ values: [ThreadListItem], room: ChatRoom, ownUserID: String? = nil,
        threadReceipts: [String: [ThreadFeedReceipt]] = [:], unthreadedReceipts: [ThreadFeedReceipt] = [],
        locallyRead: [String: LocalThreadAck] = [:], notifiedThreadKeys: Set<String> = []
    ) -> [ThreadFeedItem] {
        var unique: [String: ThreadFeedItem] = [:]
        for value in values {
            guard
                isParticipated(
                    value, room: room, ownUserID: ownUserID, threadReceipts: threadReceipts,
                    notifiedThreadKeys: notifiedThreadKeys)
            else { continue }
            var root = message(value.rootEvent, roomID: room.id)
            root.replyCount = Int(value.numReplies)
            let id = ActivityService.key(roomID: room.id, eventID: root.eventID)
            let latestEvent = value.latestEvent
            let readLocally = isLocallyRead(latestEvent, ack: locallyRead[id])
            let unread =
                !readLocally
                && isUnread(
                    latest: latestEvent, ownUserID: ownUserID, threadReceipts: threadReceipts[root.eventID] ?? [],
                    unthreadedReceipts: unthreadedReceipts)
            let item = ThreadFeedItem(
                id: id, roomID: room.id, roomName: room.name, isDirect: room.isDirect, isPrivate: room.isPrivate,
                root: root,
                latest: latestEvent.map { message($0, roomID: room.id) }, replyCount: Int(value.numReplies),
                isUnread: unread)
            if unique[id].map({ $0.lastActivityAt > item.lastActivityAt }) != true { unique[id] = item }
        }
        return Array(unique.values)
    }
}

private final class ThreadFeedItemsObserver: ThreadListEntriesListener, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ThreadListItem] = []
    private var revision = 0
    let callback: @Sendable ([ThreadListItem], Int) -> Void
    init(_ callback: @escaping @Sendable ([ThreadListItem], Int) -> Void) { self.callback = callback }
    func onUpdate(diff: [ThreadListUpdate]) {
        lock.lock()
        items.apply(diff.map(\.change))
        revision += 1
        let snapshot = items
        let next = revision
        lock.unlock()
        callback(snapshot, next)
    }
}

private final class ThreadFeedPaginationObserver: ThreadListPaginationStateListener, @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0
    let callback: @Sendable (ThreadListPaginationState, Int) -> Void
    init(_ callback: @escaping @Sendable (ThreadListPaginationState, Int) -> Void) { self.callback = callback }
    func onUpdate(state: ThreadListPaginationState) {
        lock.lock()
        revision += 1
        let next = revision
        lock.unlock()
        callback(state, next)
    }
}

private final class ThreadPreviewObserver: TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0
    let callback: @Sendable (Int) -> Void
    init(_ callback: @escaping @Sendable (Int) -> Void) { self.callback = callback }
    func onUpdate(diff: [TimelineDiff]) {
        lock.lock()
        revision += 1
        let next = revision
        lock.unlock()
        callback(next)
    }
}

/// Serializes complete subscription snapshots; selection, feed and mutations share one union.
@MainActor
final class RoomSubscriptionCoordinator {
    private var service: RoomListService?
    private var activeRoomID: String?
    private var feedRoomIDs = Set<String>()
    private var recentRoomIDs = Set<String>()
    private var mutationRooms: [UUID: String] = [:]
    private var generation = UUID()
    private var pending: Task<Void, Error>?

    func attach(_ service: RoomListService?) {
        generation = UUID()
        pending?.cancel()
        pending = nil
        self.service = service
        activeRoomID = nil
        feedRoomIDs = []
        recentRoomIDs = []
        mutationRooms = [:]
    }

    /// `recent` are the conversations kept open for coming back to.
    func setActiveRoom(_ roomID: String?, recent: [String] = []) async throws {
        activeRoomID = roomID
        recentRoomIDs = Set(recent)
        try await enqueue()
    }
    func setFeedRooms(_ roomIDs: Set<String>) async throws {
        feedRoomIDs = roomIDs
        try await enqueue()
    }

    /// Keeps a newly created room syncing without changing selection or replacing feed rooms.
    func withMutationRoom<T>(roomID: String, operation: @MainActor () async throws -> T) async throws -> T {
        let lease = UUID()
        let account = generation
        mutationRooms[lease] = roomID
        do {
            try await enqueue()
            try Task.checkCancellation()
            guard generation == account else { throw CancellationError() }
            let result = try await operation()
            try Task.checkCancellation()
            guard generation == account else { throw CancellationError() }
            await releaseMutation(lease, account: account)
            guard generation == account else { throw CancellationError() }
            return result
        } catch {
            await releaseMutation(lease, account: account)
            guard generation == account else { throw CancellationError() }
            throw error
        }
    }

    private func releaseMutation(_ lease: UUID, account: UUID) async {
        guard generation == account, mutationRooms.removeValue(forKey: lease) != nil else { return }
        // Linking success must not become a false write failure if subscription cleanup fails.
        // The next active/feed/mutation snapshot retries the desired union without this lease.
        try? await enqueue()
    }

    static func combined(
        activeRoomID: String?, feedRoomIDs: Set<String>, mutationRoomIDs: Set<String> = []
    ) -> [String] {
        var rooms = feedRoomIDs.union(mutationRoomIDs)
        if let activeRoomID { rooms.insert(activeRoomID) }
        return rooms.sorted()
    }

    private func enqueue() async throws {
        guard let service else { throw MatrixServiceError.signedOut }
        let target = Self.combined(
            activeRoomID: activeRoomID, feedRoomIDs: feedRoomIDs.union(recentRoomIDs),
            mutationRoomIDs: Set(mutationRooms.values))
        let previous = pending
        let token = generation
        let next = Task { @MainActor [weak self] in
            _ = try? await previous?.value
            guard let self, self.generation == token, !Task.isCancelled else { throw CancellationError() }
            try await service.setRoomSubscriptions(roomIds: target)
            guard self.generation == token, !Task.isCancelled else { throw CancellationError() }
        }
        pending = next
        try await next.value
    }
}

@MainActor
@Observable final class ThreadFeedService {
    private(set) var items: [ThreadFeedItem] = []
    /// Joined rooms known to hold an unread thread across active or recently viewed scopes, for the sidebar.
    private(set) var unreadRoomIDs = Set<String>()
    private(set) var roomStates: [ThreadFeedRoomState] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var liveRoomCount = 0
    var checkedRoomCount: Int { roomStates.filter { $0.state == .ready || $0.state == .error }.count }
    var failedRoomCount: Int { roomStates.filter { $0.state == .error }.count }
    var hasOlderThreads: Bool {
        !isDiscovering
            && roomStates.contains {
                $0.state == .unloaded || (($0.state == .ready || $0.state == .loading) && $0.hasMore)
            }
    }
    var totalRoomCount: Int { roomStates.count }
    var canCheckMore: Bool { roomStates.contains { $0.state == .unloaded } }
    private(set) var isActive = false
    /// Changes once per settled open so mounted rows re-attach live preview listeners after a refresh.
    private(set) var sessionID = UUID()
    /// True while opening checks every room's first page and the first screen's current text, so the list shows once,
    /// in its final order, instead of rows arriving and moving under the reader.
    private(set) var isDiscovering = false
    // Separate concurrency budgets so preview hydration, room discovery, and receipt event lookups never starve each other.
    private nonisolated static let paginationConcurrency = 16
    private let paginationLimit = ConcurrencyLimit(slots: paginationConcurrency)
    private let previewLimit = ConcurrencyLimit(slots: 12)
    private let receiptLookupLimit = ConcurrencyLimit(slots: 12)
    @ObservationIgnored var hydrationTimeout: Duration = .milliseconds(400)
    @ObservationIgnored var paginateTimeout: Duration = .seconds(5)
    @ObservationIgnored var previewTimeout: Duration = .seconds(10)
    private var client: Client?
    private var workspaceID: String?
    private var ownUserID: String?
    private var rooms: [ChatRoom] = []
    private var generation = UUID()
    private var subscriptionOrder: [String] = []
    private var subscriptions: ((Set<String>) async throws -> Void)?
    private var onReceiptTimestamps: (([String: UInt64]) -> Void)?
    private final class Record {
        let room: Room
        let service: ThreadListService
        let token = UUID()
        var handles: [TaskHandle] = []
        var values: [ThreadListItem] = [] { didSet { projected = nil } }
        var unthreadedReceipts: [ThreadFeedReceipt] = []
        var threadReceipts: [String: [ThreadFeedReceipt]] = [:]
        var receiptRevision = 0
        var needsReceiptRefresh = false
        var receiptTask: Task<Void, Never>?
        /// `values` as rows, kept until they or the room change; projecting every room on each page is the cost.
        var projected: [ThreadFeedItem]?
        var revision = 0
        var paginationRevision = 0
        init(room: Room, service: ThreadListService) {
            self.room = room
            self.service = service
        }
        func cancel() {
            receiptTask?.cancel()
            receiptTask = nil
            for item in handles { item.cancel() }
            handles = []
        }
    }
    private var records: [String: Record] = [:]
    private final class Preview {
        let token = UUID()
        var state = ThreadPreview.State.loading
        var message: ChatMessage?
        var error: String?
        var revision = 0
        var timeline: Timeline?
        var handle: TaskHandle?
        var task: Task<Void, Never>?
        func cancel() {
            task?.cancel()
            handle?.cancel()
            task = nil
            handle = nil
            timeline = nil
        }
    }
    // Rows build their previews in the feed's body; observing these would tie every row to every hydration.
    @ObservationIgnored private var previews: [String: Preview] = [:]
    @ObservationIgnored private var previewOrder: [String] = []
    @ObservationIgnored private var shownPreviews: [String: ThreadPreview] = [:]
    /// What the feed last showed per workspace scope and each message's current content, kept across closing so a
    /// reopened feed shows them at once while it checks again; signing out forgets them.
    @ObservationIgnored private var lastShownByScope: [String?: [ThreadFeedItem]] = [:]
    @ObservationIgnored private var current: [String: ChatMessage] = [:]
    private struct UnreadSnapshot: Equatable {
        var unread: Int
        var unreadMessages: Int
        var mentions: Int
        var isMarkedUnread: Bool
        func decreased(from previous: Self) -> Bool {
            unread < previous.unread || unreadMessages < previous.unreadMessages || mentions < previous.mentions
                || (previous.isMarkedUnread && !isMarkedUnread)
        }
    }
    /// Latest reply event ID and cutoff already confirmed read locally, by thread key, so read state clears before sync echoes.
    @ObservationIgnored private var locallyReadThreads: [String: LocalThreadAck] = [:]
    @ObservationIgnored private var unreadByRoom: [String: UnreadSnapshot] = [:]
    @ObservationIgnored private var notifiedThreadKeys = Set<String>()
    /// Participated thread keys observed from own replies or thread receipts, retained if another person replies next.
    @ObservationIgnored private var observedParticipatedKeys = Set<String>()
    @ObservationIgnored private var receiptEventTimestamps: [String: UInt64] = [:]
    @ObservationIgnored private var failedReceiptLookups = Set<String>()
    /// Cached rows per room captured when reopening a warm scope so a transient timeout does not erase unread rows.
    @ObservationIgnored private var previousItemsByRoom: [String: [ThreadFeedItem]] = [:]
    private static let firstScreen = 8
    @ObservationIgnored private var publishPending = false

    private var effectiveParticipatedKeys: Set<String> {
        observedParticipatedKeys.isEmpty ? notifiedThreadKeys : notifiedThreadKeys.union(observedParticipatedKeys)
    }

    private func rememberObservedParticipation(
        roomID: String, values: [ThreadListItem], threadReceipts: [String: [ThreadFeedReceipt]]
    ) {
        guard let ownUserID else { return }
        if observedParticipatedKeys.count > 4_000 { observedParticipatedKeys.removeAll(keepingCapacity: true) }
        for value in values {
            let rootID = value.rootEvent.eventId
            let latestIsOwn = value.latestEvent.map { $0.isOwn || $0.sender == ownUserID } ?? false
            if latestIsOwn || !(threadReceipts[rootID]?.isEmpty ?? true) {
                observedParticipatedKeys.insert(ActivityService.key(roomID: roomID, eventID: rootID))
            }
        }
    }

    /// Restores cached items (or marks discovery active on a cold scope) synchronously before the first frame paints,
    /// invalidating any in-flight open for another workspace so it cannot republish stale rows into this scope.
    func prepare(workspaceID: String?) {
        if isActive, self.workspaceID == workspaceID, !isDiscovering { return }
        close()
        self.workspaceID = workspaceID
        items = lastShownByScope[workspaceID] ?? []
        isDiscovering = true
    }

    func open(
        client: Client, rooms: [ChatRoom], workspaceID: String?, ownUserID: String? = nil,
        notifiedThreadKeys: Set<String> = [], knownReceiptTimestamps: [String: UInt64] = [:],
        onReceiptTimestamps: (([String: UInt64]) -> Void)? = nil,
        subscriptions: @escaping (Set<String>) async throws -> Void
    ) async {
        close()
        isActive = true
        self.client = client
        self.workspaceID = workspaceID
        self.ownUserID = ownUserID
        self.notifiedThreadKeys = notifiedThreadKeys
        self.onReceiptTimestamps = onReceiptTimestamps
        self.subscriptions = subscriptions
        failedReceiptLookups.removeAll(keepingCapacity: true)
        if !knownReceiptTimestamps.isEmpty { recordReceiptEventTimestamps(knownReceiptTimestamps, notifyOwner: false) }
        let token = generation
        if let cached = lastShownByScope[workspaceID] {
            items = cached
            previousItemsByRoom = Dictionary(grouping: cached, by: \.roomID)
        }
        isDiscovering = true
        defer { if generation == token { isDiscovering = false } }
        updateRooms(rooms)
        if self.rooms.isEmpty {
            do { try await subscriptions([]) } catch {
                if generation == token { errorMessage = MatrixService.safeError(error) }
            }
        }
        await discoverUnloadedRooms(token: token)
        guard generation == token else { return }
        await refreshDirtyReceipts(token: token)
        guard generation == token else { return }
        // The thread list carries messages as first sent, so uncached rows on the first screen wait briefly for their
        // current text; rows already cached in `current` show immediately without blocking on preview timelines.
        let uncachedFirst = sortedItems().prefix(Self.firstScreen).filter { item in
            let rootKey = ActivityService.key(roomID: item.roomID, eventID: item.root.eventID)
            if current[rootKey] == nil { return true }
            if let latest = item.latest, latest.eventID != item.root.eventID {
                return current[ActivityService.key(roomID: item.roomID, eventID: latest.eventID)] == nil
            }
            return false
        }
        if !uncachedFirst.isEmpty {
            await waitBriefly(for: hydrationTimeout) {
                await withTaskGroup(of: Void.self) { rows in
                    for item in uncachedFirst {
                        rows.addTask { @MainActor in await self.hydratePreview(item) }
                    }
                }
            }
        }
        guard generation == token else { return }
        // Catch any room that joined or updated receipts during the brief preview wait before publishing.
        if canCheckMore { await discoverUnloadedRooms(token: token) }
        guard generation == token else { return }
        await refreshDirtyReceipts(token: token)
        guard generation == token else { return }
        isDiscovering = false
        sessionID = token
        publishItems()
        lastShownByScope[workspaceID] = items
    }

    private func discoverUnloadedRooms(token: UUID) async {
        while generation == token, isActive, !Task.isCancelled, canCheckMore {
            let pending = roomStates.filter { $0.state == .unloaded }.map(\.id)
            await paginate(roomIDs: pending)
            guard generation == token else { return }
            // A cancelled or competing operation must not turn automatic discovery into a busy loop.
            if roomStates.filter({ $0.state == .unloaded }).map(\.id) == pending { break }
        }
    }

    /// Runs `operation` up to `timeout` without blocking on unstructured preview tasks once the deadline elapses.
    private func waitBriefly(for timeout: Duration, operation: @escaping @MainActor () async -> Void) async {
        var continuation: CheckedContinuation<Void, Never>?
        var finished = false
        var timer: Task<Void, Never>?
        var worker: Task<Void, Never>?
        func finish() {
            guard !finished else { return }
            finished = true
            timer?.cancel()
            timer = nil
            let pending = continuation
            continuation = nil
            pending?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if finished || Task.isCancelled {
                    cont.resume()
                    return
                }
                continuation = cont
                worker = Task { @MainActor in
                    guard !finished, !Task.isCancelled else { return }
                    timer = Task(priority: .utility) {
                        try? await Task.sleep(for: timeout)
                        await MainActor.run { finish() }
                    }
                    await operation()
                    finish()
                }
            }
        } onCancel: {
            Task { @MainActor in
                worker?.cancel()
                finish()
            }
        }
    }

    /// Forgets what the feed showed, for signing out.
    func reset() {
        close()
        lastShownByScope = [:]
        current = [:]
        locallyReadThreads = [:]
        observedParticipatedKeys = []
        receiptEventTimestamps = [:]
        failedReceiptLookups = []
        if !unreadRoomIDs.isEmpty { unreadRoomIDs = [] }
    }

    /// Keeps newly notified or participated threads visible while the feed is open.
    func updateNotifiedThreads(_ keys: Set<String>) {
        guard isActive, keys != notifiedThreadKeys else { return }
        let changed = keys.symmetricDifference(notifiedThreadKeys)
        let added = keys.subtracting(notifiedThreadKeys)
        notifiedThreadKeys = keys
        let changedRooms = Set(changed.compactMap(ActivityService.roomID(fromKey:)))
        for roomID in changedRooms { records[roomID]?.projected = nil }
        if !added.isEmpty {
            let addedRooms = Set(added.compactMap(ActivityService.roomID(fromKey:)))
            for roomID in addedRooms where records[roomID] != nil { refreshReceipts(for: roomID) }
        }
        publishSoon()
    }

    func close() {
        if isActive, !isDiscovering { lastShownByScope[workspaceID] = items }
        generation = UUID()
        for item in records.values { item.cancel() }
        records = [:]
        for item in previews.values { item.cancel() }
        previews = [:]
        previewOrder = []
        shownPreviews = [:]
        previousItemsByRoom = [:]
        client = nil
        ownUserID = nil
        notifiedThreadKeys = []
        onReceiptTimestamps = nil
        subscriptions = nil
        rooms = []
        unreadByRoom = [:]
        subscriptionOrder = []
        items = []
        roomStates = []
        isLoading = false
        isDiscovering = false
        errorMessage = nil
        liveRoomCount = 0
        isActive = false
        updateUnreadRoomIDs()
    }

    func unavailable(_ message: String) {
        close()
        errorMessage = message
    }

    private func clearUnreadInCachesAndWarmItems(where shouldClear: (ThreadFeedItem) -> Bool) {
        for (scope, var cached) in lastShownByScope {
            var changed = false
            for index in cached.indices where cached[index].isUnread && shouldClear(cached[index]) {
                cached[index].isUnread = false
                changed = true
            }
            if changed { lastShownByScope[scope] = cached }
        }
        if isActive, isDiscovering {
            var updated = items
            var changed = false
            for index in updated.indices where updated[index].isUnread && shouldClear(updated[index]) {
                updated[index].isUnread = false
                changed = true
            }
            if changed { items = updated }
        }
        for (roomID, var preserved) in previousItemsByRoom {
            var changed = false
            for index in preserved.indices where preserved[index].isUnread && shouldClear(preserved[index]) {
                preserved[index].isUnread = false
                changed = true
            }
            if changed { previousItemsByRoom[roomID] = preserved }
        }
    }

    private func recordLocalThreadAck(key: String, eventID: String, cutoffMs: UInt64?) {
        if let existing = locallyReadThreads[key] {
            switch (existing.cutoffMs, cutoffMs) {
            case (let old?, let new?) where old > new:
                return
            case (let old?, nil):
                locallyReadThreads[key] = LocalThreadAck(eventID: eventID, cutoffMs: old)
                return
            default:
                break
            }
        }
        locallyReadThreads[key] = LocalThreadAck(eventID: eventID, cutoffMs: cutoffMs)
    }

    /// Clears a thread's unread indicator once a read receipt succeeds, before sync echoes it back.
    func markThreadRead(
        roomID: String, rootID: String, eventID: String? = nil, acknowledgedAt: Date? = nil, deferPublish: Bool = false
    ) {
        let key = ActivityService.key(roomID: roomID, eventID: rootID)
        let newestCached = lastShownByScope.values.lazy.flatMap { $0 }
            .filter { $0.id == key }
            .max { $0.lastActivityAt < $1.lastActivityAt }
        let recordLatest = records[roomID]?.values.first(where: { $0.rootEvent.eventId == rootID })?.latestEvent
        let readEventID = eventID ?? recordLatest?.eventId ?? newestCached?.latest?.eventID
        let effectiveCutoff =
            acknowledgedAt
            ?? (recordLatest.flatMap {
                $0.eventId == readEventID ? Date(timeIntervalSince1970: Double($0.timestamp) / 1000) : nil
            })
        let cutoffMs = effectiveCutoff.map(ActivityBadge.milliseconds(for:))
        if let readEventID { recordLocalThreadAck(key: key, eventID: readEventID, cutoffMs: cutoffMs) }
        clearUnreadInCachesAndWarmItems { item in
            guard item.id == key else { return false }
            if let readEventID {
                if item.latest?.eventID == readEventID { return true }
                if let cutoffMs { return cutoffMs > ActivityBadge.milliseconds(for: item.lastActivityAt) }
                return false
            }
            return true
        }
        if let record = records[roomID] { record.projected = nil }
        guard !deferPublish else { return }
        updateUnreadRoomIDs()
        guard isActive, records[roomID] != nil else { return }
        publishItems()
        refreshReceipts(for: roomID)
    }

    /// Publishes and refreshes receipts once per room after a bulk Mark all as read batch completes.
    func finishBulkThreadReads(roomIDs: Set<String>) {
        updateUnreadRoomIDs()
        guard isActive else { return }
        publishItems()
        for roomID in roomIDs where records[roomID] != nil { refreshReceipts(for: roomID) }
    }

    /// Captures the current latest reply event ID for each known thread in `roomID`, before an async room-wide read.
    func snapshotLatestEventIDs(roomID: String) -> [String: String] {
        var result: [String: String] = [:]
        if let record = records[roomID] {
            for value in record.values {
                if let latestID = value.latestEvent?.eventId {
                    result[ActivityService.key(roomID: roomID, eventID: value.rootEvent.eventId)] = latestID
                }
            }
        } else {
            var newestByKey: [String: (eventID: String, activityAt: Date)] = [:]
            for cached in lastShownByScope.values {
                for item in cached where item.roomID == roomID {
                    guard let latestID = item.latest?.eventID else { continue }
                    if newestByKey[item.id].map({ item.lastActivityAt > $0.activityAt }) ?? true {
                        newestByKey[item.id] = (latestID, item.lastActivityAt)
                    }
                }
            }
            for (key, value) in newestByKey { result[key] = value.eventID }
        }
        return result
    }

    /// Clears every thread's unread indicator in `roomID` once the room itself is marked read. When `snapshot` is
    /// passed, only replies known at the time the read started are marked locally read so a newer reply stays unread.
    func markRoomRead(roomID: String, snapshot: [String: String]? = nil) {
        let acknowledged = snapshot ?? snapshotLatestEventIDs(roomID: roomID)
        for (key, latestID) in acknowledged { recordLocalThreadAck(key: key, eventID: latestID, cutoffMs: nil) }
        clearUnreadInCachesAndWarmItems { item in
            guard item.roomID == roomID else { return false }
            return snapshot == nil || item.latest.map { acknowledged[item.id] == $0.eventID } == true
        }
        if let record = records[roomID] { record.projected = nil }
        updateUnreadRoomIDs()
        guard isActive, records[roomID] != nil else { return }
        publishItems()
        refreshReceipts(for: roomID)
    }

    /// Whether `Threads` already knows `(roomID, rootID)` as a participated thread (own root, own reply, or receipt).
    func isKnownParticipated(roomID: String, rootID: String) -> Bool {
        let key = ActivityService.key(roomID: roomID, eventID: rootID)
        if observedParticipatedKeys.contains(key) || locallyReadThreads[key] != nil { return true }
        if isActive, items.contains(where: { $0.id == key }) { return true }
        return lastShownByScope.values.contains { cached in cached.contains { $0.id == key } }
    }

    /// Returns unread threads across active and cached scopes for rooms in `workspaceID`, keeping the newest reply per
    /// thread so bulk Mark all as read covers everything visible and cached in that workspace.
    func unreadItems(inWorkspace workspaceID: String?, rooms: [ChatRoom]) -> [ThreadFeedItem] {
        let allowed = Set(
            rooms.filter { ThreadFeedMapping.isInScope($0, workspaceID: workspaceID) }.map(\.id))
        guard !allowed.isEmpty else { return [] }
        var byID: [String: ThreadFeedItem] = [:]
        var liveActivityByID: [String: Date] = [:]
        var exhaustedRooms = Set<String>()
        if isActive {
            for item in items where allowed.contains(item.roomID) {
                liveActivityByID[item.id] = item.lastActivityAt
                if item.isUnread { byID[item.id] = item }
            }
            if !isDiscovering {
                exhaustedRooms = Set(roomStates.filter { $0.state == .ready && !$0.hasMore }.map(\.id))
            }
        }
        for (scope, cached) in lastShownByScope where !isActive || scope != self.workspaceID {
            for item in cached
            where item.isUnread && allowed.contains(item.roomID) && !exhaustedRooms.contains(item.roomID) {
                if let liveDate = liveActivityByID[item.id], liveDate >= item.lastActivityAt { continue }
                if byID[item.id].map({ item.lastActivityAt > $0.lastActivityAt }) ?? true {
                    byID[item.id] = item
                }
            }
        }
        return Array(byID.values)
    }

    func updateRooms(_ candidates: [ChatRoom]) {
        guard isActive else { return }
        let scoped = candidates.filter { ThreadFeedMapping.isInScope($0, workspaceID: workspaceID) }
        let next: [ChatRoom]
        if rooms.isEmpty {
            next = scoped.sorted(by: ThreadFeedMapping.roomPriorityBefore)
        } else {
            // Preserve existing room order while open so frequent unread/latest ticks never churn projections.
            let byID = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var ordered: [ChatRoom] = []
            ordered.reserveCapacity(scoped.count)
            var seen = Set<String>()
            for existing in rooms {
                if let current = byID[existing.id] {
                    ordered.append(current)
                    seen.insert(current.id)
                }
            }
            let added = scoped.filter { !seen.contains($0.id) }.sorted(by: ThreadFeedMapping.roomPriorityBefore)
            ordered.append(contentsOf: added)
            next = ordered
        }
        var becameRead: [String] = []
        var nextUnread: [String: UnreadSnapshot] = [:]
        nextUnread.reserveCapacity(next.count)
        for room in next {
            let current = UnreadSnapshot(
                unread: room.unread, unreadMessages: room.unreadMessages, mentions: room.mentions,
                isMarkedUnread: room.isMarkedUnread)
            if let previous = unreadByRoom[room.id], current.decreased(from: previous) {
                becameRead.append(room.id)
            }
            nextUnread[room.id] = current
        }
        unreadByRoom = nextUnread
        for roomID in becameRead { refreshReceipts(for: roomID) }
        // The room list refreshes with every unread change; the feed shows only which rooms, in order, and how.
        if next.elementsEqual(
            rooms,
            by: { $0.id == $1.id && $0.name == $1.name && $0.isDirect == $1.isDirect && $0.isPrivate == $1.isPrivate })
        {
            return
        }
        rooms = next
        for record in records.values { record.projected = nil }
        let allowed = Set(rooms.map(\.id))
        for id in records.keys.filter({ !allowed.contains($0) }) { records.removeValue(forKey: id)?.cancel() }
        let oldLiveRooms = Set(subscriptionOrder.prefix(32))
        subscriptionOrder.removeAll { !allowed.contains($0) }
        let liveRooms = Set(subscriptionOrder.prefix(32))
        liveRoomCount = liveRooms.count
        if oldLiveRooms != liveRooms, let subscriptions {
            let token = generation
            Task { [weak self] in
                guard let self, self.generation == token, Set(self.subscriptionOrder.prefix(32)) == liveRooms else {
                    return
                }
                do { try await subscriptions(liveRooms) } catch {
                    if self.generation == token {
                        self.errorMessage = "Couldn’t get live updates. \(MatrixService.safeError(error))"
                    }
                }
            }
        }
        let existing = Dictionary(uniqueKeysWithValues: roomStates.map { ($0.id, $0) })
        roomStates = rooms.map { room in
            var state = existing[room.id] ?? ThreadFeedRoomState(id: room.id, name: room.name)
            state.name = room.name
            return state
        }
        publishItems()
    }

    func checkMore() async {
        guard !isLoading, isActive else { return }
        await paginate(roomIDs: roomStates.filter { $0.state == .unloaded }.map(\.id))
    }

    func loadOlder() async {
        guard !isLoading, isActive else { return }
        let unloaded = roomStates.filter { $0.state == .unloaded }.map(\.id)
        if !unloaded.isEmpty {
            await paginate(roomIDs: unloaded)
            return
        }
        let candidates = Array(roomStates.filter { $0.state == .ready && $0.hasMore }.prefix(8).map(\.id))
        guard !candidates.isEmpty else { return }
        await paginate(roomIDs: candidates)
    }

    func loadOlder(roomID: String) async {
        guard !isLoading, roomStates.contains(where: { $0.id == roomID && $0.hasMore && $0.state != .unloaded }) else {
            return
        }
        await paginate(roomIDs: [roomID])
    }

    func retryFailed() async {
        guard !isLoading, isActive else { return }
        let failed = roomStates.filter { $0.state == .error }.map(\.id)
        guard !failed.isEmpty else { return }
        await paginate(roomIDs: failed)
    }

    func retry(roomID: String) async {
        guard !isLoading, roomStates.contains(where: { $0.id == roomID && $0.state == .error }) else { return }
        await paginate(roomIDs: [roomID])
    }

    /// Each thread's root, current where its preview has hydrated.
    var roots: [ChatMessage] { items.map { preview(roomID: $0.roomID, eventID: $0.root.eventID).shown($0.root) } }

    /// The current content of a thread message, for the row that shows it.
    func preview(roomID: String, eventID: String) -> ThreadPreview {
        let id = ActivityService.key(roomID: roomID, eventID: eventID)
        if let shown = shownPreviews[id] { return shown }
        // Filled without reading it: the feed's body calls this, and only the row may observe the preview.
        let content = content(id)
        let shown = ThreadPreview(state: content.state, message: content.message, error: content.error)
        shownPreviews[id] = shown
        return shown
    }

    func hydratePreview(_ item: ThreadFeedItem, retry: Bool = false) async {
        guard isActive, rooms.contains(where: { $0.id == item.roomID }) else { return }
        let roomID = item.roomID
        let rootID = item.root.eventID
        guard let latest = item.latest, latest.eventID != rootID else {
            await hydrate(roomID: roomID, eventID: rootID, retry: retry)
            return
        }
        let latestID = latest.eventID
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in await self.hydrate(roomID: roomID, eventID: rootID, retry: retry) }
            group.addTask { @MainActor in await self.hydrate(roomID: roomID, eventID: latestID, retry: retry) }
        }
    }

    private func hydrate(roomID: String, eventID: String, retry: Bool) async {
        guard let client, isActive, !Task.isCancelled else { return }
        let id = ActivityService.key(roomID: roomID, eventID: eventID)
        previewOrder.removeAll { $0 == id }
        previewOrder.append(id)
        if let existing = previews[id] {
            if retry, existing.state == .failed {
                existing.cancel()
                previews[id] = nil
            } else {
                await existing.task?.value
                return
            }
        }
        let preview = Preview()
        let token = generation
        previews[id] = preview
        while previewOrder.count > 64 {
            let removed = previewOrder.removeFirst()
            previews.removeValue(forKey: removed)?.cancel()
            show(removed)
        }
        let previewToken = preview.token
        preview.task = Task { [weak self] in
            guard let self else { return }
            do {
                guard let room = try client.getRoom(roomId: roomID) else { throw MatrixServiceError.noRoom }
                let configuration = TimelineConfiguration(
                    focus: .event(
                        eventId: eventID, numContextEvents: 0, threadMode: .automatic(hideThreadedEvents: false)),
                    filter: .all, internalIdPrefix: nil, dateDividerMode: .daily, trackReadReceipts: .disabled,
                    reportUtds: false)
                let previewDeadline = self.previewTimeout
                let timeline = try await self.previewLimit.run {
                    try await Self.withTimeout(previewDeadline) {
                        try await room.timelineWithConfiguration(configuration: configuration)
                    }
                }
                guard self.generation == token, self.previews[id]?.token == previewToken, !Task.isCancelled else {
                    return
                }
                preview.timeline = timeline
                let handle = await timeline.addListener(
                    listener: ThreadPreviewObserver { [weak self] revision in
                        Task { @MainActor [weak self] in
                            await self?.readPreview(
                                id: id, roomID: roomID, eventID: eventID, generation: token, previewToken: previewToken,
                                revision: revision)
                        }
                    })
                guard self.generation == token, self.previews[id]?.token == previewToken, !Task.isCancelled else {
                    handle.cancel()
                    return
                }
                preview.handle = handle
                await self.readPreview(
                    id: id, roomID: roomID, eventID: eventID, generation: token, previewToken: previewToken,
                    revision: preview.revision)
            } catch {
                guard self.generation == token, self.previews[id]?.token == previewToken, !Task.isCancelled else {
                    return
                }
                preview.state = .failed
                preview.message = nil
                preview.error = MatrixService.safeError(error)
                self.show(id)
            }
            if self.generation == token, self.previews[id]?.token == previewToken { preview.task = nil }
        }
        show(id)
        await preview.task?.value
    }

    private func readPreview(
        id: String, roomID: String, eventID: String, generation: UUID, previewToken: UUID, revision: Int
    ) async {
        guard self.generation == generation, let preview = previews[id], preview.token == previewToken,
            revision >= preview.revision, let timeline = preview.timeline
        else { return }
        preview.revision = revision
        do {
            let event = try await timeline.getEventTimelineItemByEventId(eventId: eventID)
            guard self.generation == generation, previews[id]?.token == previewToken, preview.revision == revision
            else { return }
            guard var message = MatrixMapping.message(event, roomID: roomID, ownUserID: nil) else {
                throw MatrixServiceError.request("This message preview is unavailable.")
            }
            if message.formattedBody?.localizedCaseInsensitiveContains("data-mx-spoiler") == true {
                message.body = "[Spoiler hidden]"
            }
            preview.message = message
            preview.state = .ready
            preview.error = nil
            current[id] = message
        } catch {
            guard self.generation == generation, previews[id]?.token == previewToken, preview.revision == revision
            else { return }
            preview.message = nil
            preview.state = .failed
            preview.error = MatrixService.safeError(error)
        }
        show(id)
    }

    private func record(for roomID: String, client: Client) throws -> Record {
        if let record = records[roomID] { return record }
        guard let room = try client.getRoom(roomId: roomID), room.membership() == .joined else {
            throw MatrixServiceError.noRoom
        }
        let record = Record(room: room, service: room.threadListService())
        let token = generation
        records[roomID] = record
        let recordToken = record.token
        record.handles.append(
            record.service.subscribeToItemsUpdates(
                listener: ThreadFeedItemsObserver { [weak self] values, revision in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, let current = self.records[roomID],
                            current.token == recordToken, revision > current.revision
                        else { return }
                        current.revision = revision
                        current.values = values
                        self.rememberObservedParticipation(
                            roomID: roomID, values: values, threadReceipts: current.threadReceipts)
                        if self.isDiscovering {
                            current.needsReceiptRefresh = true
                        } else {
                            self.refreshReceipts(for: roomID)
                        }
                        self.publishSoon()
                    }
                }))
        record.handles.append(
            record.service.subscribeToPaginationStateUpdates(
                listener: ThreadFeedPaginationObserver { [weak self] state, revision in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, let current = self.records[roomID],
                            current.token == recordToken, revision > current.paginationRevision
                        else { return }
                        current.paginationRevision = revision
                        if case .idle(let endReached) = state { self.update(roomID) { $0.hasMore = !endReached } }
                    }
                }))
        return record
    }

    private func recordReceiptEventTimestamps(_ discovered: [String: UInt64], notifyOwner: Bool = true) {
        guard !discovered.isEmpty else { return }
        if receiptEventTimestamps.count + discovered.count > 4_000 {
            receiptEventTimestamps.removeAll(keepingCapacity: true)
        }
        for (cacheKey, ts) in discovered { receiptEventTimestamps[cacheKey] = ts }
        if notifyOwner { onReceiptTimestamps?(discovered) }
    }

    private func recordFailedReceiptLookups(_ failed: Set<String>) {
        guard !failed.isEmpty else { return }
        if failedReceiptLookups.count + failed.count > 4_000 {
            failedReceiptLookups.removeAll(keepingCapacity: true)
        }
        failedReceiptLookups.formUnion(failed)
    }

    private nonisolated static func sameThreadSummaries(_ lhs: [ThreadListItem], _ rhs: [ThreadListItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            if lhs[index].rootEvent.eventId != rhs[index].rootEvent.eventId
                || lhs[index].latestEvent?.eventId != rhs[index].latestEvent?.eventId
            {
                return false
            }
        }
        return true
    }

    private func refreshDirtyReceipts(token: UUID) async {
        guard generation == token, isActive, let userID = ownUserID else { return }
        let directByRoom = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0.isDirect) })
        let dirty: [(String, Bool, Room, UUID, [ThreadListItem], Int)] = records.compactMap { roomID, record in
            guard record.needsReceiptRefresh else { return nil }
            record.needsReceiptRefresh = false
            record.receiptTask?.cancel()
            record.receiptTask = nil
            record.receiptRevision += 1
            return (
                roomID, directByRoom[roomID] ?? false, record.room, record.token, record.values, record.receiptRevision
            )
        }
        guard !dirty.isEmpty else { return }
        let participated = effectiveParticipatedKeys
        let knownTimestamps = receiptEventTimestamps
        let failedLookups = failedReceiptLookups
        let timeout = paginateTimeout
        let lookupLimit = receiptLookupLimit
        await withTaskGroup(of: (String, UUID, Int, ReceiptLoadResult).self) { group in
            var cursor = 0
            func addNext() {
                guard cursor < dirty.count, !Task.isCancelled else { return }
                let (roomID, isDirect, room, recordToken, values, revision) = dirty[cursor]
                cursor += 1
                group.addTask {
                    let loaded = await Self.loadReceipts(
                        room: room, roomID: roomID, isDirect: isDirect, values: values, ownUserID: userID,
                        knownParticipated: participated, knownTimestamps: knownTimestamps,
                        failedLookups: failedLookups, lookupTimeout: timeout, lookupLimit: lookupLimit)
                    return (roomID, recordToken, revision, loaded)
                }
            }
            for _ in 0..<min(Self.paginationConcurrency, dirty.count) { addNext() }
            for await (roomID, recordToken, revision, loaded) in group {
                guard generation == token, !Task.isCancelled else {
                    group.cancelAll()
                    continue
                }
                recordReceiptEventTimestamps(loaded.timestamps)
                recordFailedReceiptLookups(loaded.failedLookups)
                if let current = records[roomID], current.token == recordToken, current.receiptRevision == revision {
                    current.unthreadedReceipts = loaded.unthreaded
                    current.threadReceipts = loaded.threads
                    current.projected = nil
                    rememberObservedParticipation(
                        roomID: roomID, values: current.values, threadReceipts: loaded.threads)
                }
                addNext()
            }
        }
    }

    private func refreshReceipts(for roomID: String) {
        guard isActive, let userID = ownUserID, let record = records[roomID] else { return }
        if isDiscovering {
            record.receiptRevision += 1
            record.needsReceiptRefresh = true
            return
        }
        let isDirect = rooms.first(where: { $0.id == roomID })?.isDirect ?? false
        record.needsReceiptRefresh = false
        record.receiptTask?.cancel()
        record.receiptRevision += 1
        let token = generation
        let recordToken = record.token
        let revision = record.receiptRevision
        let room = record.room
        let values = record.values
        let participated = effectiveParticipatedKeys
        let knownTimestamps = receiptEventTimestamps
        let failedLookups = failedReceiptLookups
        let timeout = paginateTimeout
        let lookupLimit = receiptLookupLimit
        record.receiptTask = Task { [weak self] in
            let loaded = await Self.loadReceipts(
                room: room, roomID: roomID, isDirect: isDirect, values: values, ownUserID: userID,
                knownParticipated: participated, knownTimestamps: knownTimestamps, failedLookups: failedLookups,
                lookupTimeout: timeout, lookupLimit: lookupLimit)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.generation == token, let current = self.records[roomID],
                    current.token == recordToken, current.receiptRevision == revision
                else { return }
                current.receiptTask = nil
                self.recordReceiptEventTimestamps(loaded.timestamps)
                self.recordFailedReceiptLookups(loaded.failedLookups)
                current.unthreadedReceipts = loaded.unthreaded
                current.threadReceipts = loaded.threads
                current.projected = nil
                self.rememberObservedParticipation(
                    roomID: roomID, values: current.values, threadReceipts: loaded.threads)
                self.publishSoon()
            }
        }
    }

    private nonisolated static func uniqueEventIDs(_ first: String?, _ second: String?) -> [String] {
        switch (first, second) {
        case (let a?, let b?) where a != b: return [a, b]
        case (let a?, _): return [a]
        case (nil, let b?): return [b]
        case (nil, nil): return []
        }
    }

    private final class TimeoutState<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var result: Result<Value, Error>?
        private var worker: Task<Void, Never>?
        private var timer: Task<Void, Never>?

        func setContinuation(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
            let pending: Result<Value, Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let pending {
                continuation.resume(with: pending)
                return false
            }
            return true
        }

        func attach(worker: Task<Void, Never>, timer: Task<Void, Never>) {
            let alreadyDone = lock.withLock {
                self.worker = worker
                self.timer = timer
                return result != nil
            }
            if alreadyDone {
                worker.cancel()
                timer.cancel()
            }
        }

        private struct PendingFinish {
            var continuation: CheckedContinuation<Value, Error>?
            var timer: Task<Void, Never>?
            var worker: Task<Void, Never>?
        }

        func finish(_ outcome: Result<Value, Error>, cancelWorker: Bool = false) {
            let pending = lock.withLock { () -> PendingFinish in
                guard result == nil else { return PendingFinish() }
                result = outcome
                let next = PendingFinish(
                    continuation: continuation, timer: timer, worker: cancelWorker ? worker : nil)
                continuation = nil
                timer = nil
                if cancelWorker { worker = nil }
                return next
            }
            pending.timer?.cancel()
            pending.worker?.cancel()
            pending.continuation?.resume(with: outcome)
        }
    }

    private nonisolated static func withTimeout<Value: Sendable>(
        _ timeout: Duration, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let state = TimeoutState<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.setContinuation(continuation) else { return }
                let worker = Task {
                    do {
                        state.finish(.success(try await operation()))
                    } catch {
                        state.finish(.failure(error))
                    }
                }
                let timer = Task(priority: .utility) {
                    try? await Task.sleep(for: timeout)
                    state.finish(.failure(MatrixServiceError.request("Request timed out.")), cancelWorker: true)
                }
                state.attach(worker: worker, timer: timer)
            }
        } onCancel: {
            state.finish(.failure(CancellationError()), cancelWorker: true)
        }
    }

    private struct ReceiptLoadResult: Sendable {
        var unthreaded: [ThreadFeedReceipt] = []
        var threads: [String: [ThreadFeedReceipt]] = [:]
        var timestamps: [String: UInt64] = [:]
        var failedLookups: Set<String> = []
    }

    private nonisolated static func resolveEventTimestamps(
        _ eventIDs: [String], room: Room, roomID: String, known: [String: UInt64], failed: Set<String>,
        timeout: Duration, limit: ConcurrencyLimit
    ) async -> (resolved: [String: UInt64], failed: Set<String>) {
        let missing = eventIDs.filter { id in
            let cacheKey = "\(roomID)\0\(id)"
            return known[cacheKey] == nil && !failed.contains(cacheKey)
        }
        guard !missing.isEmpty else { return ([:], []) }
        return await withTaskGroup(of: (String, UInt64?, Bool).self) { group in
            for eventID in missing {
                group.addTask {
                    guard !Task.isCancelled else { return (eventID, nil, false) }
                    do {
                        let ts = try await limit.run {
                            try await Self.withTimeout(timeout) {
                                try await room.loadOrFetchEvent(eventId: eventID).timestamp()
                            }
                        }
                        return (eventID, ts, false)
                    } catch is CancellationError {
                        return (eventID, nil, false)
                    } catch {
                        return (eventID, nil, true)
                    }
                }
            }
            var resolved: [String: UInt64] = [:]
            var failedKeys = Set<String>()
            for await (eventID, ts, didFail) in group {
                let cacheKey = "\(roomID)\0\(eventID)"
                if let ts {
                    resolved[cacheKey] = ts
                } else if didFail {
                    failedKeys.insert(cacheKey)
                }
            }
            return (resolved, failedKeys)
        }
    }

    private nonisolated static func loadReceipts(
        room: Room, roomID: String, isDirect: Bool, values: [ThreadListItem], ownUserID: String?,
        knownParticipated: Set<String>, knownTimestamps: [String: UInt64], failedLookups: Set<String>,
        lookupTimeout: Duration, lookupLimit: ConcurrencyLimit
    ) async -> ReceiptLoadResult {
        guard let ownUserID, !values.isEmpty else { return ReceiptLoadResult() }
        var newestByRoot: [String: ThreadListItem] = [:]
        newestByRoot.reserveCapacity(values.count)
        var seededTimestamps = knownTimestamps
        for value in values {
            let root = value.rootEvent
            seededTimestamps["\(roomID)\0\(root.eventId)"] = root.timestamp
            if let latest = value.latestEvent {
                seededTimestamps["\(roomID)\0\(latest.eventId)"] = latest.timestamp
            }
            let activity = value.latestEvent?.timestamp ?? root.timestamp
            if let existing = newestByRoot[root.eventId] {
                let existingActivity = existing.latestEvent?.timestamp ?? existing.rootEvent.timestamp
                if activity >= existingActivity { newestByRoot[root.eventId] = value }
            } else {
                newestByRoot[root.eventId] = value
            }
        }
        var threadReceiptRoots: [String] = []
        threadReceiptRoots.reserveCapacity(newestByRoot.count)
        for (rootID, value) in newestByRoot {
            let root = value.rootEvent
            let latest = value.latestEvent
            let latestIsOwn = latest.map { $0.isOwn || $0.sender == ownUserID } ?? false
            let alreadyParticipated = ThreadFeedMapping.isParticipated(
                roomID: roomID, isDirect: isDirect, rootID: rootID,
                rootIsOwn: root.isOwn || root.sender == ownUserID, latestIsOwn: latestIsOwn,
                hasThreadReceipt: false, knownParticipated: knownParticipated)
            let needsUnreadCheck = latest != nil && !latestIsOwn
            if !alreadyParticipated || needsUnreadCheck { threadReceiptRoots.append(rootID) }
        }

        async let unthreadedPub = try? Self.withTimeout(lookupTimeout) {
            try await room.loadUserReceipt(receiptType: .read, thread: .unthreaded, userId: ownUserID)
        }
        async let unthreadedPriv = try? Self.withTimeout(lookupTimeout) {
            try await room.loadUserReceipt(receiptType: .readPrivate, thread: .unthreaded, userId: ownUserID)
        }

        let rawThreadReceipts: [String: [String]]
        if threadReceiptRoots.isEmpty {
            rawThreadReceipts = [:]
        } else {
            rawThreadReceipts = await withTaskGroup(of: (String, [String]).self, returning: [String: [String]].self) {
                group in
                var cursor = 0
                func addNext() {
                    guard cursor < threadReceiptRoots.count, !Task.isCancelled else { return }
                    let rootID = threadReceiptRoots[cursor]
                    cursor += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (rootID, []) }
                        let thread = ReceiptThread.thread(threadRootEventId: rootID)
                        let pub = try? await Self.withTimeout(lookupTimeout) {
                            try await room.loadUserReceipt(receiptType: .read, thread: thread, userId: ownUserID)
                        }
                        guard !Task.isCancelled else { return (rootID, Self.uniqueEventIDs(pub?.eventId, nil)) }
                        let priv = try? await Self.withTimeout(lookupTimeout) {
                            try await room.loadUserReceipt(
                                receiptType: .readPrivate, thread: thread, userId: ownUserID)
                        }
                        return (rootID, Self.uniqueEventIDs(pub?.eventId, priv?.eventId))
                    }
                }
                for _ in 0..<min(Self.paginationConcurrency, threadReceiptRoots.count) { addNext() }
                var collected: [String: [String]] = [:]
                collected.reserveCapacity(threadReceiptRoots.count)
                for await (rootID, ids) in group {
                    if !ids.isEmpty { collected[rootID] = ids }
                    if Task.isCancelled { group.cancelAll() } else { addNext() }
                }
                return collected
            }
        }
        let unthreadedIDs = uniqueEventIDs((await unthreadedPub)?.eventId, (await unthreadedPriv)?.eventId)
        guard !Task.isCancelled else { return ReceiptLoadResult() }

        // Gather participated unread candidates whose latest reply did not match any receipt event ID directly.
        var unresolvedCandidates: [(rootID: String, latest: ThreadListItemEvent, threadIDs: [String])] = []
        for (rootID, value) in newestByRoot {
            guard let latest = value.latestEvent, !latest.isOwn, latest.sender != ownUserID else { continue }
            let threadIDs = rawThreadReceipts[rootID] ?? []
            let participated = ThreadFeedMapping.isParticipated(
                roomID: roomID, isDirect: isDirect, rootID: rootID,
                rootIsOwn: value.rootEvent.isOwn || value.rootEvent.sender == ownUserID, latestIsOwn: false,
                hasThreadReceipt: !threadIDs.isEmpty, knownParticipated: knownParticipated)
            guard participated else { continue }
            if threadIDs.contains(latest.eventId) || unthreadedIDs.contains(latest.eventId) { continue }
            unresolvedCandidates.append((rootID, latest, threadIDs))
        }

        var discoveredTimestamps: [String: UInt64] = [:]
        var discoveredFailures = Set<String>()
        func makeReceipts(_ ids: [String]) -> [ThreadFeedReceipt] {
            ids.map { eventID in
                let cacheKey = "\(roomID)\0\(eventID)"
                return ThreadFeedReceipt(
                    eventID: eventID, timestamp: discoveredTimestamps[cacheKey] ?? seededTimestamps[cacheKey])
            }
        }

        // Resolve the room's 1-2 unthreaded receipts first so already-covered rooms avoid per-thread event fetches.
        if !unresolvedCandidates.isEmpty && !unthreadedIDs.isEmpty {
            let unthreadedBatch = await resolveEventTimestamps(
                unthreadedIDs, room: room, roomID: roomID, known: seededTimestamps, failed: failedLookups,
                timeout: lookupTimeout, limit: lookupLimit)
            discoveredTimestamps.merge(unthreadedBatch.resolved) { _, new in new }
            discoveredFailures.formUnion(unthreadedBatch.failed)
        }
        let resolvedUnthreaded = makeReceipts(unthreadedIDs)

        var threadEventIDsToResolve = Set<String>()
        for candidate in unresolvedCandidates
        where !ThreadFeedMapping.isRead(candidate.latest, by: resolvedUnthreaded) {
            for eventID in candidate.threadIDs { threadEventIDsToResolve.insert(eventID) }
        }
        if !threadEventIDsToResolve.isEmpty {
            let threadBatch = await resolveEventTimestamps(
                Array(threadEventIDsToResolve), room: room, roomID: roomID, known: seededTimestamps,
                failed: failedLookups.union(discoveredFailures), timeout: lookupTimeout, limit: lookupLimit)
            discoveredTimestamps.merge(threadBatch.resolved) { _, new in new }
            discoveredFailures.formUnion(threadBatch.failed)
        }

        return ReceiptLoadResult(
            unthreaded: resolvedUnthreaded,
            threads: rawThreadReceipts.mapValues(makeReceipts),
            timestamps: discoveredTimestamps,
            failedLookups: discoveredFailures)
    }

    private func paginate(roomIDs: [String]) async {
        guard let client, isActive, !roomIDs.isEmpty else { return }
        let token = generation
        isLoading = true
        errorMessage = nil
        defer { if generation == token { isLoading = false } }
        var requests: [(String, Bool, Room, UUID, ThreadListService, Int, Int)] = []
        var prioritized: [String] = []
        let directByRoom = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0.isDirect) })
        for roomID in roomIDs {
            do {
                // If an earlier timed-out paginate is still stuck in `.loading` on the SDK service, drop it so Retry
                // starts a fresh ThreadListService instead of hitting the SDK's loading no-op.
                if let existing = records[roomID], case .loading = existing.service.paginationState() {
                    records.removeValue(forKey: roomID)?.cancel()
                }
                let record = try record(for: roomID, client: client)
                requests.append(
                    (
                        roomID, directByRoom[roomID] ?? false, record.room, record.token, record.service,
                        record.revision, record.receiptRevision
                    ))
                update(roomID) {
                    $0.state = .loading
                    $0.errorMessage = nil
                }
                prioritized.append(roomID)
            } catch {
                update(roomID) {
                    $0.state = .error
                    $0.errorMessage = MatrixService.safeError(error)
                }
            }
        }
        if !prioritized.isEmpty {
            let prioritizedSet = Set(prioritized)
            subscriptionOrder.removeAll { prioritizedSet.contains($0) }
            subscriptionOrder.insert(contentsOf: prioritized, at: 0)
        }
        let liveRooms = Set(subscriptionOrder.prefix(32))
        liveRoomCount = liveRooms.count
        do { try await subscriptions?(liveRooms) } catch {
            if generation == token {
                errorMessage = "Couldn’t get live updates. \(MatrixService.safeError(error))"
            }
        }
        guard generation == token, !Task.isCancelled else { return }
        let limit = paginationLimit
        let lookupLimit = receiptLookupLimit
        let userID = ownUserID
        let participated = effectiveParticipatedKeys
        let knownTimestamps = receiptEventTimestamps
        let failedLookups = failedReceiptLookups
        let timeout = paginateTimeout
        await withTaskGroup(
            of: (String, UUID, String?, [ThreadListItem], ReceiptLoadResult, Int, Int).self
        ) { group in
            var cursor = 0
            func addNext() {
                guard cursor < requests.count else { return }
                let (id, isDirect, room, recordToken, service, startRevision, startReceiptRevision) = requests[cursor]
                cursor += 1
                group.addTask {
                    let failure: String?
                    do {
                        try await limit.run {
                            try await Self.withTimeout(timeout) { try await service.paginate() }
                        }
                        if case .loading = service.paginationState() {
                            failure = "Request timed out."
                        } else {
                            failure = nil
                        }
                    } catch { failure = await MatrixService.safeError(error) }
                    let values = service.items()
                    let loaded = await Self.loadReceipts(
                        room: room, roomID: id, isDirect: isDirect, values: values, ownUserID: userID,
                        knownParticipated: participated, knownTimestamps: knownTimestamps,
                        failedLookups: failedLookups, lookupTimeout: timeout, lookupLimit: lookupLimit)
                    return (id, recordToken, failure, values, loaded, startRevision, startReceiptRevision)
                }
            }
            for _ in 0..<min(Self.paginationConcurrency, requests.count) { addNext() }
            for await (roomID, recordToken, failure, values, loaded, startRevision, startReceiptRevision) in group {
                guard generation == token, !Task.isCancelled else {
                    group.cancelAll()
                    continue
                }
                recordReceiptEventTimestamps(loaded.timestamps)
                recordFailedReceiptLookups(loaded.failedLookups)
                if let record = records[roomID], record.token == recordToken {
                    let valuesChanged = record.revision != startRevision
                    if !valuesChanged { record.values = values }
                    let summariesMatch = !valuesChanged || Self.sameThreadSummaries(record.values, values)
                    if record.receiptRevision == startReceiptRevision && summariesMatch {
                        record.unthreadedReceipts = loaded.unthreaded
                        record.threadReceipts = loaded.threads
                        record.needsReceiptRefresh = false
                        record.projected = nil
                        rememberObservedParticipation(
                            roomID: roomID, values: record.values, threadReceipts: loaded.threads)
                    } else if isDiscovering {
                        record.needsReceiptRefresh = true
                    } else {
                        record.needsReceiptRefresh = false
                        refreshReceipts(for: roomID)
                    }
                    if failure == nil { previousItemsByRoom.removeValue(forKey: roomID) }
                    update(roomID) {
                        $0.state = failure == nil ? .ready : .error
                        $0.errorMessage = failure
                        if case .idle(let endReached) = record.service.paginationState() { $0.hasMore = !endReached }
                    }
                    publishItems()
                }
                addNext()
            }
        }
    }

    private func update(_ roomID: String, _ change: (inout ThreadFeedRoomState) -> Void) {
        guard let index = roomStates.firstIndex(where: { $0.id == roomID }) else { return }
        change(&roomStates[index])
    }

    private func publishItems() {
        guard !isDiscovering else { return }
        // Rooms report their thread lists again and again as sync runs; an unchanged list must not redraw the feed.
        let next = sortedItems()
        if next != items { items = next }
        syncReadyRoomsIntoCachedScopes(next)
        updateUnreadRoomIDs()
    }

    /// Propagates live read state for ready rooms into other cached scopes (e.g. DMs cached under All Workspaces)
    /// so a cross-device read doesn't linger in `unreadRoomIDs` while open or after closing Threads. Only clears a
    /// thread absent from `liveItems` when the room reached the end of its pages (`!hasMore`).
    private func syncReadyRoomsIntoCachedScopes(_ liveItems: [ThreadFeedItem]) {
        guard isActive else { return }
        var exhaustedByRoom: [String: Bool] = [:]
        for state in roomStates where state.state == .ready { exhaustedByRoom[state.id] = !state.hasMore }
        guard !exhaustedByRoom.isEmpty else { return }
        let unreadThreadIDs = Set(liveItems.filter(\.isUnread).map(\.id))
        var liveActivityByThread: [String: Date] = [:]
        for item in liveItems {
            if liveActivityByThread[item.id].map({ item.lastActivityAt > $0 }) ?? true {
                liveActivityByThread[item.id] = item.lastActivityAt
            }
        }
        for (scope, var cached) in lastShownByScope where scope != workspaceID {
            var changed = false
            for index in cached.indices where cached[index].isUnread {
                guard let exhausted = exhaustedByRoom[cached[index].roomID] else { continue }
                let threadID = cached[index].id
                let coveredByLive =
                    liveActivityByThread[threadID].map { $0 >= cached[index].lastActivityAt } ?? exhausted
                if !unreadThreadIDs.contains(threadID), coveredByLive {
                    cached[index].isUnread = false
                    changed = true
                }
            }
            if changed { lastShownByScope[scope] = cached }
        }
    }

    private func updateUnreadRoomIDs() {
        var rooms = Set<String>()
        var exhaustedRooms = Set<String>()
        var liveThreadIDs = Set<String>()
        if isActive {
            for item in items {
                liveThreadIDs.insert(item.id)
                if item.isUnread { rooms.insert(item.roomID) }
            }
            if !isDiscovering {
                exhaustedRooms = Set(roomStates.filter { $0.state == .ready && !$0.hasMore }.map(\.id))
            }
        }
        for (scope, cached) in lastShownByScope where !isActive || scope != workspaceID {
            for item in cached
            where item.isUnread && !exhaustedRooms.contains(item.roomID) && !liveThreadIDs.contains(item.id) {
                rooms.insert(item.roomID)
            }
        }
        if rooms != unreadRoomIDs { unreadRoomIDs = rooms }
    }

    /// Rooms report their thread lists in bursts as sync runs; the feed sorts once for the whole burst.
    private func publishSoon() {
        guard !publishPending else { return }
        publishPending = true
        let token = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.publishPending = false
            if self.generation == token { self.publishItems() }
        }
    }

    private func sortedItems() -> [ThreadFeedItem] {
        let participated = effectiveParticipatedKeys
        let stateByRoom = Dictionary(uniqueKeysWithValues: roomStates.map { ($0.id, $0.state) })
        let all = rooms.flatMap { room -> [ThreadFeedItem] in
            guard let record = records[room.id] else {
                if stateByRoom[room.id] == .error, let preserved = previousItemsByRoom[room.id] { return preserved }
                return []
            }
            if stateByRoom[room.id] == .error, record.values.isEmpty, let preserved = previousItemsByRoom[room.id] {
                return preserved
            }
            if let projected = record.projected { return projected }
            let projected = ThreadFeedMapping.project(
                record.values, room: room, ownUserID: ownUserID, threadReceipts: record.threadReceipts,
                unthreadedReceipts: record.unthreadedReceipts, locallyRead: locallyReadThreads,
                notifiedThreadKeys: participated)
            record.projected = projected
            return projected
        }
        // Sorted by key: comparing the items themselves copies two messages per comparison, on every room's update.
        return all.indices.map { (date: all[$0].lastActivityAt, id: all[$0].id, index: $0) }
            .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
            .map { all[$0.index] }
    }

    /// Copies a message's preview to the row showing it, if one does.
    private func show(_ id: String) {
        guard let shown = shownPreviews[id] else { return }
        let content = content(id)
        if shown.state != content.state { shown.state = content.state }
        if shown.message != content.message { shown.message = content.message }
        if shown.error != content.error { shown.error = content.error }
    }

    /// A message's live preview, else what it last read as, so a row never falls back to the text as first sent.
    private func content(_ id: String) -> (state: ThreadPreview.State, message: ChatMessage?, error: String?) {
        let preview = previews[id]
        if preview?.state == .ready { return (.ready, preview?.message, nil) }
        if let message = current[id] { return (.ready, message, nil) }
        return (preview?.state ?? .snapshot, nil, preview?.error)
    }

    static func placeholder(_ message: ChatMessage, failed: Bool) -> ChatMessage {
        var result = message
        result.body = failed ? "Preview unavailable. Open the thread to read this message." : "Loading current preview…"
        result.formattedBody = nil
        result.attachment = nil
        result.isEdited = false
        result.isRedacted = false
        result.kind = "unavailable"
        return result
    }
}
