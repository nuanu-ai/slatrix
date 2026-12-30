import Foundation
import MatrixRustSDK

final class FakeCancellableHandle: TaskHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    override func cancel() { lock.withLock { cancelled = true } }
}

func roomInfo(
    id: String, name: String? = nil, membership: Membership = .joined, isSpace: Bool = false, isDirect: Bool = false,
    unread: UInt64 = 0, joinRule: JoinRule? = nil
) -> RoomInfo {
    RoomInfo(
        id: id, encryptionState: .encrypted, creators: nil, displayName: name ?? id, rawName: name, topic: nil,
        avatarUrl: nil, isDirect: isDirect, isDm: isDirect, isPublic: false, isSpace: isSpace, successorRoom: nil,
        isFavourite: false, isLowPriority: false, canonicalAlias: nil, alternativeAliases: [], membership: membership,
        inviter: nil, heroes: [], activeMembersCount: 2, invitedMembersCount: 0, joinedMembersCount: 2,
        activeServiceMembersCount: 0, serviceMembers: [], highlightCount: 0, notificationCount: unread,
        cachedUserDefinedNotificationMode: nil, hasRoomCall: false, activeRoomCallParticipants: [],
        activeRoomCallConsensusIntent: .none, isMarkedUnread: false, numUnreadMessages: unread,
        numUnreadNotifications: unread, numUnreadMentions: 0, fullyReadEventId: nil, pinnedEventIds: [],
        joinRule: joinRule, historyVisibility: .joined, powerLevels: nil, roomVersion: "10",
        privilegedCreatorsRole: false)
}

final class FakeRoom: Room, @unchecked Sendable {
    private let lock = NSLock()
    private let identifier: String
    private var current: RoomInfo?
    private var newest: LatestEventValue = .none
    private var listeners: [RoomInfoListener] = []
    private var subscriptions: [FakeCancellableHandle] = []
    private var reads = 0
    let infoGate = Gate()
    /// Simulates a busy account: every read reports another change to this room.
    var changesOnEveryRead = false
    var infoReads: Int { lock.withLock { reads } }
    var handles: [FakeCancellableHandle] { lock.withLock { subscriptions } }

    /// `info == nil` makes `roomInfo()` throw.
    init(_ info: RoomInfo?, id: String? = nil) {
        identifier = id ?? info?.id ?? "!failing:example.org"
        current = info
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }

    var info: RoomInfo? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    var latest: LatestEventValue {
        get { lock.withLock { newest } }
        set { lock.withLock { newest = newValue } }
    }
    var memberList: RoomMembersIterator?
    override func latestEvent() async -> LatestEventValue { latest }
    override func id() -> String { identifier }
    override func members() async throws -> RoomMembersIterator {
        guard let memberList else { throw ClientError.Generic(msg: "fixture members failed", details: nil) }
        return memberList
    }
    override func isEncrypted() async -> Bool { true }
    override func loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String) async throws
        -> UserReceipt?
    { nil }
    override func getPowerLevels() async throws -> RoomPowerLevels {
        throw ClientError.Generic(msg: "fixture has no power levels", details: nil)
    }
    override func membership() -> Membership { info?.membership ?? .joined }
    override func roomInfo() async throws -> RoomInfo {
        lock.withLock { reads += 1 }
        await infoGate.wait()
        guard let info else { throw ClientError.Generic(msg: "fixture room info failed", details: nil) }
        if changesOnEveryRead { notifyInfoChanged() }
        return info
    }
    override func subscribeToRoomInfoUpdates(listener: RoomInfoListener) -> TaskHandle {
        let handle = FakeCancellableHandle(noHandle: .init())
        lock.withLock {
            listeners.append(listener)
            subscriptions.append(handle)
        }
        return handle
    }
    func notifyInfoChanged() {
        let (callbacks, value) = lock.withLock { (listeners, current) }
        if let value { for item in callbacks { item.call(roomInfo: value) } }
    }
}

final class FakeSpaceService: SpaceService, @unchecked Sendable {
    var parents: [String: [String]] = [:]
    /// Every room whose parents were asked for.
    let lookups = Recorder<String>()
    var roomLists: [String: SpaceRoomList] = [:]
    init() { super.init(noHandle: .init()) }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func topLevelJoinedSpaces() async -> [SpaceRoom] { [] }
    override func joinedParentIdsOfChild(childId: String) async throws -> [String] {
        lookups.append(childId)
        return parents[childId] ?? []
    }
    override func spaceRoomList(spaceId: String) async throws -> SpaceRoomList {
        guard let list = roomLists[spaceId] else { throw ClientError.Generic(msg: "unknown space", details: nil) }
        return list
    }
}

