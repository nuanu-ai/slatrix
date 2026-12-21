import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

/// Runs the shared cases in `spec/activity-badge.json`.
@MainActor
struct ActivityBadgeTests {
    struct Room: Decodable {
        var mentions: Int?
        var membership: String?
    }

    struct Reply: Decodable {
        var mention, opened: Bool?
    }

    struct Case: Decodable, CustomTestStringConvertible {
        var name: String
        var rooms: [Room]
        var replies: [Reply]
        var count: Int
        var testDescription: String { name }
    }

    struct Spec: Decodable { var count: [Case] }

    private static func reply(_ index: Int, mention: Bool = false) -> ActivityItem {
        ActivityItem(
            id: "reply-\(index)", roomID: "!room-0", eventID: "$reply-\(index)", roomName: "room",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: mention, threadRootID: "$root", kind: .message)
    }

    // capability: activity.badge
    @Test("Activity's count", arguments: try SharedSpec.decode("spec/activity-badge.json", as: Spec.self).count)
    func count(spec: Case) {
        let rooms = spec.rooms.enumerated().map { index, room in
            var chatRoom = ChatRoom(id: "!room-\(index)", name: "room")
            chatRoom.mentions = room.mentions ?? 0
            chatRoom.membership = room.membership ?? "join"
            return chatRoom
        }
        let items = spec.replies.enumerated().map { index, reply in
            var item = Self.reply(index, mention: reply.mention ?? false)
            item.opened = reply.opened ?? false
            return item
        }
        #expect(ActivityBadge.count(rooms: rooms, items: items) == spec.count)
    }

    @Test("Only the replies the reader has seen leave the count, and one decrypted again stays seen")
    func seeingReplies() {
        let activity = ActivityService()
        activity.record(Self.reply(0))
        activity.record(Self.reply(1))
        activity.markSeen { $0.id == Self.reply(0).id }
        activity.record(Self.reply(0))
        #expect(ActivityBadge.count(rooms: [], items: activity.items) == 1)
    }

    @Test("A mention shows unread until it's opened or read, whatever chat comes after it")
    func mentionUnread() {
        var room = ChatRoom(id: "!room-0", name: "room")
        room.mentions = 1
        var mention = Self.reply(0, mention: true)
        mention.threadRootID = nil
        #expect(ActivityBadge.isUnread(mention, room: room))
        room.mentions = 0
        room.unreadMessages = 2
        #expect(!ActivityBadge.isUnread(mention, room: room))
        room.mentions = 1
        mention.opened = true
        #expect(!ActivityBadge.isUnread(mention, room: room))
    }

    @Test("Left rooms and out-of-workspace replies never leave a phantom count on Activity")
    func scopedExcludesLeftRoomsAndMatchesFeed() {
        var joined = ChatRoom(id: "!joined", name: "Joined", mentions: 1)
        joined.spaceIDs = ["!space-a"]
        var left = ChatRoom(id: "!left", name: "Left", mentions: 2)
        left.membership = "leave"
        left.spaceIDs = ["!space-a"]
        var otherSpace = ChatRoom(id: "!other", name: "Other", mentions: 1)
        otherSpace.spaceIDs = ["!space-b"]
        var spaceInvite = ChatRoom(id: "!space-c", name: "Space C")
        spaceInvite.isSpace = true
        spaceInvite.membership = "invite"

        let leftReply = ActivityItem(
            id: "left-reply", roomID: "!left", eventID: "$r1", roomName: "Left",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: false, threadRootID: "$root", kind: .message)
        let joinedReply = ActivityItem(
            id: "joined-reply", roomID: "!joined", eventID: "$r2", roomName: "Joined",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: "$root", kind: .message)

        let scope = ActivityBadge.scoped(
            rooms: [joined, left, otherSpace, spaceInvite], items: [leftReply, joinedReply], workspaceID: "!space-a")
        #expect(scope.rooms.map(\.id) == ["!joined", "!space-c"])
        #expect(scope.items.map(\.id) == ["joined-reply"])
        #expect(ActivityBadge.count(rooms: scope.rooms, items: scope.items) == 3)
        // Every joined room counted by the badge (even with mentions > 0 and hasUnread == false) must appear in All.
        #expect(ActivityBadge.isSummaryRoom(joined, mentionsOnly: false))
        #expect(ActivityBadge.isSummaryRoom(joined, mentionsOnly: true))
        #expect(!ActivityBadge.isSummaryRoom(left, mentionsOnly: false))
        #expect(ActivityBadge.isSummaryRoom(spaceInvite, mentionsOnly: false))
    }

