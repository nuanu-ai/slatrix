import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

private let room = ChatRoom(id: "!one:example.org", name: "One")
private let redacted = TimelineItemContent.msgLike(
    content: MsgLikeContent(kind: .redacted, inReplyTo: nil, threadRoot: nil, threadSummary: nil))

private func thread(latest: UInt64? = 5_000, replies: UInt32 = 9) -> ThreadListItem {
    ThreadListItem(
        rootEvent: threadEvent("$root", content: redacted),
        latestEvent: latest.map { threadEvent("$reply", timestamp: $0, content: redacted) }, numReplies: replies)
}

struct ThreadFeedMappingTests {
    // capability: threads.feed
    @Test("A thread appears once, with the SDK's reply count, ordered by its latest reply")
    func projectsThread() throws {
        let projected = ThreadFeedMapping.project([thread(), thread()], room: room)
        let item = try #require(projected.first)
        #expect(projected.count == 1 && item.replyCount == 9 && item.root.replyCount == 9)
        #expect(item.latest?.id == "$reply" && item.lastActivityAt == Date(timeIntervalSince1970: 5))
    }

    @Test("A deleted thread root keeps none of its original text")
    func redactedRoot() throws {
        let item = try #require(ThreadFeedMapping.project([thread()], room: room).first)
        #expect(item.root.isRedacted && item.root.body == "This message was deleted.")
    }

    @Test("An older page of the same thread cannot replace its newer summary")
    func olderDuplicateIgnored() {
        let projected = ThreadFeedMapping.project([thread(), thread(latest: nil, replies: 1)], room: room)
        #expect(projected.map(\.replyCount) == [9])
    }

    // capability: home.private-channel-icon
    @Test("A private channel's thread carries its privacy, for its lock")
    func privateChannel() {
        var channel = room
        channel.isPrivate = true
        #expect(ThreadFeedMapping.project([thread()], room: channel).first?.isPrivate == true)
        #expect(ThreadFeedMapping.project([thread()], room: room).first?.isPrivate == false)
    }

    @Test("The same event IDs in two rooms are two threads")
    func roomsKeepThreadsApart() {
        let first = ThreadFeedMapping.project([thread()], room: room)
        let second = ThreadFeedMapping.project([thread()], room: ChatRoom(id: "!two:example.org", name: "Two"))
        #expect(first[0].id != second[0].id)
    }

    @Test("DMs show in every workspace, unlinked channels only outside one, and invites and spaces nowhere")
    func scope() {
        var dm = room
        dm.isDirect = true
        #expect(ThreadFeedMapping.isInScope(dm, workspaceID: "!workspace:example.org"))
        #expect(!ThreadFeedMapping.isInScope(room, workspaceID: "!workspace:example.org"))
        #expect(ThreadFeedMapping.isInScope(room, workspaceID: nil))
        dm.membership = "invite"
        #expect(!ThreadFeedMapping.isInScope(dm, workspaceID: nil))
        var space = ChatRoom(id: "!space:example.org", name: "Engineering")
        space.isSpace = true
        #expect(!ThreadFeedMapping.isInScope(space, workspaceID: nil))
    }

    @Test("A thread message the SDK can't show yet is marked unavailable")
    func unavailableMessage() {
        var event = threadEvent("$root")
        event.content = nil
        #expect(ThreadFeedMapping.message(event, roomID: room.id).kind == "unavailable")
    }

