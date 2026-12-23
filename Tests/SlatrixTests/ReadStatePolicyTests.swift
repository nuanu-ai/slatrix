import Foundation
import Testing

@testable import Slatrix

struct ReadStatePolicyTests {
    typealias Change = @Sendable (inout ReadStateContext) -> Void
    private static let visible = ReadStateContext(
        accountID: "@reader:example.org", sessionGeneration: UUID(), timelineGeneration: UUID(),
        roomID: "!room:example.org", selectedRoomID: "!room:example.org", latestVisibleEventID: "$rendered",
        isJoined: true, isMainTimeline: true, isLiveTimeline: true, isCaughtUp: true, isAtBottom: true,
        isWindowActive: true, isWindowVisible: true, isWindowUnoccluded: true)
    static let ineligible: [(String, Change)] = [
        ("preview", { $0.isPreview = true }), ("not joined", { $0.isJoined = false }),
        ("thread timeline", { $0.isMainTimeline = false }),
        ("historical or pinned focus", { $0.isLiveTimeline = false }),
        ("sync not up yet", { $0.isCaughtUp = false }),
        ("reading older messages", { $0.isAtBottom = false }), ("inactive app", { $0.isWindowActive = false }),
        ("closed or minimized window", { $0.isWindowVisible = false }),
        ("occluded window", { $0.isWindowUnoccluded = false }), ("modal sheet", { $0.hasModal = true }),
        ("covered by a pane, the media viewer or a dialog", { $0.isCovered = true }),
        ("different selected room", { $0.selectedRoomID = "!other:example.org" }),
        ("no selected room", { $0.selectedRoomID = nil }), ("signed out", { $0.accountID = nil }),
        ("invalid account", { $0.accountID = "reader:example.org" }),
        ("account without server", { $0.accountID = "@reader" }),
        ("missing session", { $0.sessionGeneration = nil }),
        ("missing timeline", { $0.timelineGeneration = nil }),
        ("no remote event", { $0.latestVisibleEventID = nil }),
        ("newest message not decrypted", { $0.isLatestEncrypted = true }),
        ("local transaction", { $0.latestVisibleEventID = "transaction-123" }),
        ("control character in event", { $0.latestVisibleEventID = "$event\n" }),
        ("oversized event", { $0.latestVisibleEventID = "$" + String(repeating: "é", count: 1_024) }),
        (
            "invalid room",
            {
                $0.roomID = "#alias:example.org"
                $0.selectedRoomID = $0.roomID
            }
        ),
    ]
    static let replacements: [(String, Change)] = [
        ("different account", { $0.accountID = "@other:example.org" }),
        ("new session", { $0.sessionGeneration = UUID() }), ("reopened timeline", { $0.timelineGeneration = UUID() }),
        ("another room", otherRoom), ("newer message", { $0.latestVisibleEventID = "$next-rendered" }),
    ]
    static let visitEnds: [(String, Change)] = [
        ("left the room", otherRoom), ("left main timeline", { $0.isMainTimeline = false }),
        (
            "signed out",
            {
                $0.accountID = nil
                $0.sessionGeneration = nil
            }
        ),
    ]
    private static func changed(_ change: Change) -> ReadStateContext {
        var context = visible
        change(&context)
        return context
    }
    private static let otherRoom: Change = {
        $0.roomID = "!other:example.org"
        $0.selectedRoomID = $0.roomID
    }

    // capability: conversation.read
    @Test("The latest message you can see in the open room is marked read for your account")
    func visibleLatestEvent() throws {
        let target = try #require(ReadStatePolicy.automaticTarget(Self.visible))
        #expect(target.eventID == "$rendered")
        #expect(target.roomID == "!room:example.org" && target.accountID == "@reader:example.org")
        #expect(ReadStatePolicy.isCurrent(target, in: Self.visible))
    }

    @Test(
        "Nothing is marked read unless you are actually looking at the live bottom of a joined room",
        arguments: ineligible)
    func notEligible(reason: String, change: Change) throws {
        let target = try #require(ReadStatePolicy.automaticTarget(Self.visible))
        let context = Self.changed(change)
        #expect(ReadStatePolicy.automaticTarget(context) == nil)
        #expect(!ReadStatePolicy.isCurrent(target, in: context))
    }

    @Test(
        "A receipt queued for one view is not sent after the account, session, timeline, room or latest message changed",
        arguments: replacements)
    func replacedView(reason: String, change: Change) throws {
        let target = try #require(ReadStatePolicy.automaticTarget(Self.visible))
        let context = Self.changed(change)
        #expect(ReadStatePolicy.automaticTarget(context) != nil)
        #expect(!ReadStatePolicy.isCurrent(target, in: context))
    }

