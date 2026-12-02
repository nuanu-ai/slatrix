import AppKit
import Foundation
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

private struct SystemEventSpec: Decodable {
    struct Segment: Decodable, Equatable {
        var person: String?
        var text: String
    }

    struct Case: Decodable, CustomTestStringConvertible, Sendable {
        var name: String
        var kind: String
        var change: String?
        var isDirect: Bool
        var actorId: String
        var actorName: String?
        var actorAmbiguous: Bool?
        var targetId: String?
        var targetName: String?
        var value: String?
        var members: [String: String]?
        var expected: [Segment]?
        var testDescription: String { name }
    }

    var cases: [Case]
}

extension SystemEventSpec.Segment: Sendable {}

struct RoomSystemEventTests {
    private static func membershipChange(_ raw: String?) -> MembershipChange? {
        switch raw {
        case "none": MembershipChange.none
        case "error": .error
        case "joined": .joined
        case "left": .left
        case "banned": .banned
        case "unbanned": .unbanned
        case "kicked": .kicked
        case "invited": .invited
        case "kicked_and_banned": .kickedAndBanned
        case "invitation_accepted": .invitationAccepted
        case "invitation_rejected": .invitationRejected
        case "invitation_revoked": .invitationRevoked
        case "knocked": .knocked
        case "knock_accepted": .knockAccepted
        case "knock_retracted": .knockRetracted
        case "knock_denied": .knockDenied
        case "not_implemented": .notImplemented
        default: nil
        }
    }

    private func timelineEvent(
        id: String, sender: String = "@dmitry:example.org", senderName: String? = "Dmitry",
        content: TimelineItemContent, timestamp: UInt64 = 1_000
    ) -> EventTimelineItem {
        let profile: ProfileDetails =
            if let senderName {
                .ready(
                    displayName: senderName, displayNameAmbiguous: false, avatarUrl: nil, status: nil, call: nil)
            } else {
                .unavailable
            }
        return EventTimelineItem(
            isRemote: true, eventOrTransactionId: .eventId(eventId: id), sender: sender, senderProfile: profile,
            forwarder: nil, forwarderProfile: nil, isOwn: false, isEditable: false, content: content,
            reactions: [], eventTypeRaw: "m.room.member", timestamp: timestamp, localSendState: nil,
            editSendState: nil, redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil,
            canBeRepliedTo: false, lazyProvider: LazyTimelineItemProvider(noHandle: .init()))
    }

    // capability: conversation.system-events
    @Test(
        "Shared system event cases",
        arguments: try SharedSpec.decode("spec/system-events.json", as: SystemEventSpec.self).cases)
    fileprivate func sharedSpec(row: SystemEventSpec.Case) {
        let event: RoomSystemEvent? =
            switch row.kind {
            case "membership":
                RoomSystemEvent.fromMembership(
                    change: Self.membershipChange(row.change), actorID: row.actorId, actorName: row.actorName,
                    actorAmbiguous: row.actorAmbiguous ?? false, targetID: row.targetId ?? row.actorId,
                    targetName: row.targetName)
            case "room_name":
                RoomSystemEvent.fromState(
                    .roomName(name: row.value), actorID: row.actorId, actorName: row.actorName,
                    actorAmbiguous: row.actorAmbiguous ?? false)
            case "room_topic":
                RoomSystemEvent.fromState(
                    .roomTopic(topic: row.value), actorID: row.actorId, actorName: row.actorName,
                    actorAmbiguous: row.actorAmbiguous ?? false)
            default:
                nil
            }
        let actual = event?.segments(isDirect: row.isDirect, members: row.members ?? [:])?.map { segment in
            switch segment {
            case .person(let id, let name): SystemEventSpec.Segment(person: id, text: name)
            case .text(let value): SystemEventSpec.Segment(person: nil, text: value)
            }
        }
        #expect(actual == row.expected, "\(row.name)")
    }