    // capability: threads.feed
    @Test("A thread is unread only when someone else replied after your threaded and unthreaded read receipts")
    func unreadStateFromReceipts() throws {
        let me = "@me:example.org"
        let reply = threadEvent("$reply", timestamp: 5_000, sender: "@alice:example.org", isOwn: false)
        let ownReply = threadEvent("$own", timestamp: 5_000, sender: me, isOwn: true)
        let ownBySender = threadEvent("$own-sender", timestamp: 5_000, sender: me, isOwn: false)
        #expect(
            ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [], unthreadedReceipts: []))
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: nil, ownUserID: me, threadReceipts: [], unthreadedReceipts: []))
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: ownReply, ownUserID: me, threadReceipts: [], unthreadedReceipts: []))
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: ownBySender, ownUserID: me, threadReceipts: [], unthreadedReceipts: []))
        // Older or same-millisecond-different-event threaded receipt leaves the newer reply unread.
        let olderThread = ThreadFeedReceipt(eventID: "$earlier", timestamp: 4_000)
        let sameMsOther = ThreadFeedReceipt(eventID: "$earlier-same-ms", timestamp: 5_000)
        let unresolvable = ThreadFeedReceipt(eventID: "$unknown", timestamp: nil)
        #expect(
            ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [olderThread, sameMsOther, unresolvable],
                unthreadedReceipts: []))
        // Matching event ID or strictly newer timestamp on either threaded or unthreaded receipt clears unread.
        let exactThread = ThreadFeedReceipt(eventID: "$reply", timestamp: nil)
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [olderThread, exactThread], unthreadedReceipts: []))
        let newerThread = ThreadFeedReceipt(eventID: "$later", timestamp: 5_001)
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [newerThread], unthreadedReceipts: []))
        let newerUnthreaded = ThreadFeedReceipt(eventID: "$room-latest", timestamp: 6_000)
        #expect(
            !ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [olderThread], unthreadedReceipts: [newerUnthreaded]))
        let olderUnthreaded = ThreadFeedReceipt(eventID: "$room-old", timestamp: 3_000)
        #expect(
            ThreadFeedMapping.isUnread(
                latest: reply, ownUserID: me, threadReceipts: [], unthreadedReceipts: [olderUnthreaded]))
    }

    // capability: threads.feed
    @Test("Channel threads show only when participated, while DM threads always show")
    func participatedFiltering() {
        let me = "@me:example.org"
        let unjoined = ThreadListItem(
            rootEvent: threadEvent("$unjoined", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-unjoined", timestamp: 2_000, sender: "@bob:example.org"), numReplies: 2)
        let ownRoot = ThreadListItem(
            rootEvent: threadEvent("$own-root", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-own-root", timestamp: 2_000, sender: "@alice:example.org"), numReplies: 1)
        let ownLatest = ThreadListItem(
            rootEvent: threadEvent("$own-latest", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-own-latest", timestamp: 2_000, sender: me, isOwn: true), numReplies: 1)
        let withReceipt = ThreadListItem(
            rootEvent: threadEvent("$receipt", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-receipt", timestamp: 3_000, sender: "@bob:example.org"), numReplies: 2)
        let notified = ThreadListItem(
            rootEvent: threadEvent("$notified", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-notified", timestamp: 3_000, sender: "@bob:example.org"), numReplies: 1)

        let channelProjected = ThreadFeedMapping.project(
            [unjoined, ownRoot, ownLatest, withReceipt, notified], room: room, ownUserID: me,
            threadReceipts: ["$receipt": [ThreadFeedReceipt(eventID: "$r-old", timestamp: 2_000)]],
            notifiedThreadKeys: [ActivityService.key(roomID: room.id, eventID: "$notified")])
        #expect(
            Set(channelProjected.map(\.root.eventID)) == ["$own-root", "$own-latest", "$receipt", "$notified"])

        var dm = ChatRoom(id: "!dm:example.org", name: "Alice", isDirect: true)
        dm.membership = "join"
        let dmProjected = ThreadFeedMapping.project([unjoined], room: dm, ownUserID: me)
        #expect(dmProjected.map(\.root.eventID) == ["$unjoined"])
    }
}

private final class NotificationEvent: TimelineEvent, @unchecked Sendable {
    var id = "$notification"
    var sender = "@alice:example.org"
    var timestampMs: UInt64 = 1_000
    var value: TimelineEventContent?
    override func eventId() -> String { id }
    override func senderId() -> String { sender }
    override func timestamp() -> UInt64 { timestampMs }
    override func threadRootEventId() -> String? { "$thread" }
    override func content() throws -> TimelineEventContent {
        value
            ?? .messageLike(
                content: .roomMessage(
                    messageType: .text(
                        content: TextMessageContent(
                            body: "secret",
                            formatted: FormattedBody(format: .html, body: "<span data-mx-spoiler>secret</span>"))),
                    inReplyToEventId: nil))
    }
}

private func notification(_ event: NotificationEvent, actions: [Action]? = nil) -> NotificationItem {
    NotificationItem(
        event: .timeline(event: event), rawEvent: "",
        senderInfo: NotificationSenderInfo(displayName: "Alice", avatarUrl: nil, isNameAmbiguous: false),
        roomInfo: NotificationRoomInfo(
            displayName: "One", avatarUrl: nil, canonicalAlias: nil, topic: nil, joinRule: nil, joinedMembersCount: 1,
            activeServiceMembersCount: 0, serviceMembers: [], isEncrypted: true, isDirect: false, isSpace: false,
            isDm: false), isNoisy: false, hasMention: true, threadId: nil, actions: actions)
}

@MainActor
struct ActivityTests {
    private let activity = ActivityService()
    private let me = "@me:example.org"

    @Test("Activity previews hide formatted spoilers, keep unknown formats literal, and are bounded")
    func previewBody() {
        #expect(
            ActivityService.previewBody(
                "private", formatted: FormattedBody(format: .html, body: "<span DATA-MX-SPOILER>p</span>"))
                == "[Spoiler hidden]")
        #expect(
            ActivityService.previewBody(
                "Literal text", formatted: FormattedBody(format: .unknown(format: "example"), body: "data-mx-spoiler"))
                == "Literal text")
        #expect(ActivityService.previewBody(String(repeating: "x", count: 5_000), formatted: nil).count < 5_000)
    }

    // capability: activity.feed
    @Test("A mention notification shows its sender and thread with spoilers hidden, once")
    func mentionNotification() {
        let event = NotificationEvent(noHandle: .init())
        let item = activity.receive(notification(event), roomID: room.id, ownUserID: me)
        #expect(item?.body == "[Spoiler hidden]" && item?.senderName == "Alice" && item?.threadRootID == "$thread")
        #expect(activity.mentions.count == 1)
        #expect(activity.receive(notification(event), roomID: room.id, ownUserID: me) == nil)
        #expect(activity.items.count == 1)
    }

    // capability: people.names
    @Test("A notification names the people it mentions, and finds whom to look up")
    func namedMentions() {
        let event = NotificationEvent(noHandle: .init())
        event.value = .messageLike(
            content: .roomMessage(
                messageType: .text(
                    content: TextMessageContent(body: "@sam:example.org and @kai:example.org, look", formatted: nil)),
                inReplyToEventId: nil))
        #expect(ActivityService.mentionedIDs(notification(event)) == ["@sam:example.org", "@kai:example.org"])
        let item = activity.receive(
            notification(event), roomID: room.id, ownUserID: me, names: ["@sam:example.org": "Sam Okafor"])
        #expect(item?.body == "@Sam Okafor and @kai, look")
    }

    @Test(
        "Only a reply loses the quote it opens with; another message keeps a quote that starts it",
        arguments: [
            (nil, "> <config>old value</config>\n\nUse this value."), ("$earlier", "My reply"),
        ])
    func replyFallback(inReplyTo: String?, shown: String) {
        let event = NotificationEvent(noHandle: .init())
        let body = inReplyTo == nil ? shown : "> <@bob:example.org> Earlier\n\nMy reply"
        event.value = .messageLike(
            content: .roomMessage(
                messageType: .text(content: TextMessageContent(body: body, formatted: nil)),
                inReplyToEventId: inReplyTo))
        #expect(activity.receive(notification(event), roomID: room.id, ownUserID: me)?.body == shown)
    }

    enum Ignored: CaseIterable { case own, roomState, verification }

    @Test("My own messages, room state and verification signalling stay out of Activity", arguments: Ignored.allCases)
    func ignored(kind: Ignored) {
        let event = NotificationEvent(noHandle: .init())
        switch kind {
        case .own: event.sender = me
        case .roomState: event.value = .state(content: .roomTopic(topic: "Updated topic"))
        case .verification: event.value = .messageLike(content: .keyVerificationStart)
        }
        #expect(activity.receive(notification(event), roomID: room.id, ownUserID: me) == nil)
        #expect(activity.items.isEmpty)
    }

    // capability: activity.feed
    @Test(
        "Plain edits stay out of Activity while edits adding a mention keep the original jump target and edit receipt"
    )
    func editEventsIgnoredUnlessMentioning() {
        var plainEdit = notification(NotificationEvent(noHandle: .init()), actions: [.notify])
        plainEdit.hasMention = false
        plainEdit.rawEvent = """
            {"type":"m.room.message","content":{"body":"* edited","m.relates_to":{"rel_type":"m.replace","event_id":"$orig"}}}
            """
        #expect(activity.receive(plainEdit, roomID: room.id, ownUserID: me) == nil)
        #expect(activity.items.isEmpty)

        let editEvent = NotificationEvent(noHandle: .init())
        editEvent.id = "$edit-mention"
        editEvent.timestampMs = 5_000
        var mentionEdit = notification(editEvent, actions: [.notify])
        mentionEdit.hasMention = true
        mentionEdit.rawEvent = """
            {"type":"m.room.message","content":{"body":"* @me ping","m.new_content":{"msgtype":"m.text","body":"@me ping"},"m.relates_to":{"rel_type":"m.replace","event_id":"$orig"}}}
            """
        let kept = activity.receive(mentionEdit, roomID: room.id, ownUserID: me)
        #expect(kept?.eventID == "$orig")
        #expect(kept?.receiptEventID == "$edit-mention")
        #expect(kept?.hasMention == true)
        #expect(kept?.body == "@me ping")
        // An older receipt on `$orig` must not clear a newer mention introduced by `$edit-mention`.
        if let kept {
            #expect(!ActivityBadge.isCoveredByReceipt(kept, receiptEventID: "$orig", receiptTimestampMs: 1_000))
            #expect(ActivityBadge.isCoveredByReceipt(kept, receiptEventID: "$edit-mention", receiptTimestampMs: nil))
        }
    }

    // capability: activity.feed
    @Test(
        "Live notification hasMention is authoritative, backfill never consumes live alerts, and redactions stay gone"
    )
    func liveMentionBackfillAndRedactionGuards() {
        // Plain-text MXID with SDK `hasMention == false` must not become a self-mention.
        let literalEvent = NotificationEvent(noHandle: .init())
        literalEvent.id = "$literal"
        literalEvent.value = .messageLike(
            content: .roomMessage(
                messageType: .text(content: TextMessageContent(body: "Talking about \(me)", formatted: nil)),
                inReplyToEventId: nil))
        var literalNote = notification(literalEvent, actions: [.notify])
        literalNote.hasMention = false
        let literalItem = activity.receive(literalNote, roomID: room.id, ownUserID: me)
        #expect(literalItem?.hasMention == false)

        // Backfilling an item first must not swallow the subsequent live SDK notification for the same event.
        let liveEvent = NotificationEvent(noHandle: .init())
        liveEvent.id = "$race-1"
        let backfilled = ActivityItem(
            id: ActivityService.key(roomID: room.id, eventID: "$race-1"), roomID: room.id, eventID: "$race-1",
            roomName: "One", senderID: "@alice:example.org", senderName: "Alice", body: "Hello",
            timestamp: Date(timeIntervalSince1970: 1), hasMention: true, threadRootID: nil, kind: .message,
            allowsNativeNotification: false)
        #expect(activity.recordBackfilled(backfilled))
        let liveReceived = activity.receive(notification(liveEvent, actions: [.notify]), roomID: room.id, ownUserID: me)
        #expect(liveReceived?.allowsNativeNotification == true)
        #expect(activity.receive(notification(liveEvent, actions: [.notify]), roomID: room.id, ownUserID: me) == nil)

        // Removing a key before an in-flight backfill finishes prevents resurrection.
        let goneKey = ActivityService.key(roomID: room.id, eventID: "$deleted-1")
        activity.remove([goneKey])
        let staleCopy = ActivityItem(
            id: goneKey, roomID: room.id, eventID: "$deleted-1", roomName: "One",
            senderID: "@alice:example.org", senderName: "Alice", body: "Deleted text",
            timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: nil, kind: .message,
            allowsNativeNotification: false)
        #expect(!activity.recordBackfilled(staleCopy))
        #expect(!activity.items.contains { $0.id == goneKey })
    }

    // capability: activity.feed
    @Test(
        "Server /notifications payloads parse thread roots, highlights, reactions, and pagination while skipping invalid timestamps, plain edits, and redactions"
    )
    func parsesServerNotificationsPayload() throws {
        let json = """
            {
              "next_token": "tok-2",
              "notifications": [
                {
                  "actions": ["notify", {"set_tweak": "highlight"}],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": 5000,
                  "event": {
                    "event_id": "$thread-reply",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": 5000,
                    "type": "m.room.message",
                    "content": {
                      "msgtype": "m.text",
                      "body": "Check this thread",
                      "m.relates_to": {"rel_type": "m.thread", "event_id": "$root-1"}
                    }
                  }
                },
                {
                  "actions": ["notify", {"set_tweak": "highlight", "value": false}],
                  "read": true,
                  "room_id": "!imm:example.org",
                  "ts": 4000,
                  "event": {
                    "event_id": "$enc-1",
                    "room_id": "!imm:example.org",
                    "sender": "@bob:example.org",
                    "origin_server_ts": 4000,
                    "type": "m.room.encrypted",
                    "content": {}
                  }
                },
                {
                  "actions": ["notify"],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": 3500,
                  "event": {
                    "event_id": "$react-1",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": 3500,
                    "type": "m.reaction",
                    "content": {
                      "m.relates_to": {"rel_type": "m.annotation", "event_id": "$root-1", "key": "👍"}
                    }
                  }
                },
                {
                  "actions": ["notify", {"set_tweak": "highlight"}],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": 3200,
                  "event": {
                    "event_id": "$edit-hl",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": 3200,
                    "type": "m.room.message",
                    "content": {
                      "body": "* @me check",
                      "m.new_content": {"msgtype": "m.text", "body": "@me check"},
                      "m.relates_to": {"rel_type": "m.replace", "event_id": "$root-1"}
                    }
                  }
                },
                {
                  "actions": ["notify"],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": 3000,
                  "event": {
                    "event_id": "$edit-plain",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": 3000,
                    "type": "m.room.message",
                    "content": {
                      "body": "* fixed typo",
                      "m.relates_to": {"rel_type": "m.replace", "event_id": "$root-1"}
                    }
                  }
                },
                {
                  "actions": ["notify"],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": -5,
                  "event": {
                    "event_id": "$bad-ts",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": -5,
                    "type": "m.room.message",
                    "content": {"msgtype": "m.text", "body": "Bad timestamp"}
                  }
                },
                {
                  "actions": ["notify"],
                  "read": false,
                  "room_id": "!imm:example.org",
                  "ts": 2000,
                  "event": {
                    "event_id": "$redacted-1",
                    "room_id": "!imm:example.org",
                    "sender": "@alice:example.org",
                    "origin_server_ts": 2000,
                    "type": "m.room.message",
                    "content": {},
                    "unsigned": {"redacted_because": {"event_id": "$del"}}
                  }
                }
              ]
            }
            """
        let page = ActivityService.parseServerNotificationsPage(Data(json.utf8))
        #expect(page.nextToken == "tok-2")
        let parsed = page.entries
        #expect(parsed.count == 4)
        #expect(parsed[0].eventID == "$thread-reply" && parsed[0].threadRootID == "$root-1" && parsed[0].hasHighlight)
        #expect(!parsed[0].read)
        #expect(parsed[1].eventID == "$enc-1" && !parsed[1].hasHighlight && parsed[1].read)
        #expect(
            parsed[2].eventID == "$react-1" && parsed[2].reactionTargetID == "$root-1"
                && parsed[2].reactionKey == "👍")
        #expect(
            parsed[3].eventID == "$edit-hl" && parsed[3].editedEventID == "$root-1" && parsed[3].body == "@me check")
    }

    // capability: activity.feed
    @Test("Backfilling server notifications hydrates encrypted thread replies and reconciles stored receipts")
    func ingestsEncryptedServerNotificationsWithoutNativeBanners() async {
        let openRoom = FakeOpenRoom("!imm:example.org", cached: [])
        openRoom.threadRoots = ["$enc-reply": "$root-1"]
        openRoom.eventTimestamps = ["$enc-reply": 5_000]
        openRoom.receipts = [
            .thread(threadRootEventId: "$root-1"): UserReceipt(
                eventId: "$enc-reply", receipt: Receipt(timestamp: 5_000))
        ]
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [openRoom]), roomList: FakeRoomListService(),
            user: ChatUser(id: me, name: "Me"))
        matrix.rooms = [ChatRoom(id: "!imm:example.org", name: "Immunity AI")]

        let entries = [
            ServerNotificationEntry(
                eventID: "$enc-reply", roomID: "!imm:example.org", senderID: "@alice:example.org",
                eventType: "m.room.encrypted", timestampMs: 5_000, read: false, hasHighlight: false),
            ServerNotificationEntry(
                eventID: "$plain-reply", roomID: "!imm:example.org", senderID: "@bob:example.org",
                eventType: "m.room.message", timestampMs: 6_000, read: false, hasHighlight: true,
                body: "@me please check", threadRootID: "$root-2"),
            ServerNotificationEntry(
                eventID: "$own-msg", roomID: "!imm:example.org", senderID: me,
                eventType: "m.room.message", timestampMs: 7_000, read: false, hasHighlight: false,
                body: "My own"),
        ]
        await matrix.ingestServerNotifications(entries)

        #expect(matrix.activity.items.count == 2)
        #expect(matrix.activity.items.allSatisfy { !$0.allowsNativeNotification })
        let decrypted = matrix.activity.items.first { $0.eventID == "$enc-reply" }
        #expect(decrypted?.threadRootID == "$root-1" && decrypted?.roomName == "Immunity AI")
        let plain = matrix.activity.items.first { $0.eventID == "$plain-reply" }
        #expect(plain?.hasMention == true && plain?.threadRootID == "$root-2")
        // Stored thread receipt on `$root-1` reconciles `$enc-reply` to opened.
        #expect(await eventually { matrix.activity.items.first { $0.eventID == "$enc-reply" }?.opened == true })
        #expect(matrix.activity.items.first { $0.eventID == "$plain-reply" }?.opened == false)

        // A locked encrypted placeholder upgrades in place when a later backfill decrypts it.
        let placeholder = ActivityItem(
            id: ActivityService.key(roomID: "!imm:example.org", eventID: "$late-decrypt"),
            roomID: "!imm:example.org", eventID: "$late-decrypt", roomName: "Immunity AI",
            senderID: "@alice:example.org", senderName: "Alice", body: ActivityService.encryptedPlaceholder,
            timestamp: Date(timeIntervalSince1970: 8), hasMention: false, threadRootID: nil, kind: .message,
            allowsNativeNotification: false)
        #expect(matrix.activity.recordBackfilled(placeholder))
        openRoom.eventTimestamps["$late-decrypt"] = 8_000
        openRoom.eventBodies["$late-decrypt"] = "Now decrypted"
        await matrix.ingestServerNotifications([
            ServerNotificationEntry(
                eventID: "$late-decrypt", roomID: "!imm:example.org", senderID: "@alice:example.org",
                eventType: "m.room.encrypted", timestampMs: 8_000, read: false, hasHighlight: false)
        ])
        #expect(matrix.activity.items.first { $0.eventID == "$late-decrypt" }?.body == "Now decrypted")

        // Synapse's room-level `read: true` must not hide an unread thread reply without a thread receipt, and an
        // edit-mention targeting a thread reply recovers its thread root from the edited reply.
        openRoom.threadRoots["$orig-thread-reply"] = "$root-3"
        openRoom.eventTimestamps["$orig-thread-reply"] = 8_500
        openRoom.eventTimestamps["$edit-on-thread"] = 9_000
        await matrix.ingestServerNotifications([
            ServerNotificationEntry(
                eventID: "$unread-thread-marked-read", roomID: "!imm:example.org", senderID: "@bob:example.org",
                eventType: "m.room.message", timestampMs: 8_600, read: true, hasHighlight: false,
                body: "Unread in another thread", threadRootID: "$root-4"),
            ServerNotificationEntry(
                eventID: "$edit-on-thread", roomID: "!imm:example.org", senderID: "@alice:example.org",
                eventType: "m.room.message", timestampMs: 9_000, read: false, hasHighlight: true,
                body: "@me in thread", editedEventID: "$orig-thread-reply"),
        ])
        #expect(matrix.activity.items.first { $0.eventID == "$unread-thread-marked-read" }?.opened == false)
        let threadEdit = matrix.activity.items.first { $0.receiptEventID == "$edit-on-thread" }
        #expect(threadEdit?.eventID == "$orig-thread-reply" && threadEdit?.threadRootID == "$root-3")
    }

    @Test(
        "A native alert is allowed unless the SDK's actions omit notify",
        arguments: [([], false), ([.notify], true), (nil, true)] as [([Action]?, Bool)])
    func nativeAlert(actions: [Action]?, allowed: Bool) {
        let item = activity.receive(
            notification(NotificationEvent(noHandle: .init()), actions: actions), roomID: room.id, ownUserID: me)
        #expect(item?.allowsNativeNotification == allowed)
    }

    @Test("A replayed invitation keeps its identity and first received time")
    func replayedInvitation() {
        var invite = notification(NotificationEvent(noHandle: .init()))
        invite.event = .invite(sender: "@alice:example.org")
        let first = activity.receive(
            invite, roomID: "!invite:example.org", ownUserID: me, receivedAt: Date(timeIntervalSince1970: 2))
        let repeated = activity.receive(
            invite, roomID: "!invite:example.org", ownUserID: me, receivedAt: Date(timeIntervalSince1970: 3))
        #expect(first?.eventID == nil && repeated == nil)
        #expect(activity.items.first?.timestamp == Date(timeIntervalSince1970: 2))
    }

    // capability: activity.feed
    @Test("Activity keeps the latest items first up to its limit, and clearing empties it")
    func boundedAndCleared() {
        for index in 0...ActivityService.maximumItems {
            activity.record(
                ActivityItem(
                    id: "item-\(index)", roomID: room.id, eventID: "$\(index)", roomName: room.name,
                    senderID: "@alice:example.org", senderName: "Alice", body: "Message",
                    timestamp: Date(timeIntervalSince1970: Double(index + 2)), hasMention: false, threadRootID: nil,
                    kind: .message))
        }
        #expect(activity.items.count == ActivityService.maximumItems)
        #expect(activity.items.first?.eventID == "$\(ActivityService.maximumItems)")
        activity.clear()
        #expect(activity.items.isEmpty && activity.mentions.isEmpty)
    }

    // capability: activity.feed
    @Test("A reaction notification appears in Activity targeting the reacted message without inflating the badge count")
    func reactionNotificationShowsInActivity() throws {
        let event = NotificationEvent(noHandle: .init())
        event.value = .messageLike(content: .reactionContent(relatedEventId: "$mine"))
        var raw = notification(event)
        raw.hasMention = false
        raw.threadId = nil
        raw.rawEvent = #"{"content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$mine","key":"👍"}}}"#
        let item = try #require(activity.receive(raw, roomID: room.id, ownUserID: me))
        #expect(item.kind == .reaction)
        #expect(item.eventID == "$mine")
        #expect(item.body == "Reacted 👍")
        #expect(ActivityBadge.count(rooms: [], items: activity.items) == 0)
        var unreadRoom = room
        unreadRoom.unread = 1
        #expect(ActivityBadge.isUnread(item, room: unreadRoom))
        unreadRoom.unread = 0
        #expect(!ActivityBadge.isUnread(item, room: unreadRoom))
    }
}

@MainActor
struct ThreadRoutingTests {
    private let service = MatrixService.scratch()
    private let root = ChatMessage(
        id: "$root", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice", body: "Root",
        timestamp: .distantPast)

    @Test("Opening a thread from another room is refused before the open thread is cleared")
    func crossRoomThread() async {
        service.selectedRoomID = "!selected:example.org"
        service.threadMessages = [root]
        await #expect(throws: (any Error).self) { try await service.loadThread(root) }
        #expect(service.threadMessages == [root])
    }

    @Test("Older replies asked for while the thread is still opening are left to its opening, with no error")
    func pagingWhileOpening() async throws {
        service.threadMessages = [root]
        _ = try await service.loadMoreThread(rootID: root.eventID)
        #expect(service.threadMessages == [root])
    }
}

@MainActor
struct ThreadFeedDiscoveryTests {
    private let feed = ThreadFeedService()
    private let sdkRoom = FakeThreadRoom()
    private let rooms = (0..<18).map { ChatRoom(id: "!room\($0):example.org", name: "Room \($0)") }

    // capability: threads.feed
    @Test("Opening Threads checks the first page of every room in scope by itself")
    func discoversAllRooms() async {
        await feed.open(client: FakeThreadClient(sdkRoom), rooms: rooms, workspaceID: nil) { _ in }
        #expect(feed.checkedRoomCount == rooms.count && !feed.canCheckMore && !feed.isLoading)
    }

    @Test("Threads shows its list once every room's first page is in, so threads never arrive and move on screen")
    func showsOnce() async {
        let sdkRooms = Dictionary(
            uniqueKeysWithValues: rooms.map { room in
                let id = "$root-\(room.id)"
                return (
                    room.id,
                    FakeThreadRoom(
                        threads: FakeThreadList([
                            ThreadListItem(rootEvent: threadEvent(id), latestEvent: nil, numReplies: 1)
                        ]), timelines: [id: FakeEventTimeline(textEvent(id, body: "Current"))])
                )
            })
        var shownWhilePaging: [Int] = []
        await feed.open(client: FakeThreadClient(sdkRoom, rooms: sdkRooms), rooms: rooms, workspaceID: nil) { _ in
            shownWhilePaging.append(feed.items.count)
        }
        #expect(shownWhilePaging.allSatisfy { $0 == 0 } && feed.items.count == rooms.count)
    }

    @Test("Threads opened again shows what it last showed at once, in its current text, while it checks again")
    func reopensAtOnce() async throws {
        let room = FakeThreadRoom(
            threads: FakeThreadList([ThreadListItem(rootEvent: threadEvent("$root"), latestEvent: nil, numReplies: 1)]),
            timelines: ["$root": FakeEventTimeline(textEvent("$root", body: "Edited successfully", edited: true))])
        let client = FakeThreadClient(room)
        // However busy the machine, the first visit reads the text.
        feed.hydrationTimeout = .seconds(60)
        await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil) { _ in }
        feed.close()
        var shownOnReopen: [String] = []
        await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil) { _ in
            if shownOnReopen.isEmpty {
                shownOnReopen = feed.items.map {
                    feed.preview(roomID: $0.roomID, eventID: $0.root.eventID).shown($0.root).body
                }
            }
        }
        #expect(shownOnReopen == ["Edited successfully"])
    }

    @Test("Closing Threads before discovery starts sends no page requests")
    func closeStopsDiscovery() async {
        await feed.open(client: FakeThreadClient(sdkRoom), rooms: rooms, workspaceID: nil) { _ in feed.close() }
        #expect(!feed.isActive && feed.items.isEmpty && sdkRoom.threads.pages.all.isEmpty)
    }

    @Test("Marking the feed unavailable and closing it clears what it published")
    func closeClears() {
        feed.unavailable("Unavailable")
        feed.close()
        #expect(feed.items.isEmpty && feed.roomStates.isEmpty && !feed.isActive && feed.errorMessage == nil)
    }

    // capability: threads.feed
    @Test("Threads load unread state from threaded and unthreaded receipts, clear when read, and re-arm on new replies")
    func unreadStateAndReadClearing() async throws {
        let me = "@me:example.org"
        let unreadThread = ThreadListItem(
            rootEvent: threadEvent("$t-unread", timestamp: 1_000),
            latestEvent: threadEvent("$r-unread", timestamp: 5_000), numReplies: 2)
        let readByThread = ThreadListItem(
            rootEvent: threadEvent("$t-thread", timestamp: 1_000),
            latestEvent: threadEvent("$r-thread", timestamp: 5_000), numReplies: 1)
        let readByUnthreaded = ThreadListItem(
            rootEvent: threadEvent("$t-unthreaded", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-unthreaded", timestamp: 4_000), numReplies: 1)
        let ownLatest = ThreadListItem(
            rootEvent: threadEvent("$t-own", timestamp: 1_000),
            latestEvent: threadEvent("$r-own", timestamp: 6_000, sender: me, isOwn: true), numReplies: 1)
        let list = FakeThreadList([unreadThread, readByThread, readByUnthreaded, ownLatest])
        let fakeRoom = FakeThreadRoom(
            threads: list,
            receipts: [
                .unthreaded: UserReceipt(eventId: "$room", receipt: Receipt(timestamp: 4_500)),
                .thread(threadRootEventId: "$t-thread"): UserReceipt(
                    eventId: "$r-thread", receipt: Receipt(timestamp: nil)),
                .thread(threadRootEventId: "$t-unread"): UserReceipt(
                    eventId: "$r-old", receipt: Receipt(timestamp: 2_000)),
            ],
            eventTimestamps: ["$room": 4_500, "$r-old": 2_000])
        let client = FakeThreadClient(fakeRoom)
        await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil, ownUserID: me) { _ in }
        let byRoot = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.root.eventID, $0.isUnread) })
        #expect(byRoot == ["$t-unread": true, "$t-thread": false, "$t-unthreaded": false, "$t-own": false])

        // Reading the thread clears its unread flag immediately and keeps it cleared across close/reopen.
        feed.markThreadRead(roomID: rooms[0].id, rootID: "$t-unread", eventID: "$r-unread")
        #expect(feed.items.first { $0.root.eventID == "$t-unread" }?.isUnread == false)
        feed.close()
        await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil, ownUserID: me) { _ in }
        #expect(feed.items.first { $0.root.eventID == "$t-unread" }?.isUnread == false)

        // A brand-new reply on that thread makes it unread again.
        let updatedUnread = ThreadListItem(
            rootEvent: threadEvent("$t-unread", timestamp: 1_000),
            latestEvent: threadEvent("$r-newer", timestamp: 7_000), numReplies: 3)
        list.emit([updatedUnread, readByThread, readByUnthreaded, ownLatest])
        #expect(await eventually { feed.items.first { $0.root.eventID == "$t-unread" }?.isUnread == true })

        // Marking the room read clears unread threads in that room.
        feed.markRoomRead(roomID: rooms[0].id)
        #expect(feed.items.filter(\.isUnread).map(\.root.eventID) == [])
    }

    // capability: threads.feed
    @Test(
        "Private read receipts and partial cross-device unread decreases clear read threads without rolling back live replies"
    )
    func privateReceiptsCrossDeviceDecreaseAndLiveRace() async throws {
        let me = "@me:example.org"
        let privateRead = ThreadListItem(
            rootEvent: threadEvent("$t-private", timestamp: 1_000),
            latestEvent: threadEvent("$r-private", timestamp: 5_000), numReplies: 1)
        let pending = ThreadListItem(
            rootEvent: threadEvent("$t-pending", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-a", timestamp: 5_000), numReplies: 1)
        let list = FakeThreadList([privateRead, pending])
        let fakeRoom = FakeThreadRoom(
            threads: list,
            privateReceipts: [
                .thread(threadRootEventId: "$t-private"): UserReceipt(
                    eventId: "$r-private", receipt: Receipt(timestamp: 5_000))
            ])
        let client = FakeThreadClient(fakeRoom)
        var chatRoom = rooms[0]
        chatRoom.unread = 3
        await feed.open(client: client, rooms: [chatRoom], workspaceID: nil, ownUserID: me) { _ in }
        #expect(feed.items.first { $0.root.eventID == "$t-private" }?.isUnread == false)
        #expect(feed.items.first { $0.root.eventID == "$t-pending" }?.isUnread == true)

        // A partial unread count decrease (e.g. phone read one thread while main stays unread) refreshes receipts.
        fakeRoom.receipts = [
            .thread(threadRootEventId: "$t-pending"): UserReceipt(eventId: "$r-a", receipt: Receipt(timestamp: 5_000))
        ]
        chatRoom.unread = 2
        feed.updateRooms([chatRoom])
        #expect(await eventually { feed.items.first { $0.root.eventID == "$t-pending" }?.isUnread == false })

        // Pagination suspended during receipt load must never overwrite a newer live reply emitted meanwhile.
        fakeRoom.receiptGate.arm()
        let paging = Task {
            await feed.open(client: client, rooms: [chatRoom], workspaceID: nil, ownUserID: me) { _ in }
        }
        #expect(await eventually { fakeRoom.receiptGate.isWaiting })
        let liveReply = ThreadListItem(
            rootEvent: threadEvent("$t-pending", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-b", timestamp: 6_000), numReplies: 2)
        list.emit([privateRead, liveReply])
        await drainMainActor()
        fakeRoom.receiptGate.release()
        await paging.value
        let updated = try #require(feed.items.first { $0.root.eventID == "$t-pending" })
        #expect(updated.latest?.eventID == "$r-b" && updated.isUnread)
    }

    // capability: threads.feed
    @Test("Switching workspaces keeps each workspace's cached threads and updates read state across them")
    func reopensAcrossWorkspacesAtOnce() async throws {
        let me = "@me:example.org"
        var roomA = ChatRoom(id: "!a:example.org", name: "Alpha")
        roomA.spaceIDs = ["!ws-a:example.org"]
        var roomB = ChatRoom(id: "!b:example.org", name: "Beta")
        roomB.spaceIDs = ["!ws-b:example.org"]
        let fakeA = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-a", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-a", timestamp: 5_000), numReplies: 2)
            ]),
            timelines: [
                "$root-a": FakeEventTimeline(textEvent("$root-a", body: "Alpha root")),
                "$reply-a": FakeEventTimeline(textEvent("$reply-a", body: "Alpha reply")),
            ])
        let fakeB = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-b", timestamp: 2_000, sender: me, isOwn: true),
                    latestEvent: nil, numReplies: 1)
            ]),
            timelines: ["$root-b": FakeEventTimeline(textEvent("$root-b", body: "Beta root"))])
        let client = FakeThreadClient(sdkRoom, rooms: [roomA.id: fakeA, roomB.id: fakeB])
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in }
        feed.close()
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-b:example.org", ownUserID: me) { _ in }
        feed.close()

        // Marking a thread read in workspace A clears it in workspace A's cached list too.
        feed.markThreadRead(roomID: roomA.id, rootID: "$root-a", eventID: "$reply-a")

        var shownOnReturn: [(String, Bool)] = []
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in
            if shownOnReturn.isEmpty { shownOnReturn = feed.items.map { ($0.root.eventID, $0.isUnread) } }
        }
        #expect(shownOnReturn.count == 1)
        #expect(shownOnReturn.first?.0 == "$root-a")
        #expect(shownOnReturn.first?.1 == false)
    }

    // capability: threads.feed
    @Test(
        "Unjoined channel threads stay out of Threads and unreadRoomIDs, while participated threads respect both public and private receipts without wall-clock fallback"
    )
    func excludesUnjoinedThreadsAndAvoidsWallClockFallback() async {
        let me = "@me:example.org"
        let channel = rooms[0]
        let unjoined = ThreadListItem(
            rootEvent: threadEvent("$unjoined", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-unjoined", timestamp: 5_000, sender: "@bob:example.org"), numReplies: 2)
        let participatedReadByUnthreaded = ThreadListItem(
            rootEvent: threadEvent("$read-by-room", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-read-by-room", timestamp: 3_000, sender: "@bob:example.org"), numReplies: 1)
        let unresolvableWallClock = ThreadListItem(
            rootEvent: threadEvent("$wall-clock", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-newer", timestamp: 5_000, sender: "@alice:example.org"), numReplies: 2)
        let pubWinsOverStalePriv = ThreadListItem(
            rootEvent: threadEvent("$pub-and-priv", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-both", timestamp: 5_000, sender: "@alice:example.org"), numReplies: 1)
        let notified = ThreadListItem(
            rootEvent: threadEvent("$mentioned", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-mentioned", timestamp: 6_000, sender: "@bob:example.org"), numReplies: 1)

        let fakeRoom = FakeThreadRoom(
            threads: FakeThreadList([
                unjoined, participatedReadByUnthreaded, unresolvableWallClock, pubWinsOverStalePriv, notified,
            ]),
            receipts: [
                .unthreaded: UserReceipt(eventId: "$room-latest", receipt: Receipt(timestamp: 99_000)),
                .thread(threadRootEventId: "$read-by-room"): UserReceipt(
                    eventId: "$r-old", receipt: Receipt(timestamp: 2_000)),
                // Receipt timestamp is huge (client wall clock), but event timestamp is unresolvable -> stays unread!
                .thread(threadRootEventId: "$wall-clock"): UserReceipt(
                    eventId: "$unresolvable-old", receipt: Receipt(timestamp: 999_000)),
                // Public receipt matches latest event even though private receipt has a larger wall-clock timestamp.
                .thread(threadRootEventId: "$pub-and-priv"): UserReceipt(
                    eventId: "$r-both", receipt: Receipt(timestamp: 1_000)),
            ],
            privateReceipts: [
                .thread(threadRootEventId: "$pub-and-priv"): UserReceipt(
                    eventId: "$r-earlier", receipt: Receipt(timestamp: 999_000))
            ],
            eventTimestamps: ["$room-latest": 4_000, "$r-old": 2_000])

        let client = FakeThreadClient(fakeRoom)
        // First, a room with ONLY an unjoined thread must not light up `unreadRoomIDs`.
        let onlyUnjoined = FakeThreadRoom(threads: FakeThreadList([unjoined]))
        await feed.open(
            client: FakeThreadClient(onlyUnjoined), rooms: [channel], workspaceID: nil, ownUserID: me
        ) { _ in }
        #expect(feed.items.isEmpty && feed.unreadRoomIDs.isEmpty)

        // With mixed participated + unjoined threads, only participated threads appear with exact receipt state.
        let notifiedKey = ActivityService.key(roomID: channel.id, eventID: "$mentioned")
        await feed.open(
            client: client, rooms: [channel], workspaceID: nil, ownUserID: me, notifiedThreadKeys: [notifiedKey]
        ) { _ in }
        let byRoot = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.root.eventID, $0.isUnread) })
        #expect(
            byRoot == [
                "$read-by-room": false,
                "$wall-clock": true,
                "$pub-and-priv": false,
                "$mentioned": true,
            ])
        #expect(feed.unreadRoomIDs == [channel.id])
    }

    // capability: threads.feed
    @Test("Opening Threads across many rooms updates subscriptions once with the top 32 priority rooms")
    func discoversRoomsInOneBatch() async {
        var many = (0..<36).map { ChatRoom(id: "!many\($0):example.org", name: String(format: "Room %02d", $0)) }
        many[32].latest = LatestMessage(body: "Recent", timestamp: Date(timeIntervalSince1970: 10_000), isOwn: false)
        many[33].unread = 2
        many[34].mentions = 2
        many[35].favorite = true
        let perRoom = Dictionary(uniqueKeysWithValues: many.map { ($0.id, FakeThreadRoom()) })
        var snapshots: [Set<String>] = []
        await feed.open(client: FakeThreadClient(sdkRoom, rooms: perRoom), rooms: many, workspaceID: nil) { ids in
            snapshots.append(ids)
        }
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.count == 32)
        #expect(snapshots.first?.contains(many[32].id) == true)
        #expect(snapshots.first?.contains(many[33].id) == true)
        #expect(snapshots.first?.contains(many[34].id) == true)
        #expect(snapshots.first?.contains(many[35].id) == true)
        #expect(feed.checkedRoomCount == many.count)
    }

    // capability: threads.feed
    @Test("Reopening Threads with cached previews does not block on re-opening preview timelines")
    func warmReopenSkipsHydrationBarrier() async throws {
        let fakeRoom = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root", timestamp: 1_000),
                    latestEvent: threadEvent("$reply", timestamp: 2_000), numReplies: 1)
            ]),
            timelines: [
                "$root": FakeEventTimeline(textEvent("$root", body: "Cached root")),
                "$reply": FakeEventTimeline(textEvent("$reply", body: "Cached reply")),
            ])
        let client = FakeThreadClient(fakeRoom)
        await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil) { _ in }
        // A cold open can return while its preview timelines are still resolving.
        try #require(
            await eventually {
                feed.preview(roomID: rooms[0].id, eventID: "$root").state == .ready
                    && feed.preview(roomID: rooms[0].id, eventID: "$reply").state == .ready
            })
        let firstSession = feed.sessionID
        feed.close()

        fakeRoom.timelineGate.arm()
        var finished = false
        let reopen = Task {
            await feed.open(client: client, rooms: [rooms[0]], workspaceID: nil) { _ in }
            finished = true
        }
        let settled = await eventually(timeout: .seconds(2)) { finished || fakeRoom.timelineGate.isWaiting }
        let blocked = fakeRoom.timelineGate.isWaiting
        fakeRoom.timelineGate.release()
        await reopen.value
        #expect(settled && !blocked)
        #expect(feed.sessionID != firstSession)
        #expect(feed.preview(roomID: rooms[0].id, eventID: "$root").state == .ready)
        #expect(feed.preview(roomID: rooms[0].id, eventID: "$reply").state == .ready)
    }

    // capability: threads.feed
    @Test("Preparing Threads cancels an in-flight workspace open and restores the requested scope cleanly")
    func prepareRestoresCacheOrMarksDiscovering() async {
        feed.prepare(workspaceID: "!cold:example.org")
        #expect(feed.isDiscovering && feed.items.isEmpty)

        var roomA = ChatRoom(id: "!prep-a:example.org", name: "Alpha")
        roomA.spaceIDs = ["!ws-a:example.org"]
        var roomB = ChatRoom(id: "!prep-b:example.org", name: "Beta")
        roomB.spaceIDs = ["!ws-b:example.org"]
        let fakeA = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(rootEvent: threadEvent("$root-a"), latestEvent: nil, numReplies: 1)
            ]),
            timelines: ["$root-a": FakeEventTimeline(textEvent("$root-a", body: "Ready A"))])
        let fakeB = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(rootEvent: threadEvent("$root-b"), latestEvent: nil, numReplies: 1)
            ]),
            timelines: ["$root-b": FakeEventTimeline(textEvent("$root-b", body: "Ready B"))])
        let client = FakeThreadClient(sdkRoom, rooms: [roomA.id: fakeA, roomB.id: fakeB])
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org") { _ in }
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-b:example.org") { _ in }
        feed.close()
        #expect(feed.items.isEmpty && !feed.isDiscovering)

        // Rapid A -> B -> A prepare switches restore the exact requested scope and cancel any pending open.
        fakeA.receiptGate.arm()
        let slowOpenA = Task {
            await feed.open(
                client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org", ownUserID: "@me:example.org"
            ) { _ in }
        }
        #expect(await eventually { fakeA.receiptGate.isWaiting })
        feed.prepare(workspaceID: "!ws-b:example.org")
        #expect(feed.isDiscovering && feed.items.map(\.root.eventID) == ["$root-b"])
        fakeA.receiptGate.release()
        await slowOpenA.value
        #expect(feed.items.map(\.root.eventID) == ["$root-b"])

        feed.prepare(workspaceID: "!ws-a:example.org")
        #expect(feed.isDiscovering && feed.items.map(\.root.eventID) == ["$root-a"])
    }

    // capability: threads.feed
    @Test("Cold open publishes threads when hydration times out instead of blocking on a slow preview")
    func coldOpenRespectsHydrationTimeout() async {
        let fakeRoom = FakeThreadRoom(
            threads: FakeThreadList([ThreadListItem(rootEvent: threadEvent("$slow"), latestEvent: nil, numReplies: 1)]),
            timelines: ["$slow": FakeEventTimeline(textEvent("$slow", body: "Arrived late"))])
        fakeRoom.timelineGate.arm()
        feed.hydrationTimeout = .milliseconds(25)
        var finished = false
        let opening = Task {
            await feed.open(client: FakeThreadClient(fakeRoom), rooms: [rooms[0]], workspaceID: nil) { _ in }
            finished = true
        }
        let timedOutCleanly = await eventually(timeout: .seconds(1)) { finished }
        if !timedOutCleanly { fakeRoom.timelineGate.release() }
        await opening.value
        #expect(timedOutCleanly)
        #expect(!feed.isDiscovering && feed.items.map(\.root.eventID) == ["$slow"])
        // Once the slow preview eventually lands in the background, the row updates cleanly.
        fakeRoom.timelineGate.release()
        #expect(await eventually { feed.preview(roomID: rooms[0].id, eventID: "$slow").state == .ready })
    }

    // capability: threads.feed
    @Test("Marking an older cached reply read does not clear a newer reply cached in another workspace")
    func markThreadReadMatchesReplyRevisionAcrossCaches() async {
        let me = "@me:example.org"
        var dm = ChatRoom(id: "!dm:example.org", name: "Alex", isDirect: true)
        dm.spaceIDs = []
        let list = FakeThreadList([
            ThreadListItem(
                rootEvent: threadEvent("$dm-root", timestamp: 1_000),
                latestEvent: threadEvent("$r1", timestamp: 2_000), numReplies: 1)
        ])
        let fakeDM = FakeThreadRoom(threads: list)
        let client = FakeThreadClient(fakeDM)
        await feed.open(client: client, rooms: [dm], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in }
        feed.close()

        // Workspace B sees a newer reply `$r2` on the same DM thread.
        list.values = [
            ThreadListItem(
                rootEvent: threadEvent("$dm-root", timestamp: 1_000),
                latestEvent: threadEvent("$r2", timestamp: 4_000), numReplies: 2)
        ]
        await feed.open(client: client, rooms: [dm], workspaceID: "!ws-b:example.org", ownUserID: me) { _ in }
        feed.close()

        // A receipt for `$r1` clears workspace A's cached item but leaves workspace B's newer `$r2` unread.
        feed.markThreadRead(roomID: dm.id, rootID: "$dm-root", eventID: "$r1")
        feed.prepare(workspaceID: "!ws-a:example.org")
        #expect(feed.items.first?.isUnread == false)
        feed.prepare(workspaceID: "!ws-b:example.org")
        #expect(feed.items.first?.isUnread == true)

        // Room snapshot captures the newest reply (`$r2`) regardless of cache iteration order.
        let snapshot = feed.snapshotLatestEventIDs(roomID: dm.id)
        #expect(snapshot[ActivityService.key(roomID: dm.id, eventID: "$dm-root")] == "$r2")
    }

    // capability: threads.feed
    @Test("Failed rooms and rooms with older pages can be retried or loaded in batch")
    func retryFailedAndLoadOlderBatch() async {
        let failingList = FakeThreadList([
            ThreadListItem(rootEvent: threadEvent("$recovered"), latestEvent: nil, numReplies: 1)
        ])
        failingList.failPaginate = true
        let pagedList = FakeThreadList([
            ThreadListItem(rootEvent: threadEvent("$page1"), latestEvent: nil, numReplies: 1)
        ])
        pagedList.remainingPages = 2
        let client = FakeThreadClient(
            sdkRoom,
            rooms: [
                rooms[0].id: FakeThreadRoom(threads: failingList),
                rooms[1].id: FakeThreadRoom(threads: pagedList),
            ])
        await feed.open(client: client, rooms: [rooms[0], rooms[1]], workspaceID: nil) { _ in }
        #expect(feed.failedRoomCount == 1)
        #expect(feed.hasOlderThreads)

        failingList.failPaginate = false
        await feed.retryFailed()
        #expect(feed.failedRoomCount == 0 && feed.items.contains { $0.root.eventID == "$recovered" })

        await feed.loadOlder()
        #expect(!feed.hasOlderThreads)
        #expect(pagedList.pages.all.count == 2)
    }

    // capability: threads.feed
    @Test("Unread thread rooms stay tracked after closing the feed and clear when marked read, synced, or reset")
    func unreadRoomIDsSurviveCloseAndClearOnRead() async {
        let me = "@me:example.org"
        var dm = ChatRoom(id: "!dm:example.org", name: "Alex", isDirect: true)
        dm.spaceIDs = []
        let list = FakeThreadList([
            ThreadListItem(
                rootEvent: threadEvent("$root", timestamp: 1_000),
                latestEvent: threadEvent("$reply", timestamp: 2_000, sender: "@alice:example.org"), numReplies: 1)
        ])
        let fakeDM = FakeThreadRoom(threads: list)
        let client = FakeThreadClient(fakeDM)
        // Open in All Workspaces (`nil`) so the DM thread caches unread there.
        await feed.open(client: client, rooms: [dm], workspaceID: nil, ownUserID: me) { _ in }
        #expect(feed.unreadRoomIDs == [dm.id])
        feed.close()
        #expect(feed.unreadRoomIDs == [dm.id])

        // Reading the DM on another device while viewing a specific workspace clears the stale All Workspaces cache.
        fakeDM.receipts[.thread(threadRootEventId: "$root")] = UserReceipt(
            eventId: "$reply", receipt: Receipt(timestamp: 2_000))
        await feed.open(client: client, rooms: [dm], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in }
        #expect(feed.unreadRoomIDs.isEmpty)
        feed.close()
        #expect(feed.unreadRoomIDs.isEmpty)

        // When another workspace only loaded page 1 (`hasMore == true`), an older unread DM thread cached on page 2
        // stays tracked instead of being wiped.
        list.values = [
            ThreadListItem(
                rootEvent: threadEvent("$older-root", timestamp: 500),
                latestEvent: threadEvent("$older-reply", timestamp: 600, sender: "@alice:example.org"), numReplies: 1)
        ]
        await feed.open(client: client, rooms: [dm], workspaceID: nil, ownUserID: me) { _ in }
        #expect(feed.unreadRoomIDs == [dm.id])
        feed.close()
        list.values = [
            ThreadListItem(
                rootEvent: threadEvent("$root", timestamp: 1_000),
                latestEvent: threadEvent("$reply", timestamp: 2_000, sender: "@alice:example.org"), numReplies: 1)
        ]
        list.remainingPages = 2
        await feed.open(client: client, rooms: [dm], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in }
        #expect(feed.unreadRoomIDs == [dm.id])
        feed.close()
        #expect(feed.unreadRoomIDs == [dm.id])
        feed.reset()
        #expect(feed.unreadRoomIDs.isEmpty)
    }

    // capability: threads.feed
    @Test(
        "unreadItems gathers workspace unread threads across caches and markThreadRead updates cached rows while discovering"
    )
    func unreadItemsAcrossScopesAndMarkDuringDiscovery() async {
        let me = "@me:example.org"
        var roomA = ChatRoom(id: "!ws-a-room:example.org", name: "Alpha")
        roomA.spaceIDs = ["!ws-a:example.org"]
        var roomB = ChatRoom(id: "!ws-b-room:example.org", name: "Beta")
        roomB.spaceIDs = ["!ws-b:example.org"]
        let fakeA = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-a", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-a", timestamp: 2_000), numReplies: 1)
            ]))
        let fakeB = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-b", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-b", timestamp: 3_000), numReplies: 1)
            ]))
        let client = FakeThreadClient(sdkRoom, rooms: [roomA.id: fakeA, roomB.id: fakeB])
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org", ownUserID: me) { _ in }
        feed.close()
        await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-b:example.org", ownUserID: me) { _ in }
        feed.close()

        let wsAUnread = feed.unreadItems(inWorkspace: "!ws-a:example.org", rooms: [roomA, roomB])
        #expect(wsAUnread.map(\.root.eventID) == ["$root-a"])
        let allUnread = feed.unreadItems(inWorkspace: nil, rooms: [roomA, roomB])
        #expect(Set(allUnread.map(\.root.eventID)) == ["$root-a", "$root-b"])

        // While reopening workspace A is paused in discovery, marking `$root-a` read clears visible items immediately.
        fakeA.receiptGate.arm()
        let reopen = Task {
            await feed.open(client: client, rooms: [roomA, roomB], workspaceID: "!ws-a:example.org", ownUserID: me) {
                _ in
            }
        }
        #expect(await eventually { fakeA.receiptGate.isWaiting })
        #expect(feed.isDiscovering && feed.items.first?.isUnread == true)
        feed.markThreadRead(roomID: roomA.id, rootID: "$root-a", eventID: "$reply-a")
        #expect(feed.items.first?.isUnread == false)
        #expect(!feed.unreadRoomIDs.contains(roomA.id))
        fakeA.receiptGate.release()
        await reopen.value
        #expect(feed.items.first?.isUnread == false)
    }

    // capability: threads.feed
    @Test(
        "Marking a thread card or all threads read sends threaded receipts only, preserves newer replies, and handles failure"
    )
    func markThreadFeedItemsReadSendsThreadedReceipts() async throws {
        let me = "@me:example.org"
        var roomA = ChatRoom(id: "!a:example.org", name: "Alpha")
        roomA.spaceIDs = ["!ws-a:example.org"]
        var roomB = ChatRoom(id: "!b:example.org", name: "Beta")
        roomB.spaceIDs = ["!ws-a:example.org"]
        var roomOther = ChatRoom(id: "!other:example.org", name: "Other")
        roomOther.spaceIDs = ["!ws-b:example.org"]

        let fakeA = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-a", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-a", timestamp: 2_000), numReplies: 1)
            ]))
        let fakeB = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-b", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-b", timestamp: 3_000), numReplies: 1)
            ]))
        let fakeOther = FakeThreadRoom(
            threads: FakeThreadList([
                ThreadListItem(
                    rootEvent: threadEvent("$root-other", timestamp: 1_000, sender: me, isOwn: true),
                    latestEvent: threadEvent("$reply-other", timestamp: 4_000), numReplies: 1)
            ]))

        let matrix = MatrixService.scratch()
        let client = FakeThreadClient(
            sdkRoom, rooms: [roomA.id: fakeA, roomB.id: fakeB, roomOther.id: fakeOther])
        matrix.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: me, name: "Me"))
        matrix.rooms = [roomA, roomB, roomOther]

        // Record an older and a newer Activity reply on `$root-a`, plus an unopened thread reply in `roomB` not yet in feed.
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomA.id, eventID: "$reply-a"), roomID: roomA.id, eventID: "$reply-a",
                roomName: "Alpha", senderID: "@alice:example.org", senderName: "Alice", body: "Reply A",
                timestamp: Date(timeIntervalSince1970: 2), hasMention: false, threadRootID: "$root-a", kind: .message))
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomA.id, eventID: "$reply-a-newer"), roomID: roomA.id,
                eventID: "$reply-a-newer", roomName: "Alpha", senderID: "@alice:example.org", senderName: "Alice",
                body: "Newer reply", timestamp: Date(timeIntervalSince1970: 10), hasMention: false,
                threadRootID: "$root-a", kind: .message))
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomB.id, eventID: "$reply-act"), roomID: roomB.id,
                eventID: "$reply-act", roomName: "Beta", senderID: "@alice:example.org", senderName: "Alice",
                body: "Activity only thread", timestamp: Date(timeIntervalSince1970: 5), hasMention: true,
                threadRootID: "$root-act", kind: .message))

        await matrix.openThreads(workspaceID: nil)
        let itemA = try #require(matrix.threadFeed.items.first { $0.root.eventID == "$root-a" })

        // Failure leaves unread state intact.
        fakeA.failSingleReceipt = true
        await matrix.markThreadFeedItemRead(itemA)
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$root-a" }?.isUnread == true)
        #expect(fakeA.sentSingleReceipts.all.isEmpty)

        // Single-card mark read sends one threaded receipt, clears up to cutoff, preserves newer Activity reply, and
        // never touches main-room markAsRead.
        fakeA.failSingleReceipt = false
        await matrix.markThreadFeedItemRead(itemA)
        #expect(fakeA.sentSingleReceipts.all.count == 1)
        #expect(fakeA.sentSingleReceipts.all.first?.type == .read)
        #expect(fakeA.sentSingleReceipts.all.first?.thread == .thread(threadRootEventId: "$root-a"))
        #expect(fakeA.sentSingleReceipts.all.first?.eventID == "$reply-a")
        #expect(fakeA.markedRoomReceipts.all.isEmpty)
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$root-a" }?.isUnread == false)
        #expect(
            matrix.activity.items.first { $0.eventID == "$reply-a" }?.opened == true)
        #expect(
            matrix.activity.items.first { $0.eventID == "$reply-a-newer" }?.opened == false)

        // Bulk Mark all read for workspace A clears roomB's feed thread + activity thread, and leaves workspace B alone.
        await matrix.markAllThreadsRead(inWorkspace: "!ws-a:example.org")
        let sentB = Set(fakeB.sentSingleReceipts.all.map { "\($0.thread):\($0.eventID)" })
        #expect(
            sentB == [
                "\(ReceiptThread.thread(threadRootEventId: "$root-b")):$reply-b",
                "\(ReceiptThread.thread(threadRootEventId: "$root-act")):$reply-act",
            ])
        #expect(fakeB.markedRoomReceipts.all.isEmpty)
        #expect(fakeOther.sentSingleReceipts.all.isEmpty)
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$root-b" }?.isUnread == false)
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$root-other" }?.isUnread == true)
        #expect(matrix.activity.items.first { $0.eventID == "$reply-act" }?.opened == true)
        #expect(matrix.activity.items.first { $0.eventID == "$reply-a-newer" }?.opened == true)
        #expect(fakeA.sentSingleReceipts.all.last?.eventID == "$reply-a-newer")
        // Sending a newer receipt for `$root-a` from Activity keeps the active card read even if the feed still shows `$reply-a`.
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$root-a" }?.isUnread == false)
    }

    // capability: threads.feed
    @Test("A slow channel cannot hold the first available thread behind its pagination")
    func firstPageWhileAnotherRoomIsPending() async {
        let me = "@me:example.org"
        let slow = FakeThreadList([])
        slow.paginateGate.arm()
        let fast = FakeThreadList([
            ThreadListItem(
                rootEvent: threadEvent("$fast", timestamp: 1_000, sender: me, isOwn: true),
                latestEvent: threadEvent("$reply", timestamp: 3_000), numReplies: 1)
        ])
        let client = FakeThreadClient(
            sdkRoom,
            rooms: [rooms[0].id: FakeThreadRoom(threads: slow), rooms[1].id: FakeThreadRoom(threads: fast)])
        let opening = Task {
            await feed.open(client: client, rooms: [rooms[0], rooms[1]], workspaceID: nil, ownUserID: me) { _ in }
        }
        let visible = await eventually(timeout: .seconds(1)) {
            slow.paginateGate.isWaiting && feed.items.first?.root.eventID == "$fast"
        }
        slow.paginateGate.release()
        await opening.value
        #expect(visible)
        #expect(feed.items.map(\.root.eventID) == ["$fast"])
    }

    // capability: threads.feed
    @Test(
        "A hung room times out cleanly without stalling the rest of Threads and recovers on retry even while SDK is still loading"
    )
    func hungRoomTimesOutAndRecoversOnRetry() async {
        let me = "@me:example.org"
        let hungItem = ThreadListItem(
            rootEvent: threadEvent("$hung-root", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$hung-reply", timestamp: 2_000), numReplies: 1)
        let hungList = FakeThreadList([])
        hungList.emulateSDKLoadingNoOp = true
        hungList.paginateGate.arm()
        let freshRetryList = FakeThreadList([hungItem])
        let fastList = FakeThreadList([
            ThreadListItem(
                rootEvent: threadEvent("$fast-root", timestamp: 1_000, sender: me, isOwn: true),
                latestEvent: threadEvent("$fast-reply", timestamp: 3_000), numReplies: 1)
        ])
        let hungRoom = FakeThreadRoom(threads: hungList)
        hungRoom.nextThreadLists = [hungList, freshRetryList]
        let client = FakeThreadClient(
            sdkRoom,
            rooms: [
                rooms[0].id: hungRoom,
                rooms[1].id: FakeThreadRoom(threads: fastList),
            ])
        // Only the hung room may run out of it, however slow the machine.
        feed.paginateTimeout = .seconds(2)
        var finished = false
        let opening = Task {
            await feed.open(client: client, rooms: [rooms[0], rooms[1]], workspaceID: nil, ownUserID: me) { _ in }
            finished = true
        }
        let settled = await eventually(timeout: .seconds(20)) { finished }
        await opening.value
        #expect(settled)
        #expect(!feed.isDiscovering)
        #expect(feed.failedRoomCount == 1)
        #expect(feed.items.map(\.root.eventID) == ["$fast-root"])

        // Even while the first timed-out SDK ThreadListService is STILL `.loading`, Retry creates a fresh service and recovers.
        await feed.retryFailed()
        hungList.paginateGate.release()
        #expect(feed.failedRoomCount == 0)
        #expect(Set(feed.items.map(\.root.eventID)) == ["$fast-root", "$hung-root"])
    }

    // capability: threads.feed
    @Test(
        "Replying first keeps participation when someone else replies next, and warm-refresh timeouts preserve cached unread cards"
    )
    func firstReplierStaysParticipatedAndWarmTimeoutPreservesCache() async {
        let me = "@me:example.org"
        let channel = rooms[0]
        let myReply = ThreadListItem(
            rootEvent: threadEvent("$alice-root", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$my-reply", timestamp: 2_000, sender: me, isOwn: true), numReplies: 1)
        let list = FakeThreadList([myReply])
        let fakeRoom = FakeThreadRoom(threads: list)
        let client = FakeThreadClient(fakeRoom)
        await feed.open(client: client, rooms: [channel], workspaceID: nil, ownUserID: me) { _ in }
        #expect(feed.items.map(\.root.eventID) == ["$alice-root"])
        #expect(feed.items.first?.isUnread == false)

        // Bob replies next without mentioning me; the thread stays in Threads and turns unread.
        let bobReply = ThreadListItem(
            rootEvent: threadEvent("$alice-root", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$bob-reply", timestamp: 4_000, sender: "@bob:example.org"), numReplies: 2)
        list.emit([bobReply])
        #expect(
            await eventually {
                feed.items.first?.root.eventID == "$alice-root" && feed.items.first?.isUnread == true
            })
        feed.close()
        #expect(feed.unreadRoomIDs == [channel.id])

        // Reopening when the room times out preserves the cached unread card and sidebar dot instead of erasing them.
        let hungList = FakeThreadList([])
        hungList.paginateGate.arm()
        fakeRoom.nextThreadLists = [hungList]
        feed.paginateTimeout = .milliseconds(30)
        await feed.open(client: client, rooms: [channel], workspaceID: nil, ownUserID: me) { _ in }
        hungList.paginateGate.release()
        #expect(feed.failedRoomCount == 1)
        #expect(feed.items.first?.root.eventID == "$alice-root" && feed.items.first?.isUnread == true)
        #expect(feed.unreadRoomIDs == [channel.id])

        // Once the room is marked read during a warm-refresh timeout, its snapshot falls back to the preserved card
        // and clears it cleanly.
        let snapshot = feed.snapshotLatestEventIDs(roomID: channel.id)
        #expect(snapshot[ActivityService.key(roomID: channel.id, eventID: "$alice-root")] == "$bob-reply")
        feed.markRoomRead(roomID: channel.id, snapshot: snapshot)
        #expect(feed.items.first?.isUnread == false)
        #expect(feed.unreadRoomIDs.isEmpty)
    }

    // capability: threads.feed
    @Test(
        "All-messages channel notifications stay out of Threads, same-ms and edit-mention receipts stay accurate, redacted replies clear cleanly, and overlapping bulk reads queue"
    )
    func edgeCasesForReceiptsNotificationsRedactionAndQueuedBulkRead() async throws {
        let me = "@me:example.org"
        var roomA = ChatRoom(id: "!edge-a:example.org", name: "Ops")
        roomA.spaceIDs = ["!ws-a:example.org"]
        var roomB = ChatRoom(id: "!edge-b:example.org", name: "ops")
        roomB.spaceIDs = ["!ws-b:example.org"]
        #expect(ActivityService.roomID(fromKey: ActivityService.key(roomID: roomA.id, eventID: "$e")) == roomA.id)
        #expect(ThreadFeedMapping.roomPriorityBefore(roomA, roomB))
        #expect(!ThreadFeedMapping.roomPriorityBefore(roomB, roomA))

        let sameMsThread = ThreadListItem(
            rootEvent: threadEvent("$same-ms-root", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-b", timestamp: 5_000), numReplies: 2)
        let unjoinedThread = ThreadListItem(
            rootEvent: threadEvent("$unjoined-all-msg", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-unjoined", timestamp: 6_000), numReplies: 1)
        let redactedThread = ThreadListItem(
            rootEvent: threadEvent("$redacted-root", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-redacted", timestamp: 7_000), numReplies: 1)

        let fakeA = FakeThreadRoom(
            threads: FakeThreadList([sameMsThread, unjoinedThread]),
            receipts: [
                // Earlier receipt `$r-a` shares millisecond 5_000 with `$r-b`.
                .thread(threadRootEventId: "$same-ms-root"): UserReceipt(
                    eventId: "$r-a", receipt: Receipt(timestamp: 5_000))
            ],
            eventTimestamps: ["$r-a": 5_000])
        let fakeB = FakeThreadRoom(threads: FakeThreadList([redactedThread]))
        fakeB.failSingleReceipt = true
        fakeB.redactedEventIDs = ["$r-redacted"]

        let matrix = MatrixService.scratch()
        let client = FakeThreadClient(sdkRoom, rooms: [roomA.id: fakeA, roomB.id: fakeB])
        matrix.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: me, name: "Me"))
        matrix.rooms = [roomA, roomB]

        // An "All messages" channel reply (`hasMention == false`) on an unjoined thread must NOT admit it to Threads
        // or send a server threaded receipt during Mark all as read.
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomA.id, eventID: "$r-unjoined"), roomID: roomA.id,
                eventID: "$r-unjoined", roomName: "Ops", senderID: "@alice:example.org", senderName: "Alice",
                body: "Channel reply", timestamp: Date(timeIntervalSince1970: 6), hasMention: false,
                threadRootID: "$unjoined-all-msg", kind: .message))
        // A later edit on `$r-b` that introduces a mention has `eventID = $r-b`, `receiptEventID = $edit-mention`.
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomA.id, eventID: "$edit-mention"), roomID: roomA.id,
                eventID: "$r-b", receiptEventID: "$edit-mention", roomName: "Ops", senderID: "@alice:example.org",
                senderName: "Alice", body: "@me edit", timestamp: Date(timeIntervalSince1970: 9), hasMention: true,
                threadRootID: "$same-ms-root", kind: .message))
        // Earlier valid Activity reply in `$redacted-root` must NOT be silently opened when `$r-redacted` fails and
        // falls back to local redacted cleanup.
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomB.id, eventID: "$r-valid-before-redacted"), roomID: roomB.id,
                eventID: "$r-valid-before-redacted", roomName: "ops", senderID: "@alice:example.org",
                senderName: "Alice", body: "Earlier valid reply", timestamp: Date(timeIntervalSince1970: 5),
                hasMention: false, threadRootID: "$redacted-root", kind: .message))
        // Same-ms non-reaction Activity item with different eventID is not covered by an earlier receipt at the same ms.
        let sameMsActivity = ActivityItem(
            id: ActivityService.key(roomID: roomA.id, eventID: "$r-b"), roomID: roomA.id, eventID: "$r-b",
            roomName: "Ops", senderID: "@alice:example.org", senderName: "Alice", body: "Reply B",
            timestamp: Date(timeIntervalSince1970: 5), hasMention: false, threadRootID: "$same-ms-root", kind: .message)
        #expect(!ActivityBadge.isCoveredByReceipt(sameMsActivity, receiptEventID: "$r-a", receiptTimestampMs: 5_000))
        #expect(ActivityBadge.isCoveredByReceipt(sameMsActivity, receiptEventID: "$r-b", receiptTimestampMs: nil))

        await matrix.openThreads(workspaceID: nil)
        #expect(Set(matrix.threadFeed.items.map(\.root.eventID)) == ["$same-ms-root", "$redacted-root"])
        // Marking a room read must never turn an unjoined thread into a known-participated thread.
        matrix.threadFeed.markRoomRead(roomID: roomA.id)
        #expect(!matrix.threadFeed.isKnownParticipated(roomID: roomA.id, rootID: "$unjoined-all-msg"))
        await matrix.openThreads(workspaceID: nil)
        // Re-open with a fresh service state where `$same-ms-root` is still unread (`$r-b`).
        let freshFeedRoomA = FakeThreadRoom(
            threads: FakeThreadList([sameMsThread, unjoinedThread]),
            receipts: [
                .thread(threadRootEventId: "$same-ms-root"): UserReceipt(
                    eventId: "$r-a", receipt: Receipt(timestamp: 5_000))
            ],
            eventTimestamps: ["$r-a": 5_000])
        let freshClient = FakeThreadClient(sdkRoom, rooms: [roomA.id: freshFeedRoomA, roomB.id: fakeB])
        matrix.configureRoomOpenForChecks(
            client: freshClient, roomList: FakeRoomListService(), user: ChatUser(id: me, name: "Me"))
        matrix.threadFeed.reset()
        await matrix.openThreads(workspaceID: nil)

        // Marking `$same-ms-root` card read sends a real server receipt on `$r-b` (even though `$r-a` shares 5_000ms)
        // AND preserves the later `$edit-mention` Activity item!
        let sameMsCard = try #require(matrix.threadFeed.items.first { $0.root.eventID == "$same-ms-root" })
        await matrix.markThreadFeedItemRead(sameMsCard)
        #expect(freshFeedRoomA.sentSingleReceipts.all.map(\.eventID) == ["$r-b"])
        #expect(matrix.activity.items.first { $0.receiptEventID == "$edit-mention" }?.opened == false)

        // Overlapping workspace-A bulk read + global Shift-Esc bulk read snapshots targets on click, so a reply arriving
        // after the queued call is NOT swallowed; roomB's redacted reply clears only `$r-redacted` without discarding
        // the earlier valid Activity item.
        freshFeedRoomA.singleReceiptGate.arm()
        let wsRead = Task { await matrix.markAllThreadsRead(inWorkspace: "!ws-a:example.org") }
        #expect(await eventually { freshFeedRoomA.singleReceiptGate.isWaiting })
        await matrix.markAllThreadsRead(inWorkspace: nil, excludingRooms: [])
        matrix.activity.record(
            ActivityItem(
                id: ActivityService.key(roomID: roomB.id, eventID: "$r-arrived-after-click"), roomID: roomB.id,
                eventID: "$r-arrived-after-click", roomName: "ops", senderID: "@alice:example.org",
                senderName: "Alice", body: "@me brand new", timestamp: Date(timeIntervalSince1970: 20),
                hasMention: true, threadRootID: "$after-click-root", kind: .message))
        freshFeedRoomA.singleReceiptGate.release()
        await wsRead.value

        #expect(matrix.activity.items.first { $0.eventID == "$r-unjoined" }?.opened == true)
        #expect(!freshFeedRoomA.sentSingleReceipts.all.contains { $0.eventID == "$r-unjoined" })
        #expect(freshFeedRoomA.sentSingleReceipts.all.contains { $0.eventID == "$edit-mention" })
        #expect(matrix.threadFeed.items.first { $0.root.eventID == "$redacted-root" }?.isUnread == false)
        #expect(matrix.activity.items.first { $0.eventID == "$r-valid-before-redacted" }?.opened == false)
        #expect(matrix.activity.items.first { $0.eventID == "$r-arrived-after-click" }?.opened == false)
    }

    // capability: threads.feed
    @Test(
        "updateNotifiedThreads refreshes only the affected room and mid-discovery markThreadRead preserves room receipts"
    )
    func updateNotifiedThreadsAndMidDiscoveryReceipts() async {
        let me = "@me:example.org"
        let channel = rooms[0]
        let receiptParticipated = ThreadListItem(
            rootEvent: threadEvent("$receipt-only", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-rec", timestamp: 2_000), numReplies: 1)
        let ownUnread = ThreadListItem(
            rootEvent: threadEvent("$own-unread", timestamp: 1_000, sender: me, isOwn: true),
            latestEvent: threadEvent("$r-own", timestamp: 3_000), numReplies: 1)
        let lateMentioned = ThreadListItem(
            rootEvent: threadEvent("$late-mention", timestamp: 1_000, sender: "@alice:example.org"),
            latestEvent: threadEvent("$r-late", timestamp: 4_000), numReplies: 1)
        let fakeRoom = FakeThreadRoom(
            threads: FakeThreadList([receiptParticipated, ownUnread, lateMentioned]),
            receipts: [
                .unthreaded: UserReceipt(eventId: "$room-5000", receipt: Receipt(timestamp: 5_000)),
                .thread(threadRootEventId: "$receipt-only"): UserReceipt(
                    eventId: "$r-rec", receipt: Receipt(timestamp: 2_000)),
            ],
            eventTimestamps: ["$room-5000": 5_000])
        let client = FakeThreadClient(fakeRoom)

        // Mark `$own-unread` read while discovery is suspended in `receiptGate` -> receipts still load cleanly before
        // discovery ends so `$receipt-only` does not vanish.
        fakeRoom.receiptGate.arm()
        let opening = Task {
            await feed.open(client: client, rooms: [channel], workspaceID: nil, ownUserID: me) { _ in }
        }
        #expect(await eventually { fakeRoom.receiptGate.isWaiting })
        feed.markThreadRead(roomID: channel.id, rootID: "$own-unread", eventID: "$r-own")
        fakeRoom.receiptGate.release()
        await opening.value

        #expect(Set(feed.items.map(\.root.eventID)) == ["$receipt-only", "$own-unread"])
        #expect(feed.items.allSatisfy { !$0.isUnread })

        // Late mention arriving via `updateNotifiedThreads` admits `$late-mention` and resolves the room's unthreaded receipt.
        feed.updateNotifiedThreads([ActivityService.key(roomID: channel.id, eventID: "$late-mention")])
        #expect(
            await eventually {
                feed.items.first { $0.root.eventID == "$late-mention" }?.isUnread == false
            })
    }
}