    // capability: home.invitations
    @Test("Channel invitations outside the active workspace still appear and count in Activity")
    func scopedIncludesAllInvitesRegardlessOfWorkspace() {
        var channelInvite = ChatRoom(id: "!chan-invite", name: "Invited channel", membership: "invite")
        channelInvite.spaceIDs = []
        var otherSpaceInvite = ChatRoom(id: "!other-invite", name: "Other space invite", membership: "invite")
        otherSpaceInvite.spaceIDs = ["!space-b"]
        let inviteItem = ActivityItem(
            id: "invite-item", roomID: "!chan-invite", eventID: nil, roomName: "Invited channel",
            senderID: "@alice:example.org", senderName: "Alice", body: "You were invited",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: false, threadRootID: nil, kind: .invite)

        let scope = ActivityBadge.scoped(
            rooms: [channelInvite, otherSpaceInvite], items: [inviteItem], workspaceID: "!space-a")
        #expect(scope.rooms.map(\.id) == ["!chan-invite", "!other-invite"])
        #expect(scope.items.map(\.id) == ["invite-item"])
        #expect(ActivityBadge.count(rooms: scope.rooms, items: scope.items) == 2)
    }

    // capability: activity.feed
    @Test("Muted rooms stay out of Activity's Unread summary unless mentioned or manually marked unread")
    func summaryExcludesQuietMutedRooms() {
        let mutedChannel = ChatRoom(id: "!m1", name: "Muted", unread: 5, unreadMessages: 5, muted: true)
        let mutedDM = ChatRoom(id: "!m2", name: "Muted DM", isDirect: true, unread: 3, unreadMessages: 3, muted: true)
        let mutedMention = ChatRoom(
            id: "!m3", name: "Muted Mention", unread: 2, unreadMessages: 2, mentions: 1, muted: true)
        let mutedMarked = ChatRoom(id: "!m4", name: "Muted Marked", isMarkedUnread: true, muted: true)
        let unmuted = ChatRoom(id: "!u1", name: "Active", unread: 1, unreadMessages: 1)

        #expect(!ActivityBadge.isSummaryRoom(mutedChannel, mentionsOnly: false))
        #expect(!ActivityBadge.isSummaryRoom(mutedDM, mentionsOnly: false))
        #expect(ActivityBadge.isSummaryRoom(mutedMention, mentionsOnly: false))
        #expect(ActivityBadge.isSummaryRoom(mutedMention, mentionsOnly: true))
        #expect(ActivityBadge.isSummaryRoom(mutedMarked, mentionsOnly: false))
        #expect(ActivityBadge.isSummaryRoom(unmuted, mentionsOnly: false))

        let ordinary = ActivityItem(
            id: "muted-msg", roomID: "!m1", eventID: "$e1", roomName: "Muted", senderID: "@alice:example.org",
            senderName: "Alice", body: "Hello", timestamp: Date(timeIntervalSince1970: 1), hasMention: false,
            threadRootID: nil, kind: .message)
        #expect(!ActivityBadge.isUnread(ordinary, room: mutedChannel))
        #expect(ActivityBadge.isUnread(ordinary, room: mutedMarked))
    }

    // capability: activity.badge
    @Test("Reading a room or its mentions on another device permanently marks non-thread Activity items opened")
    func crossDeviceRoomReadMarksNonThreadItemsOpenedWithoutResurrecting() {
        let room = FakeOpenRoom("!sync:example.org", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))

