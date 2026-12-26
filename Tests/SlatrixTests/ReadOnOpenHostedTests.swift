import AppKit
import MatrixRustSDK
import Testing

@testable import Slatrix

/// Reading a conversation by opening it, in the whole window, offscreen, against SDK fakes; needs an awake display. The
/// window says it is key, so it can read.
@MainActor
@Suite(
    .serialized, .tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct ReadOnOpenHostedTests {
    typealias Harness = NotificationGateHostedTests.Harness

    private static func messages(_ range: Range<Int>) -> [TimelineItem] {
        range.map { FakeTimelineItem(textEvent("$m\($0)", body: "Message \($0)")) }
    }

    private func open(_ cached: [TimelineItem], readTo fullyRead: String, focused: [TimelineItem]? = nil) throws
        -> Harness
    {
        let harness = try Harness(cached)
        harness.room.focusedItems = focused
        harness.matrix.rooms = [
            ChatRoom(id: harness.room.id(), name: "gate", unreadMessages: 80, fullyReadEventID: fullyRead)
        ]
        return harness
    }

    /// Twice as long as a new message on screen takes to be read.
    private func longEnoughToRead() async {
        let end = ContinuousClock.now + .milliseconds(700)
        _ = await eventually { ContinuousClock.now >= end }
    }

    private func receipts(_ harness: Harness) -> [String] { harness.room.timelines.all.flatMap(\.receipts.all) }

    // capability: conversation.read
    @Test("Opening a channel with more unread than fits reads it, and what comes in below the screen stays unread")
    func longUnread() async throws {
        let harness = try open(Self.messages(0..<100), readTo: "$m19")
        defer { harness.close() }
        #expect(await harness.open(showing: "$m20"))
        #expect(await eventually { receipts(harness) == ["read:$m99", "fully:$m99"] })
        #expect(!harness.shows("$m99") && harness.shows("$m20"))
        try harness.arrive("$new")
        #expect(await eventually { harness.matrix.messages.last?.eventID == "$new" })
        harness.matrix.rooms = [
            ChatRoom(id: harness.room.id(), name: "gate", unreadMessages: 81, fullyReadEventID: "$m99")
        ]
        await longEnoughToRead()
        #expect(receipts(harness).count == 2 && !harness.shows("$new"))
        harness.scroll(by: 100_000)
        #expect(await eventually { receipts(harness).suffix(2) == ["read:$new", "fully:$new"] })
    }

    // capability: conversation.read
    @Test("Opening a channel at a place its recent messages don't reach reads it to its newest message")
    func farBack() async throws {
        let harness = try open(
            Self.messages(60..<100), readTo: "$old",
            focused: [FakeTimelineItem(textEvent("$old", body: "Old"))] + Self.messages(0..<30))
        defer { harness.close() }
        harness.room.forwardGate.arm()
        #expect(await harness.open(showing: "$m0"))
        #expect(await eventually { receipts(harness) == ["read:$m99", "fully:$m99"] })
        #expect(harness.matrix.focusedEventID == "$old" && harness.shows("$m0"))
        harness.room.forwardGate.release()
    }

    // capability: conversation.read
    @Test("A click on the channel that is open and read reads nothing that comes below the screen after it")
    func clickedAgain() async throws {
        let harness = try open(Self.messages(0..<100), readTo: "$m99")
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        #expect(await harness.open(showing: "$m99"))
        #expect(await eventually { receipts(harness) == ["read:$m99", "fully:$m99"] })
        // A click before the receipts are answered would send them again.
        await longEnoughToRead()
        harness.matrix.rooms = [ChatRoom(id: harness.room.id(), name: "gate", fullyReadEventID: "$m99")]
        #expect(
            await eventually {
                accessible("gate", in: harness.hosting).contains { $0.accessibilityPerformPress?() == true }
            })
        await longEnoughToRead()
        #expect(receipts(harness).count == 2)
        harness.scroll(by: -3_000)
        #expect(await eventually { !harness.shows("$m99") })
        try harness.arrive("$new")
        #expect(await eventually { harness.matrix.messages.last?.eventID == "$new" })
        await longEnoughToRead()
        #expect(!receipts(harness).contains("read:$new") && !harness.shows("$new"))
    }

    // capability: conversation.read
    @Test("Going to an older message from a notification leaves the channel unread")
    func jump() async throws {
        let harness = try open(Self.messages(0..<100), readTo: "$m90")
        defer { harness.close() }
        #expect(await eventually { harness.matrix.notificationHandler != nil })
        PlatformIntegration.shared.open(
            try #require(
                MatrixNotificationTarget(accountID: "@me:example.org", roomID: harness.room.id(), eventID: "$m10")))
        #expect(await eventually { harness.shows("$m10") })
        await longEnoughToRead()
        #expect(receipts(harness).isEmpty)
    }

    // capability: conversation.mark-unread
    @Test("A thread opened far back in a channel marked unread leaves it unread, though the channel loads again")
    func threadKeepsUnread() async throws {
        let harness = try open(
            Self.messages(60..<100), readTo: "$old",
            focused: [FakeTimelineItem(textEvent("$old", body: "Old"))] + Self.messages(0..<30))
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        harness.room.forwardGate.arm()
        defer { harness.room.forwardGate.release() }
        #expect(await harness.open(showing: "$m0"))
        #expect(await eventually { receipts(harness) == ["read:$m99", "fully:$m99"] })
        await longEnoughToRead()
        harness.matrix.rooms = [ChatRoom(id: harness.room.id(), name: "gate", fullyReadEventID: "$m99")]
        #expect(await eventually { chooseInSidebar("Mark as unread", for: "gate", in: harness) })
        #expect(await eventually { harness.room.unreadFlags.all.last == true })
        try choose("thread", for: "$m0", in: harness)
        #expect(await eventually { harness.matrix.focusedEventID == nil && harness.shows("$m99") })
        await longEnoughToRead()
        #expect(receipts(harness).count == 2 && harness.room.unreadFlags.all.last == true)
    }

    /// Chooses a command from a channel's menu in the sidebar. False while the menu lacks it.
    private func chooseInSidebar(_ command: String, for name: String, in harness: Harness) -> Bool {
        guard let frame = accessible(name, in: harness.hosting).first?.accessibilityFrame?() else { return false }
        let place = harness.window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        guard
            let click = NSEvent.mouseEvent(
                with: .rightMouseDown, location: place, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
            let menu = harness.hosting.menu(for: click)
        else { return false }
        menu.update()
        guard let index = menu.items.firstIndex(where: { $0.title == command }) else { return false }
        menu.performActionForItem(at: index)
        return true
    }

    /// Chooses a command from a message's menu.
    private func choose(_ command: String, for eventID: String, in harness: Harness) throws {
        let cell = try #require(
            ConversationSwitchHostedTests.Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == eventID
            })
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let item = try #require(cell.menu(for: event)?.items.first { $0.identifier?.rawValue == command })
        _ = item.target?.perform(item.action, with: item)
    }

    // capability: conversation.read
    @Test("A jump from another screen into a channel left before it was read leaves it unread")
    func jumpAfterLeaving() async throws {
        let harness = try open(Self.messages(0..<100), readTo: "$m19")
        defer { harness.close() }
        harness.matrix.status = .syncing
        #expect(await harness.open(showing: "$m20"))
        NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": "later"])
        #expect(await eventually { !harness.shows("$m20") })
        PlatformIntegration.shared.open(
            try #require(
                MatrixNotificationTarget(accountID: "@me:example.org", roomID: harness.room.id(), eventID: "$m10")))
        #expect(await eventually { harness.shows("$m10") })
        harness.matrix.status = .ready
        await longEnoughToRead()
        #expect(receipts(harness).isEmpty)
    }

    // capability: conversation.unread-line
    @Test("Back from Later in a channel that was read, nothing is new: no New line, and no sheets under it")
    func backToRead() async throws {
        let harness = try open(Self.messages(0..<100), readTo: "$m19")
        defer { harness.close() }
        func hasNewLine() -> Bool {
            harness.hosting.layoutSubtreeIfNeeded()
            return ConversationSwitchHostedTests.Harness.views(in: harness.hosting).contains {
                guard let cell = $0 as? TimelineCell, cell.window != nil else { return false }
                return cell.entry?.id == "unread"
            }
        }
        #expect(await harness.open(showing: "$m20"))
        #expect(await eventually { receipts(harness) == ["read:$m99", "fully:$m99"] })
        #expect(hasNewLine())
        harness.matrix.rooms = [ChatRoom(id: harness.room.id(), name: "gate", fullyReadEventID: "$m99")]
        func press(_ action: String) {
            NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": action])
        }
        press("later")
        #expect(await eventually { !harness.shows("$m20") })
        press("workspace-1")
        #expect(await eventually { harness.shows("$m20") || harness.shows("$m99") })
        #expect(!hasNewLine())
    }

    // capability: conversation.read
    @Test("Opening a channel whose newest message can't be decrypted reads it; a new one on screen leaves it unread")
    func undecryptableNewest() async throws {
        let harness = try open(Self.messages(0..<5) + [Self.undecryptable("$locked")], readTo: "$m3")
        defer { harness.close() }
        #expect(await harness.open(showing: "$locked"))
        #expect(await eventually { receipts(harness) == ["read:$locked", "fully:$locked"] })
        let timeline = try #require(harness.room.timelines.all.first)
        timeline.emit([.pushBack(value: Self.undecryptable("$later"))])
        #expect(await eventually { harness.shows("$later") })
        await longEnoughToRead()
        #expect(receipts(harness).count == 2)
    }

    private static func undecryptable(_ id: String) -> TimelineItem {
        FakeTimelineItem(
            EventTimelineItem(
                isRemote: true, eventOrTransactionId: .eventId(eventId: id), sender: "@alice:example.org",
                senderProfile: .unavailable, forwarder: nil, forwarderProfile: nil, isOwn: false, isEditable: false,
                content: .msgLike(
                    content: MsgLikeContent(
                        kind: .unableToDecrypt(msg: .megolmV1AesSha2(sessionId: "s", cause: .unknown)),
                        inReplyTo: nil, threadRoot: nil, threadSummary: nil)),
                reactions: [], eventTypeRaw: "m.room.encrypted", timestamp: 1_000, localSendState: nil,
                editSendState: nil, redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil,
                canBeRepliedTo: true, lazyProvider: LazyTimelineItemProvider(noHandle: .init())))
    }
}