    struct Shown: CustomTestStringConvertible, Sendable {
        var testDescription: String
        var roomID = "!room:example.org"
        var threadRootID: String?
        var conversation: Change = { _ in }
        var thread: @Sendable (inout ThreadReadContext) -> Void = { _ in }
        var shown: Bool
    }
    static let shown: [Shown] = [
        Shown(testDescription: "a message in the conversation", shown: true),
        Shown(testDescription: "the conversation scrolled up", conversation: { $0.isAtBottom = false }, shown: true),
        Shown(
            testDescription: "the conversation opened at an older message", conversation: { $0.isLiveTimeline = false },
            shown: true),
        Shown(
            testDescription: "a pane in the conversation's place", conversation: { $0.isCovered = true },
            shown: false),
        Shown(
            testDescription: "a window the reader can't read", conversation: { $0.isWindowActive = false },
            shown: false),
        Shown(testDescription: "another conversation", roomID: "!other:example.org", shown: false),
        Shown(testDescription: "a reply in the open thread", threadRootID: "$root", shown: true),
        Shown(
            testDescription: "a reply to a closed thread, its conversation shown", threadRootID: "$root",
            thread: {
                $0.identity = nil
                $0.isPresented = false
            }, shown: false),
        Shown(testDescription: "a reply to another thread", threadRootID: "$other", shown: false),
        Shown(
            testDescription: "the open thread scrolled up", threadRootID: "$root", thread: { $0.isAtBottom = false },
            shown: true),
        Shown(
            testDescription: "the media viewer over the open thread", threadRootID: "$root",
            thread: { $0.isCovered = true }, shown: false),
    ]