        let mention = ActivityItem(
            id: "old-mention", roomID: "!sync:example.org", eventID: "$m1", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me look",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: true, threadRootID: nil, kind: .message)
        let message = ActivityItem(
            id: "old-message", roomID: "!sync:example.org", eventID: "$msg1", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "Hello",
            timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: nil, kind: .message)
        let reply = ActivityItem(
            id: "thread-reply", roomID: "!sync:example.org", eventID: "$r1", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "In thread",
            timestamp: Date(timeIntervalSince1970: 3), hasMention: false, threadRootID: "$root", kind: .message)
        matrix.activity.record(mention)
        matrix.activity.record(message)
        matrix.activity.record(reply)

        // Room starts unread with a mention, then another device reads the mention (while a non-mention remains).
        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 2, unreadMessages: 2, mentions: 1)]
        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 1, unreadMessages: 1, mentions: 0)]
        #expect(matrix.activity.items.first { $0.id == "old-mention" }?.opened == true)
        #expect(matrix.activity.items.first { $0.id == "old-message" }?.opened == false)
        #expect(matrix.activity.items.first { $0.id == "thread-reply" }?.opened == false)

        // Next, another device reads the rest of the room; a later mention must not resurrect old items.
        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 0, unreadMessages: 0, mentions: 0)]
        #expect(matrix.activity.items.first { $0.id == "old-message" }?.opened == true)
        #expect(matrix.activity.items.first { $0.id == "thread-reply" }?.opened == false)

        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 1, unreadMessages: 1, mentions: 1)]
        let currentRoom = matrix.rooms[0]
        #expect(!ActivityBadge.isUnread(matrix.activity.items.first { $0.id == "old-mention" }!, room: currentRoom))
        #expect(!ActivityBadge.isUnread(matrix.activity.items.first { $0.id == "old-message" }!, room: currentRoom))
    }

    // capability: activity.badge
    @Test("Cross-device thread and unthreaded receipts clear Activity replies without clearing newer reactions")
    func crossDeviceThreadReceiptsMarkRepliesOpenedAndPreserveNewerReactions() async {
        let room = FakeOpenRoom("!sync:example.org", cached: [])
        room.eventTimestamps = ["$mine": 1_000, "$r1": 2_000, "$newer": 4_000]
        room.receipts = [
            .main: UserReceipt(eventId: "$mine", receipt: Receipt(timestamp: 1_000)),
            .thread(threadRootEventId: "$root"): UserReceipt(eventId: "$r1", receipt: Receipt(timestamp: 2_500)),
            // Uncached target event `$missing` with a high client receipt timestamp must NOT clear newer items.
            .thread(threadRootEventId: "$other"): UserReceipt(eventId: "$missing", receipt: Receipt(timestamp: 9_999)),
        ]
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))

        let readReply = ActivityItem(
            id: "reply-read", roomID: "!sync:example.org", eventID: "$r1", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "Read in thread",
            timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: "$root", kind: .message)
        // Older than `$r1` (1500ms < 2000ms) in an unrelated thread, proving `$root`'s receipt stays thread-scoped.
        let unreadReply = ActivityItem(
            id: "reply-unread", roomID: "!sync:example.org", eventID: "$r2", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "Still unread",
            timestamp: Date(timeIntervalSince1970: 1.5), hasMention: false, threadRootID: "$other", kind: .message)
        let reaction = ActivityItem(
            id: "reaction-later", roomID: "!sync:example.org", eventID: "$mine", roomName: "Sync",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reacted 👍",
            timestamp: Date(timeIntervalSince1970: 3), hasMention: false, threadRootID: nil, kind: .reaction)
        matrix.activity.record(readReply)
        matrix.activity.record(unreadReply)
        matrix.activity.record(reaction)

        // Unread count decreases from sync -> automatically reconciles receipts.
        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 2, unreadMessages: 2)]
        matrix.rooms = [ChatRoom(id: "!sync:example.org", name: "Sync", unread: 1, unreadMessages: 1)]
        #expect(await eventually { matrix.activity.items.first { $0.id == "reply-read" }?.opened == true })
        #expect(matrix.activity.items.first { $0.id == "reply-unread" }?.opened == false)
        // A receipt on `$mine` from 1000ms must NOT mark a reaction that arrived at 3000ms read.
        #expect(matrix.activity.items.first { $0.id == "reaction-later" }?.opened == false)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 1)

        // Private unthreaded receipt past 4000ms covers both the other thread reply and the 3000ms reaction.
        room.privateReceipts = [.unthreaded: UserReceipt(eventId: "$newer", receipt: Receipt(timestamp: 4_000))]
        await matrix.reconcileActivityReceipts().value
        #expect(matrix.activity.items.first { $0.id == "reply-unread" }?.opened == true)
        #expect(matrix.activity.items.first { $0.id == "reaction-later" }?.opened == true)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 0)
    }

    // capability: activity.feed
    @Test("Activity summary rooms sort newest first, hide rooms already covered by Recent, and clear on Threads tab")
    func summaryRoomsSortByRecencyAndDeduplicate() {
        var alphaOld = ChatRoom(id: "!alpha", name: "Alpha", unread: 1, unreadMessages: 1)
        alphaOld.latest = LatestMessage(body: "Older", timestamp: Date(timeIntervalSince1970: 100), isOwn: false)
        var zebraNew = ChatRoom(id: "!zebra", name: "Zebra", unread: 1, unreadMessages: 1)
        zebraNew.latest = LatestMessage(body: "Newest", timestamp: Date(timeIntervalSince1970: 500), isOwn: false)
        var covered = ChatRoom(id: "!covered", name: "Covered", unread: 1, unreadMessages: 1)
        covered.latest = LatestMessage(body: "Covered", timestamp: Date(timeIntervalSince1970: 600), isOwn: false)
        var mentionRoom = ChatRoom(id: "!mention", name: "Mentions", mentions: 1)
        mentionRoom.latest = LatestMessage(body: "@me", timestamp: Date(timeIntervalSince1970: 300), isOwn: false)
        var invite = ChatRoom(id: "!invite", name: "Zeta Invite", membership: "invite")
        invite.latest = nil
        let rooms = [alphaOld, zebraNew, covered, mentionRoom, invite]

        let coveredItem = ActivityItem(
            id: "covered-1", roomID: "!covered", eventID: "$c1", roomName: "Covered",
            senderID: "@alice:example.org", senderName: "Alice", body: "Hello",
            timestamp: Date(timeIntervalSince1970: 600), hasMention: false, threadRootID: nil, kind: .message)
        let threadItem = ActivityItem(
            id: "thread-1", roomID: "!zebra", eventID: "$t1", roomName: "Zebra",
            senderID: "@alice:example.org", senderName: "Alice", body: "Thread reply",
            timestamp: Date(timeIntervalSince1970: 550), hasMention: false, threadRootID: "$root", kind: .message)

        // Invites first, then newest activity first; `!covered` is hidden because `coveredItem` is unread below,
        // and `!zebra` is also covered by `threadItem`.
        let summaryAll = ActivityFeedPolicy.summaryRooms(rooms, items: [coveredItem, threadItem], filter: .all)
        #expect(summaryAll.map(\.id) == ["!invite", "!mention", "!alpha"])

        // Once the mention itself is shown unread in Recent, `!mention` drops from Mentions summary (leaving only invites).
        let mentionItem = ActivityItem(
            id: "mention-1", roomID: "!mention", eventID: "$m1", roomName: "Mentions",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me",
            timestamp: Date(timeIntervalSince1970: 300), hasMention: true, threadRootID: nil, kind: .message)
        let inviteItem = ActivityItem(
            id: "invite-1", roomID: "!invite", eventID: nil, roomName: "Zeta Invite",
            senderID: "@alice:example.org", senderName: "Alice", body: "You were invited",
            timestamp: Date(timeIntervalSince1970: 700), hasMention: false, threadRootID: nil, kind: .invite)
        // Invites do not appear as individual rows in Mentions, so the invite summary stays visible on Mentions
        // even after its live `.invite` Activity row arrives (while All deduplicates it).
        #expect(
            ActivityFeedPolicy.summaryRooms(rooms, items: [mentionItem, inviteItem], filter: .mentions).map(\.id)
                == ["!invite"])
        #expect(
            !ActivityFeedPolicy.summaryRooms(rooms, items: [inviteItem], filter: .all).contains { $0.id == "!invite" })

        // Manually marked-unread rooms remain surfaced in All even when all mentions already appear in Recent.
        var markedMention = ChatRoom(id: "!marked", name: "Marked", isMarkedUnread: true, mentions: 1)
        markedMention.latest = nil
        let markedItem = ActivityItem(
            id: "marked-1", roomID: "!marked", eventID: "$mk1", roomName: "Marked",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me",
            timestamp: Date(timeIntervalSince1970: 800), hasMention: true, threadRootID: nil, kind: .message)
        #expect(
            ActivityFeedPolicy.summaryRooms([alphaOld, markedMention], items: [markedItem], filter: .all).map(\.id)
                == ["!marked", "!alpha"])

        // Threads tab shows only thread replies and never room-level summary rows.
        let roomsByID = Dictionary(rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(ActivityFeedPolicy.summaryRooms(rooms, items: [coveredItem, threadItem], filter: .threads).isEmpty)
        let threadOnly = ActivityFeedPolicy.filteredItems(
            [coveredItem, threadItem, mentionItem], roomsByID: roomsByID, filter: .threads, unreadOnly: true)
        #expect(threadOnly.map(\.id) == ["thread-1"])
    }

    // capability: activity.badge
    @Test("Mark as read clears a mention-only badge through stale refreshes, but a later mention counts")
    func readMentionOnlyRoom() async throws {
        let room = FakeOpenRoom("!act:example.org", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        var stale = ChatRoom(id: room.id(), name: "Act", mentions: 1)
        stale.latest = LatestMessage(body: "Hi", timestamp: Date(timeIntervalSince1970: 1), isOwn: false)
        matrix.rooms = [stale]
        try await matrix.setMarkedUnread(room.id(), value: false)
        #expect(UnreadBadge.combined(matrix.rooms) == .none)
        stale.favorite = true
        stale.fullyReadEventID = "$marker"
        matrix.rooms = [stale]
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: []) == 0)
        #expect(matrix.rooms.first?.favorite == true)
        stale.latest?.timestamp = Date(timeIntervalSince1970: 2)
        matrix.rooms = [stale]
        #expect(UnreadBadge.dock(matrix.rooms, notifications: true) == 1)
    }

    // capability: activity.badge
    @Test("Reading a thread then the room covers the original summary only after the room write succeeds")
    func threadThenRoomRead() async throws {
        let room = FakeOpenRoom("!room-0", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        let stale = ChatRoom(id: room.id(), name: "Act", unreadMessages: 3, mentions: 2)
        matrix.rooms = [stale]
        let mention = Self.reply(0, mention: true)
        matrix.activity.record(mention)
        await matrix.markActivityThreadItemRead(mention)
        #expect(matrix.rooms.first?.mentions == 1)
        #expect(matrix.rooms.first?.unreadMessages == 3)
        room.unreadFlagError = URLError(.notConnectedToInternet)
        await #expect(throws: URLError.self) { try await matrix.setMarkedUnread(room.id(), value: false) }
        #expect(UnreadBadge.combined(matrix.rooms) == .count("1"))
        room.unreadFlagError = nil
        try await matrix.setMarkedUnread(room.id(), value: false)
        matrix.rooms = [stale]
        #expect(UnreadBadge.combined(matrix.rooms) == .none)
    }

    // capability: activity.badge
    @Test("A room receipt arriving before the thread receipt cannot bring back a mention just opened in Activity")
    func partialSyncAfterOpeningMention() async throws {
        let matrix = MatrixService.scratch()
        let item = Self.reply(0, mention: true)
        var room = ChatRoom(id: item.roomID, name: "Project", unread: 2, unreadMessages: 3, mentions: 1)
        room.latest = LatestMessage(body: "Later", timestamp: Date(timeIntervalSince1970: 2), isOwn: false)
        matrix.rooms = [room]
        matrix.activity.record(item)
        matrix.markActivitySeen { $0.id == item.id }
        try #require(matrix.rooms.first?.mentions == 0)

        room.unread = 1
        room.unreadMessages = 1
        matrix.rooms = [room]
        #expect(UnreadBadge.combined(matrix.rooms) == .bold)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 0)
        #expect(matrix.rooms.first?.unreadMessages == 1)
    }

    // capability: activity.badge
    @Test("Thread receipts clear the matching mention in each channel even while the room counts lag")
    func receiptsBeforeRoomCounts() async {
        let matrix = MatrixService.scratch()
        let rooms = (0...1).map { FakeOpenRoom("!room-\($0)", cached: []) }
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: rooms), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = rooms.map { ChatRoom(id: $0.id(), name: "Project", mentions: 1) }
        for (index, room) in rooms.enumerated() {
            var item = Self.reply(index, mention: true)
            item.roomID = room.id()
            matrix.activity.record(item)
            room.receipts = [
                .thread(threadRootEventId: "$root"): UserReceipt(
                    eventId: "$reply-\(index)", receipt: Receipt(timestamp: 1_000))
            ]
        }
        await matrix.reconcileActivityReceipts().value
        #expect(matrix.activity.items.allSatisfy { $0.opened })
        #expect(UnreadBadge.combined(matrix.rooms) == .none)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 0)
    }

    // capability: activity.badge
    @Test("A burst spans more than one Activity page. Partial sync and repeat reads keep the outstanding balance")
    func readBurstInStages() async throws {
        let matrix = MatrixService.scratch()
        var room = ChatRoom(id: "!room-0", name: "Project", unread: 500, unreadMessages: 500, mentions: 500)
        matrix.rooms = [room]
        for index in 0..<500 {
            var item = Self.reply(index, mention: true)
            item.timestamp = Date(timeIntervalSince1970: Double(index))
            item.threadRootID = index.isMultiple(of: 2) ? "$even" : "$odd"
            matrix.activity.record(item)
        }
        let visible = matrix.activity.items.filter { $0.threadRootID == "$even" }
        let remaining = room.mentions - visible.count
        try #require(remaining > matrix.activity.items.count)
        #expect(await matrix.unreadMention(in: room.id)?.id == matrix.activity.items.last?.id)
        matrix.markActivitySeen { $0.threadRootID == "$even" }
        matrix.markActivitySeen { $0.threadRootID == "$even" }
        #expect(matrix.rooms.first?.mentions == remaining)
        for count in [480, 400, remaining] {
            room.mentions = count
            room.unread = count
            matrix.rooms = [room]
            #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == remaining)
        }
        #expect(await matrix.unreadMention(in: room.id)?.threadRootID == "$odd")
        room.mentions += 1
        room.unread += 1
        matrix.rooms = [room]
        #expect(matrix.rooms.first?.mentions == remaining + 1)
    }

    // capability: thread.read-state
    @Test(
        "A receipt for the visible reply clears the channel dot whichever side sees it first", arguments: [true, false])
    func replyDotAfterReceipt(syncFirst: Bool) async throws {
        let matrix = MatrixService.scratch()
        let item = Self.reply(0, mention: true)
        let room = FakeOpenRoom(item.roomID, cached: [])
        let client = FakeClient(rooms: [room])
        matrix.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: item.roomID, name: "Project", mentions: 1)]
        matrix.selectedRoomID = item.roomID
        matrix.configureThreadReadForChecks(
            client: client, main: ActionTimeline(), thread: ActionTimeline(), rootID: "$root",
            sessionID: matrix.notificationSessionID, selectionID: matrix.timelineSelectionID,
            threadID: UUID(), ready: true)
        var root = ChatMessage(
            id: "$root", roomID: item.roomID, senderID: "@me:example.org", senderName: "Me", body: "Question",
            timestamp: .distantPast)
        root.replyCount = 1
        root.lastReply = ThreadReply(
            senderID: item.senderID, senderName: item.senderName, avatarURL: nil,
            timestamp: item.timestamp, eventID: item.eventID)
        matrix.activity.record(item)
        matrix.messages = [root]
        try #require(await eventually { matrix.unreadThreadRootIDs.contains("$root") })
        room.receipts = [
            .thread(threadRootEventId: "$root"): UserReceipt(
                eventId: "$reply-0", receipt: Receipt(timestamp: 1_000))
        ]
        if syncFirst {
            await matrix.reconcileActivityReceipts().value
        } else {
            let opened = matrix.markActivitySeen { $0.id == item.id }
            await matrix.acknowledgeSeenActivity(opened, retries: []).value
        }
        #expect(matrix.rooms.first?.mentions == 0)
        #expect(matrix.unreadThreadRootIDs.isEmpty)
    }

    // capability: activity.badge
    @Test("An old reply found during backfill cannot pay off a newer mention missing from Activity")
    func historicalReceiptAndNewHighlight() async {
        let room = FakeOpenRoom("!room-0", cached: [])
        room.receipts = [
            .thread(threadRootEventId: "$root"): UserReceipt(
                eventId: "$old", receipt: Receipt(timestamp: 1_000))
        ]
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [
            ChatRoom(
                id: room.id(), name: "Project", mentions: 1,
                latest: LatestMessage(body: "Newer", timestamp: Date(timeIntervalSince1970: 8), isOwn: false))
        ]
        await matrix.ingestServerNotifications([
            ServerNotificationEntry(
                eventID: "$old", roomID: room.id(), senderID: "@alice:example.org",
                eventType: "m.room.message", timestampMs: 1_000, read: true, hasHighlight: true,
                body: "Yesterday", threadRootID: "$root")
        ])
        #expect(matrix.activity.items.first?.opened == true)
        #expect(matrix.rooms.first?.mentions == 1)
    }

    // capability: home.open-mention
    @Test("A full page of unusable highlights cannot hide a mention from another channel beyond that page")
    func pagePastUnusableHighlights() async throws {
        let room = FakeOpenRoom("!room-0", cached: [])
        let messages: [[String: any Sendable]] = (0...50).map { index in
            [
                "event_id": "$reply-\(index)", "type": "m.room.message",
                "sender": index == 50 ? "@alice:example.org" : "@me:example.org",
                "origin_server_ts": (51 - index) * 1000, "content": ["body": "Target", "msgtype": "m.text"],
            ]
        }
        let server = try await FakeHomeserver(room: room.id(), messages: messages, highlightsRead: false)
        defer { withExtendedLifetime(server) {} }
        let client = FakeClient(rooms: [room])
        client.homeserver = server.url
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", mentions: 1)]
        let target = Self.reply(50, mention: true)
        var old = target
        old.id = ActivityService.key(roomID: room.id(), eventID: "$reply-50")
        matrix.activity.record(old)
        for index in 0..<ActivityService.maximumItems {
            var newer = Self.reply(index, mention: true)
            newer.roomID = "!other"
            newer.timestamp = Date(timeIntervalSince1970: 100)
            matrix.activity.record(newer)
        }
        #expect(await matrix.unreadMention(in: room.id())?.eventID == "$reply-50")
    }

    // capability: home.open-mention
    @Test("The last unread mention can still open after it fell out of a busy Activity feed")
    func recoverEvictedMention() async throws {
        let room = FakeOpenRoom("!room-0", cached: [])
        let messages: [[String: any Sendable]] = (0...ActivityService.maximumItems).reversed().map { index in
            [
                "event_id": "$reply-\(index)", "type": "m.room.message", "sender": "@alice:example.org",
                "origin_server_ts": (index + 1) * 1000, "content": ["body": "Target", "msgtype": "m.text"],
            ]
        }
        let indices = messages.indices
        let server = try await FakeHomeserver(room: room.id(), messages: messages, highlightsRead: false)
        defer { withExtendedLifetime(server) {} }
        let client = FakeClient(rooms: [room])
        client.homeserver = server.url
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", mentions: indices.count)]
        for index in indices {
            var item = Self.reply(index, mention: true)
            item.id = ActivityService.key(roomID: room.id(), eventID: "$reply-\(index)")
            item.timestamp = Date(timeIntervalSince1970: Double(index + 1))
            item.threadRootID = nil
            matrix.activity.record(item)
        }
        matrix.markActivitySeen { $0.eventID != "$reply-0" }
        try #require(matrix.rooms.first?.mentions == 1)
        #expect(await matrix.unreadMention(in: room.id())?.eventID == "$reply-0")
    }

    // capability: activity.badge
    @Test(
        "A receipt following its room count cannot also clear an uncached mention in a different thread",
        arguments: [1, 2], [false, true])
    func countsBeforeReceipt(covered: Int, delayed: Bool) async {
        let room = FakeOpenRoom("!room-0", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", mentions: covered + 1)]
        let reduced = ChatRoom(id: room.id(), name: "Project", mentions: covered)
        if delayed { matrix.rooms = [reduced] }
        for index in 0..<covered {
            var item = Self.reply(index, mention: true)
            let root = "$root-\(index)"
            item.threadRootID = root
            matrix.activity.record(item)
            room.receipts[.thread(threadRootEventId: root)] = UserReceipt(
                eventId: "$reply-\(index)", receipt: Receipt(timestamp: 1_000))
        }
        if !delayed { matrix.rooms = [reduced] }
        await matrix.reconcileActivityReceipts().value
        #expect(matrix.activity.items.allSatisfy { $0.opened })
        #expect(matrix.rooms.first?.mentions == 1)
    }

    // capability: activity.badge
    @Test(
        "An independent local read between a count and its receipt preserves the missing third mention",
        arguments: [false, true])
    func concurrentLocalAndRemoteReads(receiptFirst: Bool) async {
        let room = FakeOpenRoom("!room-0", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        let remote = Self.reply(0, mention: true)
        var local = Self.reply(1, mention: true)
        local.threadRootID = "$another"
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", mentions: 3)]
        matrix.activity.record(remote)
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", mentions: 2)]
        room.receipts = [
            .thread(threadRootEventId: "$root"): UserReceipt(
                eventId: "$reply-0", receipt: Receipt(timestamp: 1_000))
        ]
        if receiptFirst { await matrix.reconcileActivityReceipts().value }
        matrix.activity.record(local)
        matrix.markActivitySeen { $0.id == local.id }
        await matrix.reconcileActivityReceipts().value
        #expect(matrix.activity.items.allSatisfy { $0.opened })
        #expect(matrix.rooms.first?.mentions == 1)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 1)
    }

    // capability: activity.badge
    @Test("Mark as read stays cleared through intermediate summaries")
    func manualReadSettlesInStages() async throws {
        let room = FakeOpenRoom("!room-0", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", unreadMessages: 3, mentions: 1)]
        try await matrix.setMarkedUnread(room.id(), value: false)
        matrix.rooms = [ChatRoom(id: room.id(), name: "Project", unreadMessages: 1, mentions: 1)]
        #expect(UnreadBadge.combined(matrix.rooms) == .none)
    }

    // capability: activity.badge
    @Test("A newer thread mention arriving before the room list refreshes still counts")
    func mentionAfterLocalRead() async throws {
        let room = FakeOpenRoom("!room-0", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        let stale = ChatRoom(id: room.id(), name: "Act", mentions: 1)
        matrix.rooms = [stale]
        let mention = Self.reply(0, mention: true)
        matrix.activity.record(mention)
        await matrix.markActivityThreadItemRead(mention)
        #expect(matrix.rooms.first?.mentions == 0)
        await matrix.ingestServerNotifications([
            ServerNotificationEntry(
                eventID: "$new", roomID: room.id(), senderID: "@alice:example.org",
                eventType: "m.room.message", timestampMs: 2000, read: false, hasHighlight: true,
                body: "Second mention", threadRootID: "$another")
        ])
        matrix.rooms = [stale]
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == 1)
        #expect(
            ActivityFeedPolicy.filteredItems(
                matrix.activity.items, roomsByID: [room.id(): matrix.rooms[0]], filter: .mentions, unreadOnly: true
            ).map(\.eventID) == ["$new"])
    }

    // capability: activity.badge
    @Test("A late notification counts only if the room read missed it", arguments: [true, false])
    func notificationRacingRoomRead(newer: Bool) async throws {
        let room = FakeOpenRoom("!act:example.org", cached: [])
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        let stale = ChatRoom(
            id: room.id(), name: "Act", mentions: 1,
            latest: LatestMessage(body: "Hi", timestamp: Date(timeIntervalSince1970: 1), isOwn: false))
        matrix.rooms = [stale]
        room.unreadFlagGate.arm()
        defer { room.unreadFlagGate.release() }
        let write = Task { try await matrix.setMarkedUnread(room.id(), value: false) }
        try #require(await eventually { room.unreadFlagGate.isWaiting })
        if !newer {
            room.unreadFlagGate.release()
            try await write.value
            room.receipts = [.unthreaded: UserReceipt(eventId: "$late", receipt: Receipt(timestamp: 1_000))]
        }
        await matrix.ingestServerNotifications([
            ServerNotificationEntry(
                eventID: "$late", roomID: room.id(), senderID: "@alice:example.org",
                eventType: "m.room.message", timestampMs: newer ? 2_000 : 1_000, read: false, hasHighlight: true,
                body: "Late notification", threadRootID: "$thread")
        ])
        await matrix.reconcileActivityReceipts().value
        room.unreadFlagGate.release()
        try await write.value
        matrix.rooms = [stale]
        #expect(matrix.activity.items.first?.opened == !newer)
        #expect(ActivityBadge.count(rooms: matrix.rooms, items: matrix.activity.items) == (newer ? 1 : 0))
    }

    // capability: activity.open-item
    @Test(
        "Seeing an Activity mention or thread reply sends a targeted receipt forward without moving older receipts back"
    )
    func acknowledgeSeenActivitySendsForwardReceiptsOnly() async throws {
        let room = FakeOpenRoom("!act:example.org", cached: [])
        room.eventTimestamps = ["$older-read": 1_000, "$newer-read": 9_000]
        room.receipts = [
            .main: UserReceipt(eventId: "$older-read", receipt: Receipt(timestamp: 1_000)),
            .thread(threadRootEventId: "$root"): UserReceipt(
                eventId: "$older-read", receipt: Receipt(timestamp: 1_000)),
        ]
        let mainTimeline = ActionTimeline()
        let threadTimeline = ActionTimeline()
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        matrix.rooms = [ChatRoom(id: "!act:example.org", name: "Act", unread: 2, unreadMessages: 2, mentions: 1)]
        matrix.selectedRoomID = "!act:example.org"
        matrix.configureThreadReadForChecks(
            client: FakeClient(rooms: [room]), main: mainTimeline, thread: threadTimeline, rootID: "$root",
            sessionID: matrix.notificationSessionID, selectionID: matrix.timelineSelectionID,
            threadID: UUID(), ready: true)

        let mention = ActivityItem(
            id: "m1", roomID: "!act:example.org", eventID: "$mention-5", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me",
            timestamp: Date(timeIntervalSince1970: 5), hasMention: true, threadRootID: nil, kind: .message)
        let threadReply = ActivityItem(
            id: "t1", roomID: "!act:example.org", eventID: "$reply-6", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "Reply",
            timestamp: Date(timeIntervalSince1970: 6), hasMention: false, threadRootID: "$root", kind: .message)
        let rootSelf = ActivityItem(
            id: "r0", roomID: "!act:example.org", eventID: "$root", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "Root",
            timestamp: Date(timeIntervalSince1970: 7), hasMention: false, threadRootID: "$root", kind: .message)

        await matrix.acknowledgeSeenActivity([mention, threadReply, rootSelf]).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])
        #expect(threadTimeline.writes.all == ["read:$reply-6"])

        // Once a newer receipt already covers these items, acknowledging them again must not move receipts backwards.
        room.receipts = [
            .main: UserReceipt(eventId: "$newer-read", receipt: Receipt(timestamp: 9_000)),
            .thread(threadRootEventId: "$root"): UserReceipt(
                eventId: "$newer-read", receipt: Receipt(timestamp: 9_000)),
        ]
        await matrix.acknowledgeSeenActivity([mention, threadReply], retries: []).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])
        #expect(threadTimeline.writes.all == ["read:$reply-6"])

        // Undecrypted messages, manual unread holds, and unresolvable existing receipts must never send receipts.
        let encryptedMsg = ChatMessage(
            id: "$locked-10", roomID: "!act:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: ActivityService.encryptedPlaceholder, timestamp: Date(timeIntervalSince1970: 10),
            kind: "m.room.encrypted")
        matrix.messages = [encryptedMsg]
        let lockedItem = ActivityItem(
            id: "enc-10", roomID: "!act:example.org", eventID: "$locked-10", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "Decrypted preview",
            timestamp: Date(timeIntervalSince1970: 10), hasMention: true, threadRootID: nil, kind: .message)
        room.receipts = [:]
        await matrix.acknowledgeSeenActivity([lockedItem], retries: []).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])

        let laterMention = ActivityItem(
            id: "m-11", roomID: "!act:example.org", eventID: "$mention-11", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "@me again",
            timestamp: Date(timeIntervalSince1970: 11), hasMention: true, threadRootID: nil, kind: .message)
        // Blocked by manual unread hold (`canSend == false`).
        await matrix.acknowledgeSeenActivity([laterMention], retries: [], canSend: { false }).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])

        // Fail closed when an existing receipt points at an event whose timestamp cannot be resolved.
        room.receipts = [.main: UserReceipt(eventId: "$missing-ts", receipt: Receipt(timestamp: 1_000))]
        await matrix.acknowledgeSeenActivity([laterMention], retries: []).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])

        // Edit-mentions do not send targeted receipts that would skip intervening unread messages.
        room.receipts = [:]
        let editMention = ActivityItem(
            id: "edit-12", roomID: "!act:example.org", eventID: "$mention-5", receiptEventID: "$edit-12",
            roomName: "Act", senderID: "@alice:example.org", senderName: "Alice", body: "@me",
            timestamp: Date(timeIntervalSince1970: 12), hasMention: true, threadRootID: nil, kind: .message)
        await matrix.acknowledgeSeenActivity([editMention], retries: []).value
        #expect(mainTimeline.writes.all == ["read:$mention-5"])

        // Two messages in the same millisecond advance to the later one in timeline order, even if the Activity item's
        // cached body is still the encrypted placeholder once the timeline row has decrypted.
        let sameMsA = ChatMessage(
            id: "$same-A", roomID: "!act:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "First", timestamp: Date(timeIntervalSince1970: 15))
        let sameMsB = ChatMessage(
            id: "$same-B", roomID: "!act:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "Second", timestamp: Date(timeIntervalSince1970: 15))
        matrix.messages = [sameMsA, sameMsB]
        let itemA = ActivityItem(
            id: "a", roomID: "!act:example.org", eventID: "$same-A", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: "First",
            timestamp: Date(timeIntervalSince1970: 15), hasMention: true, threadRootID: nil, kind: .message)
        let itemB = ActivityItem(
            id: "b", roomID: "!act:example.org", eventID: "$same-B", roomName: "Act",
            senderID: "@alice:example.org", senderName: "Alice", body: ActivityService.encryptedPlaceholder,
            timestamp: Date(timeIntervalSince1970: 15), hasMention: true, threadRootID: nil, kind: .message)
        await matrix.acknowledgeSeenActivity([itemA, itemB], retries: []).value
        #expect(mainTimeline.writes.all == ["read:$mention-5", "read:$same-B"])
    }
}