    // capability: conversation.system-events
    @Test("MatrixMapping maps channel membership and state events only when system events are requested")
    func sdkTimelineMapping() throws {
        let invite = timelineEvent(
            id: "$inv",
            content: .roomMembership(
                userId: "@alexey:example.org", userDisplayName: "Alexey", change: .invited, reason: nil))
        let rename = timelineEvent(id: "$ren", content: .state(stateKey: "", content: .roomName(name: "Design")))
        let topic = timelineEvent(id: "$top", content: .state(stateKey: "", content: .roomTopic(topic: "UI craft")))
        let profileEdit = timelineEvent(
            id: "$prof",
            content: .roomMembership(
                userId: "@alexey:example.org", userDisplayName: "Alexey", change: MembershipChange.none, reason: nil))
        let encryption = timelineEvent(id: "$enc", content: .state(stateKey: "", content: .roomEncryption))

        // Default mapping (used by pins, files, threads, unread) excludes system notices.
        #expect(MatrixMapping.message(invite, roomID: "!r:example.org", ownUserID: nil) == nil)
        #expect(MatrixMapping.message(rename, roomID: "!r:example.org", ownUserID: nil) == nil)

        let mappedInvite = try #require(
            MatrixMapping.message(invite, roomID: "!r:example.org", ownUserID: nil, includeSystemEvents: true))
        #expect(mappedInvite.isSystem && mappedInvite.kind == ChatMessage.systemKind)
        #expect(mappedInvite.body == "Dmitry invited Alexey")
        #expect(!mappedInvite.supportsTextEditing && !mappedInvite.supportsCaptionEditing)

