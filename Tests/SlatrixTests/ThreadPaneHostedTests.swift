import AppKit
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

/// A thread pane in the whole window, offscreen, against SDK fakes whose pages the test holds back; needs an awake
/// display.
@MainActor
@Suite(
    .serialized, .tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct ThreadPaneHostedTests {
    typealias Harness = ConversationSwitchHostedTests.Harness

    /// The thread of the first conversation's newest message, opened through its menu with `replies`, its first page
    /// failing.
    private func openFailingThread(_ harness: Harness, replies: [TimelineItem] = []) async throws -> FakeLiveTimeline {
        try #require(await harness.settled(on: 0))
        harness.rooms[0].threadItems = replies
        let message = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }
                .last { $0.window != nil && !$0.isEditable && !$0.string.isEmpty })
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let item = try #require(message.menu(for: event)?.items.first { $0.identifier?.rawValue == "thread" })
        _ = item.target?.perform(item.action, with: item)
        let room = harness.rooms[0]
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        let thread = try #require(harness.rooms[0].timelines.all.last)
        thread.pageFailure = URLError(.notConnectedToInternet)
        return thread
    }

    /// The tops of the thread pane's message rows on screen, by event ID; beside the conversation, the pane's timeline is
    /// the rightmost.
    private func threadRows(_ harness: Harness) -> [String: CGFloat] {
        harness.hosting.layoutSubtreeIfNeeded()
        let views = Harness.views(in: harness.hosting).filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
        let pane = views.compactMap { $0 as? TimelineScrollView }.max {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        var rows: [String: CGFloat] = [:]
        for case let cell as TimelineCell in views where pane != nil && cell.enclosingScrollView === pane {
            if case .message(let entry) = cell.entry?.kind {
                rows[entry.message.eventID] = cell.convert(cell.bounds, to: nil).minY
            }
        }
        return rows
    }

    // capability: message.open-native-matrix-link
    @Test("A Matrix link received before the window opens jumps to the exact reply in its thread")
    func externalLinkOpensThreadReply() async throws {
        let link = try #require(URL(string: "matrix:roomid/switch2:example.org/e/external-reply"))
        let delegate: NSApplicationDelegate = SlatrixAppDelegate()
        defer { _ = PlatformIntegration.shared.takeMatrixLink() }
        delegate.application?(NSApplication.shared, open: [link])
        let harness = try Harness()
        defer { harness.close() }
        let workspace = Workspace(id: "!links:example.org", name: "Links")
        harness.matrix.workspaces = [workspace]
        for index in harness.matrix.rooms.indices { harness.matrix.rooms[index].spaceIDs = [workspace.id] }
        let room = harness.rooms[2]
        let root = "$s2-39"
        room.threadRoots["$external-reply"] = root
        room.threadItems = [FakeTimelineItem(textEvent("$external-reply", body: "Linked reply"))]
        room.threadStartReached = true
        room.pageGate.release()
        #expect(
            await eventually {
                harness.matrix.threadOpening?.rootID == root
                    && threadRows(harness)["$external-reply"] != nil
            },
            "Room \(harness.matrix.selectedRoomID ?? "none"), thread \(harness.matrix.threadOpening?.rootID ?? "none"), error \(harness.matrix.errorMessage ?? "none")"
        )
    }

    @Test("A thread's failed page shows beside the conversation without moving the thread's rows")
    func failureMovesNothing() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        _ = try await openFailingThread(harness)
        let root = try #require(harness.matrix.threadOpening?.rootID)
        try #require(await eventually { threadRows(harness)[root] != nil })
        let before = try #require(threadRows(harness)[root])
        harness.rooms[0].pageGate.release()
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        #expect(threadRows(harness)[root] == before)
    }

    @Test("Retry on a thread's failed page goes on loading its replies past a page that shows none")
    func retryKeepsLoading() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        // Narrow enough that the thread takes the conversation's place.
        harness.window.setContentSize(NSSize(width: 700, height: 900))
        let thread = try await openFailingThread(harness)
        harness.rooms[0].pageGate.release()
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        thread.olderPages = [[], [FakeTimelineItem(textEvent("$t0", body: "The oldest reply"), uniqueID: "thread-t0")]]
        #expect(accessible("Retry", in: harness.hosting).contains { $0.accessibilityPerformPress?() == true })
        #expect(await eventually { harness.sample().rows["$t0"] != nil })
    }

    @Test("Retry on a thread's failed page brings the page from screens away, leaving the replies where they were")
    func retryAsksFromAfar() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let replies = (0..<150).map {
            FakeTimelineItem(textEvent("$r\($0)", body: "Reply \($0)"), uniqueID: "thread-r\($0)")
        }
        let thread = try await openFailingThread(harness, replies: replies)
        harness.rooms[0].pageGate.release()
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        // The thread opens at its newest reply, screens under its loading row.
        try #require(await eventually { threadRows(harness)["$r149"] != nil })
        let before = threadRows(harness)["$r149"]
        thread.olderPages = [[FakeTimelineItem(textEvent("$t0", body: "The oldest reply"), uniqueID: "thread-t0")]]
        #expect(accessible("Retry", in: harness.hosting).contains { $0.accessibilityPerformPress?() == true })
        #expect(await eventually { harness.matrix.threadMessages.contains { $0.eventID == "$t0" } })
        #expect(threadRows(harness)["$r149"] == before)
    }

    @Test("Opening a thread whose root is in the conversation never flashes an Opening thread banner")
    func cachedRootNeverFlashesOpeningBanner() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        try #require(await harness.settled(on: 0))
        harness.rooms[0].threadItems = [
            FakeTimelineItem(textEvent("$r1", body: "Reply 1"), uniqueID: "thread-r1")
        ]
        harness.rooms[0].threadStartReached = true
        var sawOpeningBanner = false
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                if !accessible("Opening thread…", in: harness.hosting).isEmpty { sawOpeningBanner = true }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }

        let message = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }
                .last { $0.window != nil && !$0.isEditable && !$0.string.isEmpty })
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let item = try #require(message.menu(for: event)?.items.first { $0.identifier?.rawValue == "thread" })
        _ = item.target?.perform(item.action, with: item)
        harness.hosting.layoutSubtreeIfNeeded()
        if !accessible("Opening thread…", in: harness.hosting).isEmpty { sawOpeningBanner = true }
        #expect(await eventually { threadRows(harness)["$r1"] != nil })
        #expect(!sawOpeningBanner)
    }

    private func openThreadMenu(for eventID: String, in harness: Harness) throws {
        try choose("thread", for: eventID, in: harness)
    }

    /// Chooses a command from a message's menu.
    private func choose(_ command: String, for eventID: String, in harness: Harness) throws {
        let cell = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first { cell in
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

    @Test("A cold tall thread with known replies waits for its first page instead of flashing the root and teleporting")
    func coldTallThreadDoesNotFlashRootThenTeleport() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        let replies = (0..<60).map {
            FakeTimelineItem(textEvent("$tall-\($0)", body: "Tall reply \($0)"), uniqueID: "tall-\($0)")
        }
        room.threadItems = []
        room.threadPages = [replies]
        room.threadStartReached = true
        // Give the root message a known reply count, as a message with a replies bar has.
        if let index = harness.matrix.messages.firstIndex(where: { $0.eventID == rootID }) {
            harness.matrix.messages[index].replyCount = 60
        }
        try openThreadMenu(for: rootID, in: harness)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        await harness.idle()
        #expect(threadRows(harness)[rootID] == nil)
        room.pageGate.release()
        #expect(await eventually { threadRows(harness)["$tall-59"] != nil })
        #expect(threadRows(harness)[rootID] == nil)
    }

    @Test("Reopening a tall thread cold restores the remembered reply instead of locking on the root alone")
    func coldThreadRestoresRememberedPosition() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        let replies = (0..<60).map {
            FakeTimelineItem(textEvent("$mem-\($0)", body: "Memory reply \($0)"), uniqueID: "mem-\($0)")
        }
        room.threadItems = []
        room.threadPages = [replies]
        room.threadStartReached = true

        // Seed a remembered reading position mid-thread, as leaving the thread would save.
        let key = TimelineMemory.Key(
            sessionID: harness.matrix.notificationSessionID, roomID: room.id(), threadRootID: rootID)
        TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: "$mem-20", offset: 0)
        defer { TimelineMemory.positions[key] = nil }

        try openThreadMenu(for: rootID, in: harness)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        // Let the window draw while the first page is still in flight.
        await harness.idle()
        room.pageGate.release()
        try #require(await eventually { harness.matrix.threadMessages.contains { $0.eventID == "$mem-20" } })
        #expect(await eventually { threadRows(harness)["$mem-20"] != nil })
        #expect(threadRows(harness)["$mem-59"] == nil)
    }

    @Test("A failed thread timeline build shows the cached root instead of staying blank forever")
    func failedThreadBuildShowsCachedRoot() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        if let index = harness.matrix.messages.firstIndex(where: { $0.eventID == rootID }) {
            harness.matrix.messages[index].replyCount = 12
        }
        room.threadError = URLError(.notConnectedToInternet)
        try openThreadMenu(for: rootID, in: harness)
        // Wait for the thread pane itself to mount beside the conversation and finish its failed build.
        try #require(
            await eventually {
                harness.hosting.layoutSubtreeIfNeeded()
                let panes = Harness.views(in: harness.hosting)
                    .filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
                    .compactMap { $0 as? TimelineScrollView }
                return panes.count == 2 && harness.matrix.threadOpening?.rootID == rootID
            })
        await harness.idle()
        #expect(!harness.matrix.isBuildingThreadTimeline)
        #expect(await eventually { threadRows(harness)[rootID] != nil })
        // Without a built thread timeline, actions on the cached root must stay disabled rather than no-oping on click.
        let threadPane = try #require(
            Harness.views(in: harness.hosting)
                .filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
                .compactMap { $0 as? TimelineScrollView }
                .max { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
        let rootCell = try #require(
            Harness.views(in: threadPane).compactMap { $0 as? TimelineCell }.first { cell in
                if case .message(let entry) = cell.entry?.kind { return entry.message.eventID == rootID }
                return false
            })
        #expect(rootCell.row?.context.canAct == false)
    }

    @Test("Retrying a failed first thread page keeps the already-visible root on screen")
    func retryingFailedFirstPageKeepsRootVisible() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        if let index = harness.matrix.messages.firstIndex(where: { $0.eventID == rootID }) {
            harness.matrix.messages[index].replyCount = 12
        }
        room.threadItems = []
        try openThreadMenu(for: rootID, in: harness)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        let thread = try #require(room.timelines.all.last)
        thread.pageFailure = URLError(.notConnectedToInternet)
        room.pageGate.release()
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        try #require(await eventually { threadRows(harness)[rootID] != nil })

        // Hold the retry page in flight: clearing threadPageError must not hide the visible root again.
        room.pageGate.arm()
        defer { room.pageGate.release() }
        #expect(accessible("Retry", in: harness.hosting).contains { $0.accessibilityPerformPress?() == true })
        try #require(await eventually { room.pageGate.isWaiting })
        await harness.idle()
        #expect(threadRows(harness)[rootID] != nil)
    }

    // capability: conversation.new-below
    @Test("Replies a thread gets only on Retry aren't new, though the reader is still at a root taller than the pane")
    func retriedRepliesAreNotNew() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let root = FakeTimelineItem(
            textEvent("$tall", body: (0..<120).map { "Line \($0)" }.joined(separator: "\n"), sender: "@bob:example.org")
        )
        try #require(room.timelines.all.first).emit([.append(values: [root])])
        try #require(await eventually { harness.matrix.messages.last?.eventID == "$tall" })
        harness.matrix.messages[harness.matrix.messages.count - 1].replyCount = 2
        room.threadItems = []
        await harness.idle()
        try openThreadMenu(for: "$tall", in: harness)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        let thread = try #require(room.timelines.all.last)
        thread.pageFailure = URLError(.notConnectedToInternet)
        room.pageGate.release()
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        harness.matrix.readsThread = true
        await harness.idle()
        thread.olderPages = [
            (0..<2).map { FakeTimelineItem(textEvent("$t-\($0)", body: "Reply \($0)", sender: "@bob:example.org")) }
        ]
        #expect(accessible("Retry", in: harness.hosting).contains { $0.accessibilityPerformPress?() == true })
        try #require(await eventually { harness.matrix.threadMessages.count == 3 })
        await harness.idle()
        #expect(accessible("new message", in: harness.hosting).isEmpty)
        #expect(threadRows(harness)["$tall"] != nil)
    }

    @Test("Reopening a tall thread cold paginates to page 2 to restore a remembered reply beyond page 1")
    func coldThreadRestoresPageTwoRememberedPosition() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        let page1 = (30..<60).map {
            FakeTimelineItem(textEvent("$p2-\($0)", body: "Page reply \($0)"), uniqueID: "p2-\($0)")
        }
        let page2 = (0..<30).map {
            FakeTimelineItem(textEvent("$p2-\($0)", body: "Page reply \($0)"), uniqueID: "p2-\($0)")
        }
        room.threadItems = []
        room.threadPages = [page1, page2]
        room.threadPageAnswers = [false, true]
        room.threadStartReached = true

        let key = TimelineMemory.Key(
            sessionID: harness.matrix.notificationSessionID, roomID: room.id(), threadRootID: rootID)
        TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: "$p2-10", offset: 0)
        defer { TimelineMemory.positions[key] = nil }

        try openThreadMenu(for: rootID, in: harness)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        room.pageGate.release()
        try #require(await eventually { harness.matrix.threadMessages.contains { $0.eventID == "$p2-10" } })
        #expect(await eventually { threadRows(harness)["$p2-10"] != nil })
        #expect(threadRows(harness)["$p2-59"] == nil)
    }

    @Test("Reopening a remembered thread whose prepared first page failed keeps the root visible without auto-retrying")
    func reopeningRememberedThreadWithFailedPreparedPageKeepsRootVisible() async throws {
        let harness = try Harness()
        defer { harness.close() }
        VoiceOver.listen()
        defer { VoiceOver.done() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let rootID = "$s0-39"
        let root = try #require(harness.matrix.messages.first { $0.eventID == rootID })
        room.threadItems = []

        // Seed a remembered reply and pre-warm the thread with a failing first page.
        let key = TimelineMemory.Key(
            sessionID: harness.matrix.notificationSessionID, roomID: room.id(), threadRootID: rootID)
        TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: "$mem-10", offset: 0)
        defer { TimelineMemory.positions[key] = nil }

        room.pageGate.arm()
        harness.matrix.prepareThread(root)
        try #require(await eventually { room.timelines.all.count == 2 && room.pageGate.isWaiting })
        let prepared = try #require(room.timelines.all.last)
        prepared.pageFailure = URLError(.notConnectedToInternet)
        room.pageGate.release()
        try #require(await eventually { !room.pageGate.isWaiting })
        await drainMainActor()
        #expect(prepared.paginations.all.count == 1)

        try openThreadMenu(for: rootID, in: harness)
        try #require(await eventually { !accessible("Retry", in: harness.hosting).isEmpty })
        await harness.idle()
        #expect(prepared.paginations.all.count == 1)
        #expect(threadRows(harness)[rootID] != nil)
    }

    // capability: conversation.new-below
    @Test("A thread's count of new replies outlives a profile opened over it, and goes when the thread closes")
    func countOutlivesProfile() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        let room = harness.rooms[0]
        let replies = (0..<62).map {
            FakeTimelineItem(
                textEvent("$t-\($0)", body: "Reply \($0)", sender: "@bob:example.org"), uniqueID: "t-\($0)")
        }
        room.threadItems = Array(replies.prefix(60))
        room.threadStartReached = true
        room.pageGate.release()
        try openThreadMenu(for: "$s0-39", in: harness)
        try #require(await eventually { threadRows(harness)["$t-59"] != nil })
        // As in the active window.
        harness.matrix.readsThread = true
        await harness.idle()
        let pane = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineScrollView }
                .max { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
        pane.contentView.setBoundsOrigin(NSPoint(x: 0, y: pane.contentView.bounds.minY - 300))
        pane.reflectScrolledClipView(pane.contentView)
        room.threadItems = replies
        try #require(room.timelines.all.last).emit([.append(values: Array(replies.suffix(2)))])
        func counts() -> Bool { !accessible("2 new messages", in: harness.hosting).isEmpty }
        func press(_ label: String) throws {
            let button = try #require(
                accessible(label, in: harness.hosting).first { $0.accessibilityRole?() == .button })
            try #require(button.accessibilityPerformPress?() == true)
        }
        try #require(await eventually { counts() })
        try choose("profile", for: try #require(threadRows(harness).keys.first { $0.hasPrefix("$t-") }), in: harness)
        try #require(await eventually { !accessible("Close profile", in: harness.hosting).isEmpty })
        #expect(await eventually { !counts() })
        try press("Close profile")
        #expect(await eventually { !threadRows(harness).isEmpty && counts() })
        // Opened again, what it opens with counts as seen.
        try press("Close thread")
        try #require(await eventually { harness.matrix.threadOpening == nil })
        try openThreadMenu(for: "$s0-39", in: harness)
        try #require(await eventually { threadRows(harness).keys.contains { $0.hasPrefix("$t-") } })
        await harness.idle()
        #expect(!counts())
    }
}