final class FakeClient: Client, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Room] = []
    let spaces = FakeSpaceService()
    /// Whether each `rooms()` call ran on the main thread.
    let roomsOnMainThread = Recorder<Bool>()
    init(rooms: [Room] = []) {
        list = rooms
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    var roomList: [Room] {
        get { lock.withLock { list } }
        set { lock.withLock { list = newValue } }
    }
    override func rooms() -> [Room] {
        roomsOnMainThread.append(Thread.isMainThread)
        return roomList
    }
    override func getRoom(roomId: String) throws -> Room? { roomList.first { $0.id() == roomId } }
    override func userId() throws -> String { "@me:example.org" }
    /// The rooms the server lets this account into, by ID.
    var joinable: [String: Room] = [:]
    let joinGate = Gate()
    private let joins = Recorder<String>()
    var joined: [String] { joins.all }
    override func joinRoomByIdOrAlias(roomIdOrAlias: String, serverNames: [String]) async throws -> Room {
        await joinGate.wait()
        guard let room = joinable[roomIdOrAlias] else {
            throw ClientError.MatrixApi(kind: .forbidden, code: "M_FORBIDDEN", msg: "No", details: nil)
        }
        joins.append(roomIdOrAlias)
        return room
    }
    /// The rooms this account made, as it asked for them.
    private let creations = Recorder<CreateRoomParameters>()
    var created: [CreateRoomParameters] { creations.all }
    let createGate = Gate()
    override func createRoom(request: CreateRoomParameters) async throws -> String {
        creations.append(request)
        let made = "!made\(creations.all.count):example.org"
        await createGate.wait()
        return made
    }
    /// The direct messages the account says it is in, by how many times it has been asked before.
    var directRooms: (Int) -> [Room] = { _ in [] }
    private let directLookups = Recorder<Void>()
    override func getDmRooms(userId: String) throws -> [Room] {
        defer { directLookups.append(()) }
        return directRooms(directLookups.all.count)
    }
    override func spaceService() async -> SpaceService { spaces }
    override func addRecentEmoji(emoji: String) async throws {}
    /// Coming back to the app asks for your profile; the server doesn't answer.
    override func getProfile(userId: String) async throws -> UserProfile { throw URLError(.timedOut) }
    var homeserver: String?
    override func session() throws -> Session {
        guard let homeserver else { throw URLError(.userAuthenticationRequired) }
        return Session(
            accessToken: "fixture", refreshToken: nil, userId: "@me:example.org", deviceId: "ME",
            homeserverUrl: homeserver, oauthData: nil, slidingSyncVersion: .native)
    }
    private var serverLogout = false
    /// Whether anything asked the server to end this session.
    var loggedOut: Bool { lock.withLock { serverLogout } }
    override func logout() async throws { lock.withLock { serverLogout = true } }

    private var downloadCount = 0
    var downloads: Int { lock.withLock { downloadCount } }
    /// What every downloaded file holds, under the name asked for, so a player knows its type.
    var file = Data("downloaded".utf8)
    let downloading = Gate()
    override func getMediaFile(
        mediaSource: MediaSource, filename: String?, mimeType: String, useCache: Bool, tempDir: String?
    ) async throws -> MediaFileHandle {
        lock.withLock { downloadCount += 1 }
        await downloading.wait()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "fake-media-" + UUID().uuidString + "-" + (filename ?? "file"))
        try file.write(to: url)
        return FakeMediaFile(url)
    }

    /// What every thumbnail request answers, once `thumbnails` lets it through.
    var thumbnail = Data()
    var thumbnailError: Error?
    let thumbnails = Gate()
    override func getMediaThumbnail(mediaSource: MediaSource, width: UInt64, height: UInt64) async throws -> Data {
        await thumbnails.wait()
        if let thumbnailError { throw thumbnailError }
        return thumbnail
    }

    /// The whole file from the media store, which holds what the send queue sends; nil when it isn't there.
    var stored: Data?
    override func getMediaContent(mediaSource: MediaSource) async throws -> Data {
        guard let stored else { throw CancellationError() }
        return stored
    }
}

final class FakeMediaFile: MediaFileHandle, @unchecked Sendable {
    private let url: URL
    init(_ url: URL) {
        self.url = url
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func path() throws -> String { url.path }
    deinit { try? FileManager.default.removeItem(at: url) }
}

func roomMember(_ id: String, name: String? = nil, membership: MembershipState = .join) -> RoomMember {
    RoomMember(
        userId: id, displayName: name, avatarUrl: nil, status: nil, call: nil, membership: membership,
        isNameAmbiguous: false, powerLevel: .value(value: 0), isIgnored: false, suggestedRoleForPowerLevel: .creator,
        membershipChangeReason: nil, isServiceMember: false)
}