    // capability: notifications.alert
    @Test("A message's conversation or thread is shown only where the reader can see it", arguments: shown)
    func paneShown(shown: Shown) {
        var conversation = Self.visible
        shown.conversation(&conversation)
        var thread = ThreadReadContext(
            identity: ThreadReadIdentity(
                accountID: "@reader:example.org", sessionID: UUID(), roomID: "!room:example.org", timelineID: UUID(),
                rootID: "$root", threadSelectionID: UUID(), presentationID: UUID()),
            eventID: "$reply", isPresented: true, isReady: true, isAtBottom: true, isWindowActive: true,
            isWindowVisible: true, isWindowUnoccluded: true)
        shown.thread(&thread)
        #expect(
            ReadStatePolicy.isShown(
                roomID: shown.roomID, threadRootID: shown.threadRootID, conversation: conversation, thread: thread)
                == shown.shown)
    }

    struct Seen: CustomTestStringConvertible, Sendable {
        var testDescription: String
        var event: String
        var shown = true
        var newestInView: String?
        var laidOut: String? = "$c"
        var seen: Bool?
    }
    static let seen: [Seen] = [
        Seen(testDescription: "the newest message in view", event: "$c", newestInView: "$c", seen: true),
        Seen(testDescription: "a message above the newest in view", event: "$a", newestInView: "$b", seen: true),
        Seen(testDescription: "a message below the newest in view", event: "$c", newestInView: "$b", seen: false),
        Seen(testDescription: "nothing in view", event: "$a", seen: false),
        Seen(testDescription: "a message its pane has yet to lay out", event: "$d", newestInView: "$c", seen: nil),
        Seen(testDescription: "a pane that hasn't reported", event: "$a", laidOut: nil, seen: nil),
        Seen(
            testDescription: "a message in a pane that isn't shown", event: "$c", shown: false, newestInView: "$c",
            seen: false),
    ]

    // capability: notifications.alert
    @Test(
        "A message is seen once its shown pane has it at or before the newest message in view, asked once or again",
        arguments: seen)
    func messageSeen(seen: Seen) {
        let timeline = TimelinePositions(["$a", "$b", "$c", "$d"])
        let report = seen.laidOut.map { PaneReport(newestInView: seen.newestInView, laidOut: $0) }
        // The first question searches the timeline, the next asks its index.
        let answers = (0..<2).map { _ in
            ReadStatePolicy.seen(seen.event, shown: seen.shown, in: timeline, report: report)
        }
        #expect(answers == [seen.seen, seen.seen])
    }

    // capability: conversation.mark-unread
    @Test("Mark unread holds even while the bottom is visible and new messages arrive")
    func holdSurvivesNewMessages() throws {
        let target = try #require(ReadStatePolicy.automaticTarget(Self.visible))
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        #expect(ReadStatePolicy.automaticTarget(Self.visible, hold: hold) == nil)
        // Also once a jump or the way back from it loads the conversation again.
        let newMessage = Self.changed {
            $0.latestVisibleEventID = "$arrived-after-mark-unread"
            $0.timelineGeneration = UUID()
        }
        hold.observe(newMessage)
        #expect(hold.blocks(newMessage))
        #expect(!ReadStatePolicy.isCurrent(target, in: Self.visible, hold: hold))
    }

    // capability: conversation.mark-unread
    @Test("Marked unread before opening it has read it, a conversation stays unread after the hold ends too")
    func markUnreadEndsOpening() {
        let below = Self.changed { $0.isAtBottom = false }
        var hold = ReadStateHold()
        hold.select(below.roomID, eventID: nil, selectedRoomID: nil)
        #expect(ReadStatePolicy.opening(below, hold: hold) != nil)
        hold.markUnread(below)
        hold.clearForExplicitRead(below)
        #expect(!hold.blocks(below) && ReadStatePolicy.opening(below, hold: hold) == nil)
    }

    // capability: conversation.read
    @Test("Opening a conversation reads it wherever it opens, but not before it is shown and sync is up")
    func openingWaitsToBeShown() {
        var hold = ReadStateHold()
        hold.select(Self.visible.roomID, eventID: nil, selectedRoomID: nil)
        let anywhere: [Change] = [
            { $0.isLiveTimeline = false }, { $0.isAtBottom = false }, { $0.isLatestEncrypted = true },
        ]
        for change in anywhere { #expect(ReadStatePolicy.opening(Self.changed(change), hold: hold) != nil) }
        let hidden: [Change] = [
            { $0.isCaughtUp = false }, { $0.isWindowActive = false }, { $0.hasModal = true }, { $0.isCovered = true },
            { $0.isMainTimeline = false }, { $0.latestVisibleEventID = nil }, Self.otherRoom,
        ]
        for change in hidden { #expect(ReadStatePolicy.opening(Self.changed(change), hold: hold) == nil) }
    }

    // capability: conversation.read
    @Test("A newest message on screen is read even while reading what the conversation opened with keeps failing")
    func seenWhileOpeningFails() {
        var hold = ReadStateHold()
        hold.select(Self.visible.roomID, eventID: nil, selectedRoomID: nil)
        #expect(ReadStatePolicy.automaticTarget(Self.visible, hold: hold) != nil)
    }

    // capability: conversation.mark-unread
    @Test("Following a quote within a conversation marked unread keeps it unread, and a click on it opens it anew")
    func jumpWithinKeepsHold() {
        let room = Self.visible.roomID
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        hold.select(room, eventID: "$quoted", selectedRoomID: room)
        #expect(hold.blocks(Self.visible))
        hold.select(room, eventID: nil, opensThread: true, selectedRoomID: room)
        #expect(hold.blocks(Self.visible) && hold.opening == nil)
        hold.select(room, eventID: nil, selectedRoomID: room)
        #expect(ReadStatePolicy.opening(Self.visible, hold: hold) != nil)
        hold.select(room, eventID: "$found", selectedRoomID: "!other:example.org")
        #expect(ReadStatePolicy.opening(Self.visible, hold: hold) == nil)
        hold.select(room, eventID: nil, opensThread: true, selectedRoomID: "!other:example.org")
        #expect(ReadStatePolicy.opening(Self.visible, hold: hold) != nil)
    }

    @Test("Hiding and showing the window keeps a room marked unread")
    func holdSurvivesHiding() {
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        hold.observe(Self.changed { $0.isWindowVisible = false })
        #expect(hold.blocks(Self.visible))
    }

    @Test("Only Mark read on the same room releases the hold")
    func explicitReadReleases() {
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        hold.clearForExplicitRead(Self.changed(Self.otherRoom))
        #expect(hold.blocks(Self.visible))
        hold.clearForExplicitRead(Self.visible)
        #expect(ReadStatePolicy.automaticTarget(Self.visible, hold: hold) != nil)
    }

    @Test(
        "Leaving the room or signing out ends the hold",
        arguments: visitEnds)
    func visitEndsHold(reason: String, change: Change) {
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        let next = Self.changed(change)
        hold.observe(next)
        #expect(!hold.blocks(Self.visible) && !hold.blocks(next))
    }

    @Test("Mark unread from an incomplete view does not release an existing hold")
    func invalidMarkKeepsHold() {
        var hold = ReadStateHold()
        hold.markUnread(Self.visible)
        hold.markUnread(Self.changed { $0.sessionGeneration = nil })
        #expect(hold.blocks(Self.visible))
    }

    @Test("Rolling back a failed Mark unread releases that hold without affecting a newer hold or visit")
    func rollbackMarkUnread() {
        var hold = ReadStateHold()
        let first = hold.markUnread(Self.visible)
        hold.rollbackMarkUnread(Self.changed(Self.otherRoom), token: first)
        #expect(hold.blocks(Self.visible))
        // Re-arming on the same timeline produces a newer token; rolling back the older token keeps the newer hold.
        let second = hold.markUnread(Self.visible)
        hold.rollbackMarkUnread(Self.visible, token: first)
        #expect(hold.blocks(Self.visible))
        hold.rollbackMarkUnread(Self.visible, token: second)
        #expect(!hold.blocks(Self.visible))
    }

    @Test("Mark unread outside the main timeline does not arm a stuck hold")
    func markUnreadOutsideMainTimelineDoesNotHold() {
        var hold = ReadStateHold()
        hold.markUnread(Self.changed { $0.isMainTimeline = false })
        #expect(!hold.blocks(Self.visible))
    }

    // capability: notifications.alert
    @Test("A reaction targeting a message checks both the open conversation and open thread panes")
    func seenReactionChecksConversationAndThread() {
        let messages = TimelinePositions(["$root", "$m1"])
        let replies = TimelinePositions(["$root", "$reply", "$later"])
        let mainReport = PaneReport(newestInView: "$m1", laidOut: "$m1")
        let threadReport = PaneReport(newestInView: "$reply", laidOut: "$later")
        let thread = ThreadReadContext(
            identity: ThreadReadIdentity(
                accountID: "@reader:example.org", sessionID: UUID(), roomID: "!room:example.org", timelineID: UUID(),
                rootID: "$root", threadSelectionID: UUID(), presentationID: UUID()),
            eventID: "$later", isPresented: true, isReady: true, isAtBottom: false, isWindowActive: true,
            isWindowVisible: true, isWindowUnoccluded: true)
        // Reaction to a visible thread reply is seen even though main timeline does not contain it.
        #expect(
            ReadStatePolicy.seenReaction(
                "$reply", roomID: "!room:example.org", conversation: Self.visible, thread: thread, messages: messages,
                replies: replies, conversationReport: mainReport, threadReport: threadReport) == true)
        // Reaction to a visible thread reply is also seen when the thread pane covers main in a narrow window.
        let coveredConversation = Self.changed { $0.isCovered = true }
        #expect(
            ReadStatePolicy.seenReaction(
                "$reply", roomID: "!room:example.org", conversation: coveredConversation, thread: thread,
                messages: messages, replies: replies, conversationReport: mainReport, threadReport: threadReport)
                == true)
        // Reaction to a reply scrolled below newestInView in the open thread is immediately unseen (false, not nil).
        #expect(
            ReadStatePolicy.seenReaction(
                "$later", roomID: "!room:example.org", conversation: Self.visible, thread: thread, messages: messages,
                replies: replies, conversationReport: mainReport, threadReport: threadReport) == false)
        // Reaction to a main-timeline message is seen when visible in main.
        #expect(
            ReadStatePolicy.seenReaction(
                "$m1", roomID: "!room:example.org", conversation: Self.visible, thread: thread, messages: messages,
                replies: replies, conversationReport: mainReport, threadReport: threadReport) == true)
        // Reaction in another room is not seen.
        #expect(
            ReadStatePolicy.seenReaction(
                "$reply", roomID: "!other:example.org", conversation: Self.visible, thread: thread, messages: messages,
                replies: replies, conversationReport: mainReport, threadReport: threadReport) == false)
    }

    @Test(
        "A room shows as unread for notification counts, message counts or an explicit flag",
        arguments: [
            (ChatRoom(id: "!room", name: "Room", unread: 3), true),
            (ChatRoom(id: "!room", name: "Room", unreadMessages: 4), true),
            (ChatRoom(id: "!room", name: "Room", isMarkedUnread: true), true),
            (ChatRoom(id: "!room", name: "Room"), false),
        ])
    func roomUnread(room: ChatRoom, unread: Bool) {
        #expect(room.hasUnread == unread)
    }
}
