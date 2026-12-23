import Foundation
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

/// Budgets for main-thread work at the scale of a busy account. The CI runner takes about 3.5 times as long as an M4 Pro
/// debug run, so a budget is set near seven times the local time: a required check must not flip on noise, and the
/// owner's performance log tracks finer drift. The room-list and rich-text budgets predate this and sit near three
/// times. The timeline table's budgets are in `TimelineHostedTests`.
@MainActor
@Suite(.serialized, .tags(.budget), .enabled(if: budgetsEnabled))
struct PerformanceBudgetTests {
    @Test("Saving a message into a 1,000-message Later holds the main thread within budget")
    func laterSaveBudget() async {
        let saved = (1...1_000).map {
            SavedMessageReference(
                roomID: "!design:example.org", eventID: "$saved\($0)", savedAt: Date(timeIntervalSince1970: Double($0)))
        }
        let time = await fastest(of: 5) {
            let later = SavedMessagesService()
            later.merge(SavedMessages(saved: saved), accountID: "@owner:example.org")
            let start = threadCPUTime()
            later.set(roomID: "!general:example.org", eventID: "$new", saved: true)
            return threadCPUTime() - start
        }
        #expect(time < .milliseconds(50), "\(time)")
    }

    @Test("A room-list pass over 300 rooms in 20 workspaces publishes the sidebar within budget")
    func roomListBudget() async {
        var rooms: [ChatRoom] = []
        let time = await fastest(of: 5) {
            let refresher = RoomListRefresher()
            refresher.attach(busyAccount())
            let start = ContinuousClock.now
            await withCheckedContinuation { published in
                refresher.onChange = { published.resume() }
                refresher.request()
            }
            rooms = refresher.rooms
            return .now - start
        }
        #expect(rooms.count == 280 && rooms.allSatisfy { $0.spaceIDs.count == 1 })
        #expect(time < .milliseconds(35), "\(time)")
    }

    @Test("A room-list pass over 300 rooms holds the main thread within budget")
    func roomListMainThreadBudget() async {
        let time = await fastest(of: 5) {
            let refresher = RoomListRefresher()
            refresher.attach(busyAccount())
            let start = threadCPUTime()
            await withCheckedContinuation { published in
                refresher.onChange = { published.resume() }
                refresher.request()
            }
            return threadCPUTime() - start
        }
        #expect(time < .milliseconds(1), "\(time)")
    }

    @Test("A row with the largest table, or a table that holds a whole long message, lays out within budget")
    func tableBudget() {
        let cells = (1...300).map { "<td>service-\($0)</td>" + ($0.isMultiple(of: 3) ? "</tr><tr>" : "") }.joined()
        let long = String(repeating: "word слово שלום ", count: 1_500)
        for html in ["<table><tr>\(cells)</tr></table>", "<table><tr><td>a</td><td>\(long)</td></tr></table>"] {
            _ = MessageBodyRenderer.shared.render(body: "", formattedBody: html)
            let start = threadCPUTime()
            let row = NSHostingView(
                rootView: NativeMessageBody(messageID: "$1", body: "", formattedBody: html).frame(width: 600)
                    .environmentObject(AppearanceStore()))
            row.frame.size = row.fittingSize
            row.layoutSubtreeIfNeeded()
            let time = threadCPUTime() - start
            #expect(row.frame.height > 2_000)
            #expect(time < .milliseconds(1_500), "\(time)")
        }
    }

    private func busyAccount() -> FakeClient {
        let spaces = (0..<20).map { FakeRoom(roomInfo(id: "!space\($0):example.org", isSpace: true)) }
        let client = FakeClient(
            rooms: spaces
                + (0..<280).map {
                    FakeRoom(roomInfo(id: "!room\($0):example.org", name: "Room \($0)", unread: UInt64($0 % 3)))
                })
        for index in 0..<280 {
            client.spaces.parents["!room\(index):example.org"] = ["!space\(index % 20):example.org"]
        }
        return client
    }

