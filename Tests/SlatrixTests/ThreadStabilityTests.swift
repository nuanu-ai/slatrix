import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

/// Thread loading, pagination, and anchor stability against SDK fakes.
@MainActor
struct ThreadStabilityTests {
    @Test("A thread whose older pages show nothing stops loading them on its own, until an older reply lands or Retry")
    func blankPagesStopAutoPagination() async throws {
        let root = FakeTimelineItem(textEvent("$root", body: "Root"), uniqueID: "root")
        let room = FakeOpenRoom("!thread-blank:example.org", cached: [root])
        room.threadItems = [FakeTimelineItem(textEvent("$r1", body: "Reply 1"), uniqueID: "r1")]
        room.threadStartReached = false
        let service = MatrixService.scratch()
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        await service.selectRoom(room.id())
        try await service.loadThread(try #require(service.messages.first), openedWith: 1)
        // Wait for the initial opening page to finish.
        #expect(await eventually { !service.isLoadingThreadPage && service.threadPagesLanded >= 1 })

        var extraPages = 0
        while service.loadsMoreThreadHistory && extraPages < 12 {
            _ = try await service.loadMoreThread(rootID: "$root")
            extraPages += 1
        }
        #expect(!service.loadsMoreThreadHistory, "Blank thread pages must trip a circuit breaker")
        #expect(service.hasMoreThreadHistory)
        #expect(extraPages <= 5)

        // Retrying explicitly resets the blank-page counter so the reader can load further history.
        let timeline = try #require(room.timelines.all.last)
        let pagesBeforeRetry = timeline.paginations.all.count
        service.retryThreadPage()
        #expect(await eventually { timeline.paginations.all.count > pagesBeforeRetry && !service.isLoadingThreadPage })
        // Reaching the blank-page limit again trips it, and an older reply landing resets it too.
        while service.loadsMoreThreadHistory {
            _ = try await service.loadMoreThread(rootID: "$root")
        }
        #expect(!service.loadsMoreThreadHistory)
        timeline.emit([.pushFront(value: FakeTimelineItem(textEvent("$r0", body: "Older reply"), uniqueID: "r0"))])
        #expect(await eventually { service.loadsMoreThreadHistory })
    }

    @Test("Opening a tall thread with only a partial local reply cache waits for page 1 instead of revealing early")
    func partialCacheWaitsForFirstPage() async throws {
        let root = FakeTimelineItem(textEvent("$root", body: "Root"), uniqueID: "root")
        let room = FakeOpenRoom("!thread-partial:example.org", cached: [root])
        // Local SDK cache holds 2 recent replies, while the thread is known to have 40.
        room.threadItems = [
            FakeTimelineItem(textEvent("$r39", body: "Reply 39"), uniqueID: "r39"),
            FakeTimelineItem(textEvent("$r40", body: "Reply 40"), uniqueID: "r40"),
        ]
        room.threadPages = [
            (1...38).map { FakeTimelineItem(textEvent("$r\($0)", body: "Reply \($0)"), uniqueID: "r\($0)") }
        ]
        room.threadStartReached = true
        let service = MatrixService.scratch()
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        await service.selectRoom(room.id())

        room.pageGate.arm()
        defer { room.pageGate.release() }
        try await service.loadThread(try #require(service.messages.first), openedWith: 40)
        #expect(await eventually { room.pageGate.isWaiting })
        #expect(service.isOpeningThread, "Partial cache (2 of 40 replies) must wait for page 1 before opening")

        room.pageGate.release()
        #expect(await eventually { !service.isOpeningThread && service.threadMessages.count == 41 })
    }

    @Test("A stale remembered thread anchor that cannot be found is cleared instead of re-scanning on every reopen")
    func staleRememberedThreadAnchorIsCleared() async throws {
        let root = FakeTimelineItem(textEvent("$root", body: "Root"), uniqueID: "root")
        let room = FakeOpenRoom("!thread-stale:example.org", cached: [root])
        room.threadItems = []
        room.threadPages = [[FakeTimelineItem(textEvent("$r1", body: "Reply 1"), uniqueID: "r1")]]
        room.threadStartReached = true
        let service = MatrixService.scratch()
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        await service.selectRoom(room.id())

        let key = TimelineMemory.Key(
            sessionID: service.notificationSessionID, roomID: room.id(), threadRootID: "$root")
        TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: "$deleted-anchor", offset: 0)
        defer { TimelineMemory.positions[key] = nil }

        try await service.loadThread(try #require(service.messages.first), openedWith: 1)
        service.reachThreadAnchor("$deleted-anchor", inThread: "$root", maxPages: 2)
        #expect(await eventually { service.threadAnchorSearchDoneSelection == service.threadSelection })
        #expect(
            TimelineMemory.positions[key] == nil,
            "Unreachable remembered thread anchor must be cleared once search finishes")
    }

    @Test("A transient page failure while searching for a remembered thread anchor preserves the saved position")
    func transientPageErrorPreservesRememberedThreadAnchor() async throws {
        let root = FakeTimelineItem(textEvent("$root", body: "Root"), uniqueID: "root")
        let room = FakeOpenRoom("!thread-transient:example.org", cached: [root])
        room.threadItems = [FakeTimelineItem(textEvent("$r20", body: "Reply 20"), uniqueID: "r20")]
        room.threadPages = [[FakeTimelineItem(textEvent("$r19", body: "Reply 19"), uniqueID: "r19")]]
        room.threadPageAnswers = [false]
        room.threadStartReached = false
        let service = MatrixService.scratch()
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        await service.selectRoom(room.id())

        let key = TimelineMemory.Key(
            sessionID: service.notificationSessionID, roomID: room.id(), threadRootID: "$root")
        TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: "$r5", offset: 12)
        defer { TimelineMemory.positions[key] = nil }

        try await service.loadThread(try #require(service.messages.first), openedWith: 20)
        #expect(await eventually { !service.isLoadingThreadPage && service.threadMessages.count == 3 })
        let timeline = try #require(room.timelines.all.last)
        timeline.pageFailure = URLError(.timedOut)
        service.reachThreadAnchor("$r5", inThread: "$root", maxPages: 2)
        #expect(await eventually { service.threadPageError != nil && !service.isLoadingThreadPage })
        #expect(
            TimelineMemory.positions[key]?.eventID == "$r5",
            "Transient network failure must not erase a valid remembered thread anchor")
    }

    @Test("Staging a thread opening before mounting reuses the same threadSelection in loadThread without remounting")
    func stagedThreadOpeningReusesSelection() async throws {
        let root = FakeTimelineItem(textEvent("$root", body: "Root"), uniqueID: "root")
        let room = FakeOpenRoom("!thread-stage:example.org", cached: [root])
        room.threadItems = [FakeTimelineItem(textEvent("$r1", body: "Reply 1"), uniqueID: "r1")]
        room.threadStartReached = true
        let service = MatrixService.scratch()
        service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@me:example.org", name: "Me"))
        await service.selectRoom(room.id())
        let rootMessage = try #require(service.messages.first)

        service.beginThreadOpening(rootMessage, openedWith: 1)
        let stagedSelection = service.threadSelection
        #expect(service.threadOpening?.rootID == "$root")

        try await service.loadThread(rootMessage, openedWith: 1)
        #expect(service.threadSelection == stagedSelection)
        #expect(await eventually { service.threadMessages.count == 2 })
    }
}