        let mappedRename = try #require(
            MatrixMapping.message(rename, roomID: "!r:example.org", ownUserID: nil, includeSystemEvents: true))
        #expect(mappedRename.body == "Dmitry renamed the channel to Design")

        let mappedTopic = try #require(
            MatrixMapping.message(topic, roomID: "!r:example.org", ownUserID: nil, includeSystemEvents: true))
        #expect(mappedTopic.body == "Dmitry set the channel topic: UI craft")

        #expect(
            MatrixMapping.message(profileEdit, roomID: "!r:example.org", ownUserID: nil, includeSystemEvents: true)
                == nil)
        #expect(
            MatrixMapping.message(encryption, roomID: "!r:example.org", ownUserID: nil, includeSystemEvents: true)
                == nil)
    }

    // capability: conversation.system-events
    @Test("System notices break message grouping, skip unread markers and edit shortcuts, and keep read ticks intact")
    func layoutGroupingUnreadAndSeenIsolation() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var first = ChatMessage(
            id: "$m1", roomID: "!r:example.org", senderID: "@dmitry:example.org", senderName: "Dmitry",
            body: "Adding Alexey now", timestamp: base)
        first.readBy = ["@marina:example.org"]

        var notice = ChatMessage(
            id: "$sys", roomID: "!r:example.org", senderID: "@dmitry:example.org", senderName: "Dmitry",
            body: "Dmitry invited Alexey", timestamp: base.addingTimeInterval(10), kind: ChatMessage.systemKind)
        notice.systemEvent = RoomSystemEvent(
            kind: .invited, actorID: "@dmitry:example.org", actorName: "Dmitry",
            targetID: "@alexey:example.org", targetName: "Alexey")

        let second = ChatMessage(
            id: "$m2", roomID: "!r:example.org", senderID: "@dmitry:example.org", senderName: "Dmitry",
            body: "Welcome!", timestamp: base.addingTimeInterval(20))

        let calendar = Calendar(identifier: .gregorian)
        let rows = TimelineLayout.rows(
            [first, notice, second], unreadBoundaryEventID: "$sys", groups: true, now: base, calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX"))

        // Day divider + first message + system notice (no unread line!) + ungrouped second message.
        #expect(rows.count == 4)
        if case .system(let mapped, _) = rows[2].kind {
            #expect(mapped.id == "$sys")
        } else {
            Issue.record("Expected system row at index 2, got \(rows[2].kind)")
        }
        if case .message(let mapped, let grouped, _) = rows[3].kind {
            #expect(mapped.id == "$m2" && !grouped)
        } else {
            Issue.record("Expected ungrouped follow-up message at index 3, got \(rows[3].kind)")
        }

        // Seen ticks stay on the real message group and never attach to the system notice.
        let headers = SeenPolicy.headers(rows, me: "@dmitry:example.org")
        #expect(headers["$m1"] == ["@marina:example.org"])
        #expect(headers["$sys"] == nil)

        // Up-arrow edit shortcut ignores system notices even when the user triggered them last.
        let lastEditable = ConversationKeys.lastEditable([first, notice], userID: "@dmitry:example.org")
        #expect(lastEditable?.id == "$m1")
    }

    // capability: conversation.system-events
    @MainActor
    @Test("Channels show system notices without moving the unread line, while direct messages and threads hide them")
    func serviceChannelDirectAndThreadFiltering() async throws {
        let invite = FakeTimelineItem(
            timelineEvent(
                id: "$sys",
                content: .roomMembership(
                    userId: "@alexey:example.org", userDisplayName: "Alexey", change: .invited, reason: nil)))
        let before = FakeTimelineItem(textEvent("$m1", body: "Earlier", sender: "@marina:example.org"))
        let readMarker = FakeTimelineItem(virtual: .readMarker)
        let after = FakeTimelineItem(textEvent("$m2", body: "Unread", sender: "@marina:example.org"))

        let channel = FakeOpenRoom("!channel:example.org", cached: [before, readMarker, invite, after])
        let dm = FakeOpenRoom("!dm:example.org", cached: [before, invite, after])
        let service = MatrixService.scratch()
        service.rooms = [
            ChatRoom(id: channel.id(), name: "Design", isDirect: false),
            ChatRoom(id: dm.id(), name: "Alexey", isDirect: true),
        ]
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [channel, dm]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@dmitry:example.org", name: "Dmitry"))

        await service.selectRoom(channel.id())
        #expect(service.messages.map(\.eventID) == ["$m1", "$sys", "$m2"])
        // Read marker before the system notice points the unread line at the real message after it.
        #expect(service.firstUnreadEventID == "$m2")

        // Threads never show room-level membership or topic notices.
        let root = try #require(service.messages.first)
        try await service.loadThread(root)
        #expect(service.threadMessages.allSatisfy { !$0.isSystem })

        // Direct messages hide system notices.
        await service.selectRoom(dm.id())
        #expect(service.messages.map(\.eventID) == ["$m1", "$m2"])
        #expect(service.messages.allSatisfy { !$0.isSystem })

        // Unknown room classification hides notices until the summary arrives, and a live flip to DM removes them.
        let unknown = FakeOpenRoom("!late:example.org", cached: [before, invite])
        let lateService = MatrixService.scratch()
        lateService.configureRoomOpenForChecks(
            client: FakeClient(rooms: [unknown]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@dmitry:example.org", name: "Dmitry"))
        await lateService.selectRoom(unknown.id())
        #expect(lateService.messages.map(\.eventID) == ["$m1"])
        lateService.rooms = [ChatRoom(id: unknown.id(), name: "Design", isDirect: false)]
        #expect(lateService.messages.map(\.eventID) == ["$m1", "$sys"])
        // System notices are never opened as a thread root.
        let systemRow = try #require(lateService.messages.last)
        try await lateService.loadThread(systemRow)
        #expect(lateService.threadMessages.isEmpty)
        // Marking the channel read succeeds when a system notice follows the latest real message.
        let readTarget = ReadReceiptTarget(
            accountID: "@dmitry:example.org", sessionGeneration: lateService.notificationSessionID,
            timelineGeneration: lateService.timelineSelectionID, roomID: unknown.id(), eventID: "$m1")
        try await lateService.markVisibleRead(readTarget, retries: []) { true }
        // Flipping the room to a DM removes notices immediately without needing a new timeline revision.
        lateService.rooms = [ChatRoom(id: unknown.id(), name: "Alexey", isDirect: true)]
        #expect(lateService.messages.map(\.eventID) == ["$m1"])
    }

    @MainActor
    @Test(
        "SystemNoticeRow formats clickable person links and lays out cleanly in both comfortable and compact densities")
    func rowLinksAndSizing() throws {
        let event = RoomSystemEvent(
            kind: .invited, actorID: "@dmitry:example.org", actorName: "Dmitry",
            targetID: "@alexey:example.org", targetName: nil)
        let segments = try #require(event.segments(members: ["@alexey:example.org": "Alexey Petrov"]))
        let attributed = SystemNoticeRow.attributed(
            segments: segments, time: "16:27", m: Metrics(), colors: AppColors(dark: true), linkable: true)
        #expect(String(attributed.characters) == "Dmitry invited Alexey Petrov  16:27")

        let links = attributed.runs.compactMap(\.link).compactMap(SystemNoticeRow.personID(from:))
        #expect(links == ["@dmitry:example.org", "@alexey:example.org"])

        var message = ChatMessage(
            id: "$sys", roomID: "!r:example.org", senderID: "@dmitry:example.org", senderName: "Dmitry",
            body: "Dmitry invited Alexey Petrov", timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            kind: ChatMessage.systemKind)
        message.systemEvent = event
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let members = [ChatUser(id: "@alexey:example.org", name: "Alexey Petrov")]
        for density: MessageDensity in [.comfortable, .compact] {
            let appearance = AppearanceStore()
            appearance.density = density
            let host = NSHostingController(
                rootView: SystemNoticeRow(message: message, timeLabel: "16:27", onOpenProfile: { _, _ in })
                    .environmentObject(appearance)
                    .environment(\.metrics, Metrics())
                    .environment(\.mentions, MentionContext(members: members)))
            let wide = host.sizeThatFits(in: CGSize(width: 600, height: 200))
            let narrow = host.sizeThatFits(in: CGSize(width: 240, height: 200))
            #expect(wide.height > 16 && wide.height < 44)
            #expect(narrow.height >= wide.height)
        }
    }
}