    @Test("Every room of a busy account reporting its threads again updates Threads within budget")
    func threadFeedBudget() async {
        let rooms = (0..<40).map { ChatRoom(id: "!room\($0):example.org", name: "Room \($0)") }
        let lists = Dictionary(
            uniqueKeysWithValues: rooms.enumerated().map { index, room in
                let threads = (0..<10).map { thread in
                    let id = "$root-\(index)-\(thread)"
                    return ThreadListItem(
                        rootEvent: threadEvent(id, timestamp: UInt64(index * 10 + thread) * 1_000),
                        latestEvent: threadEvent(id + "-reply", timestamp: UInt64(index * 10 + thread) * 1_000 + 500),
                        numReplies: 3)
                }
                return (room.id, FakeThreadList(threads))
            })
        let client = FakeThreadClient(
            FakeThreadRoom(), rooms: lists.mapValues { FakeThreadRoom(threads: $0) })
        let feed = ThreadFeedService()
        await feed.open(client: client, rooms: rooms, workspaceID: nil) { _ in }
        let time = await fastest(of: 5) {
            let start = threadCPUTime()
            for list in lists.values { list.replaySnapshot() }
            // Once for the rooms' callbacks and once for the list they publish.
            await drainMainActor()
            await drainMainActor()
            return threadCPUTime() - start
        }
        #expect(feed.items.count == 400)
        #expect(time < .milliseconds(35), "\(time)")
        feed.close()
    }

    @Test("A 50-message diff on a 1,000-message timeline is applied and projected within budget")
    func timelineDiffBudget() async {
        let service = MatrixService.scratch()
        service.user = ChatUser(id: "@ana:example.org", name: "Ana")
        let roomID = "!busy:example.org"
        let time = await fastest(of: 5) {
            let items: [TimelineItem] = busyConversation(1_050, roomID: roomID, tag: UUID().uuidString).map {
                FakeTimelineItem(textEvent($0.id, body: $0.body, sender: $0.senderID))
            }
            var timeline = Array(items.prefix(1_000))
            let start = ContinuousClock.now
            timeline.apply([.append(Array(items.suffix(50)))])
            service.projectMediaCaptionForChecks(timeline, roomID: roomID, inThread: false)
            return .now - start
        }
        #expect(service.messages.count == 1_050)
        #expect(time < .milliseconds(25), "\(time)")
    }

    @Test("The day at the top of ten years of days is found for a scroll's 1,000 frames within budget")
    func floatingDayBudget() async {
        let days = Array(stride(from: 1, to: 7_300, by: 2))
        var found: [Int?] = []
        let time = await fastest(of: 3) {
            let start = threadCPUTime()
            found = (0..<1_000).map { TimelineScrollPolicy.day(at: $0, in: days) }
            return threadCPUTime() - start
        }
        #expect(found[0] == nil && found[1] == 0 && found[2] == 0 && found[3] == 1 && found[999] == 499)
        #expect(time < .milliseconds(5), "\(time)")
    }

    @Test("Rendering 1,000 formatted message bodies stays within budget")
    func richTextBudget() async {
        var last: RenderedMessageBody?
        let time = await fastest(of: 5) {
            let renderer = MessageBodyRenderer()
            let bodies = busyConversation(1_000, roomID: "!busy:example.org", tag: UUID().uuidString).map {
                (
                    $0.body,
                    "<p><strong>\($0.id)</strong> \($0.body) <em>today</em> <a href=\"https://example.org\">notes</a> "
                        + "<code>make check</code></p><ul><li>first</li><li>second</li></ul>"
                )
            }
            let start = ContinuousClock.now
            for (body, html) in bodies { last = renderer.render(body: body, formattedBody: html) }
            return .now - start
        }
        #expect(last?.runs.contains { $0.style.contains(.code) } == true)
        #expect(time < .milliseconds(900), "\(time)")
    }
}
