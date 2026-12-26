import AppKit
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

extension Tag {
    @Tag static var hosted: Tag
}

/// A history page that waits for the test, then lands older messages above the current ones. `onPage` returns
/// whether that was the oldest page.
private final class HistoryTimeline: Timeline, @unchecked Sendable {
    let gate = Gate()
    let reactions = Recorder<String>()
    var onPage: (@MainActor () -> Bool)?
    override func toggleReaction(itemId: EventOrTransactionId, key: String) async throws -> Bool {
        reactions.append("\(key) \(MatrixMapping.identifier(itemId))")
        return true
    }
    override func paginateBackwards(numEvents: UInt16) async throws -> Bool {
        await gate.wait()
        return await onPage?() ?? false
    }
    /// Holds a send before the queue takes it.
    let sendGate = Gate()
    override func send(msg: RoomMessageEventContentWithoutRelation) async throws -> SendHandle {
        await sendGate.wait()
        return SendHandle(noHandle: .init())
    }
}

/// The production timeline in a real offscreen window. These need an unlocked, awake display, so they run only
/// with `SLATRIX_HOSTED_UI_CHECKS=1`.
@MainActor
@Suite(
    .serialized, .tags(.hosted),
    .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct TimelineHostedTests {
    private static let room = ChatRoom(id: "!timeline:example.org", name: "Timeline")
    private static let user = "@reader:example.org"
    /// A header and a composer over the timeline's ends, as the app floats them.
    private static let insets = EdgeInsets(top: 52, leading: 0, bottom: 100, trailing: 0)

    private struct Fixture: View {
        let service: MatrixService
        let room: ChatRoom
        let appearance: AppearanceStore
        let popovers: Popovers
        let onReport: (PaneReport) -> Void
        var zoom: CGFloat = 1
        var thread = false
        var threadRootID: String?
        var canPinMessages = false
        var onTogglePin: ((ChatMessage) -> Void)? = nil
        /// A new timeline of the same conversation, as the app opens one at an older message and back.
        var timeline = 0
        var unreadAnchor: String?
        var body: some View {
            TimelineView(
                matrix: service, room: room, thread: thread, threadRootID: threadRootID, savedIDs: [],
                onThread: { _ in },
                onReply: { _ in }, onEdit: { _ in }, onSave: { _ in }, canPinMessages: canPinMessages,
                onTogglePin: onTogglePin, onReport: onReport, onJumpToLatest: { _ = service.leaveJump() },
                unreadAnchor: unreadAnchor, insets: TimelineHostedTests.insets
            )
            // As the app's room pane, a table per timeline the service opens.
            .id("\(room.id):\(timeline):\(thread ? service.threadSelection : service.shownTimelineID)")
            .environmentObject(appearance).environment(\.metrics, Metrics(zoom: zoom)).environment(popovers)
        }
    }

    @MainActor private final class Harness {
        let service = MatrixService.scratch()
        let timeline = HistoryTimeline(noHandle: .init())
        let appearance = AppearanceStore()
        let client: FakeClient
        let popovers = Popovers()
        let window: OffscreenWindow
        let hosting: NSHostingView<Fixture>
        var reports: [PaneReport] = []

        /// With `opening`, the conversation opens the way the app opens it, its timelines built by that room.
        init(
            messages: [ChatMessage] = [], room: ChatRoom = TimelineHostedTests.room, width: CGFloat = 620,
            height: CGFloat = 400, opening: FakeOpenRoom? = nil
        ) {
            client = FakeClient(rooms: [opening ?? FakeRoom(roomInfo(id: room.id))])
            let user = ChatUser(id: TimelineHostedTests.user, name: "Reader")
            service.user = user
            service.rooms = [room]
            if opening != nil {
                service.configureRoomOpenForChecks(client: client, roomList: FakeRoomListService(), user: user)
            } else {
                service.selectedRoomID = room.id
                service.configureMessageActionsForChecks(
                    client: client, main: timeline, thread: nil,
                    rootID: nil, sessionID: UUID(), selectionID: UUID(), threadID: UUID())
                service.messages = messages
            }
            window = offscreenWindow(NSSize(width: width, height: height))
            hosting = NSHostingView(
                rootView: Fixture(
                    service: service, room: room, appearance: appearance, popovers: popovers, onReport: { _ in }))
            hosting.rootView = fixture(room)
            window.contentView = hosting
        }

        func fixture(_ room: ChatRoom) -> Fixture {
            Fixture(
                service: service, room: room, appearance: appearance, popovers: popovers,
                onReport: { [weak self] in self?.reports.append($0) })
        }

        func close() {
            timeline.gate.release()
            window.contentView = nil
            window.close()
        }

        var scrollView: TimelineScrollView? {
            if let found, found.window != nil { return found }
            found = Self.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first
            return found
        }
        private var found: TimelineScrollView?
        var clip: NSClipView { scrollView!.contentView }
        /// From the rows' end to the composer's top. Negative when the rows end under the composer.
        var distanceFromBottom: CGFloat {
            let document = scrollView!.documentView!
            return document.frame.height - (clip.bounds.maxY - TimelineHostedTests.insets.bottom)
        }
        /// The composer's top and the header's bottom, in the window.
        var composerTop: CGFloat {
            scrollView!.convert(scrollView!.bounds, to: nil).minY + TimelineHostedTests.insets.bottom
        }
        var headerBottom: CGFloat {
            scrollView!.convert(scrollView!.bounds, to: nil).maxY - TimelineHostedTests.insets.top
        }

        /// A message's top edge in window coordinates, while its row is on screen.
        func top(of body: String) -> CGFloat? {
            guard
                let text = Self.views(in: hosting).compactMap({ $0 as? MessageTextView }).first(where: {
                    $0.string == body && $0.window != nil
                })
            else { return nil }
            let frame = text.convert(text.bounds, to: nil)
            return frame.maxY
        }

        func layout() { hosting.layoutSubtreeIfNeeded() }

        /// Moves the pointer there, where the timeline also finds it when rows move under it.
        func point(at point: NSPoint?) {
            window.pointer = point
            scrollView?.onPointer?(point)
        }
        var rowCount: Int { (scrollView?.documentView as? NSTableView)?.numberOfRows ?? 0 }

        /// The body of the first message whose text is on screen.
        var firstVisibleBody: String? {
            let visible = clip.convert(clip.bounds, to: nil)
            return Self.views(in: hosting).compactMap { $0 as? MessageTextView }
                .filter { $0.window != nil && visible.contains($0.convert($0.bounds, to: nil)) }
                .min { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }?.string
        }

        func scroll(toTop top: CGFloat) {
            clip.setBoundsOrigin(NSPoint(x: 0, y: top))
            scrollView!.reflectScrolledClipView(clip)
            layout()
        }

        static func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

        /// The on-screen row of the message with this event or transaction ID.
        func cell(showing eventID: String) -> TimelineCell? {
            Self.views(in: hosting).compactMap { $0 as? TimelineCell }.first { cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == eventID
            }
        }
        func rowFrame(showing eventID: String) -> NSRect? {
            guard let table = scrollView?.documentView as? NSTableView, let cell = cell(showing: eventID) else {
                return nil
            }
            let row = table.row(for: cell)
            return row < 0 ? nil : table.rect(ofRow: row)
        }
        var showsWelcome: Bool {
            layout()
            return Self.views(in: hosting).contains { view in
                guard let cell = view as? TimelineCell, cell.window != nil, case .welcome = cell.entry?.kind
                else { return false }
                return true
            }
        }
        /// How far below its place the screen shows each row right now, mid-animation too, and what is wrong with the
        /// rows it shows: one not as tall as its content, a gap or an overlap between two, or a blank strip.
        func drawn() -> (lag: CGFloat, faults: [String]) {
            CATransaction.flush()
            guard let clip = scrollView?.contentView, let pane = clip.layer?.presentation(),
                let table = clip.documentView as? NSTableView
            else { return (0, ["no layers"]) }
            // What the reader sees: the pane between the header and the composer.
            let window = CGRect(
                x: pane.bounds.minX, y: pane.bounds.minY + TimelineHostedTests.insets.top, width: pane.bounds.width,
                height: pane.bounds.height - TimelineHostedTests.insets.top - TimelineHostedTests.insets.bottom)
            let rows = Self.views(in: table).compactMap { $0 as? TimelineCell }.compactMap {
                cell -> (cell: TimelineCell, frame: CGRect)? in
                guard let layer = cell.layer?.presentation() else { return nil }
                return (cell, layer.convert(layer.bounds, to: pane))
            }.filter { $0.frame.intersects(window) }.sorted { $0.frame.minY < $1.frame.minY }
            var faults: [String] = []
            var end = window.minY
            for (cell, frame) in rows {
                let id = cell.entry?.id ?? "-"
                if frame.minY > end + 1 { faults.append("gap of \(frame.minY - end) over \(id)") }
                if frame.minY < end - 1, end > window.minY { faults.append("\(id) overlaps by \(end - frame.minY)") }
                if case .message = cell.entry?.kind, ceil(cell.height(width: frame.width)) != frame.height {
                    faults.append("\(id) is \(frame.height) tall")
                }
                let row = cell.superview as? TimelineRowView
                let ground = row?.clearing.presentation().map { $0.convert(CGPoint.zero, to: pane).y }
                let place = row?.layer?.presentation().map { $0.convert($0.bounds, to: pane).minY }
                if ground == nil || place == nil || abs(ground! - place!) > 0.5 {
                    faults.append("the ground of \(id) is at \(ground ?? .nan), not under it")
                }
                end = frame.maxY
            }
            if end < window.maxY - 1 { faults.append("blank under \(end) of \(window)") }
            return (clip.bounds.minY - pane.bounds.minY, faults)
        }
        /// How far below its place the screen draws each row in the pane and how opaque, mid-animation too, by row ID.
        func travels() -> [String: (lag: CGFloat, opacity: Float)] {
            layout()
            CATransaction.flush()
            guard let clip = scrollView?.contentView, let pane = clip.layer?.presentation() else { return [:] }
            var travels: [String: (lag: CGFloat, opacity: Float)] = [:]
            for case let cell as TimelineCell in Self.views(in: clip) {
                guard let id = cell.entry?.id, let layer = cell.layer?.presentation(),
                    let row = cell.superview?.layer?.presentation()
                else { continue }
                let place = cell.convert(cell.bounds, to: clip)
                guard place.intersects(clip.bounds) else { continue }
                let drawn = layer.convert(layer.bounds, to: pane)
                let lag = (drawn.minY - pane.bounds.minY) - (place.minY - clip.bounds.minY)
                travels[id] = ((lag * 10).rounded() / 10, (row.opacity * layer.opacity * 100).rounded() / 100)
            }
            return travels
        }
        /// Holds each row's motion `time` after it began, or lets it run on.
        func hold(at time: TimeInterval?) {
            layout()
            CATransaction.flush()
            for case let cell as TimelineCell in Self.views(in: clip) {
                guard let layer = cell.superview?.layer else { continue }
                let began = [layer, cell.layer].compactMap { layer in
                    layer?.animationKeys()?.compactMap { layer?.animation(forKey: $0)?.beginTime }.max()
                }.max()
                for layer in [layer] + ((cell.superview as? TimelineRowView)?.under ?? []) {
                    layer.speed = time == nil ? 1 : 0
                    layer.timeOffset = time.map { (began ?? CACurrentMediaTime()) + $0 } ?? 0
                }
            }
            // A jump moves the pane as a whole.
            if let layer = clip.layer, let glide = layer.animationKeys()?.first.flatMap(layer.animation(forKey:)) {
                layer.speed = time == nil ? 1 : 0
                layer.timeOffset = time.map { glide.beginTime + $0 } ?? 0
            }
            CATransaction.flush()
        }
        /// The pane as the window server shows it, without the scroller.
        func screen() -> [UInt8]? {
            layout()
            CATransaction.flush()
            guard let image = composited([window]) else { return nil }
            let width = image.width - image.width / 30
            guard
                let context = CGContext(
                    data: nil, width: width, height: image.height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return context.data.map { Array(UnsafeRawBufferPointer(start: $0, count: width * image.height * 4)) }
        }
        /// Whether the pane shows `other`, but for what blending rounds away.
        func shows(_ other: [UInt8]?) -> Bool {
            guard let now = screen(), let other, now.count == other.count else { return false }
            // Most of the pane is the same to the byte, so only the pieces that differ are read a byte at a time.
            return now.withUnsafeBytes { now in
                other.withUnsafeBytes { other in
                    stride(from: 0, to: now.count, by: 4_096).allSatisfy { start in
                        let piece = start..<min(start + 4_096, now.count)
                        return memcmp(now.baseAddress! + start, other.baseAddress! + start, piece.count) == 0
                            || piece.allSatisfy { abs(Int(now[$0]) - Int(other[$0])) <= 3 }
                    }
                }
            }
        }
        /// The row as SwiftUI draws it now, mid-animation too.
        func picture(of eventID: String) -> Data? {
            layout()
            guard let cell = cell(showing: eventID),
                let image = cell.bitmapImageRepForCachingDisplay(in: cell.bounds)
            else { return nil }
            cell.cacheDisplay(in: cell.bounds, to: image)
            return image.bitmapData.map { Data(bytes: $0, count: image.bytesPerPlane) }
        }
        /// The rows with anything animating on them, by ID.
        var animating: Set<String> {
            layout()
            CATransaction.flush()
            return Set(
                Self.views(in: clip).compactMap { $0 as? TimelineCell }.filter {
                    [$0.layer, $0.superview?.layer].contains { $0?.animationKeys()?.isEmpty == false }
                }.compactMap { $0.entry?.id })
        }
        /// The rows drawn over what they showed before, by ID.
        var fading: Set<String> {
            layout()
            return Set(
                Self.views(in: clip).compactMap { $0 as? TimelineCell }
                    .filter { $0.layer?.animation(forKey: kCATransition) != nil }.compactMap { $0.entry?.id })
        }
        var still: Bool { travels().values.allSatisfy { $0.lag == 0 && $0.opacity == 1 } }
        var picture: NSImage? { Self.views(in: hosting).lazy.compactMap { ($0 as? MediaImageView)?.image }.first }
        var showsImage: Bool { Self.views(in: hosting).contains { ($0 as? NSImageView)?.image != nil } }
    }

    /// A message taller than the screen: a heading, a code block of long unbroken lines, a list and a reaction.
    private static func longMessage(_ index: Int) -> ChatMessage {
        let tunnel = String(repeating: "-L 27190:127.0.0.1:27190 ", count: 12)
        let steps = (0..<8).map { "<li>Step \($0) with <code>inline code</code> and <strong>bold words</strong></li>" }
        let html =
            "<p><strong>Setting up the tunnel</strong></p><pre><code>ssh \(tunnel)\n\(tunnel)\n\(tunnel)</code></pre>"
            + "<ul>\(steps.joined())</ul><p>" + String(repeating: "More prose that keeps going. ", count: 30) + "</p>"
        var message = ChatMessage(
            id: "Long-\(index)", roomID: room.id, senderID: "@other:example.org", senderName: "Other",
            body: "Setting up the tunnel", formattedBody: html,
            timestamp: Date(timeIntervalSince1970: 1_761_192_000 + Double(index) * 400))
        message.reactions = [MessageReaction(key: "👍", count: 1, mine: false, senders: ["@other:example.org"])]
        return message
    }

    private static func messages(_ range: Range<Int>, prefix: String = "Message") -> [ChatMessage] {
        range.map { index in
            ChatMessage(
                id: "\(prefix)-\(index)", roomID: room.id, senderID: index % 3 == 0 ? user : "@other:example.org",
                senderName: index % 3 == 0 ? "Reader" : "Other", body: "\(prefix) \(index)",
                timestamp: Date(timeIntervalSince1970: 1_761_192_000 + Double(index) * 400))
        }
    }

    /// A reaction as wide as the column, which takes a line of its own under any message.
    private static let wideReaction = MessageReaction(
        key: String(repeating: "W", count: 80), count: 1, mine: false, senders: ["@other:example.org"])

    private func settle(_ harness: Harness, until condition: () -> Bool = { true }) async {
        _ = await eventually {
            harness.layout()
            return harness.scrollView != nil && condition()
        }
    }

    @Test("A row shrinks with its content when people's names land after it was measured")
    func rowShrinksWithItsContent() async throws {
        let id = "@someone-with-a-long-name:a-homeserver-with-a-long-name.example.org"
        var messages = Self.messages(0..<6)
        messages[5].senderID = "@other:example.org"
        messages[5].formattedBody = Array(repeating: "<a href=\"https://matrix.to/#/\(id)\">\(id)</a>", count: 8)
            .joined(separator: " ")
        let harness = Harness(messages: messages, width: 620, height: 700)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: messages[5].eventID) != nil }
        let cell = try #require(harness.cell(showing: messages[5].eventID))
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let row = table.row(for: cell)
        let before = table.rect(ofRow: row).height

        harness.service.members = [ChatUser(id: id, name: "Sam")]
        // Names are drawn from the members as they land, without a new row, so the cell reports its own height.
        let content = { ceil(cell.height(width: cell.frame.width)) }
        #expect(
            await eventually {
                harness.layout()
                return content() < before
            }, "Short names take fewer lines")
        #expect(
            await eventually {
                harness.layout()
                return abs(table.rect(ofRow: row).height - content()) < 0.5
            },
            "The row closes up under the shorter text instead of keeping its old height")
    }

    // capability: conversation.history
    @Test("A conversation opens at its newest message in its first layout")
    func opensAtBottom() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        harness.layout()
        #expect(harness.scrollView != nil)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
        #expect(harness.top(of: "Message 39") != nil)
        await settle(harness) { !harness.reports.isEmpty }
        #expect(harness.reports.map(\.newestInView) == ["Message-39"])
    }

    // capability: conversation.history
    @Test(
        "Every row fits its rendered content on opening, before any scrolling",
        arguments: [false, true])
    func openingRowsFit(longPlainBody: Bool) throws {
        let messages = (0..<100).map { index -> ChatMessage in
            var message = Self.messages(index..<index + 1, prefix: "Opening-\(longPlainBody)")[0]
            message.body =
                longPlainBody
                ? String(repeating: "A link destination in the plain body. ", count: 100) : "Short plain body"
            message.formattedBody =
                longPlainBody
                ? "<p>A short formatted message \(index)</p>"
                : String(
                    repeating:
                        "<p>A longer formatted paragraph with <strong>emphasis</strong> and a <a href='https://example.org'>link</a>.</p>",
                    count: 8)
            return message
        }
        let harness = Harness(messages: messages, height: 900)
        defer { harness.close() }
        harness.layout()
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let shown = try #require(Range(table.rows(in: harness.clip.bounds)))
        for row in shown {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell,
                case .message = cell.entry?.kind
            else { continue }
            #expect(
                abs(table.rect(ofRow: row).height - ceil(cell.height(width: cell.frame.width))) < 0.5,
                "Row \(row) must fit before a scroll can repair it")
        }
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    // capability: conversation.history
    @Test("A conversation's rows fit after the same messages were shown in a thread")
    func threadHeightDoesNotCarryOver() throws {
        var message = Self.messages(0..<1, prefix: "Thread-height")[0]
        message.senderID = "@other:example.org"
        message.replyCount = 2
        let harness = Harness(messages: [message], width: 400, height: 600)
        defer { harness.close() }
        harness.service.threadMessages = [message]
        var fixture = harness.fixture(Self.room)
        fixture.thread = true
        harness.hosting.rootView = fixture
        harness.layout()
        let threadRow = try #require(harness.cell(showing: message.eventID))
        let threadHeight = threadRow.frame.height

        fixture.thread = false
        fixture.timeline = 1
        harness.hosting.rootView = fixture
        harness.layout()
        let conversationRow = try #require(harness.cell(showing: message.eventID))
        #expect(conversationRow.frame.height > threadHeight, "The conversation also shows the replies bar")
        #expect(conversationRow.frame.height == ceil(conversationRow.height(width: conversationRow.frame.width)))
    }

    @Test("At its newest message the last row sits on the composer, and once it slips under the composer it is unread")
    func bottomSitsOnComposer() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness) { harness.reports.last?.newestInView == "Message-39" }
        let row = try #require(harness.cell(showing: "Message-39"))
        let frame = row.convert(row.bounds, to: nil)
        #expect(frame.minY >= harness.composerTop && frame.minY - harness.composerTop < frame.height)
        // Down past the composer's top, though still in the scroll view.
        harness.scroll(toTop: harness.clip.bounds.minY - (frame.maxY - harness.composerTop) - 1)
        await settle(harness) { harness.reports.last?.newestInView == "Message-38" }
        #expect(harness.reports.last?.newestInView == "Message-38")
    }

    @Test("A short channel's messages sit on the composer, under the header and clear of both")
    func shortChannelSitsOnComposer() async throws {
        let harness = Harness(messages: Self.messages(0..<3), height: 800)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: "Message-2") != nil }
        let newest = try #require(harness.cell(showing: "Message-2"))
        let frame = newest.convert(newest.bounds, to: nil)
        #expect(frame.minY >= harness.composerTop && frame.minY - harness.composerTop < frame.height)
        let first = try #require(harness.cell(showing: "Message-0"))
        #expect(first.convert(first.bounds, to: nil).maxY <= harness.headerBottom)
        // Nothing to scroll: the rows fill exactly the space between the header and the composer.
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let between = harness.headerBottom - harness.composerTop
        #expect(table.rect(ofRow: table.numberOfRows - 1).maxY == between)
    }

    @Test(
        "A short channel stays anchored on the composer while history ends and welcome loads, with or without a New line",
        arguments: [false, true])
    func shortChannelStaysOnComposerWhenHistoryEnds(withUnreadLine: Bool) async throws {
        let items = (0..<3).map { index in
            FakeTimelineItem(textEvent("$short-\(index)", body: "Short \(index)", sender: "@other:example.org"))
        }
        let room = FakeOpenRoom(Self.room.id, cached: items)
        room.pageGate.arm()
        defer { room.pageGate.release() }
        let harness = Harness(height: 800, opening: room)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        if withUnreadLine { fixture.unreadAnchor = "$short-0" }
        harness.hosting.rootView = fixture
        if withUnreadLine {
            await harness.service.resumeRoom(Self.room.id, at: "$short-0")
        } else {
            await harness.service.selectRoom(Self.room.id)
        }
        try #require(await eventually { room.pageGate.isWaiting })
        await settle(harness) { harness.cell(showing: "$short-2") != nil }
        let newestBefore = try #require(harness.cell(showing: "$short-2"))
        let before = newestBefore.convert(newestBefore.bounds, to: nil)
        #expect(before.minY >= harness.composerTop && before.minY - harness.composerTop < before.height)

        try #require(room.timelines.all.first).startReached = true
        room.pageGate.release()
        #expect(await eventually { !harness.service.hasMoreHistory && harness.showsWelcome })
        harness.layout()
        let newestAfter = try #require(harness.cell(showing: "$short-2"))
        let after = newestAfter.convert(newestAfter.bounds, to: nil)
        #expect(after.minY >= harness.composerTop && after.minY - harness.composerTop < after.height)
        #expect(abs(after.minY - before.minY) < 1)
    }

    private struct UnderBarsFixture: View {
        let service: MatrixService
        let room: ChatRoom
        let appearance: AppearanceStore
        let popovers: Popovers
        var headerHeight: CGFloat = 52
        var footerHeight: CGFloat = 84
        var timeline = 0
        var zoom: CGFloat = 1
        var body: some View {
            TimelineUnderBars { insets in
                TimelineView(
                    matrix: service, room: room, savedIDs: [], onThread: { _ in }, onReply: { _ in },
                    onEdit: { _ in }, onSave: { _ in }, insets: insets
                ).id("\(room.id):\(timeline):\(service.shownTimelineID)")
            } header: {
                Color.clear.frame(maxWidth: .infinity).frame(height: headerHeight * zoom)
            } footer: {
                Color.clear.frame(maxWidth: .infinity).frame(height: footerHeight * zoom)
            }
            .environmentObject(appearance).environment(\.metrics, Metrics(zoom: zoom)).environment(popovers)
        }
    }

    @Test(
        "Under real header and composer bars, the first layout already clears both bars and never jumps on the next",
        arguments: [40, 3])
    func underBarsFirstLayoutClearsBars(count: Int) async throws {
        let service = MatrixService.scratch()
        let timeline = HistoryTimeline(noHandle: .init())
        let client = FakeClient(rooms: [FakeRoom(roomInfo(id: Self.room.id))])
        service.user = ChatUser(id: Self.user, name: "Reader")
        service.rooms = [Self.room]
        service.selectedRoomID = Self.room.id
        service.configureMessageActionsForChecks(
            client: client, main: timeline, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        service.messages = Self.messages(0..<count)
        let window = offscreenWindow(NSSize(width: 620, height: 600))
        defer {
            window.contentView = nil
            window.close()
        }
        let hosting = NSHostingView(
            rootView: UnderBarsFixture(
                service: service, room: Self.room, appearance: AppearanceStore(), popovers: Popovers()))
        window.contentView = hosting
        var recordedInsets: [NSEdgeInsets] = []
        var recordedTops: [CGFloat] = []
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                if let sv = Harness.views(in: hosting).compactMap({ $0 as? TimelineScrollView }).first {
                    recordedInsets.append(sv.contentInsets)
                    if let cell = Harness.views(in: hosting).compactMap({ $0 as? TimelineCell }).first(where: { cell in
                        guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                        return entry.message.eventID == "Message-\(count - 1)"
                    }) {
                        recordedTops.append(cell.convert(cell.bounds, to: nil).minY)
                    }
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }
        window.orderFrontRegardless()
        _ = await eventually { recordedInsets.count >= 4 }

        let scrollView = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first)
        #expect(recordedInsets.first?.top == 52, "insets per frame: \(recordedInsets), tops: \(recordedTops)")
        #expect(recordedInsets.first?.bottom == 84, "insets per frame: \(recordedInsets), tops: \(recordedTops)")
        #expect(scrollView.contentInsets.top == 52)
        #expect(scrollView.contentInsets.bottom == 84)
        let newestID = "Message-\(count - 1)"
        let newest = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineCell }.first { cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == newestID
            })
        let frame1 = newest.convert(newest.bounds, to: nil)
        let footerTop = scrollView.convert(scrollView.bounds, to: nil).minY + 84
        #expect(frame1.minY >= footerTop - 0.5)
        if let firstTop = recordedTops.first, let lastTop = recordedTops.last {
            #expect(abs(lastTop - firstTop) < 0.5, "tops across frames: \(recordedTops), insets: \(recordedInsets)")
        }
    }

    /// How much shows at once is what a channel of them is read for. 0.2.70 took 396 pt for the same report.
    @Test("An agent's report of ten lines takes no more than 295 pt in a window of an ordinary size")
    func reportHeight() async throws {
        let harness = Harness(messages: AgentReports.reviews(in: Self.room.id), width: 1_110, height: 900)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: "report-3") != nil }
        let report = try #require(harness.cell(showing: "report-3"))
        #expect(report.frame.height <= 295, "\(report.frame.height)")
    }

    @Test("Zooming with the pointer on a message keeps its buttons in its row", arguments: [1.25, 0.8])
    func zoomUnderPointer(zoom: CGFloat) async throws {
        let service = MatrixService.scratch()
        service.user = ChatUser(id: Self.user, name: "Reader")
        service.rooms = [Self.room]
        service.selectedRoomID = Self.room.id
        service.configureMessageActionsForChecks(
            client: FakeClient(rooms: [FakeRoom(roomInfo(id: Self.room.id))]),
            main: HistoryTimeline(noHandle: .init()), thread: nil, rootID: nil, sessionID: UUID(),
            selectionID: UUID(), threadID: UUID())
        service.messages = Self.actionable(0..<40)
        let window = offscreenWindow(NSSize(width: 620, height: 600))
        defer {
            window.contentView = nil
            window.close()
        }
        var fixture = UnderBarsFixture(
            service: service, room: Self.room, appearance: AppearanceStore(), popovers: Popovers())
        let hosting = NSHostingView(rootView: fixture)
        window.contentView = hosting
        window.orderFrontRegardless()
        func find<T: NSView>(_: T.Type, _ matches: (T) -> Bool = { _ in true }) -> T? {
            Harness.views(in: hosting).lazy.compactMap { $0 as? T }.first { $0.window != nil && matches($0) }
        }
        try #require(await eventually { find(MessageTextView.self) { $0.string == "Message 36" } != nil })
        let text = try #require(find(MessageTextView.self) { $0.string == "Message 36" })
        let pointer = text.convert(NSPoint(x: text.bounds.midX, y: text.bounds.midY), to: nil)
        window.pointer = pointer
        find(TimelineScrollView.self)?.onPointer?(pointer)
        try #require(await eventually { find(TimelineToolbarView.self) { !$0.isHidden } != nil })

        // The bars grow with the text, so the timeline learns of it in the middle of SwiftUI's own layout.
        fixture.zoom = zoom
        hosting.rootView = fixture
        #expect(await eventually { find(TimelineScrollView.self)?.contentInsets.bottom == 84 * zoom })
        #expect(
            await eventually {
                guard let buttons = find(TimelineToolbarView.self, { !$0.isHidden }),
                    let id = (buttons.rootView ?? nil)?.entry.message.id, let frame = try? frame(buttons),
                    let row = find(
                        TimelineCell.self,
                        {
                            guard case .message(let entry) = $0.entry?.kind else { return false }
                            return entry.message.id == id
                        })
                else { return false }
                let place = row.convert(row.bounds, to: nil)
                return place.contains(pointer) && place.intersects(frame)
            })
    }

    @Test("Under real bars, a focused message opens dead-center between header and composer on its first layout")
    func underBarsFirstLayoutCentersFocus() async throws {
        let service = MatrixService.scratch()
        let timeline = HistoryTimeline(noHandle: .init())
        let client = FakeClient(rooms: [FakeRoom(roomInfo(id: Self.room.id))])
        service.user = ChatUser(id: Self.user, name: "Reader")
        service.rooms = [Self.room]
        service.selectedRoomID = Self.room.id
        service.configureMessageActionsForChecks(
            client: client, main: timeline, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        service.messages = Self.messages(0..<80)
        service.focusedEventID = "Message-25"
        let window = offscreenWindow(NSSize(width: 620, height: 600))
        defer {
            window.contentView = nil
            window.close()
        }
        let hosting = NSHostingView(
            rootView: UnderBarsFixture(
                service: service, room: Self.room, appearance: AppearanceStore(), popovers: Popovers()))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        let scrollView = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first)
        let bounds = scrollView.convert(scrollView.bounds, to: nil)
        let center = (bounds.minY + 84 + bounds.maxY - 52) / 2
        let focused = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineCell }.first { cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == "Message-25"
            })
        let mid1 = focused.convert(focused.bounds, to: nil).midY
        #expect(abs(mid1 - center) <= 2)

        await drainMainActor()
        hosting.layoutSubtreeIfNeeded()
        let mid2 = focused.convert(focused.bounds, to: nil).midY
        #expect(abs(mid2 - center) <= 2)
    }

    @Test(
        "Switching rooms inside TimelineUnderBars with a different composer height opens at the new height with no jump"
    )
    func underBarsWarmSwitchDifferentFooterHeight() async throws {
        let roomA = ChatRoom(id: "!a:example.org", name: "Room A")
        let roomB = ChatRoom(id: "!b:example.org", name: "Room B")
        let service = MatrixService.scratch()
        let timeline = HistoryTimeline(noHandle: .init())
        let client = FakeClient(rooms: [FakeRoom(roomInfo(id: roomA.id)), FakeRoom(roomInfo(id: roomB.id))])
        service.user = ChatUser(id: Self.user, name: "Reader")
        service.rooms = [roomA, roomB]
        service.selectedRoomID = roomA.id
        service.configureMessageActionsForChecks(
            client: client, main: timeline, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        service.messages = Self.messages(0..<40, prefix: "A")
        let appearance = AppearanceStore()
        let popovers = Popovers()
        let window = offscreenWindow(NSSize(width: 620, height: 600))
        defer {
            window.contentView = nil
            window.close()
        }
        let hosting = NSHostingView(
            rootView: UnderBarsFixture(
                service: service, room: roomA, appearance: appearance, popovers: popovers, footerHeight: 120,
                timeline: 0))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        await drainMainActor()
        hosting.layoutSubtreeIfNeeded()

        // Switch to Room B whose composer is much shorter, keeping TimelineUnderBars mounted.
        service.selectedRoomID = roomB.id
        service.messages = Self.messages(0..<40, prefix: "B")
        hosting.rootView = UnderBarsFixture(
            service: service, room: roomB, appearance: appearance, popovers: popovers, footerHeight: 56, timeline: 1)
        hosting.layoutSubtreeIfNeeded()

        let scrollView = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first)
        #expect(scrollView.contentInsets.bottom == 56)
        let newest = try #require(
            Harness.views(in: hosting).compactMap { $0 as? TimelineCell }.first { cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == "B-39"
            })
        let frame1 = newest.convert(newest.bounds, to: nil)
        await drainMainActor()
        hosting.layoutSubtreeIfNeeded()
        let frame2 = newest.convert(newest.bounds, to: nil)
        #expect(abs(frame2.minY - frame1.minY) < 0.5)
    }

    @Test("The row kept still through a resize is the first below the header, not one passing under it")
    func anchorBelowHeader() async throws {
        let harness = Harness(
            messages: Self.messages(0..<40).map { message in
                var message = message
                message.body += String(repeating: " — long enough to wrap more as the conversation narrows", count: 3)
                return message
            })
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 600)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        func isMessage(_ row: Int) -> Bool {
            guard
                case .message = (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell)?.entry?
                    .kind
            else { return false }
            return true
        }
        // A message's top flush with the header's edge, and the message before it wholly under the header.
        let shown = table.rows(in: harness.clip.bounds)
        let row = try #require(
            (shown.location + 1..<NSMaxRange(shown)).first {
                isMessage($0) && isMessage($0 - 1) && table.rect(ofRow: $0 - 1).minY >= harness.clip.bounds.minY
            })
        harness.scroll(toTop: table.rect(ofRow: row).minY - Self.insets.top)
        func offset() -> CGFloat { table.rect(ofRow: row).minY - harness.clip.bounds.minY }
        let before = offset()
        // Every message wraps more and grows, the one under the header too.
        harness.window.setContentSize(NSSize(width: 380, height: 400))
        harness.layout()
        await settle(harness)
        #expect(offset() == before)
    }

    @Test("A new message keeps a conversation at its newest message")
    func staysPinned() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        harness.service.messages += Self.messages(40..<41)
        await settle(harness) { harness.top(of: "Message 40") != nil }
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("Opening a side pane narrows the conversation without losing its newest message")
    func staysPinnedThroughResize() async throws {
        let harness = Harness(
            messages: Self.messages(0..<40).map { message in
                var message = message
                message.body += " — long enough to wrap once the conversation gets narrower than it was."
                return message
            })
        defer { harness.close() }
        await settle(harness)
        harness.window.setContentSize(NSSize(width: 380, height: 400))
        harness.layout()
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
        await settle(harness)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("A conversation at its newest message stays there when the space above or below it changes")
    func staysPinnedThroughHeightChange() async throws {
        let harness = Harness(messages: Self.messages(0..<20) + [Self.longMessage(20)], height: 700)
        defer { harness.close() }
        await settle(harness)
        // The composer grows with a draft or queued files, or the header with a banner.
        harness.window.setContentSize(NSSize(width: 620, height: 505))
        harness.layout()
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
        harness.window.setContentSize(NSSize(width: 620, height: 700))
        harness.layout()
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("Narrowing the window keeps the message you are reading where it was, even one scrolled mostly past")
    func readingStaysStillThroughResize() async throws {
        let harness = Harness(
            messages: Self.messages(0..<30) + [Self.longMessage(30)] + Self.messages(31..<70), height: 800)
        defer { harness.close() }
        harness.window.setContentSize(NSSize(width: 1_381, height: 800))
        await settle(harness)
        _ = await eventually {
            harness.scroll(toTop: harness.clip.bounds.minY - 200)
            return harness.cell(showing: "Long-30") != nil
        }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let row = table.row(for: try #require(harness.cell(showing: "Long-30")))
        // Only its last 100 points on screen.
        harness.scroll(toTop: table.rect(ofRow: row).maxY - 100)
        /// The message's edges from the top of the screen.
        func edges() -> (top: CGFloat, bottom: CGFloat) {
            let rect = table.rect(ofRow: row)
            return (rect.minY - harness.clip.bounds.minY, rect.maxY - harness.clip.bounds.minY)
        }
        let before = edges().top
        #expect(before < 0)
        // Its lines wrap more and it grows, from the top edge it keeps.
        harness.window.setContentSize(NSSize(width: 500, height: 800))
        harness.layout()
        #expect(edges().top == before && edges().bottom > 100)
        await drainMainActor()
        await settle(harness)
        #expect(edges().top == before && edges().bottom > 100)
    }

    /// Pictures someone sent one after another, from "$photo-0" on, a second apart.
    private static func photos(_ range: Range<Int>, after message: ChatMessage) -> [ChatMessage] {
        range.map { index in
            var photo = ChatMessage(
                id: "photo-\(index)", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice",
                body: "photo-\(index).jpg", timestamp: message.timestamp.addingTimeInterval(60 + Double(index)),
                kind: "m.image",
                attachment: MessageAttachment(
                    name: "photo-\(index).jpg", url: "", mimeType: "image/jpeg", size: 90_000, width: 1_600,
                    height: 1_200, blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj"))
            photo.timelineEventID = "$photo-\(index)"
            return photo
        }
    }

    /// Where each picture of the grid that starts at `first` is, in the window, by its message's ID.
    private func tiles(_ harness: Harness, _ first: String = "$photo-0") -> [String: NSRect] {
        guard let cell = harness.cell(showing: first), let frames = cell.row?.context.photoFrames,
            case .message(let entry)? = cell.entry?.kind
        else { return [:] }
        return Dictionary(
            uniqueKeysWithValues: entry.all.compactMap { photo in
                frames[photo.message.id].map { (photo.message.id, cell.content.convert($0, to: nil)) }
            })
    }

    // capability: message.photo-grid
    @Test("A picture that joins a grid takes the next place, and the others keep theirs")
    func photosKeepTheirPlaces() async throws {
        let earlier = Self.messages(0..<6)
        let harness = Harness(messages: earlier + Self.photos(0..<2, after: earlier[5]), height: 900)
        defer { harness.close() }
        await settle(harness)
        let rows = harness.rowCount
        #expect(harness.cell(showing: "$photo-1") == nil, "The second picture has a row of its own")
        let two = tiles(harness)
        #expect(two.count == 2)
        harness.service.messages = earlier + Self.photos(0..<4, after: earlier[5])
        await settle(harness) { tiles(harness).count == 4 }
        let four = tiles(harness)
        #expect(harness.rowCount == rows && four.count == 4)
        func place(_ tiles: [String: NSRect], _ id: String) throws -> NSRect {
            let origin = try #require(tiles["photo-0"])
            return try #require(tiles[id]).offsetBy(dx: -origin.minX, dy: -origin.maxY)
        }
        for id in ["photo-0", "photo-1"] { #expect(try place(two, id) == place(four, id)) }
        let all = four.values.sorted { ($0.maxY, -$0.minX) > ($1.maxY, -$1.minX) }
        for (index, tile) in all.enumerated() {
            #expect(all.dropFirst(index + 1).allSatisfy { !$0.intersects(tile) }, "Pictures overlap")
        }
    }

    // capability: message.photo-grid
    @Test("A row's buttons and menu act on the picture the pointer came to, on the way to them too")
    func buttonsActOnThePointedPhoto() async throws {
        let earlier = Self.messages(0..<6)
        var room = Self.room
        room.pinnedEventIDs = ["$photo-1"]
        let harness = Harness(
            messages: earlier + Self.photos(0..<3, after: earlier[5]), room: room, width: 900, height: 900)
        defer { harness.close() }
        var fixture = harness.fixture(room)
        fixture.onTogglePin = { _ in }
        harness.hosting.rootView = fixture
        await settle(harness)
        let tile = try #require(tiles(harness)["photo-1"])
        harness.point(at: NSPoint(x: tile.midX, y: tile.midY))
        harness.layout()
        let toolbar = try await shownToolbar(harness)
        func target() -> String? { (toolbar.rootView ?? nil)?.entry.message.id }
        #expect(target() == "photo-1")
        let buttons = try frame(toolbar)
        harness.point(at: NSPoint(x: buttons.midX, y: buttons.midY))
        harness.layout()
        #expect(target() == "photo-1")
        let aim = try #require(harness.cell(showing: "$photo-0")?.row).context.photoAim
        #expect(aim.id == "photo-1", "The picture they act on isn't outlined")

        func menu(_ id: String) throws -> [String] {
            let tile = try #require(tiles(harness)[id])
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: NSPoint(x: tile.midX, y: tile.midY), modifierFlags: [],
                    timestamp: 0, windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1))
            return try #require(harness.cell(showing: "$photo-0")?.menu(for: event)).items.map(\.title)
        }
        #expect(try menu("photo-1").contains("Unpin from conversation"))
        #expect(try menu("photo-2").contains("Pin to conversation"))
    }

    // capability: message.photo-grid
    @Test("Every picture of a grid counts: as new below, and as read once on screen")
    func photosCountOneByOne() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let earlier = Self.messages(0..<60)
        let harness = try await conversation(earlier)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.messages = earlier + Self.photos(0..<2, after: earlier[59])
        #expect(await shows(harness, "2 new messages"))
        harness.service.messages = earlier + Self.photos(0..<3, after: earlier[59])
        #expect(await shows(harness, "3 new messages"))
        try press("3 new messages", harness)
        #expect(await shows(harness))
        #expect(await eventually { harness.reports.last?.newestInView == "$photo-2" })
    }

    // capability: message.photo-grid
    @Test("Of a grid taller than what shows, only the pictures that came on screen are read")
    func photosAreReadAsTheyShow() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let earlier = Self.messages(0..<40)
        let harness = try await conversation(earlier)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.messages = earlier + Self.photos(0..<12, after: earlier[39])
        #expect(await shows(harness, "12 new messages"))
        // Their sender and the first line of three.
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let top = table.rect(ofRow: harness.rowCount - 2).minY
        harness.scroll(toTop: top + 150 + Self.insets.bottom - harness.clip.bounds.height)
        #expect(await shows(harness, "9 new messages"))
        #expect(await eventually { harness.reports.last?.newestInView == "$photo-2" })
    }

    // capability: message.photo-grid
    @Test("A link to a picture lands on it, however far down its grid it is")
    func jumpToPicture() async throws {
        let earlier = Self.messages(0..<40)
        let harness = try await conversation(
            Self.photos(0..<18, after: earlier[0]) + earlier.dropFirst())
        defer { harness.close() }
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-16")
        #expect(
            await eventually {
                harness.layout()
                guard let tile = tiles(harness)["photo-16"] else { return false }
                return tile.minY >= harness.composerTop && tile.maxY <= harness.headerBottom
            })
    }

    /// Whether all of a picture shows between the header and the composer.
    private func isWhole(_ photo: String, in harness: Harness) -> Bool {
        harness.layout()
        guard let tile = tiles(harness)[photo] else { return false }
        return tile.minY >= harness.composerTop && tile.maxY <= harness.headerBottom
    }

    // capability: message.photo-grid
    @Test("A wider or narrower pane keeps the pictures one is looking at, and links to the others still land")
    func gridInAnotherWidth() async throws {
        let earlier = Self.messages(0..<40)
        let messages = earlier + Self.photos(0..<60, after: earlier[39]) + Self.messages(40..<80)
        let harness = Harness(messages: messages, width: 900, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-30")
        #expect(await eventually { isWhole("photo-30", in: harness) })
        harness.window.setContentSize(NSSize(width: 500, height: 700))
        await settle(harness)
        await drainMainActor()
        #expect(isWhole("photo-30", in: harness))
        // Away from the grid, which keeps the height it had in the narrow pane until it is measured again.
        harness.scroll(toTop: harness.scrollView?.documentView?.frame.height ?? 0)
        await settle(harness)
        harness.window.setContentSize(NSSize(width: 900, height: 700))
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-1")
        #expect(await eventually { isWhole("photo-1", in: harness) })
    }

    // capability: message.photo-grid
    @Test("A link to a picture lands on it when its grid, out of view, still has the height of a narrower pane")
    func jumpToGridOfAnotherWidth() async throws {
        let earlier = Self.messages(0..<60)
        let messages = earlier + Self.photos(0..<60, after: earlier[59]) + Self.messages(60..<80)
        let harness = Harness(messages: messages, width: 480, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-1")
        #expect(await eventually { isWhole("photo-1", in: harness) })
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let row = try #require(harness.cell(showing: "$photo-0").map(table.row(for:)))
        harness.scroll(toTop: table.rect(ofRow: row).minY - 1_250)
        harness.window.setContentSize(NSSize(width: 900, height: 700))
        harness.layout()
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-1")
        #expect(await eventually { isWhole("photo-1", in: harness) })
    }

    // capability: message.photo-grid
    @Test("Another text size keeps the pictures one is looking at on screen")
    func gridInAnotherSize() async throws {
        let earlier = Self.messages(0..<20)
        let messages = earlier + Self.photos(0..<30, after: earlier[19]) + Self.messages(20..<40)
        let harness = Harness(messages: messages, width: 900, height: 700)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        fixture.zoom = 1.5
        harness.hosting.rootView = fixture
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-16")
        #expect(await eventually { isWhole("photo-16", in: harness) })
        fixture.zoom = 1
        harness.hosting.rootView = fixture
        await settle(harness)
        await drainMainActor()
        #expect(isWhole("photo-16", in: harness))
    }

    // capability: message.photo-grid
    @Test("A picture that leaves the end of a grid moves none of the ones above it")
    func lastPhotoLeaves() async throws {
        let earlier = Self.messages(0..<10)
        let later = Self.messages(10..<40)
        var photos = Self.photos(0..<6, after: earlier[9])
        let harness = Harness(messages: earlier + photos + later, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "$photo-3")
        #expect(await eventually { isWhole("photo-3", in: harness) })
        // Its line a little past the header, the one above it out of view.
        let tile = try #require(tiles(harness)["photo-3"])
        harness.scroll(toTop: harness.clip.bounds.minY + harness.headerBottom - tile.maxY + 10)
        let before = try #require(tiles(harness)["photo-3"])
        photos[5].mediaCaption = "The pier"
        photos[5].body = "The pier"
        let rows = harness.rowCount
        harness.service.messages = earlier + photos + later
        await settle(harness) { harness.rowCount == rows + 1 }
        await drainMainActor()
        harness.layout()
        let after = try #require(tiles(harness)["photo-3"])
        #expect(abs(after.maxY - before.maxY) < 1, "It moved from \(before.maxY) to \(after.maxY)")
    }

    // capability: message.photo-grid
    @Test("The buttons never pass to another picture when the one they were for leaves the grid")
    func pointedPhotoLeaves() async throws {
        let earlier = Self.messages(0..<2)
        let later = Self.messages(2..<40)
        var photos = Self.photos(0..<3, after: earlier[1])
        let harness = Harness(messages: earlier + photos + later, width: 900, height: 900)
        defer { harness.close() }
        await settle(harness)
        // Up here nothing below moves the grid.
        harness.scroll(toTop: 0)
        await settle(harness) { harness.cell(showing: "$photo-0") != nil }
        let tile = try #require(tiles(harness)["photo-2"])
        harness.point(at: NSPoint(x: tile.midX, y: tile.midY))
        harness.layout()
        let shown = try await shownToolbar(harness)
        let buttons = try frame(shown)
        harness.point(at: NSPoint(x: buttons.midX, y: buttons.midY))
        harness.layout()
        #expect((shown.rootView ?? nil)?.entry.message.id == "photo-2")
        let rows = harness.rowCount
        photos[2].mediaCaption = "The pier"
        photos[2].body = "The pier"
        harness.service.messages = earlier + photos + later
        await settle(harness) { harness.rowCount == rows + 1 }
        #expect(toolbar(harness) == nil)
        // The one the pointer goes to next has them.
        let next = try #require(tiles(harness)["photo-1"])
        harness.point(at: NSPoint(x: next.midX, y: next.midY))
        #expect((try await shownToolbar(harness).rootView ?? nil)?.entry.message.id == "photo-1")
    }

    // capability: message.photo-grid
    @Test("A picture that joins a hidden grid stays hidden with it")
    func photoJoinsHiddenGrid() async throws {
        let earlier = Self.messages(0..<6)
        let photos = Self.photos(0..<4, after: earlier[5])
        let harness = Harness(messages: earlier + photos.prefix(3), height: 900)
        defer { harness.close() }
        harness.service.collapsedMedia = ["$photo-0", "$photo-1", "$photo-2"]
        await settle(harness)
        let height = try rowFrame(harness, "$photo-0").height
        harness.service.messages = earlier + photos
        await settle(harness) {
            guard case .message(let entry)? = harness.cell(showing: "$photo-0")?.entry?.kind else { return false }
            return entry.joined.count == 3
        }
        #expect(try rowFrame(harness, "$photo-0").height == height)
    }

    // capability: message.photo-grid
    @Test("Earlier pictures that join a grid at its start leave the ones on screen where they are")
    func earlierPhotosKeepThePlace() async throws {
        let later = Self.messages(1..<20)
        let photos = Self.photos(0..<18, after: Self.messages(0..<1)[0])
        let harness = Harness(messages: Array(photos[6...]) + later, height: 700)
        defer { harness.close() }
        await settle(harness)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        harness.scroll(toTop: 0)
        await settle(harness) { harness.cell(showing: "$photo-6") != nil }
        let row = try #require(harness.cell(showing: "$photo-6").map(table.row(for:)))
        harness.scroll(toTop: table.rect(ofRow: row).minY + 100 - Self.insets.top)
        await settle(harness)
        let before = try #require(tiles(harness, "$photo-6")["photo-12"])
        harness.service.messages = photos + later
        await settle(harness) { harness.cell(showing: "$photo-0") != nil }
        await drainMainActor()
        harness.layout()
        let after = try #require(tiles(harness)["photo-12"])
        #expect(abs(after.minY - before.minY) < 1, "It moved from \(before.minY) to \(after.minY)")
    }

    // capability: message.photo-grid
    @Test("A pointer that crosses other pictures on its way to the buttons keeps the one it came from")
    func pointerCrossesPhotos() async throws {
        let earlier = Self.messages(0..<6)
        let harness = Harness(messages: earlier + Self.photos(0..<6, after: earlier[5]), width: 900, height: 900)
        defer { harness.close() }
        await settle(harness)
        let start = try #require(tiles(harness)["photo-3"])
        harness.point(at: NSPoint(x: start.midX, y: start.midY))
        harness.layout()
        let toolbar = try await shownToolbar(harness)
        let buttons = try frame(toolbar)
        func target() -> String? { (toolbar.rootView ?? nil)?.entry.message.id }
        func move(from: NSRect, to: NSRect) -> [String?] {
            (1...16).map { step in
                let part = CGFloat(step) / 16
                harness.point(
                    at: NSPoint(
                        x: from.midX + (to.midX - from.midX) * part, y: from.midY + (to.midY - from.midY) * part))
                harness.layout()
                return target()
            }
        }
        #expect(move(from: start, to: buttons).allSatisfy { $0 == "photo-3" })
        // One it stops on has them.
        let stop = try #require(tiles(harness)["photo-1"])
        harness.point(at: NSPoint(x: start.midX, y: start.midY))
        #expect(await eventually { target() == "photo-3" })
        _ = move(from: start, to: stop)
        #expect(await eventually { target() == "photo-1" })
    }

    // capability: message.photo-grid
    @Test("A picture you send brings the conversation to it when it joins the ones you sent before")
    func sendingIntoGridBringsToBottom() async throws {
        let earlier = Self.messages(0..<60)
        var mine = Self.photos(0..<4, after: earlier[59])
        for index in mine.indices { mine[index].senderID = Self.user }
        mine[3].timelineEventID = "transaction-3"
        mine[3].sendState = "sending"
        let harness = Harness(messages: earlier + mine.prefix(3), height: 700)
        defer { harness.close() }
        await settle(harness)
        let rows = harness.rowCount
        harness.scroll(toTop: harness.clip.bounds.minY - 1_500)
        harness.service.messages = earlier + mine
        await settle(harness) { tiles(harness).count == 4 }
        #expect(harness.rowCount == rows)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("Sending files brings the conversation to them, from wherever you were reading")
    func sendingBringsToBottom() async throws {
        let earlier = Self.messages(0..<60)
        let harness = Harness(messages: earlier, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 1_500)
        let files = [
            ("wide.jpg", "image/jpeg", 4_032, 3_024, 3_400_000), ("tall.png", "image/png", 1_080, 1_920, 900_000),
            ("pano.jpg", "image/jpeg", 3_000, 800, 1_200_000), ("square.png", "image/png", 800, 800, 300_000),
            ("report.pdf", "application/pdf", 0, 0, 80_000), ("notes.txt", "text/plain", 0, 0, 2_000),
        ]
        let sent = files.enumerated().map { index, file in
            var message = ChatMessage(
                id: "sent-\(index)", roomID: Self.room.id, senderID: Self.user, senderName: "Reader", body: file.0,
                timestamp: earlier[59].timestamp.addingTimeInterval(60), kind: file.2 > 0 ? "m.image" : "m.file")
            message.timelineEventID = "transaction-\(index)"
            message.sendState = "sending"
            message.attachment = MessageAttachment(
                name: file.0, url: "", mimeType: file.1, size: UInt64(file.4),
                width: file.2 > 0 ? UInt64(file.2) : nil, height: file.3 > 0 ? UInt64(file.3) : nil)
            return message
        }
        harness.service.messages = earlier + sent
        await settle(harness) { harness.cell(showing: "transaction-5") != nil }
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
        await drainMainActor()
        await settle(harness)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("Your send brings the conversation to it even when the server confirms it before the list shows it")
    func confirmedSendBringsToBottom() async throws {
        let earlier = Self.messages(0..<60)
        let harness = Harness(messages: earlier, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 1_500)
        let rows = harness.rowCount
        try await harness.service.sendMessage("On my way", roomID: Self.room.id)
        var sent = ChatMessage(
            id: "mine", roomID: Self.room.id, senderID: Self.user, senderName: "Reader", body: "On my way",
            timestamp: earlier[59].timestamp.addingTimeInterval(60))
        sent.timelineEventID = "$mine"
        harness.service.messages = earlier + [sent]
        await settle(harness) { harness.rowCount > rows }
        await drainMainActor()
        await settle(harness)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test("A send finishing after you moved to another conversation leaves what you read there in place")
    func sendElsewhereLeavesReadingInPlace() async throws {
        let harness = Harness(messages: Self.messages(0..<60), height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.timeline.sendGate.arm()
        let sending = Task { try await harness.service.sendMessage("On my way", roomID: Self.room.id) }
        #expect(await eventually { harness.timeline.sendGate.isWaiting })
        let other = ChatRoom(id: "!other:example.org", name: "Other")
        harness.service.rooms.append(other)
        harness.service.selectedRoomID = other.id
        harness.service.messages = Self.messages(0..<60).map { message in
            var message = message
            message.roomID = other.id
            return message
        }
        harness.hosting.rootView = harness.fixture(other)
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 1_500)
        let reading = try #require(harness.firstVisibleBody)
        let before = try #require(harness.top(of: reading))

        harness.timeline.sendGate.release()
        try await sending.value
        await drainMainActor()
        await settle(harness)
        #expect(abs(try #require(harness.top(of: reading)) - before) < 0.5)
    }

    @Test("New messages do not move what you are reading further up")
    func readingStaysStill() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 900)
        let reading = try #require(harness.firstVisibleBody)
        let before = try #require(harness.top(of: reading))
        let rows = harness.rowCount
        harness.service.messages += Self.messages(40..<45)
        await settle(harness) { harness.rowCount >= rows + 5 }
        #expect(abs(try #require(harness.top(of: reading)) - before) < 0.5)
        #expect(harness.distanceFromBottom > 900)
    }

    // capability: message.image
    @Test("An image's row keeps the height it reserved when the image arrives, so nothing around it moves")
    func imageArrivalKeepsLayout() async throws {
        let harness = Harness(messages: [], height: 800)
        defer { harness.close() }
        harness.client.thumbnail = try pngData()
        harness.client.thumbnails.arm()
        harness.service.projectMediaCaptionForChecks(
            [
                FakeTimelineItem(textEvent("$before", body: "Before the photo")),
                FakeTimelineItem(try imageEvent("$photo", width: 1_600, height: 900)),
                FakeTimelineItem(textEvent("$after", body: "After the photo")),
            ], roomID: Self.room.id, inThread: false)
        await settle(harness) { harness.top(of: "After the photo") != nil && harness.client.thumbnails.isWaiting }
        let before = try #require(harness.top(of: "Before the photo"))
        let after = try #require(harness.top(of: "After the photo"))
        harness.client.thumbnails.release()
        #expect(
            await eventually {
                harness.layout()
                return harness.showsImage
            })
        harness.layout()
        // The row's content still measures the height the table gave it before the image came.
        let row = try #require(harness.cell(showing: "$photo"))
        #expect(ceil(row.height(width: row.frame.width)) == row.frame.height)
        #expect(try #require(harness.top(of: "Before the photo")) == before)
        #expect(try #require(harness.top(of: "After the photo")) == after)
    }

    @Test("Hovering a photo's row leaves its picture alone")
    func hoverKeepsPicture() async throws {
        let harness = Harness(messages: [], height: 800)
        defer { harness.close() }
        harness.client.thumbnail = try pngData()
        harness.service.projectMediaCaptionForChecks(
            [FakeTimelineItem(try imageEvent("$photo", width: 1_600, height: 900))], roomID: Self.room.id,
            inThread: false)
        await settle(harness) { harness.showsImage }
        let picture = harness.picture
        let cell = try #require(harness.cell(showing: "$photo"))
        let frame = cell.convert(cell.bounds, to: nil)
        harness.scrollView?.onPointer?(NSPoint(x: frame.midX, y: frame.midY))
        #expect(
            await eventually {
                harness.layout()
                return cell.row?.hovered == true
            })
        #expect(picture != nil && harness.picture === picture)
    }

    @Test("Your own image appears once the server confirms it, without reopening the conversation")
    func sentImageAppearsWhenConfirmed() async throws {
        let harness = Harness(messages: [], height: 800)
        defer { harness.close() }
        harness.client.thumbnail = try pngData()
        let url = "mxc://example.org/photo"
        func show(_ event: EventTimelineItem) {
            harness.service.projectMediaCaptionForChecks(
                [FakeTimelineItem(event, uniqueID: "photo")], roomID: Self.room.id, inThread: false)
        }
        show(try imageEvent("photo-transaction", width: 1_600, height: 900, url: url, sending: true))
        await settle(harness) { harness.cell(showing: "photo-transaction") != nil }
        show(try imageEvent("$photo", width: 1_600, height: 900, url: url))
        #expect(
            await eventually {
                harness.layout()
                return harness.cell(showing: "$photo") != nil && harness.showsImage
            })
    }

    @Test("Your own image shows from the copy being sent and stays on screen as the server confirms it")
    func sendingImageStaysWhenConfirmed() async throws {
        let harness = Harness(messages: [], height: 800)
        defer { harness.close() }
        harness.client.stored = try pngData()
        // The server's thumbnail never comes, so a picture after the confirmation is the one shown while sending.
        harness.client.thumbnails.arm()
        defer { harness.client.thumbnails.release() }
        let url = "mxc://example.org/photo"
        func show(_ event: EventTimelineItem) {
            harness.service.projectMediaCaptionForChecks(
                [FakeTimelineItem(event, uniqueID: "photo")], roomID: Self.room.id, inThread: false)
        }
        show(try imageEvent("photo-transaction", width: 1_600, height: 900, url: url, sending: true))
        #expect(
            await eventually {
                harness.layout()
                return harness.showsImage
            })
        show(try imageEvent("$photo", width: 1_600, height: 900, url: url))
        await settle(harness) { harness.cell(showing: "$photo") != nil }
        #expect(harness.showsImage)
    }

    @Test(
        "Your message keeps its height and place as the server confirms it, with no sending line coming and going",
        arguments: [true, false])
    func confirmedSendKeepsLayout(grouped: Bool) async throws {
        let earlier = Self.messages(0..<10)
        // The fixture's messages are long past, so this one has been sending long enough to show the slow clock.
        var echo = ChatMessage(
            id: "mine", roomID: Self.room.id, senderID: Self.user, senderName: "Reader", body: "On my way",
            timestamp: earlier[9].timestamp.addingTimeInterval(grouped ? 60 : 3_600))
        echo.timelineEventID = "mine-transaction"
        echo.sendState = "sending"
        let harness = Harness(messages: earlier)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 9") != nil }
        harness.service.messages = earlier + [echo]
        await settle(harness) { harness.cell(showing: "mine-transaction") != nil }
        let sending = try #require(harness.cell(showing: "mine-transaction"))
        let frame = sending.convert(sending.bounds, to: nil)
        let above = try #require(harness.top(of: "Message 9"))

        var confirmed = echo
        confirmed.timelineEventID = "$mine"
        confirmed.sendState = "sent"
        harness.service.messages = earlier + [confirmed]
        await settle(harness) { harness.cell(showing: "$mine") != nil }
        let sent = try #require(harness.cell(showing: "$mine"))
        #expect(sent.convert(sent.bounds, to: nil) == frame)
        #expect(harness.top(of: "Message 9") == above)
    }

    // capability: conversation.history
    @Test("A thread opens with its root under the header and keeps it there as its first page ends")
    func threadRootStaysPut() async throws {
        let words = String(repeating: "Words that wrap across the pane. ", count: 6)
        let root = FakeTimelineItem(textEvent("$root", body: words), uniqueID: "root")
        let room = FakeOpenRoom(Self.room.id, cached: [root])
        // The SDK adds the root to its thread's timeline only with the thread's start, which the first page reaches.
        room.threadItems = [FakeTimelineItem(textEvent("$reply", body: "Reply 1"), uniqueID: "reply")]
        room.threadPages = [[FakeTimelineItem(textEvent("$root", body: words), uniqueID: "thread-root")]]
        room.threadStartReached = true
        let harness = Harness(width: 400, height: 600, opening: room)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        fixture.thread = true
        fixture.threadRootID = "$root"
        harness.hosting.rootView = fixture
        await harness.service.selectRoom(Self.room.id)
        try #require(await eventually { harness.service.messages.first?.eventID == "$root" })
        room.pageGate.arm()
        defer { room.pageGate.release() }
        try await harness.service.loadThread(harness.service.messages[0], openedWith: 1)
        func loadingRow() -> Bool {
            harness.layout()
            return Harness.views(in: harness.hosting).contains { view in
                (view as? TimelineCell)?.entry?.id == "older" && view.window != nil
            }
        }
        try #require(
            await eventually {
                harness.layout()
                return harness.top(of: words) != nil && harness.cell(showing: "$reply") != nil
            })
        let opened = try #require(harness.top(of: words))
        let replyOpened = try #require(harness.top(of: "Reply 1"))

        // The opening's own first page ends at the thread's start.
        #expect(await eventually { room.pageGate.isWaiting })
        room.pageGate.release()
        #expect(await eventually { !harness.service.hasMoreThreadHistory })
        harness.layout()
        #expect(abs(try #require(harness.top(of: words)) - opened) < 0.5)
        #expect(abs(try #require(harness.top(of: "Reply 1")) - replyOpened) < 0.5)
    }

    @Test("Opening a thread whose root is taller than the pane starts at the top of the root instead of cutting it off")
    func tallThreadRootOpensAtTop() async throws {
        var root = Self.longMessage(0)
        root.id = root.eventID
        let harness = Harness(width: 400, height: 420)
        defer { harness.close() }
        let thread = threadPane(harness, root: root, replies: []) { true }
        defer { thread.gate.release() }
        await settle(harness) { harness.cell(showing: root.eventID) != nil }
        let cell = try #require(harness.cell(showing: root.eventID))
        let screenHeight = harness.headerBottom - harness.composerTop
        try #require(cell.frame.height > screenHeight, "Root must exceed pane height to test top anchoring")
        let frame = cell.convert(cell.bounds, to: nil)
        #expect(
            frame.maxY <= harness.headerBottom + 1 && harness.clip.bounds.minY + Self.insets.top < 1,
            "Tall thread root top should sit under header (\(harness.headerBottom)), got maxY=\(frame.maxY) scrollTop=\(harness.clip.bounds.minY + Self.insets.top)"
        )

        // Scrolling to the bottom of the standalone root and reopening restores the bottom instead of jumping to top.
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let bottomTop = table.rect(ofRow: table.numberOfRows - 1).maxY - screenHeight - Self.insets.top
        harness.scroll(toTop: bottomTop)
        try #require(harness.clip.bounds.minY + Self.insets.top > 100)
        var reopened = harness.fixture(Self.room)
        reopened.thread = true
        reopened.threadRootID = root.eventID
        reopened.timeline = 1
        harness.hosting.rootView = reopened
        await settle(harness) { harness.cell(showing: root.eventID) != nil }
        #expect(
            abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance,
            "Reopened standalone root should stay at the remembered bottom, distanceFromBottom=\(harness.distanceFromBottom)"
        )
    }

    @Test("A thread loading indicator appearing under a short thread's root never pushes the root under the header")
    func threadOlderIndicatorKeepsRootAtTop() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let replies = Self.messages(1..<6, prefix: "Reply")
        let harness = Harness(width: 400, height: 540)
        defer { harness.close() }
        let thread = threadPane(harness, root: root, replies: replies) { true }
        defer { thread.gate.release() }
        await settle(harness) { harness.cell(showing: root.eventID) != nil && harness.cell(showing: "Reply-5") != nil }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let screenHeight = harness.headerBottom - harness.composerTop
        let contentBefore = table.rect(ofRow: table.numberOfRows - 1).maxY
        try #require(
            contentBefore <= screenHeight && contentBefore + 40 > screenHeight,
            "Thread (\(contentBefore)) must fit in \(screenHeight) and overflow once the 40 pt loading row appears")
        let rootBefore = try #require(harness.top(of: root.body))
        #expect(await eventually { thread.gate.isWaiting })
        #expect(
            await eventually(timeout: .seconds(2)) {
                harness.layout()
                return Harness.views(in: harness.hosting).contains {
                    ($0 as? TimelineCell)?.entry?.id == "older" && $0.window != nil
                }
            })
        #expect(harness.still)
        let rootAfter = try #require(harness.top(of: root.body))
        #expect(
            abs(rootAfter - rootBefore) < 0.5,
            "Root jumped from \(rootBefore) to \(rootAfter) when older row appeared")
    }

    @Test(
        "A thread loading indicator stays steady across back-to-back pages and never jumps the root when it disappears")
    func threadOlderIndicatorStaysSteadyAcrossConsecutivePages() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let replies = Self.messages(1..<7, prefix: "Reply")
        let harness = Harness(width: 400, height: 558)
        defer { harness.close() }
        var pageCount = 0
        var thread: HistoryTimeline?
        thread = threadPane(harness, root: root, replies: replies) {
            pageCount += 1
            if pageCount < 2 {
                // Re-arm immediately so the next consecutive page stays in flight.
                thread?.gate.arm()
                return false
            }
            return true
        }
        defer { thread?.gate.release() }
        await settle(harness) { harness.cell(showing: root.eventID) != nil && harness.cell(showing: "Reply-6") != nil }
        let rootBefore = try #require(harness.top(of: root.body))
        func olderCellVisible() -> Bool {
            harness.layout()
            return Harness.views(in: harness.hosting).contains {
                ($0 as? TimelineCell)?.entry?.id == "older" && $0.window != nil
            }
        }
        // Page 1 takes longer than the loading delay, so the loading row appears once.
        #expect(await eventually { thread?.gate.isWaiting == true })
        #expect(await eventually(timeout: .seconds(2)) { olderCellVisible() })

        // Release Page 1 while Page 2 immediately starts: the loading row must NOT tear down between pages.
        var disappearedBetweenPages = false
        thread?.gate.release()
        #expect(
            await eventually(timeout: .seconds(2)) {
                if !olderCellVisible() { disappearedBetweenPages = true }
                return pageCount == 1 && thread?.gate.isWaiting == true
            })
        #expect(!disappearedBetweenPages, "Loading row must not tear down in the gap between consecutive thread pages")

        // Finish Page 2 (endReached == true): the loading row removes cleanly and the root stays anchored at top.
        thread?.gate.release()
        #expect(await eventually(timeout: .seconds(2)) { !harness.service.hasMoreThreadHistory && !olderCellVisible() })
        #expect(harness.still)
        let rootAfter = try #require(harness.top(of: root.body))
        #expect(
            abs(rootAfter - rootBefore) < 0.5,
            "Root jumped from \(rootBefore) to \(rootAfter) when older row disappeared at endReached")
    }

    @Test("TimelineMemory ignores unsent local-echo transaction IDs when remembering a thread reading position")
    func rememberSkipsNonRemoteTransactionIDs() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        var replies = Self.messages(1..<40, prefix: "Reply")
        // Make replies 15..16 unsent local echoes and scroll so reply 15 sits at the top of the viewport.
        replies[14].id = "txn-local-15"
        replies[14].timelineEventID = nil
        replies[14].sendState = "sending"
        let harness = Harness(width: 400, height: 360)
        defer { harness.close() }
        let thread = threadPane(harness, root: root, replies: replies) { true }
        defer { thread.gate.release() }
        await settle(harness) { harness.cell(showing: "Reply-39") != nil }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        // Row 0 spacer, 1 day, 2 root, 3..16 replies 1..14, row 17 is replies[14] (txn-local-15).
        harness.scroll(toTop: table.rect(ofRow: 17).minY - Self.insets.top + 2)
        // Confirm the local echo is visibly at the top of the viewport, then switch threads so dismantleNSView calls remember().
        try #require(harness.cell(showing: "txn-local-15") != nil)
        let nextRoot = Self.messages(0..<1, prefix: "OtherRoot")[0]
        let nextThread = HistoryTimeline(noHandle: .init())
        nextThread.onPage = { true }
        let sessionID = harness.service.notificationSessionID
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: nextThread, rootID: nextRoot.eventID,
            sessionID: sessionID, selectionID: harness.service.timelineSelectionID, threadID: UUID())
        harness.service.threadMessages = [nextRoot] + Self.messages(1..<10, prefix: "OtherReply")
        var nextPane = harness.fixture(Self.room)
        nextPane.thread = true
        nextPane.threadRootID = nextRoot.eventID
        harness.hosting.rootView = nextPane
        await settle(harness) { harness.top(of: "OtherReply 9") != nil }
        let key = TimelineMemory.Key(sessionID: sessionID, roomID: Self.room.id, threadRootID: root.eventID)
        defer { TimelineMemory.positions[key] = nil }
        #expect(TimelineMemory.positions[key]?.eventID != "txn-local-15")
        #expect(TimelineMemory.positions[key]?.eventID == "Reply-16")
    }

    /// A thread pane showing `root` and `replies`, more of them older, each older page landing as `onPage` says.
    private func threadPane(
        _ harness: Harness, root: ChatMessage, replies: [ChatMessage], onPage: @escaping @MainActor () -> Bool
    ) -> HistoryTimeline {
        let thread = HistoryTimeline(noHandle: .init())
        thread.gate.arm()
        thread.onPage = onPage
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: thread, rootID: root.eventID, sessionID: UUID(),
            selectionID: UUID(), threadID: UUID())
        harness.service.threadMessages = [root] + replies
        var fixture = harness.fixture(Self.room)
        fixture.thread = true
        fixture.threadRootID = root.eventID
        harness.hosting.rootView = fixture
        return thread
    }

    @Test("Older replies landing under a thread's root leave the reply you were reading where it was")
    func olderRepliesKeepReplyStill() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let replies = Self.messages(1..<121, prefix: "Reply")
        let harness = Harness(width: 400, height: 600)
        defer { harness.close() }
        let thread = threadPane(harness, root: root, replies: Array(replies.suffix(50))) {
            harness.service.threadMessages = [root] + replies.suffix(100)
            return false
        }
        defer { thread.gate.release() }
        await settle(harness) { harness.top(of: "Reply 120") != nil }
        // At the top, the root and the oldest loaded reply both show, its older replies on their way.
        harness.scroll(toTop: 0)
        #expect(await eventually { thread.gate.isWaiting })
        let reading = try #require(harness.top(of: "Reply 71"))
        try #require(harness.top(of: root.body) != nil)
        thread.gate.release()
        var after: CGFloat?
        _ = await eventually {
            harness.layout()
            guard harness.service.threadMessages.count == 101 else { return false }
            after = harness.top(of: "Reply 71")
            return true
        }
        #expect(abs(try #require(after) - reading) < 0.5)
    }

    @Test("A thread asks for older replies as its reader nears them, not counting its root above them")
    func rootDoesNotDelayOlder() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let harness = Harness(width: 400, height: 600)
        defer { harness.close() }
        let thread = threadPane(harness, root: root, replies: Self.messages(1..<33, prefix: "Reply")) { false }
        defer { thread.gate.release() }
        await settle(harness) { harness.top(of: "Reply 32") != nil }
        // The replies alone sit within the three screens history loads ahead; with the root above them they don't.
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let screen = 600 - Self.insets.top - Self.insets.bottom
        let top = harness.clip.bounds.minY + Self.insets.top
        // Under the top spacer, the day, and the root, replies begin right below row 2.
        let repliesStart = table.rect(ofRow: 2).maxY
        try #require(top >= screen * TimelineScrollPolicy.historyLead)
        try #require(top - repliesStart < screen * TimelineScrollPolicy.historyLead)
        #expect(await eventually { thread.gate.isWaiting })
    }

    @Test("Older history arrives without moving a pixel of what you are reading")
    func prependIsPixelStable() async throws {
        let current = Self.messages(0..<30)
        let older = Self.messages(0..<30, prefix: "Older")
        let harness = Harness(messages: current)
        defer { harness.close() }
        harness.timeline.gate.arm()
        harness.timeline.onPage = {
            harness.service.messages = older + current
            return false
        }
        await settle(harness)
        // Near the top, the timeline asks for the page before the reader gets there.
        harness.scroll(toTop: 120)
        #expect(await eventually { harness.timeline.gate.isWaiting })
        let before = try #require(harness.top(of: "Message 2"))
        harness.timeline.gate.release()
        // The first layout that contains the older rows must already show the reader's row where it was.
        var after: CGFloat?
        _ = await eventually {
            harness.layout()
            guard harness.top(of: "Older 29") != nil || harness.service.messages.count == 60 else { return false }
            after = harness.top(of: "Message 2")
            return true
        }
        #expect(abs(try #require(after) - before) < 0.5)
    }

    private static func report(_ index: Int, sender: String = "@agent:example.org") -> ChatMessage {
        var message = messages(index..<(index + 1), prefix: "Report")[0]
        message.senderID = sender
        message.formattedBody =
            "<h3>Report \(index)</h3><ul><li>Build is green</li><li>Tests passed</li></ul><p>Ready to ship.</p>"
        return message
    }

    @Test("A sheet lies under its row from edge to edge, as the row grows and as it scrolls")
    func sheetUnderRow() async throws {
        let harness = Harness(messages: Self.messages(0..<20) + [Self.report(20)] + Self.messages(21..<24))
        let reportID = Self.report(20).eventID
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        (fixture.unreadAnchor, fixture.timeline) = ("Message-18", 1)
        harness.hosting.rootView = fixture
        await settle(harness) { harness.cell(showing: reportID) != nil }
        /// How far the sheet stops short of the row, over and under it.
        func margins() -> [CGFloat]? {
            harness.layout()
            guard let row = harness.cell(showing: reportID)?.superview as? TimelineRowView, !row.sheet.isHidden,
                let table = row.superview?.layer, let holder = row.sheet.superlayer
            else { return nil }
            let sheet = holder.convert(row.sheet.frame, to: table)
            return [sheet.minY - row.frame.minY, row.frame.maxY - sheet.maxY]
        }
        #expect(await eventually { margins() == [12, 4] })
        #expect((harness.cell(showing: "Message-21")?.superview as? TimelineRowView)?.sheet.isHidden == true)
        let height = try #require(harness.cell(showing: reportID)).frame.height
        harness.service.messages[20].reactions = [Self.wideReaction]
        #expect(await eventually { harness.cell(showing: reportID)?.frame.height ?? 0 > height })
        #expect(margins() == [12, 4])
        harness.scroll(toTop: harness.clip.bounds.minY - 60)
        #expect(margins() == [12, 4])
    }

    // capability: conversation.sheets
    @Test("A report has a sheet only if it came unseen, until more comes after the reader has been back")
    func sheetsForUnseen() async throws {
        let harness = Harness(messages: Self.messages(0..<30))
        defer { harness.close() }
        harness.service.status = .ready
        await settle(harness) { harness.distanceFromBottom < 1 }
        func comes(_ message: ChatMessage) {
            var message = message
            message.timestamp = Date() + 5
            harness.service.messages.append(message)
        }
        func hasSheet(_ id: Int) -> Bool? {
            harness.layout()
            let row = harness.cell(showing: Self.report(id).eventID)?.superview as? TimelineRowView
            return row.map { !$0.sheet.isHidden }
        }
        await drainMainActor()
        comes(Self.report(30))
        #expect(await eventually { hasSheet(30) != nil })
        // Right behind it, while the first still pushes the conversation up.
        comes(Self.report(31))
        #expect(await eventually { hasSheet(31) != nil })
        await settle(harness) { harness.distanceFromBottom < 1 }
        // One the reader, further up, has yet to see has its sheet, and those two still have none.
        harness.scroll(toTop: harness.clip.bounds.minY - 400)
        await drainMainActor()
        comes(Self.report(40))
        await settle(harness) { harness.distanceFromBottom > 401 }
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom)
        #expect(await eventually { hasSheet(40) == true })
        #expect([30, 31].map(hasSheet) == [false, false])
        harness.service.readsConversation = false
        await drainMainActor()
        comes(Self.report(32))
        #expect(await eventually { hasSheet(32) == true })
        harness.service.readsConversation = true
        await settle(harness) { harness.distanceFromBottom < 1 }
        #expect(hasSheet(32) == true)
        func text(_ id: Int) -> CGFloat? {
            harness.layout()
            guard let cell = harness.cell(showing: Self.report(id).eventID) else { return nil }
            return cell.textFrames.first.map { cell.convert($0, to: harness.clip.documentView).minY }
        }
        let place = try #require(text(32))
        harness.service.readsConversation = false
        await drainMainActor()
        comes(Self.messages(34..<35)[0])
        #expect(await eventually { hasSheet(32) == false })
        await settle(harness) { harness.distanceFromBottom < 1 }
        // Only what is drawn goes: its words stay where they were in the conversation.
        #expect(text(32) == place)
    }

    @Test("History that comes above a sheet, which then stands further from the message before it, moves no word of it")
    func historyAboveSheet() async throws {
        // After a long time offline what came meanwhile stands alone at first, and all of it is new.
        func dated(_ messages: [ChatMessage], _ date: Date) -> [ChatMessage] {
            messages.map { message in
                var message = message
                message.timestamp = date
                return message
            }
        }
        let current = dated([Self.report(0)] + Self.messages(1..<30), Date() + 5)
        let older = dated(Self.messages(0..<30, prefix: "Older"), Date())
        let harness = Harness(messages: current)
        defer { harness.close() }
        harness.timeline.gate.arm()
        harness.timeline.onPage = {
            harness.service.messages = older + current
            return false
        }
        await settle(harness)
        /// Where the report's first line is.
        func words() -> CGFloat? {
            harness.cell(showing: Self.report(0).eventID).flatMap { cell in
                Harness.views(in: cell).compactMap { $0 as? MessageTextView }.first
            }.map { $0.convert($0.bounds, to: nil).maxY }
        }
        harness.scroll(toTop: 60)
        #expect(await eventually { harness.timeline.gate.isWaiting })
        let before = try #require(words())
        harness.timeline.gate.release()
        var after: CGFloat?
        _ = await eventually {
            harness.layout()
            guard harness.service.messages.count == 60 else { return false }
            after = words()
            return true
        }
        #expect(abs(try #require(after) - before) < 0.5)
    }

    @Test("A long message you were reading that shrinks under the header leaves the message after it where it was")
    func shrinkingRowKeepsNextStill() async throws {
        let harness = Harness(
            messages: Self.messages(0..<30) + [Self.longMessage(30)] + Self.messages(31..<70), height: 800)
        defer { harness.close() }
        await settle(harness)
        _ = await eventually {
            harness.scroll(toTop: harness.clip.bounds.minY - 200)
            return harness.cell(showing: "Long-30") != nil
        }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let row = table.row(for: try #require(harness.cell(showing: "Long-30")))
        // Only its last 100 points below the header, with the next message under them.
        harness.scroll(toTop: table.rect(ofRow: row).maxY - 100 - Self.insets.top)
        let before = try #require(harness.top(of: "Message 31"))
        let tall = table.rect(ofRow: row).height
        // Edited down to a line, as a deletion leaves it.
        var short = Self.longMessage(30)
        short.body = "Short"
        short.formattedBody = nil
        short.reactions = []
        harness.service.messages[30] = short
        #expect(
            await eventually {
                harness.layout()
                return table.rect(ofRow: row).height < tall && harness.top(of: "Short") != nil
            })
        #expect(abs(try #require(harness.top(of: "Message 31")) - before) < 0.5)
    }

    enum Reflow: CaseIterable {
        case reaction, reactionBeforeDay, edit, replies, memberNames
    }

    // capability: conversation.history
    @Test("A message changing height at the header keeps the next messages' text still", arguments: Reflow.allCases)
    func resizedRowKeepsTextStill(change: Reflow) async throws {
        let memberID = "@someone-with-a-long-name:a-homeserver-with-a-long-name.example.org"
        var messages = Self.messages(0..<60)
        if change == .reactionBeforeDay {
            for i in 41..<messages.count { messages[i].timestamp.addTimeInterval(86_400) }
        }
        if change == .memberNames {
            messages[40].formattedBody = Array(
                repeating: "<a href=\"https://matrix.to/#/\(memberID)\">\(memberID)</a>", count: 5
            ).joined(separator: " ")
        }
        let id = messages[40].eventID
        let harness = Harness(messages: messages, width: 420, height: 720)
        defer { harness.close() }
        await settle(harness)
        try #require(
            await eventually {
                harness.scroll(toTop: harness.clip.bounds.minY - 150)
                return harness.rowFrame(showing: id) != nil
            })
        let original = try #require(harness.rowFrame(showing: id))
        let top =
            switch change {
            case .reaction, .reactionBeforeDay: original.maxY - 1
            case .edit, .replies: original.maxY - Metrics().lineHeight(.reading)
            case .memberNames: original.minY + 10
            }
        harness.scroll(toTop: top - Self.insets.top)
        let reading = messages[41...42].map(\.body)
        let before = try reading.map { try #require(harness.top(of: $0)) }
        try #require(before.allSatisfy { $0 < harness.headerBottom && $0 > harness.composerTop })

        switch change {
        case .reaction, .reactionBeforeDay:
            harness.service.messages[40].reactions = [Self.wideReaction]
        case .edit:
            harness.service.messages[40].body = String(repeating: "More text.\n", count: 8)
        case .replies:
            harness.service.messages[40].replyCount = 1
        case .memberNames:
            harness.service.members = [ChatUser(id: memberID, name: "Sam")]
        }
        try #require(
            await eventually {
                harness.layout()
                return harness.rowFrame(showing: id).map { $0.height != original.height } ?? false
            })
        for (body, top) in zip(reading, before) {
            let after = try #require(harness.top(of: body))
            #expect(abs(after - top) < 0.5, "\(body) moved \(after - top) points")
        }
    }

    enum Addition: CaseIterable {
        case reaction, reactionBelowParagraph, moreLines, extendParagraph
    }

    @Test("The text in view stays put as a reaction or more lines appear below it", arguments: Addition.allCases)
    func changesBelowProseKeepItStill(addition: Addition) async throws {
        var messages = Self.messages(0..<40)
        if addition == .reactionBelowParagraph || addition == .extendParagraph {
            messages[25].body = String(repeating: "Still reading the paragraph. ", count: 40)
        }
        if addition == .reaction {
            for i in 25..<messages.count { messages[i].timestamp.addTimeInterval(86_400) }
        }
        let harness = Harness(messages: messages, width: 420, height: 800)
        defer { harness.close() }
        await settle(harness)
        let id = messages[25].eventID
        try #require(
            await eventually {
                harness.scroll(toTop: harness.clip.bounds.minY - 150)
                return harness.rowFrame(showing: id) != nil
            })
        let original = try #require(harness.rowFrame(showing: id))
        let top =
            switch addition {
            case .reaction: original.minY - 1
            case .moreLines: original.minY + 1
            case .reactionBelowParagraph: original.maxY - 200
            case .extendParagraph: original.maxY - 50
            }
        harness.scroll(toTop: top - Self.insets.top)
        let before = try #require(harness.top(of: messages[25].body))
        if addition == .moreLines || addition == .extendParagraph {
            harness.service.messages[25].body += String(repeating: "\nNew line", count: 8)
        } else {
            harness.service.messages[25].reactions = [Self.wideReaction]
        }
        try #require(
            await eventually {
                harness.layout()
                return harness.rowFrame(showing: id).map { $0.height > original.height } ?? false
            })
        let body = harness.service.messages[25].body
        #expect(abs(try #require(harness.top(of: body)) - before) < 0.5)
        harness.service.messages[25] = messages[25]
        try #require(
            await eventually {
                harness.layout()
                return harness.rowFrame(showing: id)?.height == original.height
            })
        #expect(abs(try #require(harness.top(of: messages[25].body)) - before) < 0.5)
    }

    enum FirstMessage: CaseIterable {
        case short, paragraph, spoiler
    }

    // capability: conversation.grouping
    @Test(
        "Grouping the first message with an older page keeps its text still", arguments: [-1, 10],
        FirstMessage.allCases)
    func regroupingOnPrependKeepsTextStill(clipped: Int, kind: FirstMessage) async throws {
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        var current = Self.messages(0..<40)
        var older = Self.messages(-30..<0, prefix: "Older")
        for i in current.indices { current[i].timestamp = noon.addingTimeInterval(Double(i) * 400) }
        for i in older.indices { older[i].timestamp = noon.addingTimeInterval(Double(i - older.count) * 400) }
        if kind != .short { current[0].body = String(repeating: "A line of text. ", count: 50) + "End." }
        if kind == .spoiler {
            current[0].formattedBody = "<span data-mx-spoiler>\(current[0].body)</span>"
        }
        let first = current[0]
        older[29].senderID = first.senderID
        older[29].senderName = first.senderName
        older[29].timestamp = first.timestamp.addingTimeInterval(-299)
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = Harness(messages: current, height: 580)
        harness.window.orderFrontRegardless()
        defer { harness.close() }
        harness.timeline.gate.arm()
        harness.timeline.onPage = {
            if kind != .short {
                current[0].reactions = [
                    MessageReaction(key: "👍", count: 1, mine: false, senders: ["@other:example.org"])
                ]
            }
            harness.service.messages = older + current
            return false
        }
        await settle(harness)
        harness.scroll(toTop: 30)
        try #require(
            await eventually {
                harness.layout()
                return harness.timeline.gate.isWaiting && harness.rowFrame(showing: first.eventID) != nil
            })
        if kind == .spoiler {
            let cell = try #require(harness.cell(showing: first.eventID))
            let hidden = try #require(harness.rowFrame(showing: first.eventID))
            try #require(
                await eventually {
                    accessible("Reveal message spoilers", in: cell.content).contains {
                        $0.accessibilityPerformPress?() == true
                    }
                })
            try #require(
                await eventually {
                    harness.layout()
                    return harness.rowFrame(showing: first.eventID).map { $0.height > hidden.height } ?? false
                })
        }
        let original = try #require(harness.rowFrame(showing: first.eventID))
        harness.scroll(toTop: original.minY - Self.insets.top + CGFloat(clipped))
        let reading = current[0...(kind == .short ? 2 : 0)].map(\.body)
        let before = try reading.map { try #require(harness.top(of: $0)) }
        try #require(before.allSatisfy { $0 < harness.headerBottom && $0 > harness.composerTop })

        harness.timeline.gate.release()
        try #require(
            await eventually {
                harness.layout()
                return harness.rowFrame(showing: first.eventID).map { $0.minY != original.minY } ?? false
            })
        for (body, top) in zip(reading, before) {
            let after = try #require(harness.top(of: body))
            #expect(abs(after - top) < 0.5, "\(body) moved \(after - top) points")
        }
    }

    @Test("When the message you were reading goes as older history arrives, the next one you saw stays where it was")
    func removedRowKeepsNextStill() async throws {
        let current = Self.messages(0..<40)
        let harness = Harness(messages: current)
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 600)
        await settle(harness)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        func message(_ row: Int) -> ChatMessage? {
            guard
                case .message(let entry) = (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell)?
                    .entry?.kind
            else { return nil }
            return entry.message
        }
        // Two messages in a row, the first just below the header.
        let shown = table.rows(in: harness.clip.bounds)
        let row = try #require(
            (shown.location..<NSMaxRange(shown) - 1).first {
                message($0) != nil && message($0 + 1) != nil
                    && table.rect(ofRow: $0).minY >= harness.clip.bounds.minY + Self.insets.top
            })
        let (gone, next) = (try #require(message(row)), try #require(message(row + 1)))
        // The first passes 10 points under the header, so it is the row the view keeps still.
        harness.scroll(toTop: table.rect(ofRow: row).minY - Self.insets.top + 10)
        let before = try #require(harness.top(of: next.body))
        let rows = harness.rowCount
        // In one update it is deleted and a page of older history lands above.
        harness.service.messages = Self.messages(0..<30, prefix: "Older") + current.filter { $0.id != gone.id }
        #expect(
            await eventually {
                harness.layout()
                return harness.rowCount > rows && harness.cell(showing: gone.eventID) == nil
            })
        #expect(abs(try #require(harness.top(of: next.body)) - before) < 0.5)
    }

    @Test("A reaction below the reading anchor logs how far the following messages moved")
    func logsReflow() async throws {
        let messages = Self.messages(0..<40)
        let harness = Harness(messages: messages, height: 700)
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 200)
        let reading = messages[30]
        let before = try #require(harness.top(of: reading.body))
        let mark = performanceMark()
        harness.service.messages[29].reactions = [Self.wideReaction]
        try #require(
            await eventually {
                harness.layout()
                return harness.top(of: reading.body).map { $0 < before } == true
            })
        let delta = Int((try #require(harness.top(of: reading.body)) - before).rounded())
        let event = await firstPerformanceMessage(after: mark) { $0.hasPrefix("event=timeline.reflow ") }
        #expect(event == "event=timeline.reflow pt=\(-delta)")
    }

    @Test("A row the reader is looking at that the table cannot hold still is logged as a jump")
    func logsJumps() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 120)
        let mark = performanceMark()
        let rows = harness.rowCount
        // The last rows go, taller together than the reader is scrolled up: the view has to move to stay on content.
        harness.service.messages = Self.messages(0..<36)
        await settle(harness) { harness.rowCount < rows }
        let jump = await firstPerformanceMessage(after: mark) { $0.hasPrefix("event=timeline.jump ") }
        #expect(jump != nil)
    }

    @Test("An opened conversation logs whether its rows fit their content and it sits at its newest message")
    func logsFitAfterOpening() async throws {
        let mark = performanceMark()
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        let fit = await firstPerformanceMessage(after: mark) { $0.hasPrefix("event=timeline.fit ") }
        #expect(
            fit
                == "event=timeline.fit misfit=0 px=0 bottom=0 opening=0 live=1 below=22 past=0 inset=100")
    }

    @Test("A conversation at its newest message shows no space under it, however the view got past it")
    func noSpaceUnderNewest() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        // AppKit's own layout leaves the table taller than its rows and the view at the table's end.
        table.setFrameSize(NSSize(width: table.frame.width, height: table.frame.height + 150))
        harness.scroll(toTop: table.frame.height + Self.insets.bottom - harness.clip.bounds.height)
        let end = table.rect(ofRow: table.numberOfRows - 1).maxY
        #expect(abs(harness.clip.bounds.maxY - Self.insets.bottom - end) < 1)
    }

    @Test("Zooming in redraws the rows already on screen at the new size")
    func zoomRedrawsRows() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 39") != nil }
        func lineHeight() -> CGFloat? {
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }
                .first { $0.string == "Message 39" && $0.window != nil }?.frame.height
        }
        let before = try #require(lineHeight())
        var zoomed = harness.fixture(Self.room)
        zoomed.zoom = 1.5
        harness.hosting.rootView = zoomed
        await settle(harness) { (lineHeight() ?? 0) > before * 1.3 }
        #expect(try #require(lineHeight()) > before * 1.3)
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    // capability: conversation.keep-position
    @Test("Leaving a conversation and coming back returns to where you were reading")
    func restoresPosition() async throws {
        let messages = Self.messages(0..<40)
        let harness = Harness(messages: messages)
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 700)
        let reading = try #require(harness.firstVisibleBody)
        let before = try #require(harness.top(of: reading))
        let other = ChatRoom(id: "!other:example.org", name: "Other")
        harness.hosting.rootView = harness.fixture(other)
        await settle(harness)
        harness.hosting.rootView = harness.fixture(Self.room)
        await settle(harness) { harness.top(of: reading) != nil }
        #expect(abs(try #require(harness.top(of: reading)) - before) < 0.5)
    }

    // capability: conversation.keep-position
    @Test("Returning after a conversation's history was evicted restores the message and its screen offset")
    func restoresPositionBeyondCache() async throws {
        let items = (0..<120).map { index in
            FakeTimelineItem(textEvent("$reading-\(index)", body: "Reading \(index)", sender: "@other:example.org"))
        }
        let room = FakeOpenRoom(Self.room.id, cached: Array(items.suffix(20)))
        room.focusedItems = items
        let others = (0..<(RecentTimelines<Any>.capacity + 2)).map { index in
            FakeOpenRoom(
                "!away-\(index):example.org",
                cached: [FakeTimelineItem(textEvent("$away-\(index)", body: "Away \(index)"))])
        }
        let harness = Harness(opening: room)
        defer { harness.close() }
        harness.service.configureRoomOpenForChecks(
            client: FakeClient(rooms: [room] + others), roomList: FakeRoomListService(),
            user: ChatUser(id: Self.user, name: "Reader"))
        await harness.service.selectRoom(room.id())
        await settle(harness) { harness.cell(showing: "$reading-119") != nil }
        let timeline = try #require(room.timelines.all.first)
        timeline.emit([.reset(values: items)])
        await settle(harness) { harness.rowCount > 100 }
        harness.scroll(toTop: 600)
        let reading = try #require(harness.firstVisibleBody)
        let before = try #require(harness.top(of: reading))

        // Leave the view before the SDK replaces its messages, as the room pane's identity does.
        harness.hosting.rootView = harness.fixture(ChatRoom(id: others[0].id(), name: "Away"))
        harness.layout()
        for other in others { await harness.service.selectRoom(other.id()) }
        #expect(timeline.allListenersCancelled)
        await harness.service.selectRoom(room.id())
        harness.hosting.rootView = harness.fixture(Self.room)
        await settle(harness) { harness.top(of: reading) != nil }
        #expect(harness.service.messages.contains { $0.body == reading })
        #expect(abs(try #require(harness.top(of: reading)) - before) < 0.5)
    }

    // capability: conversation.unread-line
    @Test("An unread conversation whose messages come before its read marker opens at its New line")
    func opensAtLineWithoutMarker() async throws {
        let room = FakeOpenRoom(
            Self.room.id,
            cached: (0..<40).map { index in
                FakeTimelineItem(textEvent("$early-\(index)", body: "Early \(index)", sender: "@other:example.org"))
            })
        let harness = Harness(opening: room)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        fixture.unreadAnchor = "$early-10"
        harness.hosting.rootView = fixture
        await harness.service.resumeRoom(Self.room.id, at: "$early-10")
        let line = {
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                $0.window != nil && $0.entry?.id == "unread"
            }.map { $0.convert($0.bounds, to: nil).maxY }
        }
        #expect(
            await eventually {
                harness.layout()
                return line().map { abs($0 - harness.headerBottom) < 0.5 } == true
            }, "The line sits under the header, not past it at the newest message")
    }

    @Test("Leaving an older message for the newest ones lands at the newest, wherever the reader had been")
    func returnFromOlderLandsAtNewest() async throws {
        let harness = Harness(messages: Self.messages(0..<40))
        defer { harness.close() }
        await settle(harness)
        harness.scroll(toTop: harness.clip.bounds.minY - 700)
        var fixture = harness.fixture(Self.room)
        fixture.timeline = 1
        harness.service.focusedEventID = "Message-5"
        harness.hosting.rootView = fixture
        await settle(harness) { harness.top(of: "Message 5") != nil }
        fixture.timeline = 2
        harness.service.focusedEventID = nil
        harness.hosting.rootView = fixture
        await settle(harness) { harness.top(of: "Message 39") != nil }
        #expect(abs(harness.distanceFromBottom) <= TimelineScrollPolicy.bottomTolerance)
    }

    @Test(
        "Scrolled to its newest, a conversation opened at an older message turns live if the live one fills the screen",
        arguments: zip([10, 36], [true, false]))
    func turnsLiveAtNewest(cachedFrom: Int, turnsLive: Bool) async throws {
        // Like the SDK's, each timeline numbers its own items in the order it loads them, so one ID names different
        // messages in each.
        // Older messages run over several lines, so a row given another message's height shows.
        func body(_ index: Int) -> String {
            "Message \(index)" + String(repeating: " and more", count: index < 20 ? 40 : 0)
        }
        func items(_ range: Range<Int>, id: (Int) -> Int = { $0 }) -> [TimelineItem] {
            range.enumerated().map { offset, index in
                FakeTimelineItem(
                    textEvent(
                        "$m\(index)", body: body(index), sender: index % 3 == 0 ? Self.user : "@other:example.org"),
                    uniqueID: "\(id(offset))")
            }
        }
        let room = FakeOpenRoom(Self.room.id, cached: items(cachedFrom..<40))
        // Loaded around the message, then a page before it.
        room.focusedItems = items(0..<40) { ($0 + 21) % 40 }
        let harness = Harness(opening: room)
        defer { harness.close() }
        await harness.service.jumpToMessage(roomID: Self.room.id, eventID: "$m5")
        await settle(harness) { harness.top(of: body(5)) != nil }
        // The live timeline waits here, so the screen can be read before it takes over.
        room.buildGate.arm()
        harness.scroll(toTop: harness.clip.bounds.minY + 10_000)
        await settle(harness) { room.buildGate.isWaiting }
        #expect(harness.service.focusedEventID == "$m5" && !harness.service.hasMoreForwardHistory)
        let screen = harness.clip.convert(harness.clip.bounds, to: nil)
        let shown = (0..<40).map(body).filter { body in
            harness.top(of: body).map { $0 > screen.minY && $0 <= screen.maxY } ?? false
        }
        let before = shown.map { harness.top(of: $0) ?? -1 }
        #expect(shown.contains(body(39)))
        room.buildGate.release()
        // The first layout with the live timeline's rows already shows every row where it was. A live timeline that
        // doesn't reach the screen is closed, the conversation left as it was.
        var after: [CGFloat] = []
        _ = await eventually {
            harness.layout()
            let closed = room.timelines.all.last?.allListenersCancelled == true
            guard turnsLive ? harness.service.focusedEventID == nil : closed else { return false }
            after = shown.map { harness.top(of: $0) ?? -1 }
            return true
        }
        #expect(harness.service.focusedEventID == (turnsLive ? nil : "$m5"))
        #expect(harness.service.messages.first?.body == body(turnsLive ? cachedFrom : 0))
        #expect(zip(after, before).allSatisfy { abs($0 - $1) < 0.5 } && after.count == before.count)
    }

    @Test("A newer page that lands as the message you were reading shrinks shows its start, not its end")
    func newerPageShowsItsStart() async throws {
        // The last loaded message runs over many lines until the page arrives with it shortened.
        func body(_ index: Int, long: Bool = true) -> String {
            "Message \(index)" + String(repeating: " and more", count: index == 39 && long ? 150 : 0)
        }
        func item(_ index: Int, long: Bool = true) -> TimelineItem {
            FakeTimelineItem(
                textEvent(
                    "$m\(index)", body: body(index, long: long),
                    sender: index % 3 == 0 ? Self.user : "@other:example.org"),
                uniqueID: "\(index)")
        }
        // The live timeline's cache starts after the message the reader jumps to.
        let room = FakeOpenRoom(Self.room.id, cached: (20..<40).map { item($0) })
        room.focusedItems = (0..<40).map { item($0) }
        let harness = Harness(opening: room)
        defer {
            room.forwardGate.release()
            harness.close()
        }
        // Newer history waits, so its loading row stays under the last message.
        room.forwardGate.arm()
        await harness.service.jumpToMessage(roomID: Self.room.id, eventID: "$m5")
        await settle(harness) { harness.top(of: body(5)) != nil }
        #expect(
            await eventually {
                harness.scroll(toTop: harness.clip.bounds.minY + 10_000)
                return room.forwardGate.isWaiting
            })
        // Only the end of the last message is on screen, above the loading row.
        #expect(try #require(harness.top(of: body(39))) > harness.headerBottom)
        let timeline = try #require(room.timelines.all.last)
        let rows = harness.rowCount
        timeline.emit([
            .reset(values: (0..<39).map { item($0) } + [item(39, long: false)] + (40..<100).map { item($0) })
        ])
        // The first layout with the page shows messages near its start, not its end, between the header and the
        // composer.
        #expect(
            await eventually {
                harness.layout()
                return harness.rowCount > rows
            })
        let shown = (40..<100).filter { index in
            harness.top(of: body(index)).map { $0 > harness.composerTop && $0 <= harness.headerBottom } ?? false
        }
        #expect(!shown.isEmpty && shown.allSatisfy { $0 < 70 })
    }

    // capability: conversation.jump-to-message
    @Test("Jumping to a loaded message scrolls it into view in the same table and highlights it at its own height")
    func jumpToLoaded() async throws {
        let harness = Harness(messages: Self.messages(0..<80))
        defer { harness.close() }
        await settle(harness)
        let scrollView = try #require(harness.scrollView)
        #expect(harness.top(of: "Message 10") == nil)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-10")
        // In the layout that takes the jump, before the highlight changes any row.
        harness.layout()
        #expect(harness.top(of: "Message 10") != nil)
        // The highlight comes as the jump lands.
        await settle(harness) { Self.highlighted("Message-10", in: harness) }
        #expect(harness.scrollView === scrollView)
        let row = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first { cell in
                guard cell.window != nil, case .message(let entry) = cell.entry?.kind else { return false }
                return entry.message.eventID == "Message-10"
            })
        guard case .message(let entry) = row.entry?.kind else { return }
        #expect(entry.highlighted)
        #expect(ceil(row.height(width: row.frame.width)) == row.frame.height)
        // Jumping to it again while it is still highlighted, after scrolling away, comes back to it.
        harness.scroll(toTop: harness.clip.bounds.minY + 4_000)
        #expect(harness.top(of: "Message 10") == nil)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-10")
        harness.layout()
        #expect(harness.top(of: "Message 10") != nil)
    }

    /// What the screen shows, frame by frame, from now until the rows are drawn in their places.
    private func framesUntilStill(_ harness: Harness) async -> [(lag: CGFloat, faults: [String])] {
        var frames: [(lag: CGFloat, faults: [String])] = []
        _ = await eventually {
            harness.layout()
            frames.append(harness.drawn())
            return frames.last?.lag == 0
        }
        return frames
    }

    /// Scrolls to the oldest message and presses "Jump to recent".
    private func jumpToRecent(_ harness: Harness, from top: CGFloat = 0) async throws {
        harness.scroll(toTop: top)
        try #require(await eventually { !accessible("Jump to recent", in: harness.hosting).isEmpty })
        let pill = try #require(accessible("Jump to recent", in: harness.hosting).first)
        try #require(pill.accessibilityPerformPress?() == true)
    }

    // capability: conversation.jump-to-newest
    @Test("Jump to recent from far up shows the newest rows in place at once and eases only the last stretch")
    func jumpToRecentEasesLastStretch() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = Harness(
            messages: busyConversation(200, roomID: Self.room.id, tag: UUID().uuidString), width: 760, height: 700)
        defer { harness.close() }
        await settle(harness) { harness.rowCount > 200 }
        try await jumpToRecent(harness)
        // In place before anything is drawn, whatever the screen still eases through.
        #expect(abs(harness.distanceFromBottom) < 1)
        let first = harness.drawn()
        let frames = [first] + (await framesUntilStill(harness))
        #expect(frames.flatMap(\.faults).isEmpty, "\(frames.filter { !$0.faults.isEmpty }.prefix(3))")
        #expect(frames.allSatisfy { (0...160).contains($0.lag) }, "\(frames.map(\.lag))")
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.lag >= $1.lag }, "\(frames.map(\.lag))")
        #expect(first.lag > 0, "It eases")
        #expect(abs(harness.distanceFromBottom) < 1)
    }

    @Test(
        "A scroll during a jump takes over from what the screen shows, and the jump pulls no further",
        arguments: ["trackpad", "wheel"])
    func scrollTakesOverJump(input: String) async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = Harness(
            messages: busyConversation(200, roomID: Self.room.id, tag: UUID().uuidString), width: 760, height: 700)
        defer { harness.close() }
        await settle(harness) { harness.rowCount > 200 }
        // The jump holds at its first frame.
        harness.clip.layer?.speed = 0
        try await jumpToRecent(harness)
        let lag = harness.drawn().lag
        try #require(lag > 1)
        let scrollView = try #require(harness.scrollView)
        if input == "wheel" {
            let event = try #require(
                CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0))
            scrollView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        } else {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        }
        defer { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView) }
        #expect(harness.drawn().lag == 0)
        #expect(abs(harness.distanceFromBottom - lag) <= 1)
    }

    // capability: conversation.jump-to-message
    @Test("Jumping to a message already in view only highlights it")
    func jumpInViewMovesNothing() async throws {
        let harness = Harness(messages: Self.messages(0..<80))
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 78") != nil }
        harness.scroll(toTop: harness.clip.bounds.minY - 900)
        let seen = (0..<80).filter { index in
            harness.cell(showing: "Message-\(index)").map { cell in
                let row = cell.convert(cell.bounds, to: nil)
                return row.maxY <= harness.headerBottom && row.minY >= harness.composerTop
            } ?? false
        }
        let id = "Message-\(try #require(seen.first))"
        let top = harness.clip.bounds.minY
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: id)
        await settle(harness) { Self.highlighted(id, in: harness) }
        #expect(Self.highlighted(id, in: harness))
        #expect(harness.clip.bounds.minY == top)
        #expect(harness.drawn().lag == 0)
    }

    @Test("A jump to an older message lands on it at once and eases in from the newer side")
    func jumpToOlderEasesIn() async throws {
        // Shorter than the guess for a row not yet measured, so the rows measured to fill the screen end with it and the
        // jump passes others.
        let messages = Self.messages(0..<200).map {
            var message = $0
            message.body = String(repeating: "word ", count: 200)
            message.formattedBody = "<p>Short</p>"
            return message
        }
        let harness = Harness(messages: messages, width: 760, height: 700)
        defer { harness.close() }
        await settle(harness) { harness.rowCount > 200 }
        // Only what is on screen can ease.
        try #require(harness.drawn().lag == 0)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: messages[40].eventID)
        harness.layout()
        let first = harness.drawn()
        func middle() -> CGFloat? {
            harness.cell(showing: messages[40].eventID).map { $0.convert($0.bounds, to: nil).midY }
        }
        let landed = try #require(middle())
        #expect(abs(landed - (harness.composerTop + harness.headerBottom) / 2) <= 1)
        // The highlight lands mid-ease, and so changes a row while the screen is still on its way.
        let frames = [first] + (await framesUntilStill(harness))
        #expect(frames.flatMap(\.faults).isEmpty, "\(frames.filter { !$0.faults.isEmpty }.prefix(3))")
        #expect(frames.allSatisfy { (-160...0).contains($0.lag) }, "\(frames.map(\.lag))")
        #expect(first.lag < 0, "It eases")
        await settle(harness) { Self.highlighted(messages[40].eventID, in: harness) }
        #expect(abs(try #require(middle()) - landed) < 0.5)
    }

    @Test("Messages just below where a jump lands show their words when the reader scrolls on")
    func wordsBelowAJump() async throws {
        let messages = Self.messages(0..<200)
        let harness = Harness(messages: messages, width: 760, height: 700)
        defer { harness.close() }
        await settle(harness) { harness.rowCount > 200 }
        // Only what is on screen can ease.
        try #require(harness.drawn().lag == 0)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: messages[100].eventID)
        harness.layout()
        try #require(harness.drawn().lag < 0, "It eases")
        _ = await framesUntilStill(harness)
        // Far enough for the highlighted message, which fades, to leave.
        harness.scroll(toTop: harness.clip.bounds.minY + 420)
        let shown = harness.screen()
        for text in Harness.views(in: harness.clip).compactMap({ $0 as? MessageTextView }) { text.needsDisplay = true }
        #expect(harness.shows(shown), "Every word was already drawn")
    }

    // MARK: Motion

    private let watched = Date()

    /// Messages that come while the reader watches, each from someone else than the one before.
    private func arriving(_ range: Range<Int>) -> [ChatMessage] {
        range.map { index in
            ChatMessage(
                id: "New-\(index)", roomID: Self.room.id, senderID: index % 2 == 0 ? Self.user : "@other:example.org",
                senderName: index % 2 == 0 ? "Reader" : "Other", body: "New \(index)",
                timestamp: watched.addingTimeInterval(Double(index)))
        }
    }

    /// A conversation at its newest message.
    private func conversation(_ messages: [ChatMessage]? = nil, height: CGFloat = 700) async throws -> Harness {
        let messages = messages ?? Self.messages(0..<40)
        let harness = Harness(messages: messages, height: height)
        await settle(harness) { harness.cell(showing: messages[messages.count - 1].eventID) != nil }
        try #require(harness.still)
        return harness
    }

    /// Lets held motion run out.
    private func finish(_ harness: Harness) async -> Bool {
        harness.hold(at: nil)
        return await eventually { harness.still }
    }

    private func contentHeight(_ harness: Harness) -> CGFloat { harness.scrollView?.documentView?.frame.height ?? 0 }

    @Test(
        "New messages are in place at once while the list is drawn moving up to them in one piece and they fade in",
        arguments: [1, 3])
    func arrivalMovesTheList(count: Int) async throws {
        let harness = try await conversation()
        defer { harness.close() }
        let height = contentHeight(harness)
        harness.service.messages += arriving(0..<count)
        harness.hold(at: 0)
        let first = harness.travels()
        #expect(abs(harness.distanceFromBottom) < 1)
        #expect(Set(first.values.map(\.lag)) == [contentHeight(harness) - height])
        for index in 0..<count { #expect(first["New-\(index)"]?.opacity == 0) }
        #expect(first.filter { $0.key.hasPrefix("Message") }.allSatisfy { $0.value.opacity == 1 })
        // The rows that leave at the top are there until they have left.
        #expect(harness.drawn().faults.isEmpty, "\(harness.drawn().faults)")
        #expect(await finish(harness))
        #expect(abs(harness.distanceFromBottom) < 1)
    }

    enum FirstFrame: CaseIterable {
        case arrival, arrivalUnderTables, edit, reactionOverReplies, jump
    }

    @Test("The first frame of a change looks like the last one before it", arguments: FirstFrame.allCases)
    func motionStartsFromTheScreen(change: FirstFrame) async throws {
        var messages = Self.messages(0..<40)
        if change == .arrivalUnderTables {
            for index in 0..<40 {
                messages[index].formattedBody =
                    "<table><tr><th>Service</th><th>p95</th></tr><tr><td>Search \(index)</td><td>95 ms</td></tr></table>"
            }
        }
        if change == .reactionOverReplies { messages[37].replyCount = 2 }
        let harness = try await conversation(messages)
        defer { harness.close() }
        // Still off screen, but ordered in, so the window server composites it.
        harness.window.orderFrontRegardless()
        var before: [UInt8]?
        var unchanged = 0
        try #require(
            await eventually {
                let now = harness.screen()
                unchanged = now != nil && now == before ? unchanged + 1 : 0
                before = now
                return unchanged == 10
            })
        switch change {
        case .arrival, .arrivalUnderTables: harness.service.messages += arriving(0..<3)
        case .edit: harness.service.messages[37].body += "\nOne more line"
        case .reactionOverReplies:
            harness.service.messages[37].reactions = [Self.wideReaction]
        // Close enough to glide all the way, with its highlight still above the pane.
        case .jump: harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-27")
        }
        harness.hold(at: 0)
        #expect(await eventually(timeout: .seconds(1)) { harness.shows(before) })
        #expect(await finish(harness))
        #expect(await eventually { !harness.shows(before) })
    }

    enum GroundChange: CaseIterable {
        case reused, widened, named
    }

    // capability: app.themes
    @Test(
        "The ground is clear of the wallpaper under every row's words and face, whatever becomes of the row",
        arguments: GroundChange.allCases)
    func groundFollowsTheRow(change: GroundChange) async throws {
        let appearance = AppearanceStore()
        let saved = (appearance.density, appearance.chatWallpaper)
        defer { (appearance.density, appearance.chatWallpaper) = saved }
        appearance.density = .comfortable
        appearance.chatWallpaper = true
        // One person's, so a cell that goes on to another message finds its name and face where they were.
        var messages = Self.messages(0..<60)
        for index in messages.indices {
            messages[index].senderID = "@other:example.org"
            messages[index].senderName = "Other"
            // In one group, so the rows hold nothing but text.
            if change == .widened { messages[index].timestamp = messages[0].timestamp + Double(index) }
        }
        if change == .named {
            messages[59].formattedBody = "<a href=\"https://matrix.to/#/@k:example.org\">@k</a>"
        }
        let harness = Harness(messages: messages, width: 1_200)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: "Message-59") != nil }
        harness.window.orderFrontRegardless()
        #expect(await eventually { uncleared(harness) == [] })
        switch change {
        case .reused:
            for _ in 0..<12 { harness.scroll(toTop: harness.clip.bounds.minY - 250) }
        case .widened: harness.window.setContentSize(NSSize(width: 1_500, height: 700))
        case .named:
            // The names of the room's people land late.
            harness.service.members = [ChatUser(id: "@k:example.org", name: "Katherine Longworth-Montgomery")]
            let cell = try #require(harness.cell(showing: "Message-59"))
            #expect(
                await eventually {
                    harness.layout()
                    return Harness.views(in: cell.content).contains {
                        ($0 as? MessageTextView)?.string.contains("Longworth") == true
                    }
                })
        }
        await drainMainActor()
        #expect(uncleared(harness) == [])
    }

    // capability: app.themes
    @Test("The wallpaper goes on right beside a table wider than its card")
    func groundOfAWideTable() async throws {
        let appearance = AppearanceStore()
        let saved = appearance.chatWallpaper
        defer { appearance.chatWallpaper = saved }
        appearance.chatWallpaper = true
        let cells = (0..<14).map { "<td>A long heading \($0)</td>" }.joined()
        var message = Self.messages(0..<1)[0]
        message.formattedBody = "<table><tr>\(cells)</tr><tr>\(cells)</tr></table>"
        let harness = Harness(messages: [message], width: 1_400)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: message.eventID) != nil }
        harness.window.orderFrontRegardless()
        let cell = try #require(harness.cell(showing: message.eventID))
        let row = try #require(cell.superview as? TimelineRowView)
        try #require(Harness.views(in: cell.content).contains { $0 is TableTextView && $0.frame.width > 800 })
        #expect(
            await eventually {
                harness.hosting.displayIfNeeded()
                return row.patches.sublayers?.isEmpty == false
            })
        // As far past the card's edge as past any other's.
        let edge = (cell.bounds.width + ConversationGrid.rowWidth) / 2
        #expect(row.patches.sublayers?.allSatisfy { $0.frame.maxX < edge + 40 } == true)
    }

    /// The messages on screen with a line of text, or a face, on the wallpaper.
    private func uncleared(_ harness: Harness) -> [String] {
        harness.layout()
        harness.hosting.displayIfNeeded()
        CATransaction.flush()
        let shown = Harness.views(in: harness.clip).compactMap { $0 as? TimelineCell }
            .filter { $0.convert($0.bounds, to: harness.clip).intersects(harness.clip.bounds) }
        return shown.compactMap { cell -> String? in
            guard case .message(let entry)? = cell.entry?.kind, let row = cell.superview as? TimelineRowView else {
                return nil
            }
            var parts: [CGRect] = []
            for case let text as MessageTextView in Harness.views(in: cell.content) {
                guard let manager = text.layoutManager, let container = text.textContainer else { continue }
                manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
                    parts.append(text.convert(used, to: cell.content))
                }
            }
            // The face, or the time that shows in its place under the pointer.
            let column = (cell.bounds.width - ConversationGrid.rowWidth) / 2
            parts.append(CGRect(x: column + 24, y: entry.grouped ? 7 : 28, width: 28, height: entry.grouped ? 12 : 20))
            let clear = (row.patches.sublayers ?? []).map { cell.content.convert($0.frame, from: row) }
            return parts.allSatisfy { part in clear.contains { $0.contains(part) } } ? nil : entry.message.id
        }
    }

    enum Unwatched: CaseIterable {
        case opening, history, catchUp, readingAbove, scrolling, replaced, taller
    }

    @Test("What the reader doesn't watch happen is in place at once", arguments: Unwatched.allCases)
    func unwatchedChangeIsInPlace(change: Unwatched) async throws {
        let short = change == .history
        let harness =
            change == .opening
            ? Harness(messages: arriving(0..<30), height: 700)
            : try await conversation(Self.messages(short ? 36..<40 : 0..<40))
        defer { harness.close() }
        let rows = harness.rowCount
        switch change {
        case .opening: break
        case .history: harness.service.messages = Self.messages(30..<40)
        case .catchUp: harness.service.messages += Self.messages(40..<43)
        case .readingAbove:
            harness.scroll(toTop: harness.clip.bounds.minY - 60)
            harness.service.messages += arriving(0..<1)
        case .scrolling:
            NotificationCenter.default.post(
                name: NSScrollView.willStartLiveScrollNotification, object: harness.scrollView)
            harness.service.messages += arriving(0..<1)
        case .replaced:
            // A send confirmed under another ID.
            harness.service.messages[39...] = arriving(0..<1)[...]
        case .taller:
            harness.service.messages += arriving(0..<1).map {
                var message = $0
                message.body = String(repeating: "Line\n", count: 25)
                return message
            }
        }
        // A message taller than the pane leaves nothing on screen to move; it only fades in.
        #expect(change == .taller ? harness.travels().values.allSatisfy { $0.lag == 0 } : harness.still)
        #expect(change == .replaced || harness.rowCount > rows)
    }

    enum RowChange: CaseIterable {
        case reaction, edit, removal
    }

    @Test("A row that changes height is in place at once and its neighbors slide", arguments: RowChange.allCases)
    func changedRowMovesNeighbors(change: RowChange) async throws {
        let harness = try await conversation()
        defer { harness.close() }
        let height = contentHeight(harness)
        switch change {
        case .reaction:
            harness.service.messages[37].reactions = [Self.wideReaction]
        case .edit: harness.service.messages[37].body += "\nOne more line"
        case .removal: harness.service.messages.remove(at: 37)
        }
        harness.hold(at: 0)
        let first = harness.travels()
        let grown = contentHeight(harness) - height
        #expect(grown != 0)
        #expect(first["Message-36"]?.lag == grown)
        #expect(first["Message-38"]?.lag == 0)
        #expect(first["Message-39"]?.lag == 0)
        #expect(first.values.allSatisfy { $0.opacity == 1 })
        #expect(await finish(harness))
    }

    @Test("A deleted message's words are gone at once while the rows around it slide")
    func deletionClearsTheWords() async throws {
        var messages = Self.messages(0..<40)
        messages[37].body += "\nOne more line"
        let harness = try await conversation(messages)
        defer { harness.close() }
        harness.service.messages[36].body = "Edited"
        harness.service.messages[37].isRedacted = true
        harness.hold(at: 0)
        #expect(harness.travels()["Message-36"]?.lag != 0)
        #expect(harness.fading == ["Message-36"])
        #expect(await finish(harness))
    }

    @Test("Words deleted while their row still fades from an edit are gone at once", arguments: ["message", "quote"])
    func deletionEndsTheFade(of deleted: String) async throws {
        var messages = Self.messages(0..<40)
        messages[37].replyPreview = ChatReplyPreview(
            state: .ready, eventID: "$Message-1", senderID: "@bo:example.org", senderName: "Bo", body: "Quoted")
        let harness = try await conversation(messages)
        defer { harness.close() }
        harness.service.messages[37].body = "Edited"
        harness.hold(at: 0.03)
        try #require(harness.fading == ["Message-37"])
        if deleted == "message" {
            harness.service.messages[37].isRedacted = true
        } else {
            harness.service.messages[37].replyPreview?.isRedacted = true
        }
        #expect(harness.fading.isEmpty)
        #expect(await finish(harness))
    }

    @Test("While the reader is further up, a row that grows pushes the ones under it")
    func changedRowAboveNewest() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.scroll(toTop: try #require(harness.rowFrame(showing: "Message-32")).minY - Self.insets.top - 300)
        let before = try #require(harness.rowFrame(showing: "Message-32")).height
        harness.service.messages[32].reactions = [Self.wideReaction]
        harness.hold(at: 0)
        let first = harness.travels()
        let grown = try #require(harness.rowFrame(showing: "Message-32")).height - before
        #expect(grown > 0)
        #expect(first["Message-31"]?.lag == 0)
        #expect(first["Message-32"]?.lag == 0)
        #expect(first["Message-33"]?.lag == -grown)
        #expect(await finish(harness))
    }

    @Test("A message that comes during an arrival joins it from where the rows are drawn")
    func arrivalJoinsArrival() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        func drawn(_ id: String) -> CGFloat? {
            guard let row = harness.rowFrame(showing: id), let travel = harness.travels()[id] else { return nil }
            return row.minY - harness.clip.bounds.minY + travel.lag
        }
        harness.service.messages += arriving(0..<1)
        harness.hold(at: 0.03)
        let before = try ["Message-39", "New-0"].map { try #require(drawn($0)) }
        harness.service.messages += arriving(1..<2)
        let after = try ["Message-39", "New-0"].map { try #require(drawn($0)) }
        for (before, after) in zip(before, after) { #expect(abs(before - after) < 0.5) }
        #expect(await finish(harness))
    }

    @Test("Changes that together would move the rows by more than the pane are in place at once")
    func arrivalsPastThePaneLand() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.messages += arriving(0..<7)
        harness.hold(at: 0.01)
        try #require(!harness.still)
        harness.service.messages += arriving(7..<14)
        #expect(harness.still)
        #expect(harness.drawn().faults.isEmpty, "\(harness.drawn().faults)")
        #expect(await finish(harness))
        // The next one moves them again.
        harness.service.messages += arriving(14..<15)
        #expect(!harness.still)
        #expect(await finish(harness))
    }

    @Test("Changes within one frame count together")
    func arrivalsInOneFrame() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.messages += arriving(0..<7)
        harness.layout()
        harness.service.messages += arriving(7..<14)
        harness.layout()
        #expect(harness.still)
        #expect(harness.rowCount > 14)
        #expect(await finish(harness))
    }

    @Test("A jump to a message that isn't here leaves the rest moving")
    func jumpElsewhereKeepsMotion() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Elsewhere")
        harness.layout()
        harness.service.messages += arriving(0..<1)
        #expect(!harness.still)
        #expect(await finish(harness))
    }

    @Test("A change adds only to what is left of the one before")
    func arrivalAfterMostOfAnother() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.messages += arriving(0..<5)
        harness.hold(at: Motion.travelDuration * 0.7)
        try #require(!harness.still)
        harness.service.messages += arriving(5..<10)
        #expect(!harness.still)
        #expect(await finish(harness))
    }

    @Test("Messages in quick succession move the list as one piece in every frame")
    func quickArrivalsStayTogether() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        for index in 0..<4 {
            harness.service.messages += arriving(index..<index + 1)
            #expect(!harness.still)
            for _ in 0..<3 {
                let lags = harness.travels().values.map(\.lag)
                #expect(try #require(lags.max()) - (try #require(lags.min())) < 1, "\(lags)")
                #expect(harness.drawn().faults.isEmpty, "\(harness.drawn().faults)")
                let last = try #require(lags.max())
                #expect(
                    await eventually {
                        let lag = harness.travels().values.map(\.lag).max() ?? 0
                        return lag < last || lag == 0
                    })
            }
        }
        #expect(await finish(harness))
    }

    enum TakeOver: CaseIterable {
        case trackpad, wheel, keys, resize, zoom
    }

    @Test("A scroll, a resize or a zoom ends an arrival at once", arguments: TakeOver.allCases)
    func readerEndsArrival(by input: TakeOver) async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.messages += arriving(0..<1)
        harness.hold(at: 0.03)
        try #require(!harness.still)
        let scrollView = try #require(harness.scrollView)
        switch input {
        case .trackpad:
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        case .wheel:
            let event = try #require(
                CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0))
            scrollView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        case .keys: harness.scroll(toTop: harness.clip.bounds.minY - 100)
        case .resize: harness.window.setContentSize(NSSize(width: 500, height: 700))
        case .zoom:
            var fixture = harness.fixture(Self.room)
            fixture.zoom = 1.25
            harness.hosting.rootView = fixture
        }
        #expect(harness.still)
    }

    @Test("A mark fades in on its message and moves nothing; a scroll ends the fade")
    func markFadesIn() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        func pin(_ ids: [String]) {
            harness.service.rooms[0].pinnedEventIDs = ids
            harness.hosting.rootView = harness.fixture(harness.service.rooms[0])
        }
        let height = contentHeight(harness)
        pin(["Message-38"])
        #expect(harness.animating == ["Message-38"])
        #expect(harness.still)
        #expect(contentHeight(harness) == height)
        #expect(await eventually { harness.animating.isEmpty })
        // The highlight of a jump is there at once.
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-38")
        #expect(await eventually { Self.highlighted("Message-38", in: harness) })
        #expect(harness.animating.isEmpty)
        pin([])
        try #require(harness.animating == ["Message-38"])
        harness.scroll(toTop: harness.clip.bounds.minY - 10)
        #expect(harness.animating.isEmpty)
    }

    @Test("Someone reading on past messages that show no ticks fades nothing")
    func readingOnFadesNothing() async throws {
        var messages = Self.messages(0..<40)
        for index in 36..<40 { messages[index].senderID = "@other:example.org" }
        messages[37].readBy = ["@third:example.org"]
        let harness = try await conversation(messages)
        defer { harness.close() }
        messages[37].readBy = []
        messages[39].readBy = ["@third:example.org"]
        harness.service.messages = messages
        #expect(harness.animating.isEmpty)
    }

    @Test("A conversation opened during a change shows none of it", arguments: [true, false])
    func switchLeavesMotionBehind(arrival: Bool) async throws {
        let harness = try await conversation()
        defer { harness.close() }
        if arrival {
            harness.service.messages += arriving(0..<1)
        } else {
            harness.service.messages[38].body = "Edited"
        }
        try #require(!harness.animating.isEmpty)
        let other = ChatRoom(id: "!other:example.org", name: "Other")
        harness.service.rooms.append(other)
        harness.service.selectedRoomID = other.id
        harness.service.messages = Self.messages(0..<40, prefix: "Other")
        harness.hosting.rootView = harness.fixture(other)
        // At once: what was left of the change would be over in a moment.
        harness.layout()
        try #require(harness.cell(showing: "Other-39") != nil)
        #expect(harness.animating.isEmpty)
        #expect(harness.still)
    }

    enum ReactionChange: CaseIterable {
        case first, another, count
    }

    @Test(
        "A reaction the reader sees land eases in; one that lands under a scroll is there at once",
        arguments: ReactionChange.allCases, [true, false])
    func reactionEasesIn(change: ReactionChange, watched: Bool) async throws {
        var messages = Self.messages(0..<40)
        if change != .first { messages[38].reactions = [MessageReaction(key: "👍", count: 1, mine: false)] }
        let harness = try await conversation(messages)
        defer { harness.close() }
        if !watched {
            NotificationCenter.default.post(
                name: NSScrollView.willStartLiveScrollNotification, object: harness.scrollView)
        }
        messages[38].reactions =
            [MessageReaction(key: "👍", count: change == .count ? 2 : 1, mine: false)]
            + (change == .another ? [MessageReaction(key: "🎉", count: 1, mine: false)] : [])
        harness.service.messages = messages
        let first = try #require(harness.picture(of: "Message-38"))
        // The same row, opened with the reaction in it.
        let other = try await conversation(messages)
        defer { other.close() }
        let final = try #require(other.picture(of: "Message-38"))
        #expect((first == final) != watched)
        #expect(await eventually { harness.picture(of: "Message-38") == final })
    }

    @Test("A row fades over when its counts push the replies under them to another line", arguments: [2, 1000])
    func wrappedReactionsFade(count: Int) async throws {
        var messages = Self.messages(0..<40)
        messages[37].replyCount = 2
        messages[37].reactions = ["👍", "🎉", "❤️", "🚀", "👀", "🔥", "🙏", "😄"].map {
            MessageReaction(key: $0, count: 1, mine: false)
        }
        let harness = try await conversation(messages)
        defer { harness.close() }
        let height = contentHeight(harness)
        for index in messages[37].reactions.indices { messages[37].reactions[index].count = count }
        harness.service.messages = messages
        #expect(harness.fading == (count == 1000 ? ["Message-37"] : []))
        #expect((contentHeight(harness) > height) == (count == 1000))
        #expect(await finish(harness))
    }

    @Test("With Reduce Motion a new message still fades in, but nothing slides or rolls")
    func reduceMotionOnlyFades() async throws {
        var messages = Self.messages(0..<40)
        messages[36].reactions = [MessageReaction(key: "👍", count: 1, mine: false)]
        let harness = try await conversation(messages)
        defer { harness.close() }
        try await reducingMotion {
            harness.service.messages += arriving(0..<1)
            harness.hold(at: 0)
            let first = harness.travels()
            #expect(first["New-0"]?.opacity == 0)
            #expect(first.values.allSatisfy { $0.lag == 0 })
            #expect(await finish(harness))
            harness.service.messages[38].reactions = [MessageReaction(key: "👍", count: 1, mine: false)]
            #expect(harness.travels().values.allSatisfy { $0.lag == 0 })
            harness.service.messages[36].reactions[0].count = 2
            let counted = harness.picture(of: "Message-36")
            let other = try await conversation(harness.service.messages)
            defer { other.close() }
            #expect(counted == other.picture(of: "Message-36"))
        }
    }

    @Test("With Reduce Motion a message goes on fading in when the next one comes; a scroll ends it")
    func reduceMotionFadesOverlap() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        try await reducingMotion {
            harness.service.messages += arriving(0..<1)
            harness.hold(at: 0.03)
            let before = try #require(harness.travels()["New-0"]?.opacity)
            try #require(before < 1)
            harness.service.messages += arriving(1..<2)
            #expect(harness.travels()["New-0"]?.opacity == before)
            harness.scroll(toTop: harness.clip.bounds.minY - 10)
            #expect(harness.still)
        }
    }

    @Test("A reaction still growing leaves none of it to the message that takes its cell")
    func recycledReactionIsWhole() async throws {
        var messages = Self.messages(0..<120)
        // Cells go to rows of their kind, so all have reactions from the start.
        let both = ["👍", "🎉"].map { MessageReaction(key: $0, count: 1, mine: false) }
        for index in 0..<120 { messages[index].reactions = index == 119 ? [both[0]] : both }
        let harness = try await conversation(messages)
        defer { harness.close() }
        harness.service.messages[119].reactions = both
        try #require(harness.picture(of: "Message-119") != nil)
        let cell = try #require(harness.cell(showing: "Message-119"))
        var top = harness.clip.bounds.minY
        while cell.entry?.id == "Message-119" || cell.window == nil, top > 1000 {
            // Fast enough that the reaction is still growing when the cell goes to another message.
            top -= 100
            harness.scroll(toTop: top)
            // The table hands on the cells of rows that left only once the main thread goes on.
            await Task.yield()
        }
        guard case .message(let entry) = cell.entry?.kind else {
            Issue.record("No message took the cell")
            return
        }
        try #require(entry.message.eventID != "Message-119", "The table kept the cell")
        let shown = harness.picture(of: entry.message.eventID)
        // The same message, in a cell of its own.
        let other = try await conversation(messages)
        defer { other.close() }
        other.scroll(toTop: top)
        let settled = try #require(other.picture(of: entry.message.eventID))
        #expect(shown == settled)
    }

    @Test("A jump during an arrival takes none of it to the rows it lands on")
    func jumpLeavesArrivalBehind() async throws {
        let harness = try await conversation(Self.messages(0..<120))
        defer { harness.close() }
        harness.service.messages += arriving(0..<1)
        harness.hold(at: 0.03)
        try #require(!harness.still)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-20")
        let landed = harness.travels()
        #expect(landed["Message-20"] != nil)
        #expect(landed.values.allSatisfy { $0.opacity == 1 })
        // Only the jump itself moves them, all alike.
        #expect(Set(landed.values.map { $0.lag.rounded() }).count == 1)
        #expect(await finish(harness))
    }

    @Test("A jump and an arrival at once both end in their places, with no gap on the way", arguments: [true, false])
    func jumpMeetsArrival(jumpFirst: Bool) async throws {
        let harness = try await conversation(Self.messages(0..<120))
        defer { harness.close() }
        if jumpFirst {
            VoiceOver.listen()
            defer { VoiceOver.done() }
            try await jumpToRecent(harness)
            harness.hold(at: 0.03)
            try #require(harness.drawn().lag != 0)
            harness.hold(at: nil)
            harness.service.messages += arriving(0..<1)
        } else {
            harness.service.messages += arriving(0..<1)
            harness.hold(at: 0.03)
            try #require(!harness.still)
            harness.hold(at: nil)
            harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-100")
        }
        harness.layout()
        func middle() -> CGFloat? {
            harness.cell(showing: "Message-100").map { $0.convert($0.bounds, to: nil).midY }
        }
        let landed = middle()
        var frames: [(lag: CGFloat, faults: [String])] = []
        #expect(
            await eventually {
                harness.layout()
                frames.append(harness.drawn())
                return frames.last?.lag == 0 && harness.still
            })
        #expect(frames.flatMap(\.faults).isEmpty, "\(frames.filter { !$0.faults.isEmpty }.prefix(3))")
        if jumpFirst {
            #expect(abs(harness.distanceFromBottom) < 1)
            #expect(harness.cell(showing: "New-0") != nil)
        } else {
            #expect(abs(try #require(landed) - (harness.composerTop + harness.headerBottom) / 2) <= 1)
            #expect(middle() == landed)
        }
    }

    @Test("A jump that comes with a change is all that moves the rows")
    func jumpInTheSameUpdate() async throws {
        let harness = try await conversation()
        defer { harness.close() }
        harness.service.messages[33].reactions = [MessageReaction(key: "👍", count: 1, mine: false)]
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-27")
        let reacted = try #require(harness.picture(of: "Message-33"))
        harness.hold(at: 0)
        let glide = harness.drawn().lag
        #expect(glide != 0)
        #expect(harness.travels().values.allSatisfy { abs($0.lag - glide) < 1 }, "\(glide) \(harness.travels())")
        #expect(harness.drawn().faults.isEmpty, "\(harness.drawn().faults)")
        #expect(await finish(harness))
        // The same row, opened with the reaction in it.
        let other = try await conversation(harness.service.messages)
        defer { other.close() }
        #expect(other.picture(of: "Message-33") == reacted)
    }

    /// The pane closed and opened again, as from the replies bar, or moved between the side and the overlay.
    @Test("A thread opened again after landing on a jumped-to reply returns to where the reader was")
    func threadJumpUsedOnce() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let harness = Harness(width: 400, height: 600)
        defer { harness.close() }
        let thread = HistoryTimeline(noHandle: .init())
        thread.onPage = { true }
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: thread, rootID: root.eventID, sessionID: UUID(),
            selectionID: UUID(), threadID: UUID())
        harness.service.threadMessages = [root] + Self.messages(1..<60, prefix: "Reply")
        harness.service.jump = MessageJump(
            roomID: Self.room.id, eventID: "Reply-10", threadRootID: root.eventID, opensThread: true)
        var pane = harness.fixture(Self.room)
        pane.thread = true
        pane.threadRootID = root.eventID
        harness.hosting.rootView = pane
        await settle(harness) { Self.highlighted("Reply-10", in: harness) }
        harness.scroll(toTop: harness.clip.bounds.minY + 1_500)
        let reading = try #require(harness.firstVisibleBody)
        let before = try #require(harness.top(of: reading))
        try #require(harness.top(of: "Reply 10").map { $0 > harness.headerBottom } ?? true)
        // A pane of its own, as the app builds one each time.
        pane.timeline = 1
        harness.hosting.rootView = pane
        await settle(harness) { harness.top(of: reading) != nil }
        #expect(abs(try #require(harness.top(of: reading)) - before) < 0.5)
    }

    @Test("Switching from Thread A to Thread B keeps Thread A's remembered position intact")
    func threadSwitchPreservesRememberedPosition() async throws {
        var rootA = Self.messages(0..<1, prefix: "RootA")[0]
        rootA.id = "$rootA"
        var rootB = Self.messages(0..<1, prefix: "RootB")[0]
        rootB.id = "$rootB"
        let harness = Harness(width: 400, height: 600)
        defer { harness.close() }
        let threadA = HistoryTimeline(noHandle: .init())
        threadA.onPage = { true }
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: threadA, rootID: rootA.eventID, sessionID: UUID(),
            selectionID: UUID(), threadID: UUID())
        let repliesA = Self.messages(1..<60, prefix: "ReplyA")
        harness.service.threadMessages = [rootA] + repliesA
        var pane = harness.fixture(Self.room)
        pane.thread = true
        pane.threadRootID = rootA.eventID
        harness.hosting.rootView = pane
        await settle(harness) { harness.top(of: "ReplyA 59") != nil }
        harness.scroll(toTop: harness.clip.bounds.minY - 1_200)
        // First message whose row intersects the viewport below the header, matching TimelineTableCoordinator.visible.
        let readingA = try #require(
            repliesA.first { reply in
                guard let cell = harness.cell(showing: reply.eventID) else { return false }
                return cell.convert(cell.bounds, to: nil).minY < harness.headerBottom
            })
        let expectedEventID = readingA.eventID

        // Switch service to Thread B before SwiftUI dismantles Thread A's table.
        let threadB = HistoryTimeline(noHandle: .init())
        threadB.onPage = { true }
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: threadB, rootID: rootB.eventID,
            sessionID: harness.service.notificationSessionID, selectionID: harness.service.timelineSelectionID,
            threadID: UUID())
        harness.service.threadMessages = [rootB] + Self.messages(1..<60, prefix: "ReplyB")
        pane.threadRootID = rootB.eventID
        harness.hosting.rootView = pane
        await settle(harness) { harness.top(of: "ReplyB 59") != nil }

        let keyA = TimelineMemory.Key(
            sessionID: harness.service.notificationSessionID, roomID: Self.room.id, threadRootID: rootA.eventID)
        defer { TimelineMemory.positions[keyA] = nil }
        #expect(TimelineMemory.positions[keyA]?.eventID == expectedEventID)
    }

    @Test("A jumped-to reply that arrives late lands as it arrives: centred, highlighted then, and the jump used")
    func lateReplyLands() async throws {
        var root = Self.messages(0..<1, prefix: "Root")[0]
        root.id = root.eventID
        let harness = Harness(width: 400, height: 600)
        defer { harness.close() }
        let thread = HistoryTimeline(noHandle: .init())
        thread.onPage = { true }
        harness.service.configureMessageActionsForChecks(
            client: harness.client, main: harness.timeline, thread: thread, rootID: root.eventID, sessionID: UUID(),
            selectionID: UUID(), threadID: UUID())
        harness.service.threadMessages = [root] + Self.messages(30..<60, prefix: "Reply")
        harness.service.jump = MessageJump(
            roomID: Self.room.id, eventID: "Reply-20", threadRootID: root.eventID, opensThread: true)
        var pane = harness.fixture(Self.room)
        pane.thread = true
        pane.threadRootID = root.eventID
        harness.hosting.rootView = pane
        await settle(harness) { harness.top(of: "Reply 59") != nil }
        #expect(harness.service.jump?.eventID(inThread: root.eventID) == "Reply-20")
        // An older page brings it, far from both ends.
        harness.service.threadMessages = [root] + Self.messages(1..<60, prefix: "Reply")
        await settle(harness) { Self.highlighted("Reply-20", in: harness) }
        #expect(Self.highlighted("Reply-20", in: harness))
        let cell = try #require(harness.cell(showing: "Reply-20"))
        let row = cell.convert(cell.bounds, to: nil)
        #expect(abs(row.midY - (harness.composerTop + harness.headerBottom) / 2) <= 2)
        #expect(harness.service.jump?.eventID(inThread: root.eventID) == nil)
    }

    @Test("A pane taken away before its landing is reported leaves the jump for the pane that comes next")
    func detachedPaneLeavesJump() async throws {
        let harness = Harness(messages: Self.messages(0..<80))
        defer { harness.close() }
        await settle(harness)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Message-10")
        // The layout that lands it queues the report; the pane goes before the report runs.
        harness.layout()
        #expect(harness.top(of: "Message 10") != nil)
        harness.window.contentView = nil
        await drainMainActor()
        #expect(harness.service.jump?.eventID(inThread: nil) == "Message-10")
    }

    /// Whether the row of `eventID` is on screen with its jump highlight.
    private static func highlighted(_ eventID: String, in harness: Harness) -> Bool {
        Harness.views(in: harness.hosting).contains { view in
            guard let cell = view as? TimelineCell, cell.window != nil, case .message(let entry) = cell.entry?.kind
            else { return false }
            return entry.message.eventID == eventID && entry.highlighted
        }
    }

    // capability: message.react.picker
    // capability: message.copy-text
    @Test("A message at rest offers its whole menu, its VoiceOver actions and the emoji picker")
    func restingRowActions() async throws {
        let harness = Harness(
            messages: Self.messages(0..<5).map {
                var message = $0
                message.id = "$" + message.id
                return message
            })
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 4") != nil }
        let text = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }.first { $0.string == "Message 4" })
        var row: NSView? = text
        while let view = row, !(view is TimelineCell) { row = view.superview }
        let host = try #require(row)
        let frame = host.convert(host.bounds, to: nil)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: NSPoint(x: frame.maxX - 40, y: frame.midY), modifierFlags: [],
                timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(host.menu(for: event))
        #expect(
            menu.items.map(\.title).filter { !$0.isEmpty } == [
                "Add reaction…", "Reply in thread", "Reply", "Save for later", "Copy text", "Copy link",
                "Copy direct link",
            ])
        #expect(
            host.accessibilityCustomActions()?.map(\.name) == ["Reply in thread", "Add reaction", "Save for later"])
        // The text's own menu carries the same commands under its copy item.
        #expect(text.menu(for: event)?.items.map(\.title).contains("Reply in thread") == true)
        let reaction = try #require(menu.items.first { $0.title == "Add reaction…" })
        _ = reaction.target?.perform(reaction.action, with: reaction)
        guard case .emoji(let pick) = harness.popovers.current?.kind else {
            Issue.record("No emoji picker")
            return
        }
        pick.action("🎉")
        #expect(await eventually { harness.timeline.reactions.all == ["🎉 $Message-4"] })
    }

    @Test("Flipping pin permission or thread action context never wipes cached row heights or re-measures rows")
    func actionContextAndPinPermissionDoNotRemeasureRows() async throws {
        let harness = Harness(messages: Self.actionable(0..<20))
        defer { harness.close() }
        harness.window.orderFrontRegardless()
        var fixture = harness.fixture(Self.room)
        fixture.onTogglePin = { _ in }
        harness.hosting.rootView = fixture
        await settle(harness) { harness.cell(showing: "$Message-19") != nil }
        // Let background prefetch finish measuring every row so later measurements are strictly from our mutations.
        var passes = 0
        let counter = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { _, _ in MainActor.assumeIsolated { passes += 1 } }
        CFRunLoopAddObserver(CFRunLoopGetMain(), counter, .commonModes)
        defer { CFRunLoopObserverInvalidate(counter) }
        for _ in 0..<10 {
            let check = Date()
            let start = passes
            _ = await eventually { passes >= start + 6 }
            if !(await performanceMessages(since: check).contains { $0.message.hasPrefix("interval=rows.measure ") }) {
                break
            }
        }

        let since = Date()
        // Flip pin permission as loadPinPermission does asynchronously.
        fixture.canPinMessages = true
        harness.hosting.rootView = fixture
        harness.layout()
        // Mutate messageActionContext as opening and closing a thread does.
        harness.service.setMessageActionThread(rootID: "$Message-19")
        harness.layout()
        harness.service.setMessageActionThread(rootID: nil)
        harness.layout()
        let settledStart = passes
        _ = await eventually { passes >= settledStart + 6 }

        let measured = await performanceMessages(since: since).filter {
            $0.message.hasPrefix("interval=rows.measure ")
        }
        #expect(measured.isEmpty, "Unexpected row re-measurements: \(measured.map(\.message))")

        // The context menu still reflects the live pin permission without having rebuilt rows.
        let cell = try #require(harness.cell(showing: "$Message-19"))
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let pinItem = try #require(cell.menu(for: event)?.items.first { $0.title == "Pin to conversation" })
        #expect(pinItem.isEnabled)
        fixture.canPinMessages = false
        harness.hosting.rootView = fixture
        harness.layout()
        let disabledPin = try #require(cell.menu(for: event)?.items.first { $0.title == "Pin to conversation" })
        #expect(!disabledPin.isEnabled)
    }
}

extension TimelineHostedTests {
    private static func actionable(_ range: Range<Int>) -> [ChatMessage] {
        messages(range).map {
            var message = $0
            message.id = "$" + message.id
            return message
        }
    }

    /// Hovers the middle of a message's text, as the pointer would, and returns the text view.
    private func hover(_ harness: Harness, _ body: String) throws -> MessageTextView {
        let text = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }.first {
                $0.string.hasPrefix(body) && $0.window != nil
            })
        let frame = text.convert(text.bounds, to: nil)
        harness.point(at: NSPoint(x: frame.midX, y: frame.midY))
        harness.layout()
        return text
    }

    private func toolbar(_ harness: Harness) -> TimelineToolbarView? {
        harness.scrollView?.subviews.lazy.compactMap { $0 as? TimelineToolbarView }.first { !$0.isHidden }
    }

    /// The hovered message's buttons, once the pointer has stayed on it.
    private func shownToolbar(_ harness: Harness) async throws -> TimelineToolbarView {
        _ = await eventually { toolbar(harness) != nil }
        harness.layout()
        return try #require(toolbar(harness))
    }

    /// Scrolls up to a message and leaves it `gap` under the header.
    private func reach(_ eventID: String, in harness: Harness, below gap: CGFloat) throws {
        while harness.rowFrame(showing: eventID) == nil, harness.clip.bounds.minY > -Self.insets.top {
            harness.scroll(toTop: harness.clip.bounds.minY - 150)
        }
        let row = try #require(harness.rowFrame(showing: eventID))
        harness.scroll(toTop: row.minY - Self.insets.top - gap)
    }

    /// Where the buttons are, in the window.
    private func frame(_ toolbar: TimelineToolbarView) throws -> NSRect {
        try #require(toolbar.superview).convert(toolbar.buttons, to: nil)
    }

    private func rowFrame(_ harness: Harness, _ eventID: String) throws -> NSRect {
        let cell = try #require(harness.cell(showing: eventID))
        return cell.convert(cell.bounds, to: nil)
    }

    private func hovered(_ harness: Harness) -> [String?] {
        Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }
            .filter { $0.window != nil && $0.row?.hovered == true }.map(\.entry?.id)
    }

    /// Messages with the last few by one sender in one group, each a single short line.
    private static func grouped() -> [ChatMessage] {
        var messages = actionable(0..<30)
        for index in 26..<30 {
            messages[index].senderID = "@group:example.org"
            messages[index].senderName = "Group"
            messages[index].timestamp = messages[26].timestamp.addingTimeInterval(Double(index - 26) * 5)
        }
        return messages
    }

    /// Moves the pointer in a straight line, `step` points at a time.
    private func move(_ harness: Harness, from start: NSPoint, to end: NSPoint, step: CGFloat = 12) {
        let steps = Int((max(abs(end.x - start.x), abs(end.y - start.y)) / step).rounded(.up))
        for step in 0...steps {
            let part = CGFloat(step) / CGFloat(steps)
            harness.point(
                at: NSPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part))
        }
        harness.layout()
    }

    @Test("Hovering a message shows its buttons inside its own row, and no row moves or changes height")
    func hoverKeepsRowsStill() async throws {
        var messages = Self.actionable(0..<30)
        messages[27].reactions = [MessageReaction(key: "👍", count: 2, mine: true, senders: [Self.user, "@b:x"])]
        messages[27].replyCount = 3
        messages[28].isEdited = true
        // Tall enough that the newest rows are all on screen above the composer, and so measured.
        let harness = Harness(messages: messages, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        // The newest rows, on screen and so measured.
        func heights() -> [CGFloat] {
            (table.numberOfRows - 7..<table.numberOfRows).map { table.rect(ofRow: $0).height }
        }
        let bodies = ["Message 27", "Message 28", "Message 29"]
        let before = heights()
        let tops = bodies.map(harness.top)
        for body in bodies {
            let text = try hover(harness, body)
            var cell: NSView? = text
            while let view = cell, !(view is TimelineCell) { cell = view.superview }
            let row = try #require(cell as? TimelineCell)
            let frame = row.convert(row.bounds, to: nil)
            let bar = try self.frame(await shownToolbar(harness))
            #expect(frame.insetBy(dx: 0, dy: -0.5).contains(bar), "\(body): \(bar) in \(frame)")
            // The hovered row lays out at the height it was measured at without hover.
            #expect(abs(row.height(width: row.bounds.width) - row.bounds.height) < 0.5, "\(body)")
        }
        await drainMainActor()
        harness.layout()
        #expect(heights() == before)
        // On the pixel grid: converting a frame to the window leaves rounding far below a pixel.
        func pixels(_ tops: [CGFloat?]) -> [CGFloat?] { tops.map { $0.map { ($0 * 2).rounded() } } }
        #expect(pixels(bodies.map(harness.top)) == pixels(tops))
        // Leaving the timeline takes the toolbar with it.
        harness.point(at: nil)
        #expect(toolbar(harness) == nil)
    }

    // capability: conversation.system-events
    @Test("Hovering a system notice row never shows the message hover toolbar")
    func systemNoticeHasNoHoverToolbar() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var notice = ChatMessage(
            id: "$sys", roomID: Self.room.id, senderID: "@dmitry:example.org", senderName: "Dmitry",
            body: "Dmitry invited Alexey", timestamp: base.addingTimeInterval(10), kind: ChatMessage.systemKind)
        notice.systemEvent = RoomSystemEvent(
            kind: .invited, actorID: "@dmitry:example.org", actorName: "Dmitry",
            targetID: "@alexey:example.org", targetName: "Alexey")
        let messages = [
            ChatMessage(
                id: "$m1", roomID: Self.room.id, senderID: "@dmitry:example.org", senderName: "Dmitry",
                body: "Hello channel", timestamp: base),
            notice,
        ]
        let harness = Harness(messages: messages, height: 360)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Hello channel") != nil }

        // Hovering the real message shows the toolbar; moving onto the system notice clears it.
        _ = try hover(harness, "Hello channel")
        _ = try await shownToolbar(harness)
        let noticeCell = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                $0.identifier?.rawValue == "timeline-system" && $0.window != nil
            })
        let frame = noticeCell.convert(noticeCell.bounds, to: nil)
        harness.point(at: NSPoint(x: frame.midX, y: frame.midY))
        harness.layout()
        #expect(toolbar(harness) == nil)
        // PaneReport excludes system notices so viewing only a notice never marks offscreen messages above it as read.
        await settle(harness) { !harness.reports.isEmpty }
        let report = try #require(harness.reports.last)
        #expect(report.newestInView == "$m1" && report.laidOut == "$m1")
    }

    @Test(
        "A message's band and buttons fade as the pointer leaves; when the rows move instead, the buttons go at once",
        .enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func hoverFades() async throws {
        let harness = Harness(messages: Self.actionable(0..<80), height: 560)
        harness.window.orderFrontRegardless()
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 79") != nil && harness.still }
        let text = try hover(harness, "Message 79")
        let line = text.convert(text.bounds, to: nil)
        // Between the text and the buttons.
        let band = NSRect(x: line.midX, y: line.midY, width: 4, height: 4)
        let buttons = try frame(try await shownToolbar(harness))
        /// How bright the band is, and how far the buttons stand out from it.
        func look() -> [CGFloat] {
            guard let image = composited([harness.window]) else { return [0, 0] }
            let level = brightness(image, harness, in: band)
            return [level, abs(brightness(image, harness, in: buttons) - level)]
        }
        func settled() async -> [CGFloat] {
            var last = look()
            var same = 0
            _ = await eventually {
                let now = look()
                same = now == last ? same + 1 : 0
                last = now
                return same == 5
            }
            return last
        }
        harness.point(at: nil)
        _ = await eventually { look()[1] < 0.002 }
        let rest = await settled()
        /// Which of the two were seen part of the way out.
        func passed(_ leave: () throws -> Void) async throws -> [Bool] {
            _ = try hover(harness, "Message 79")
            _ = try await shownToolbar(harness)
            _ = await eventually { look()[1] > rest[1] + 0.01 }
            let lit = await settled()
            try leave()
            #expect(toolbar(harness) == nil, "Buttons on their way out take no clicks")
            var part = [false, false]
            _ = await eventually {
                let now = look()
                for i in part.indices {
                    let left = (now[i] - rest[i]) / (lit[i] - rest[i])
                    part[i] = part[i] || (0.15...0.9).contains(left)
                }
                return now == rest
            }
            return part
        }
        // A busy machine can miss every frame of one fade.
        var seen = [false, false]
        for _ in 0..<5 where seen != [true, true] {
            seen = zip(seen, try await passed { harness.point(at: nil) }).map { $0 || $1 }
        }
        #expect(seen == [true, true])

        for _ in 0..<3 {
            let scrolled = try await passed {
                NotificationCenter.default.post(
                    name: NSScrollView.willStartLiveScrollNotification, object: harness.scrollView)
            }
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: harness.scrollView)
            #expect(!scrolled[1], "Buttons left over rows that scroll")

            let start = harness.clip.bounds.minY
            let moved = try await passed {
                _ = try hover(harness, "Message 78")
                harness.scroll(toTop: start - 1)
            }
            harness.scroll(toTop: start)
            #expect(!moved[1], "Buttons left over rows that move once the pointer is on another")
        }
    }

    /// How bright `rect`, a frame in the window, is on average in `image` of it.
    private func brightness(_ image: CGImage, _ harness: Harness, in rect: NSRect) -> CGFloat {
        let scale = CGFloat(image.width) / harness.window.frame.width
        let place = NSRect(
            x: rect.minX * scale, y: (harness.hosting.bounds.height - rect.maxY) * scale, width: rect.width * scale,
            height: rect.height * scale)
        guard let part = image.cropping(to: place.integral) else { return 0 }
        let bitmap = NSBitmapImageRep(cgImage: part)
        var sum: CGFloat = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh { sum += bitmap.colorAt(x: x, y: y)?.brightnessComponent ?? 0 }
        }
        return (sum / CGFloat(bitmap.pixelsWide * bitmap.pixelsHigh) * 1000).rounded() / 1000
    }

    @Test("Live scrolling clears hover immediately and suppresses toolbar churn until momentum ends")
    func liveScrollSuspendsHover() async throws {
        let harness = Harness(messages: Self.actionable(0..<80), height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 79") != nil }
        let scrollView = try #require(harness.scrollView)
        _ = try hover(harness, "Message 79")
        _ = try await shownToolbar(harness)

        let mid = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: nil)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        #expect(toolbar(harness) == nil)

        for _ in 0..<6 {
            harness.scroll(toTop: max(0, harness.clip.bounds.minY - 60))
            harness.point(at: mid)
            harness.layout()
            #expect(toolbar(harness) == nil)
        }

        // Slow enough that buttons waiting to appear would have.
        var churned = false
        let slow = ContinuousClock.now
        _ = await eventually {
            harness.scroll(toTop: max(0, harness.clip.bounds.minY - 1))
            harness.point(at: mid)
            harness.layout()
            churned = churned || toolbar(harness) != nil || !hovered(harness).isEmpty
            return slow.duration(to: .now) > .seconds(ToolbarCorridor.settle * 3)
        }
        #expect(!churned)

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        harness.point(at: mid)
        #expect(toolbar(harness) == nil, "The buttons wait for the pointer to settle here too")
        _ = try await shownToolbar(harness)
    }

    @Test("Live window resize keeps visible message text views mounted, preserves selection, and settles scrolled rows")
    func liveResizePreservesVisibleCellsAndSelection() async throws {
        let messages = (0..<80).map { i in
            let body =
                i % 4 == 0
                ? "Message \(i) with a longer wrapped sentence so narrowing the window changes its line count cleanly."
                : "Message \(i)"
            return ChatMessage(
                id: "$m\(i)", roomID: Self.room.id, senderID: "@a:x", senderName: "Alice",
                body: body, timestamp: Date(timeIntervalSince1970: Double(i) * 60))
        }
        let harness = Harness(messages: messages, width: 900, height: 640)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 79") != nil }
        let textView = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }
                .first { $0.string == "Message 79" })
        let selection = NSRange(location: 0, length: 7)
        harness.window.makeFirstResponder(textView)
        textView.setSelectedRange(selection)

        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: harness.window)
        for width in stride(from: CGFloat(860), through: 560, by: -30) {
            harness.window.setContentSize(NSSize(width: width, height: 640))
            harness.layout()
            #expect(textView.window === harness.window)
            #expect(textView.selectedRange() == selection)
        }
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: harness.window)
        harness.layout()
        #expect(textView.window === harness.window)
        #expect(textView.selectedRange() == selection)

        // Scrolling into previously offscreen wrapped rows after resize settles them to the new width without misfit.
        harness.scroll(toTop: max(0, harness.clip.bounds.minY - 600))
        harness.layout()
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        for row in Range(table.rows(in: harness.clip.bounds)) ?? 0..<0 {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell,
                case .message = cell.entry?.kind
            else { continue }
            #expect(abs(ceil(cell.height(width: cell.bounds.width)) - cell.frame.height) <= 1)
        }
    }

    @Test("In a wide pane the buttons end at the column's edge, over the end of the text")
    func toolbarAtColumnEdge() async throws {
        let harness = Harness(messages: Self.actionable(0..<30), width: 1_200, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        // Past the rows' 20 pt inset, so the last icon rather than the air around it lines up with the text's edge.
        func barEdge() async throws -> CGFloat {
            _ = try hover(harness, "Message 29")
            return try frame(await shownToolbar(harness)).maxX
        }
        #expect(abs(try await barEdge() - ((1_200 + ConversationGrid.rowWidth) / 2 - 14)) < 1)
        harness.window.setContentSize(NSSize(width: 1_500, height: 560))
        harness.layout()
        #expect(abs(try await barEdge() - ((1_500 + ConversationGrid.rowWidth) / 2 - 14)) < 1)
    }

    enum FirstLine: CaseIterable {
        case short, shortAboveLong, senderAboveLong, long, code, quote, longSender
    }

    @Test(
        "The buttons share a row's first line where it has room, and hang on the row's top edge where it doesn't",
        arguments: FirstLine.allCases)
    func toolbarKeepsClear(of line: FirstLine) async throws {
        let long = String(repeating: "word ", count: 60)
        var messages = Self.grouped()
        switch line {
        case .short: break
        case .shortAboveLong: messages[28].body = "Short\n" + long
        case .senderAboveLong:
            messages[28].senderID = "@sam:example.org"
            messages[28].senderName = "Sam"
            messages[28].body = long
        case .long: messages[28].body = long
        case .code: messages[28].formattedBody = "<pre><code>let x = 1</code></pre>"
        case .quote:
            messages[28].replyToID = "$Message-1"
            messages[28].replyPreview = ChatReplyPreview(
                state: .ready, eventID: "$Message-1", senderID: "@bo:example.org", senderName: "Bo", body: "Hi")
        case .longSender:
            messages[28].senderID = "@sam:example.org"
            messages[28].senderName = "Sam Whose Name Goes On And On Across The Whole Of The Conversation"
        }
        let harness = Harness(messages: messages, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let row = try rowFrame(harness, "$Message-28")
        harness.point(at: NSPoint(x: row.midX, y: row.midY))
        let bar = try frame(await shownToolbar(harness))
        switch line {
        case .short, .shortAboveLong, .senderAboveLong:
            #expect(row.insetBy(dx: 0, dy: -0.5).contains(bar), "\(bar) in \(row)")
        case .long, .code, .quote, .longSender:
            // Down to the first line, never over it.
            let inset: CGFloat = line == .longSender ? 20 : 8
            #expect(bar.maxY > row.maxY && bar.minY >= row.maxY - inset - 0.5, "\(bar) on \(row)")
        }
    }

    @Test("The highlight follows the pointer at once; the buttons wait until it stays on a message, and leave at once")
    func buttonsWaitForThePointer() async throws {
        let harness = Harness(messages: Self.grouped(), height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        for index in 26..<30 {
            let row = try rowFrame(harness, "$Message-\(index)")
            harness.point(at: NSPoint(x: row.midX, y: row.midY))
            #expect(hovered(harness) == ["$Message-\(index)"])
            #expect(toolbar(harness) == nil, "None flash by on the way")
        }
        let bar = try frame(await shownToolbar(harness))
        #expect(try rowFrame(harness, "$Message-29").insetBy(dx: 0, dy: -0.5).contains(bar))
        let row = try rowFrame(harness, "$Message-27")
        harness.point(at: NSPoint(x: row.midX, y: row.midY))
        #expect(toolbar(harness) == nil && hovered(harness) == ["$Message-27"])
    }

    @Test("A pointer that drifts onto the next message on its way to the buttons keeps them, and its click presses one")
    func driftKeepsTheButtons() async throws {
        let harness = Harness(messages: Self.grouped(), width: 900, height: 560)
        defer { harness.close() }
        // Ordered in, still off every screen: a window that isn't takes no clicks.
        harness.window.orderFrontRegardless()
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let row = try rowFrame(harness, "$Message-27")
        let start = NSPoint(x: row.minX + 100, y: row.midY)
        harness.point(at: start)
        let shown = try await shownToolbar(harness)
        let bar = try frame(shown)
        // Below the first emoji, over the next message, whose click it is until the pointer comes here for the buttons.
        let below = NSPoint(x: bar.minX + 16, y: row.minY - 12)
        func takesClick() -> Bool { harness.hosting.hitTest(below)?.isDescendant(of: shown) == true }
        #expect(!takesClick())
        move(harness, from: start, to: below)
        #expect(hovered(harness) == ["$Message-27"])
        #expect(takesClick())
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            await drainMainActor()
            harness.window.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: below, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        #expect(await eventually { harness.timeline.reactions.all == ["✅ $Message-27"] })

        // Back in its row and then straight down, it leaves like any other pointer.
        harness.point(at: NSPoint(x: below.x, y: row.midY))
        move(harness, from: NSPoint(x: below.x, y: row.midY), to: below, step: 4)
        #expect(hovered(harness) == ["$Message-28"])
    }

    enum Underneath: CaseIterable { case text, code, deleted, nothing }

    @Test(
        "A pointer resting past the row's edge keeps its buttons over empty space and gives way to what is there",
        arguments: Underneath.allCases)
    func restingPastTheEdge(over underneath: Underneath) async throws {
        var messages = Self.grouped()
        switch underneath {
        case .text: messages[28].body = String(repeating: "word ", count: 60)
        case .code: messages[28].formattedBody = "<pre><code>let x = 1</code></pre>"
        case .deleted: messages[28].isRedacted = true
        case .nothing: break
        }
        // Narrow enough for the line a deleted message leaves to reach under the first button.
        let harness = Harness(messages: messages, width: underneath == .deleted ? 420 : 900, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let shown = try await reachPastTheEdge(harness)
        let point = try #require(harness.window.pointer)
        func takesClick() -> Bool { harness.hosting.hitTest(point)?.isDescendant(of: shown) == true }
        #expect(takesClick(), "Still on the move, it means the lit button")
        if underneath == .nothing {
            let stopped = ContinuousClock.now
            _ = await eventually { stopped.duration(to: .now) > .seconds(ToolbarCorridor.patience * 2) }
            #expect(hovered(harness) == ["$Message-27"] && takesClick())
        } else {
            #expect(await eventually { hovered(harness) == ["$Message-28"] })
            #expect(!takesClick())
        }
    }

    /// Crosses message 27 to its first button and ends 12 pt under the row, over message 28.
    private func reachPastTheEdge(_ harness: Harness) async throws -> TimelineToolbarView {
        let row = try rowFrame(harness, "$Message-27")
        let start = NSPoint(x: row.minX + 100, y: row.midY)
        harness.point(at: start)
        let shown = try await shownToolbar(harness)
        move(harness, from: start, to: NSPoint(x: try frame(shown).minX + 16, y: row.minY - 12))
        return shown
    }

    @Test("A menu opened past the row's edge keeps the buttons it belongs to while it is open")
    func openMenuKeepsTheButtons() async throws {
        var messages = Self.grouped()
        messages[28].body = String(repeating: "word ", count: 60)
        let harness = Harness(messages: messages, width: 900, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        _ = try await reachPastTheEdge(harness)
        var whileOpen: [String?]?
        // An open menu runs the main run loop in this mode until it closes.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let close = Date(timeIntervalSinceNow: ToolbarCorridor.patience * 2)
                while Date.now < close { RunLoop.main.run(mode: .eventTracking, before: close) }
                whileOpen = hovered(harness)
            }
        }
        #expect(await eventually { whileOpen != nil })
        #expect(whileOpen == ["$Message-27"])
        #expect(await eventually { hovered(harness) == ["$Message-28"] })
    }

    @Test("When a new message moves the rows under a pointer resting on a button, the row now there has it")
    func rowsMoveUnderTheButtons() async throws {
        var messages = Self.grouped()
        var next = messages[29]
        next.id = "$Message-30"
        next.body = "Message 30"
        next.timestamp += 5
        let harness = Harness(messages: messages, width: 900, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let row = try rowFrame(harness, "$Message-28")
        harness.point(at: NSPoint(x: row.midX, y: row.midY))
        let bar = try frame(await shownToolbar(harness))
        harness.point(at: NSPoint(x: bar.minX + 16, y: row.midY))
        #expect(hovered(harness) == ["$Message-28"])
        messages.append(next)
        harness.service.messages = messages
        await settle(harness) { harness.top(of: "Message 30") != nil }
        #expect(await eventually { hovered(harness) == ["$Message-29"] })
        let moved = try frame(await shownToolbar(harness))
        #expect(try rowFrame(harness, "$Message-29").insetBy(dx: 0, dy: -0.5).contains(moved))
    }

    @Test("The buttons keep their columns from a row that holds them to one they hang over")
    func sameColumnsOnTheCard() async throws {
        var messages = Self.grouped()
        messages[28].body = String(repeating: "word ", count: 60)
        let harness = Harness(messages: messages, width: 900, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        func bar(_ id: String) async throws -> NSRect {
            let row = try rowFrame(harness, id)
            harness.point(at: NSPoint(x: row.midX, y: row.midY))
            return try frame(await shownToolbar(harness))
        }
        let inRow = try await bar("$Message-27")
        let card = try await bar("$Message-28")
        // The card's edges stand out from the same buttons by its padding.
        let padding = MessageToolbar.cardPadding
        #expect(abs(card.minX + padding - inRow.minX) < 0.5 && abs(card.maxX - padding - inRow.maxX) < 0.5)
    }

    @Test("A pointer that stops on the next message, short of the buttons, soon hovers that message")
    func stoppingShortOfTheButtons() async throws {
        let harness = Harness(messages: Self.grouped(), width: 900, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let row = try rowFrame(harness, "$Message-27")
        let start = NSPoint(x: row.minX + 100, y: row.midY)
        harness.point(at: start)
        _ = try await shownToolbar(harness)
        move(harness, from: start, to: NSPoint(x: row.midX, y: row.minY - 12))
        #expect(hovered(harness) == ["$Message-27"])
        #expect(await eventually { hovered(harness) == ["$Message-28"] })
    }

    @Test(
        "TimelineView gives a grouped message after an attachment extra top breathing room, and resets after plain text"
    )
    func timelineDerivesAttachmentBreathingRoom() async throws {
        var messages = Self.actionable(0..<6)
        messages[3].kind = "m.file"
        messages[3].attachment = MessageAttachment(
            name: "spec.txt", url: "mxc://example.org/spec", mimeType: "text/plain", size: 1_024)
        messages[4].timestamp = messages[3].timestamp.addingTimeInterval(10)
        messages[5].timestamp = messages[4].timestamp.addingTimeInterval(10)
        let harness = Harness(messages: messages, height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 5") != nil }
        let afterAttachment = try #require(harness.cell(showing: messages[4].id))
        let afterText = try #require(harness.cell(showing: messages[5].id))
        #expect(
            afterAttachment.frame.height >= afterText.frame.height + 6,
            "Grouped row after attachment (\(afterAttachment.frame.height)) should have extra breathing room over plain grouped row (\(afterText.frame.height))"
        )
    }

    @Test("A message passing under the header shows its toolbar below the header, and the header itself hovers none")
    func toolbarBelowHeader() async throws {
        let harness = Harness(messages: Self.actionable(0..<30), height: 560)
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 29") != nil }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        let row = table.rect(ofRow: table.row(for: try #require(harness.cell(showing: "$Message-24"))))
        // Its top a few points under the header, its text below it.
        harness.scroll(toTop: row.minY - Self.insets.top + 6)
        let text = try hover(harness, "Message 24")
        #expect(try self.frame(await shownToolbar(harness)).maxY <= harness.headerBottom)
        let frame = text.convert(text.bounds, to: nil)
        harness.point(at: NSPoint(x: frame.midX, y: harness.headerBottom + 4))
        #expect(toolbar(harness) == nil)
    }

    @Test("The pointer is an I-beam over message text and an arrow over the hover toolbar on top of it")
    func toolbarCursor() async throws {
        var messages = Self.actionable(0..<6)
        // Grouped under a long message, with no room on its own first line, so the toolbar hung on its top edge covers
        // that message's last lines.
        messages[4].body = String(repeating: "word ", count: 60)
        messages[5].body = String(repeating: "next ", count: 60)
        messages[5].timestamp = messages[4].timestamp.addingTimeInterval(30)
        let harness = Harness(messages: messages)
        defer { harness.close() }
        await settle(harness) { harness.top(of: messages[5].body) != nil }
        _ = try hover(harness, messages[5].body)
        let text = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? MessageTextView }.first {
                $0.string.hasPrefix("word word")
            })
        let frame = text.convert(text.bounds, to: nil)
        let shown = try await shownToolbar(harness)
        let bar = try self.frame(shown)
        let overToolbar = NSPoint(x: bar.midX, y: bar.maxY - 3)
        let body = NSPoint(x: frame.minX + 10, y: frame.maxY - 6)
        #expect(frame.contains(overToolbar))
        // The toolbar never takes the click that would drag the window.
        #expect(!shown.mouseDownCanMoveWindow)
        let window = harness.window

        // AppKit sends the text view these for its whole visible rect, wherever the pointer enters or moves.
        func entered(at point: NSPoint) throws -> NSCursor {
            NSCursor.crosshair.set()
            text.cursorUpdate(
                with: try #require(
                    NSEvent.enterExitEvent(
                        with: .cursorUpdate, location: point, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
                        userData: nil)))
            return NSCursor.current
        }
        func moved(to point: NSPoint) throws -> NSCursor {
            text.mouseMoved(
                with: try #require(
                    NSEvent.mouseEvent(
                        with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
            return NSCursor.current
        }
        #expect(try entered(at: body) == .iBeam)
        #expect(try entered(at: overToolbar) == .arrow)
        #expect(try moved(to: body) == .iBeam)
        // That hovered the long message; back down on the short one, its toolbar hangs over the long one's text again.
        _ = try hover(harness, messages[5].body)
        _ = try await shownToolbar(harness)
        #expect(try moved(to: overToolbar) == .arrow)
        #expect(try moved(to: body) == .iBeam)
    }

    private func tooltip(_ harness: Harness) -> TooltipView? {
        harness.window.childWindows?.lazy.compactMap { $0.contentView as? TooltipView }.first
    }

    @Test("Hovering a reaction shows who reacted above it after a short delay, moving no row, and leaving hides it")
    func reactionTooltip() async throws {
        // Few enough to fit on screen, so no row is measured ahead of the reader (which follows the real pointer).
        var messages = Self.actionable(0..<4)
        messages[3].reactions = [MessageReaction(key: "👍", count: 2, mine: true, senders: ["@bea:x", Self.user])]
        let harness = Harness(messages: messages)
        harness.service.members = [ChatUser(id: "@bea:x", name: "Bea")]
        // History stays loading, so no page lands while the test points.
        harness.timeline.gate.arm()
        defer { harness.close() }
        await settle(harness) { harness.top(of: "Message 3") != nil }
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        func heights() -> [CGFloat] { (0..<table.numberOfRows).map { table.rect(ofRow: $0).height } }
        let text = try hover(harness, "Message 3")
        harness.layout()
        await drainMainActor()
        let before = heights()
        let top = harness.top(of: "Message 3")

        // The reaction stands after the last word.
        let m = Metrics()
        let words = text.convert(text.usedFrame, to: nil)
        let chip = NSPoint(x: words.maxX + m.sp16, y: words.midY)
        harness.point(at: chip)
        let start = ContinuousClock.now
        #expect(tooltip(harness) == nil, "Nothing shows at once")
        _ = await eventually { tooltip(harness) != nil }
        let shown = try #require(tooltip(harness))
        #expect(ContinuousClock.now - start >= .milliseconds(250))
        #expect(shown.text == "You and Bea reacted with :+1:")
        let frame = harness.window.convertFromScreen(try #require(shown.window).frame)
        #expect(frame.minY >= chip.y && frame.minX <= chip.x && chip.x <= frame.maxX)
        // Inside the window, but for room the shadow takes.
        #expect(harness.hosting.bounds.insetBy(dx: -m.sp12, dy: -m.sp12).contains(frame))
        harness.layout()
        #expect(heights() == before)
        #expect(harness.top(of: "Message 3") == top)

        harness.point(at: nil)
        #expect(tooltip(harness) == nil)
    }

    // capability: message.reactions.toggle
    @Test("A click on a reaction after the last word adds the reader's, and leaves the message's text alone")
    func reactionBesideTextTakesClick() async throws {
        var messages = Self.actionable(0..<4)
        messages[3].reactions = [MessageReaction(key: "👍", count: 1, mine: false, senders: ["@bea:x"])]
        let harness = Harness(messages: messages)
        harness.timeline.gate.arm()
        defer { harness.close() }
        // Ordered in, still off every screen: a window that isn't takes no clicks.
        harness.window.orderFrontRegardless()
        await settle(harness) { harness.top(of: "Message 3") != nil }
        let text = try hover(harness, "Message 3")
        let words = text.convert(text.usedFrame, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            harness.window.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: words.maxX + 20, y: words.midY), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            await drainMainActor()
        }
        #expect(await eventually { harness.timeline.reactions.all == ["👍 $Message-3"] })
        #expect(harness.window.firstResponder !== text)
    }

    // capability: message.reactions.toggle
    @Test(
        "Under the header the buttons keep clear of a reaction beside the text, and of the button that adds one",
        arguments: [620, 755] as [CGFloat])
    func toolbarClearsReaction(width: CGFloat) async throws {
        var messages = Self.actionable(0..<30)
        // One line and no name over it, long enough to reach the buttons' place.
        messages[20].body = "Words that reach most of the way across the column, or so"
        messages[20].timestamp = messages[19].timestamp + 5
        messages[20].reactions = [MessageReaction(key: "👍", count: 1, mine: false, senders: ["@bea:x"])]
        let harness = Harness(messages: messages, width: width)
        defer { harness.close() }
        await settle(harness) { harness.cell(showing: messages[29].eventID) != nil }
        try reach(messages[20].eventID, in: harness, below: 0)
        _ = try hover(harness, messages[20].body)
        let buttons = try frame(try await shownToolbar(harness))
        let cell = try #require(harness.cell(showing: messages[20].eventID))
        let last = try #require(cell.parts.max { $0.maxX < $1.maxX })
        let adds = cell.content.convert(last, to: nil)
        try #require(cell.bounds.height < 40 && buttons.minX < adds.maxX)
        #expect(!buttons.intersects(adds), "\(buttons) over \(adds)")
    }

    @Test("The pointer over a day divider or the New line hovers the message below it, as if the line weren't there")
    func dividersLetThePointerThrough() async throws {
        // The table on its own, as `Harness` has no way to put the New line in.
        let context = TimelineRowContext()
        context.matrix = MatrixService.scratch()
        context.appearance = AppearanceStore()
        func message(_ index: Int) -> TimelineEntry {
            let message = Self.actionable(index..<index + 1)[0]
            return TimelineEntry(
                id: message.id,
                kind: .message(
                    TimelineMessageEntry(
                        message: message, grouped: false, time: "10:00 AM", saved: false, pinned: false,
                        highlighted: false, sendBusy: false)))
        }
        let entries = [
            TimelineEntry(id: "day", kind: .day("Today", new: false)), message(0), message(1),
            TimelineEntry(id: "unread", kind: .unread), message(2),
        ]
        let window = offscreenWindow(NSSize(width: 620, height: 400))
        let hosting = NSHostingView(
            rootView: TimelineTable(
                entries: entries, context: context, live: true, bottomAligned: true, focusedEventID: nil, jumpID: nil,
                startsAtUnread: false, memoryKey: nil, canLoadOlder: false, canLoadNewer: false,
                scroller: TimelineScroller(), onLoadOlder: {}, onLoadNewer: {}, onScroll: { _, _ in }))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        func cells() -> [TimelineCell] {
            hosting.layoutSubtreeIfNeeded()
            return Harness.views(in: hosting).compactMap { $0 as? TimelineCell }.filter { $0.window != nil }
        }
        // The table adds a spacer row above the entries and an end row below them.
        #expect(await eventually { cells().count == entries.count + 2 })
        let scrollView = try #require(Harness.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first)
        for (divider, below) in [("day", message(0).id), ("unread", message(2).id)] {
            let line = try #require(cells().first { $0.entry?.id == divider })
            let frame = line.convert(line.bounds, to: nil)
            // Wide of the "Today" pill and the "New" label.
            scrollView.onPointer?(NSPoint(x: frame.minX + frame.width / 4, y: frame.midY))
            #expect(cells().filter { $0.row?.hovered == true }.map(\.entry?.id) == [below], "\(divider)")
            #expect(
                await eventually { scrollView.subviews.contains { $0 is TimelineToolbarView && !$0.isHidden } },
                "\(divider)")
        }
    }
}

extension TimelineHostedTests {
    @Test("A page that lands with nothing to show leads to the next, though the rows and the loading row stay the same")
    func blankPageLeadsOn() async throws {
        let context = TimelineRowContext()
        context.matrix = MatrixService.scratch()
        context.appearance = AppearanceStore()
        let entries =
            [TimelineEntry(id: "older", kind: .loading(false))]
            + Self.actionable(0..<3).map { message in
                TimelineEntry(
                    id: message.id,
                    kind: .message(
                        TimelineMessageEntry(
                            message: message, grouped: false, time: "10:00 AM", saved: false, pinned: false,
                            highlighted: false, sendBusy: false)))
            }
        var asked = 0
        func table(landed: Int, canLoadOlder: Bool) -> TimelineTable {
            TimelineTable(
                entries: entries, context: context, live: true, bottomAligned: true, focusedEventID: nil, jumpID: nil,
                startsAtUnread: false, memoryKey: nil, pagesLanded: landed, canLoadOlder: canLoadOlder,
                canLoadNewer: false, scroller: TimelineScroller(), onLoadOlder: { asked += 1 }, onLoadNewer: {},
                onScroll: { _, _ in })
        }
        let window = offscreenWindow(NSSize(width: 620, height: 400))
        // A failed page shows its error, so the table doesn't ask.
        let hosting = NSHostingView(rootView: table(landed: 0, canLoadOlder: false))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        try #require(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return Harness.views(in: hosting).contains { ($0 as? TimelineCell)?.entry?.id == entries[3].id }
            })
        // Retry's page came back blank before the table saw it loading: only the count of pages changed.
        hosting.rootView = table(landed: 1, canLoadOlder: true)
        #expect(await eventually { asked > 0 })
    }
}

/// Budgets for the table at the scale of a busy room; see `PerformanceBudgetTests`.
extension TimelineHostedTests {
    /// Lays out until `body` is on screen and returns how long that took.
    // MARK: Reading place

    /// The buttons over the composer, as VoiceOver names them.
    private func buttons(_ harness: Harness) -> [String] {
        ["Jump to recent", "new message", "Back to reply"].flatMap { accessible($0, in: harness.hosting) }
            .filter { $0.accessibilityRole?() == .button }.compactMap { $0.accessibilityLabel?() }
    }

    /// Whether they become just these.
    private func shows(_ harness: Harness, _ titles: String...) async -> Bool {
        await eventually { buttons(harness) == titles }
    }

    private func press(_ title: String, _ harness: Harness) throws {
        let button = try #require(accessible(title, in: harness.hosting).first { $0.accessibilityRole?() == .button })
        try #require(button.accessibilityPerformPress?() == true)
        harness.layout()
    }

    // capability: conversation.new-below
    @Test("Scrolled up a little, the button counts what others write below, down again as it is read, and moves no row")
    func countsNewBelow() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        let reading = try #require(harness.firstVisibleBody)
        let top = try #require(harness.top(of: reading))
        #expect(await shows(harness))
        // Yours from another device, then someone else's.
        let new = arriving(0..<6)
        harness.service.messages = old + new.prefix(1)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        #expect(
            await eventually {
                (0..<table.numberOfRows).suffix(3).contains { row in
                    let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TimelineCell
                    guard case .message(let entry) = cell?.entry?.kind else { return false }
                    return entry.message.eventID == "New-0"
                }
            })
        await drainMainActor()
        #expect(buttons(harness).isEmpty)
        harness.service.messages = old + new.prefix(2)
        #expect(await shows(harness, "1 new message"))
        harness.service.messages = old + new
        #expect(await shows(harness, "3 new messages"))
        #expect(abs(try #require(harness.top(of: reading)) - top) < 0.5)
        // Older history changes nothing below; a deleted message no longer counts.
        harness.service.messages = Self.messages(0..<20, prefix: "Older") + old + new
        #expect(await eventually { harness.rowCount > 60 } && buttons(harness) == ["3 new messages"])
        #expect(abs(try #require(harness.top(of: reading)) - top) < 0.5)
        var left = new
        left[5].isRedacted = true
        harness.service.messages = Self.messages(0..<20, prefix: "Older") + old + left
        #expect(await shows(harness, "2 new messages"))
        // Reading down to the first of them, then back up.
        let row = try #require((0..<harness.rowCount).last { table.rect(ofRow: $0).maxY > 0 }) - 1
        let up = harness.clip.bounds.minY
        // The second, third, fourth, fifth and sixth message and the deleted one are the last six rows.
        harness.scroll(
            toTop: table.rect(ofRow: row - 3).minY + 1 + Self.insets.bottom - harness.clip.bounds.height)
        #expect(await shows(harness, "1 new message"))
        harness.scroll(toTop: up)
        #expect(await shows(harness, "1 new message"))
        try press("1 new message", harness)
        #expect(await shows(harness))
        #expect(abs(harness.distanceFromBottom) < 1)
    }

    // capability: conversation.new-below
    @Test("A conversation opened at its New line counts what is left below the screen")
    func countsBelowTheNewLine() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let room = FakeOpenRoom(
            Self.room.id,
            cached: (0..<60).map { index in
                FakeTimelineItem(
                    textEvent(
                        "$m-\(index)", body: "Early \(index)",
                        sender: index % 3 == 0 ? Self.user : "@other:example.org"))
            })
        let harness = Harness(opening: room)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        fixture.unreadAnchor = "$m-19"
        harness.hosting.rootView = fixture
        await harness.service.resumeRoom(Self.room.id, at: "$m-19")
        await settle(harness) { harness.top(of: "Early 20") != nil }
        let last = try #require(
            (20..<60).last { index in
                harness.rowFrame(showing: "$m-\(index)").map { $0.minY < harness.clip.bounds.maxY - Self.insets.bottom }
                    == true
            })
        try #require(last < 50)
        let left = (last + 1..<60).filter { $0 % 3 != 0 }.count
        #expect(await shows(harness, "\(left) new messages"))
    }

    // capability: conversation.new-below
    @Test("Around an older message there is no count")
    func noCountAroundOlder() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.messages = old + arriving(0..<2)
        #expect(await shows(harness, "1 new message"))
        var fixture = harness.fixture(Self.room)
        fixture.timeline = 1
        harness.service.focusedEventID = "Message-5"
        harness.hosting.rootView = fixture
        #expect(await shows(harness, "Jump to recent"))
    }

    // capability: conversation.new-below
    @Test("What scrolls by unseen, in a window behind another, still counts until the reader is back at it")
    func unseenStillCounts() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.readsConversation = false
        harness.service.messages = old + arriving(0..<6)
        #expect(await shows(harness, "3 new messages"))
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom - 40)
        #expect(harness.cell(showing: "New-5") != nil)
        await drainMainActor()
        #expect(buttons(harness) == ["3 new messages"])
        harness.service.readsConversation = true
        #expect(await shows(harness))
    }

    // capability: conversation.new-below
    @Test("A thread counts the replies below too")
    func threadCountsReplies() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = Harness()
        defer { harness.close() }
        harness.service.threadMessages = old
        var fixture = harness.fixture(Self.room)
        fixture.thread = true
        fixture.threadRootID = old[0].eventID
        harness.hosting.rootView = fixture
        await settle(harness) { harness.rowCount > 40 }
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom)
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.threadMessages = old + arriving(0..<2)
        #expect(await shows(harness, "1 new message"))
    }

    // capability: conversation.new-below
    @Test("A flick down past unread messages counts them down, and says what is on screen only once it slows")
    func flickCountsDown() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.messages = old + arriving(0..<80)
        try #require(await shows(harness, "40 new messages"))
        NotificationCenter.default.post(
            name: NSScrollView.willStartLiveScrollNotification, object: harness.scrollView)
        defer {
            NotificationCenter.default.post(
                name: NSScrollView.didEndLiveScrollNotification, object: harness.scrollView)
        }
        harness.reports = []
        for _ in 0..<20 { harness.scroll(toTop: harness.clip.bounds.minY + 60) }
        let newest = try #require(
            (0..<80).last { index in
                harness.rowFrame(showing: "New-\(index)").map {
                    $0.minY < harness.clip.bounds.maxY - Self.insets.bottom
                } == true
            })
        let left = (newest + 1..<80).count { $0 % 2 != 0 }
        try #require(left > 0 && left < 35)
        #expect(await shows(harness, "\(left) new messages"))
        #expect(await eventually { harness.reports.last?.newestInView == "New-\(newest)" })
        #expect(Set(harness.reports.map(\.newestInView)) == ["New-\(newest)"])
    }

    // capability: conversation.new-below
    @Test("History replaced by one that ends in a channel notice counts again once the reader has been at its end")
    func countsPastNotice() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await conversation()
        defer { harness.close() }
        var notice = ChatMessage(
            id: "$notice", roomID: Self.room.id, senderID: "@other:example.org", senderName: "Other",
            body: "Other joined", timestamp: watched, kind: ChatMessage.systemKind)
        notice.systemEvent = RoomSystemEvent(
            kind: .joined, actorID: "@other:example.org", actorName: "Other", targetID: "@other:example.org",
            targetName: "Other")
        let replaced = Self.messages(0..<40, prefix: "Again") + [notice]
        harness.service.messages = replaced
        try #require(await eventually { harness.cell(showing: "Again-39") != nil })
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom)
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.messages = replaced + arriving(0..<2)
        #expect(await shows(harness, "1 new message"))
    }

    // capability: conversation.new-below
    @Test("Inside a long message still sending, what is above the screen isn't seen; at its end everything is")
    func unsentSaysNothingOfAbove() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<40)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 300)
        harness.service.readsConversation = false
        var unsent = arriving(2..<3)
        unsent[0].sendState = "failed"
        unsent[0].body = String(repeating: "Line\n", count: 100)
        harness.service.messages = old + arriving(0..<2) + unsent
        // Your own message has brought the conversation to it.
        try #require(await eventually { harness.cell(showing: "New-2") != nil })
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom - 100)
        #expect(await shows(harness, "1 new message"))
        try #require(harness.cell(showing: "New-2") != nil && harness.cell(showing: "New-1") == nil)
        harness.service.readsConversation = true
        harness.hosting.layoutSubtreeIfNeeded()
        await drainMainActor()
        harness.scroll(toTop: harness.clip.bounds.minY - 20)
        await drainMainActor()
        #expect(buttons(harness) == ["1 new message"])
        harness.scroll(toTop: harness.clip.bounds.minY + harness.distanceFromBottom)
        harness.scroll(toTop: harness.clip.bounds.minY - 100)
        #expect(await shows(harness))
    }

    // capability: conversation.new-below
    @Test("The newest message chosen, a message still to come from history no longer takes the screen")
    func recentDropsFocus() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let old = Self.messages(0..<80)
        let harness = try await conversation(old)
        defer { harness.close() }
        harness.scroll(toTop: harness.clip.bounds.minY - 2_000)
        #expect(await shows(harness, "Jump to recent"))
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: "Older-0")
        await settle(harness) { harness.cell(showing: "Message-79") == nil }
        try press("Jump to recent", harness)
        harness.service.messages = Self.messages(0..<20, prefix: "Older") + old
        #expect(await eventually { harness.rowCount > 100 })
        #expect(abs(harness.distanceFromBottom) < 1)
    }

    /// Eight messages a day.
    private static func daily(_ count: Int) -> [ChatMessage] {
        zip(0..., messages(0..<count)).map { index, message in
            var message = message
            message.timestamp = Date(
                timeIntervalSince1970: 1_761_220_000 + Double(index / 8) * 86_400 + Double(index % 8))
            return message
        }
    }

    /// The day floating under the header, with its row's frame in the table.
    private func floatingDay(_ harness: Harness) -> (label: String?, frame: NSRect, view: TimelineFloatingDayView)? {
        harness.layout()
        return Harness.views(in: harness.hosting).compactMap { $0 as? TimelineFloatingDayView }
            .first { !$0.isHidden }.map {
                ($0.rootView?.label, $0.convert($0.bounds, to: harness.scrollView?.documentView), $0)
            }
    }

    /// The reader scrolls up and back, so the day floats for a moment.
    private func wiggle(_ harness: Harness) {
        let top = harness.clip.bounds.minY
        harness.scroll(toTop: top - 130)
        harness.scroll(toTop: top)
    }

    /// The day dividers' rows, with the label of each.
    private func dividers(_ harness: Harness) throws -> [(label: String, frame: NSRect)] {
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        return (0..<table.numberOfRows).compactMap { row in
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TimelineCell,
                case .day(let label, _) = cell.entry?.kind
            else { return nil }
            return (label, table.rect(ofRow: row))
        }
    }

    /// What the pane draws in `rect`, in the table's coordinates.
    private func drawing(_ rect: NSRect, in harness: Harness) throws -> Data {
        harness.layout()
        let local = harness.hosting.convert(rect, from: harness.scrollView?.documentView)
        let image = try #require(harness.hosting.bitmapImageRepForCachingDisplay(in: local))
        harness.hosting.cacheDisplay(in: local, to: image)
        return Data(bytes: try #require(image.bitmapData), count: image.bytesPerPlane)
    }

    // capability: conversation.floating-date
    @Test("The day at the top floats under the header, from its divider's place until the next divider pushes it up")
    func dayFloats() async throws {
        let harness = try await conversation(Self.daily(64))
        defer { harness.close() }
        let days = try dividers(harness)
        #expect(days.count == 8)
        // From a divider further down to one a screen above it, a few points at a time.
        var last: (label: String, bottom: CGFloat)?
        var labels = Set<String>()
        for step in 0..<200 {
            let clip = days[5].frame.minY - Self.insets.top - 60 - CGFloat(step) * 3
            harness.scroll(toTop: clip)
            let header = clip + Self.insets.top
            let float = try #require(floatingDay(harness))
            let label = try #require(float.label)
            labels.insert(label)
            // The day is that of the row at the top, and it keeps clear of the next divider's row.
            let index = try #require(days.firstIndex { $0.label == label })
            #expect(days[index].frame.minY <= header && float.frame.minY >= days[index].frame.minY)
            #expect(float.frame.maxY <= days[index + 1].frame.minY && days[index + 1].frame.maxY > header)
            #expect(float.frame.maxY - header <= 26)
            // It never jumps: it stays, or moves with the rows.
            let bottom = float.frame.maxY - header
            if let last, last.label == label { #expect(abs(last.bottom - bottom) <= 3) }
            last = (label, bottom)
        }
        #expect(labels.count >= 2)
        // At the conversation's start its first divider is there itself.
        harness.scroll(toTop: -Self.insets.top)
        #expect(floatingDay(harness) == nil)
    }

    // capability: conversation.floating-date
    @Test("The day floats only while the reader is on the move, and at rest its word is in the list")
    func dayLeavesAtRest() async throws {
        let saved = UserDefaults.standard.object(forKey: "appearance.chatWallpaper")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.chatWallpaper") }
        let harness = try await conversation(Self.daily(64))
        defer { harness.close() }
        harness.appearance.chatWallpaper = false
        #expect(floatingDay(harness) == nil, "Opening is not the reader's")
        let day = try dividers(harness)[5]
        /// The divider as its own row draws it, whatever lies over it.
        func inRow() throws -> Data {
            harness.layout()
            let cell = try #require(
                Harness.views(in: harness.clip).compactMap { $0 as? TimelineCell }.first {
                    $0.window != nil && $0.entry?.kind == .day(day.label, new: false)
                })
            let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
            cell.cacheDisplay(in: cell.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        harness.scroll(toTop: day.frame.minY - Self.insets.top - 10)
        #expect(await eventually { floatingDay(harness) == nil })
        let inList = try inRow()
        // A few points take its divider past where the day floats.
        harness.scroll(toTop: day.frame.minY - Self.insets.top + TimelineDayDivider.gap - 4)
        #expect(floatingDay(harness)?.label == day.label)
        #expect(try inRow() != inList)
        let floated = try #require(floatingDay(harness)).frame.minY
        #expect(await eventually { floatingDay(harness) == nil })
        // Its word goes on from where the day floated, so the two never show side by side.
        harness.hold(at: 0)
        let row = try #require(
            Harness.views(in: harness.clip).compactMap { $0 as? TimelineCell }.first {
                $0.window != nil && $0.entry?.kind == .day(day.label, new: false)
            }?.superview?.layer)
        let lag = try #require(row.presentation()).position.y - row.position.y
        #expect(abs(lag - (floated - day.frame.minY)) < 0.5)
        #expect(await finish(harness))
        #expect(await eventually { (try? inRow()) == inList })
        // Within a day a nudge shows nothing, and a way through it does.
        let rest = harness.clip.bounds.minY
        harness.scroll(toTop: rest + 60)
        #expect(floatingDay(harness) == nil)
        harness.scroll(toTop: rest + 130)
        #expect(floatingDay(harness)?.label == day.label)
    }

    // capability: conversation.floating-date
    @Test("What the app moves by itself shows no day, and a jump to a message does")
    func dayShowsAfterJump() async throws {
        let messages = Self.daily(64)
        let harness = try await conversation(messages)
        defer { harness.close() }
        harness.service.messages = Self.messages(0..<20, prefix: "Older") + messages + arriving(0..<3)
        #expect(await eventually { harness.cell(showing: "New-2") != nil && harness.still })
        #expect(floatingDay(harness) == nil)
        harness.window.setContentSize(NSSize(width: 500, height: 400))
        await settle(harness) { harness.clip.bounds.width == 500 }
        #expect(floatingDay(harness) == nil)
        // Nor does what it moved count toward the reader's own way.
        harness.scroll(toTop: harness.clip.bounds.minY - 5)
        #expect(floatingDay(harness) == nil)
        harness.service.jump = MessageJump(roomID: Self.room.id, eventID: messages[20].eventID)
        #expect(await eventually { floatingDay(harness) != nil })
        #expect(await eventually { floatingDay(harness) == nil })
    }

    // capability: conversation.floating-date
    @Test("A day on its way out is gone as soon as the list moves under it", arguments: [false, true])
    func dayGivesWay(toArrival: Bool) async throws {
        let messages = Self.daily(64)
        let harness = try await conversation(messages)
        defer { harness.close() }
        let layer = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineFloatingDayView }.first?.layer)
        wiggle(harness)
        try #require(floatingDay(harness) != nil)
        try #require(await eventually { floatingDay(harness) == nil })
        CATransaction.flush()
        // It holds at its first frame, so it never ends by itself.
        layer.speed = 0
        try #require(layer.presentation()?.isHidden == false)
        if toArrival {
            harness.service.messages = messages + arriving(0..<1)
            try #require(await eventually { harness.cell(showing: "New-0") != nil })
        } else {
            harness.scroll(toTop: harness.clip.bounds.minY - 50)
        }
        CATransaction.flush()
        #expect(layer.presentation()?.isHidden == true)
    }

    // capability: conversation.floating-date
    @Test("The next day takes over from its word at once, though the one before was still fading in")
    func dayTakesOverMidFade() async throws {
        let harness = try await conversation(Self.daily(64))
        defer { harness.close() }
        let day = try dividers(harness)[5]
        let layer = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineFloatingDayView }.first?.layer)
        // The fade holds at its first frame.
        layer.speed = 0
        harness.scroll(toTop: day.frame.minY - Self.insets.top - 10)
        try #require(floatingDay(harness).map { $0.label != day.label } == true)
        CATransaction.flush()
        try #require(layer.presentation()?.opacity == 0)
        harness.scroll(toTop: day.frame.minY - Self.insets.top + 10)
        try #require(floatingDay(harness)?.label == day.label)
        CATransaction.flush()
        #expect(layer.presentation()?.opacity == 1)
    }

    // capability: conversation.floating-date
    @Test("A divider's day floats from its own place, and leaves no second one in its row as the row goes on")
    func dayTakesOverInPlace() async throws {
        let saved = UserDefaults.standard.object(forKey: "appearance.chatWallpaper")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.chatWallpaper") }
        let harness = try await conversation(Self.daily(64))
        defer { harness.close() }
        // The rows would go by over its doodles.
        harness.appearance.chatWallpaper = false
        let day = try dividers(harness)[5]
        let gap = TimelineDayDivider.gap
        let pill = NSRect(x: day.frame.midX - 40, y: day.frame.minY + gap + 2, width: 80, height: 14)
        harness.scroll(toTop: day.frame.minY - Self.insets.top - 40)
        #expect(floatingDay(harness)?.label != day.label)
        harness.scroll(toTop: day.frame.minY - Self.insets.top + gap - 8)
        #expect(floatingDay(harness)?.label == day.label && floatingDay(harness)?.frame == day.frame)
        let floating = try drawing(pill, in: harness)
        // The strip between the header and the pill stays empty as the divider passes under it.
        let strip = pill.offsetBy(dx: 0, dy: -9).insetBy(dx: 0, dy: 4)
        let empty = try drawing(strip, in: harness)
        harness.scroll(toTop: day.frame.minY - Self.insets.top + gap + 1)
        #expect(try drawing(strip.offsetBy(dx: 0, dy: 9), in: harness) == empty)
        #expect(try drawing(pill.offsetBy(dx: 0, dy: 9), in: harness) == floating)
    }

    // capability: conversation.floating-date
    @Test("A day that began with New floats on once earlier messages of it land above")
    func dayOutlivesItsNewLine() async throws {
        let context = TimelineRowContext()
        context.matrix = MatrixService.scratch()
        context.appearance = AppearanceStore()
        let messages = Self.actionable(0..<30).map { message in
            TimelineEntry(
                id: message.id,
                kind: .message(
                    TimelineMessageEntry(
                        message: message, grouped: false, time: "10:00 AM", saved: false, pinned: false,
                        highlighted: false, sendBusy: false)))
        }
        func table(_ entries: [TimelineEntry]) -> TimelineTable {
            TimelineTable(
                entries: entries, context: context, live: true, bottomAligned: true, focusedEventID: nil, jumpID: nil,
                startsAtUnread: false, memoryKey: nil, canLoadOlder: false, canLoadNewer: false,
                scroller: TimelineScroller(), onLoadOlder: {}, onLoadNewer: {}, onScroll: { _, _ in })
        }
        let window = offscreenWindow(NSSize(width: 620, height: 400))
        let hosting = NSHostingView(
            rootView: table([TimelineEntry(id: "unread", kind: .day("Today", new: true))] + messages[5...]))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        let scrollView = try #require(
            await { () -> TimelineScrollView? in
                _ = await eventually {
                    hosting.layoutSubtreeIfNeeded()
                    return Harness.views(in: hosting).contains { ($0 as? TimelineCell)?.entry?.id == messages[29].id }
                }
                return Harness.views(in: hosting).compactMap { $0 as? TimelineScrollView }.first
            }())
        /// The day that floats once the reader has scrolled up a little.
        func floating() -> String? {
            for _ in 0..<2 {
                scrollView.contentView.setBoundsOrigin(
                    NSPoint(x: 0, y: scrollView.contentView.bounds.minY - 60))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                hosting.layoutSubtreeIfNeeded()
            }
            return Harness.views(in: hosting).compactMap { $0 as? TimelineFloatingDayView }.first { !$0.isHidden }?
                .rootView?.label
        }
        try #require(floating() == "Today")
        hosting.rootView = table(
            [TimelineEntry(id: "day", kind: .day("Today", new: false))] + messages[..<5]
                + [TimelineEntry(id: "unread", kind: .unread)] + messages[5...])
        hosting.layoutSubtreeIfNeeded()
        #expect(floating() == "Today")
    }

    // capability: conversation.sheets
    @Test("The line being read stays put when the read marker lands late and gives its message a sheet")
    func lateSheetKeepsText() async throws {
        var messages = Self.actionable(0..<40)
        // Too short for a sheet until it is new and names the reader, and tall enough to be what is being read.
        let words = String(repeating: "a few words ", count: 24)
        messages[20].body = "Reader, \(words)"
        messages[20].formattedBody = "<a href=\"https://matrix.to/#/\(Self.user)\">Reader</a>, \(words)"
        messages[20].senderID = "@other:example.org"
        let harness = Harness(messages: Array(messages[10...]))
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        (fixture.unreadAnchor, fixture.timeline) = (messages[5].eventID, 1)
        harness.hosting.rootView = fixture
        await settle(harness) { harness.cell(showing: messages[39].eventID) != nil }
        try reach(messages[20].eventID, in: harness, below: -4)
        /// The top of the message's words, in the window.
        func top() throws -> CGFloat {
            let cell = try #require(harness.cell(showing: messages[20].eventID))
            let text = try #require(Harness.views(in: cell).compactMap { $0 as? MessageTextView }.first)
            return text.convert(text.bounds, to: nil).maxY
        }
        let before = try top()
        let height = try #require(harness.rowFrame(showing: messages[20].eventID)).height
        harness.service.messages = messages
        await settle(harness) {
            harness.rowFrame(showing: messages[20].eventID).map { $0.height > height } == true
        }
        #expect(try #require(harness.rowFrame(showing: messages[20].eventID)).height > height)
        #expect(abs(try top() - before) < 0.5)
    }

    // capability: conversation.floating-date
    @Test("At the New line a conversation opens at, the day floats centred on the line")
    func dayOnNewLine() async throws {
        let messages = Self.daily(64)
        let harness = Harness(messages: messages)
        defer { harness.close() }
        var fixture = harness.fixture(Self.room)
        fixture.unreadAnchor = messages[35].eventID
        fixture.timeline = 1
        harness.hosting.rootView = fixture
        await settle(harness) { harness.top(of: messages[35].body) != nil }
        let line = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first { $0.entry?.id == "unread" })
        let opened = harness.clip.bounds.minY
        harness.scroll(toTop: opened + 200)
        harness.scroll(toTop: opened)
        // Both are 18 pt tall at the end of what they are drawn in.
        let pill = try #require(floatingDay(harness)).frame.maxY
        #expect(abs(line.convert(line.bounds, to: harness.scrollView?.documentView).maxY - pill) < 0.5)
    }

    // capability: conversation.floating-date
    @Test("A long date shows whole in a narrow thread")
    func longDateFits() throws {
        func pill(width: CGFloat) throws -> Data {
            let view = NSHostingView(
                rootView: TimelineFloatingDay(
                    label: "Wednesday, 15 November 2023", isThread: true, metrics: Metrics(), displayScale: 1,
                    appearance: AppearanceStore()))
            view.frame = NSRect(x: 0, y: 0, width: width, height: 36)
            view.layoutSubtreeIfNeeded()
            let middle = NSRect(x: width / 2 - 110, y: 0, width: 220, height: 36)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: middle))
            view.cacheDisplay(in: middle, to: image)
            return Data(bytes: try #require(image.bitmapData), count: image.bytesPerPlane)
        }
        #expect(try pill(width: 300) == pill(width: 900))
    }

    // capability: conversation.floating-date
    @Test("VoiceOver finds the floating day once, as its divider's heading")
    func dayIsReadOnce() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await conversation(Self.daily(64))
        defer { harness.close() }
        let day = try dividers(harness)[5]
        harness.scroll(toTop: day.frame.minY - Self.insets.top + 14)
        try #require(floatingDay(harness)?.label == day.label)
        // Its row says it, with the pill gone from it; the pill over the rows doesn't.
        let row = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                $0.window != nil && $0.entry?.kind == .day(day.label, new: false)
            })
        let found = accessible(day.label, in: row)
        #expect(found.count == 1 && found.first?.accessibilityRole?() == .init(rawValue: "AXHeading"))
        let scrollView = try #require(harness.scrollView)
        #expect(accessible(day.label, in: scrollView).isEmpty)
    }

    // capability: conversation.floating-date
    @Test("A change that moves a divider to or from where its day floats has the pill go on from where it was drawn")
    func dayFollowsChanges() async throws {
        let old = Self.daily(64)
        // The last divider ends up just under the header.
        let harness = try await conversation(old, height: 700)
        defer { harness.close() }
        let day = try #require(try dividers(harness).last)
        harness.window.setContentSize(
            NSSize(width: 620, height: harness.clip.bounds.maxY - day.frame.minY + Self.insets.top + 20))
        await settle(harness) { harness.still }
        let table = try #require(harness.scrollView?.documentView)
        func drawn(_ view: NSView) -> CGFloat? {
            CATransaction.flush()
            guard let layer = view.layer?.presentation(), let pane = harness.scrollView?.layer?.presentation() else {
                return nil
            }
            return layer.convert(layer.bounds, to: pane).minY
        }
        try #require(floatingDay(harness)?.label != day.label)
        func divider() throws -> TimelineCell {
            try #require(
                Harness.views(in: table).compactMap { $0 as? TimelineCell }.first {
                    $0.window != nil && $0.entry?.kind == .day(day.label, new: false)
                })
        }
        let before = try #require(drawn(divider()))
        let float = try #require(Harness.views(in: harness.hosting).compactMap { $0 as? TimelineFloatingDayView }.first)
        wiggle(harness)
        // What moves holds at its first frame.
        float.layer?.speed = 0
        harness.service.messages = old + arriving(1..<2)
        #expect(await eventually { floatingDay(harness)?.label == day.label })
        #expect(abs(try #require(drawn(float)) - before) < 1)
        float.layer?.speed = 1
        #expect(await eventually { drawn(float).map { abs($0 - float.frame.minY) < 0.5 } == true })
        // A deletion that brings the divider back down has it go on from there.
        try #require(await eventually { harness.still })
        wiggle(harness)
        let floated = try #require(drawn(float))
        harness.service.messages = old
        try #require(await eventually { floatingDay(harness)?.label != day.label })
        harness.hold(at: 0)
        #expect(abs(try #require(drawn(divider())) - floated) < 1)
        // As it does back from halfway up, over its own ground.
        #expect(await finish(harness))
        wiggle(harness)
        harness.service.messages = old + arriving(1..<2)
        try #require(await eventually { floatingDay(harness)?.label == day.label })
        harness.service.messages = old
        try #require(await eventually { floatingDay(harness)?.label != day.label })
        harness.hold(at: 0)
        #expect(harness.drawn().faults.isEmpty, "\(harness.drawn().faults)")
    }

    // capability: conversation.floating-date
    @Test("A deletion that brings a day's divider back down never draws it over the day that floats from then on")
    func daysNeverOverlap() async throws {
        let old = Self.daily(64)
        let harness = try await conversation(old, height: 700)
        defer { harness.close() }
        let day = try #require(try dividers(harness).last)
        // The last divider rests well below the header.
        harness.window.setContentSize(
            NSSize(width: 620, height: harness.clip.bounds.maxY - day.frame.minY + Self.insets.top + 160))
        await settle(harness) { harness.still }
        harness.service.messages = old + arriving(1..<2) + arriving(3..<8)
        try #require(await eventually { harness.cell(showing: "New-7") != nil && harness.still })
        wiggle(harness)
        try #require(floatingDay(harness)?.label == day.label)
        let float = try #require(floatingDay(harness)?.view)
        // The days' own drawing, not their rows' margins.
        func drawn(_ view: NSView) throws -> CGRect {
            CATransaction.flush()
            let layer = try #require(view.layer?.presentation())
            return layer.convert(layer.bounds, to: try #require(harness.scrollView?.layer?.presentation()))
        }
        harness.service.messages = old
        try #require(await eventually { floatingDay(harness)?.label != day.label })
        for time in [0, 0.03, 0.06, 0.1] {
            harness.hold(at: time)
            if let layer = float.layer {
                let began = layer.animationKeys()?.compactMap { layer.animation(forKey: $0)?.beginTime }.max()
                layer.speed = 0
                layer.timeOffset = (began ?? CACurrentMediaTime()) + time
            }
            let divider = try #require(
                Harness.views(in: harness.clip).compactMap { $0 as? TimelineCell }.first {
                    $0.window != nil && $0.entry?.kind == .day(day.label, new: false)
                })
            let days = (float: try drawn(float), divider: try drawn(divider))
            #expect(float.isHidden || days.float.maxY <= days.divider.minY + 1, "\(time): \(days)")
        }
    }

    private func timeUntilShown(_ body: String, in harness: Harness, after change: () -> Void) async -> Duration {
        let start = ContinuousClock.now
        change()
        _ = await eventually(timeout: .seconds(20)) {
            harness.layout()
            return harness.top(of: body) != nil
        }
        return .now - start
    }

    /// A busy conversation whose formatted bodies are rendered, as the app renders them off the main thread before a
    /// timeline shows them.
    private func received(_ count: Int, roomID: String) -> [ChatMessage] {
        let messages = busyConversation(count, roomID: roomID, tag: UUID().uuidString)
        for message in messages where message.formattedBody != nil {
            _ = MessageBodyRenderer.shared.render(body: message.body, formattedBody: message.formattedBody)
        }
        return messages
    }

    @Test(
        "A room's 1,000 messages arrive and its newest rows are on screen within budget", .tags(.budget),
        .enabled(if: budgetsEnabled))
    func openBudget() async {
        let time = await fastest {
            let harness = Harness(messages: [])
            defer { harness.close() }
            await settle(harness)
            let messages = received(1_000, roomID: Self.room.id)
            return await timeUntilShown(messages[999].body, in: harness) { harness.service.messages = messages }
        }
        #expect(time < .milliseconds(350), "\(time)")
    }

    @Test(
        "Switching between two 1,000-message rooms shows the other's newest rows within budget", .tags(.budget),
        .enabled(if: budgetsEnabled))
    func switchBudget() async {
        let other = ChatRoom(id: "!other:example.org", name: "Other")
        let time = await fastest {
            let harness = Harness(messages: busyConversation(1_000, roomID: Self.room.id, tag: UUID().uuidString))
            defer { harness.close() }
            await settle(harness)
            let messages = received(1_000, roomID: other.id)
            return await timeUntilShown(messages[999].body, in: harness) {
                harness.service.messages = messages
                harness.hosting.rootView = harness.fixture(other)
            }
        }
        #expect(time < .milliseconds(260), "\(time)")
    }

    /// Scrolls up `step` points at a time from the newest message, laying out and drawing each step as a frame
    /// would, until the oldest message is on screen; `each` runs after every step.
    private func scrollToTop(
        _ harness: Harness, step: CGFloat = 40, each: (Duration) async -> Void = { _ in }
    ) async {
        for _ in 0..<20_000 {
            let top = harness.clip.bounds.minY
            if top <= 0 && !harness.service.hasMoreHistory { return }
            let start = ContinuousClock.now
            harness.scroll(toTop: max(0, top - step))
            harness.hosting.displayIfNeeded()
            // Work the step queued for after the frame, like a history request, runs before the next one.
            await Task.yield()
            await each(.now - start)
        }
        Issue.record("Never reached the oldest message")
    }

    @Test(
        "Scrolling a 1,000-message room up to its first message keeps its slowest step within budget", .tags(.budget),
        .enabled(if: budgetsEnabled))
    func scrollBudget() async {
        var steps = 0
        let worst = await fastest {
            let harness = Harness(messages: busyConversation(1_000, roomID: Self.room.id, tag: UUID().uuidString))
            defer { harness.close() }
            harness.timeline.onPage = { true }
            harness.window.setContentSize(NSSize(width: 760, height: 900))
            harness.window.orderFrontRegardless()
            await settle(harness)
            var worst = Duration.zero
            steps = 0
            await scrollToTop(harness) {
                worst = max(worst, $0)
                steps += 1
            }
            return worst
        }
        #expect(steps > 1_000)
        #expect(worst < .milliseconds(300), "\(worst)")
    }

    // capability: conversation.intro
    @Test("A conversation whose loaded history shows nothing loads the rest and shows its intro")
    func emptyConversationShowsIntro() async throws {
        let harness = Harness(messages: [])
        defer { harness.close() }
        harness.timeline.onPage = { true }
        await settle(harness)
        #expect(await eventually { harness.showsWelcome })
        #expect(!harness.service.hasMoreHistory)
    }

    @Test("An empty-cache room whose first page brings messages and reaches the start never flashes welcome alone")
    func emptyCacheWithMessagesNeverFlashesWelcomeAlone() async throws {
        let room = FakeOpenRoom(Self.room.id, cached: [])
        let harness = Harness(opening: room)
        defer { harness.close() }
        room.pageGate.arm()
        defer { room.pageGate.release() }
        let opening = Task { await harness.service.selectRoom(Self.room.id) }
        #expect(await eventually { room.pageGate.isWaiting })
        let timeline = try #require(room.timelines.all.first)
        timeline.olderPages = [
            [
                FakeTimelineItem(textEvent("$w0", body: "Hello")),
                FakeTimelineItem(textEvent("$w1", body: "World")),
            ]
        ]
        timeline.startReached = true
        var sawWelcomeWithoutMessages = false
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                let cells = Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }
                    .filter { $0.window != nil }
                let hasWelcome = cells.contains { if case .welcome = $0.entry?.kind { true } else { false } }
                let hasMessage = cells.contains { if case .message = $0.entry?.kind { true } else { false } }
                if hasWelcome && !hasMessage { sawWelcomeWithoutMessages = true }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }
        room.pageGate.release()
        await opening.value
        await settle(harness) { harness.top(of: "World") != nil && harness.showsWelcome }
        #expect(!sawWelcomeWithoutMessages)
    }

    @Test("A conversation whose older pages never show anything stops loading them and shows its intro")
    func hiddenHistoryShowsIntro() async throws {
        let harness = Harness(messages: [])
        defer { harness.close() }
        await settle(harness)
        #expect(await eventually { harness.showsWelcome })
        #expect(harness.service.hasMoreHistory && !harness.service.loadsMoreHistory)
    }

    @Test("Scrolling up through history at a reading pace never reaches the loading row")
    func historyArrivesAhead() async throws {
        let all = busyConversation(400, roomID: Self.room.id, tag: UUID().uuidString)
        // History loads screens ahead, and a screen is what shows between the header and composer: a real window's.
        let harness = Harness(messages: Array(all.suffix(100)), height: 600)
        defer { harness.close() }
        harness.timeline.gate.arm()
        harness.timeline.onPage = {
            let loaded = harness.service.messages.count + 100
            harness.service.messages = Array(all.suffix(loaded))
            return loaded >= all.count
        }
        await settle(harness)
        let table = try #require(harness.scrollView?.documentView as? NSTableView)
        var waited = 0
        var stalls = 0
        // While older history exists, the row under the top spacer is its loading row.
        // 40 points a frame; each page takes 20 frames, a third of a second at 60 Hz, to arrive.
        await scrollToTop(harness) { _ in
            if harness.timeline.gate.isWaiting {
                waited += 1
                if waited == 20 {
                    waited = 0
                    harness.timeline.gate.release()
                    harness.timeline.gate.arm()
                }
            }
            let top = harness.clip.bounds.minY + Self.insets.top
            if harness.service.hasMoreHistory && top < table.rect(ofRow: 1).maxY { stalls += 1 }
        }
        #expect(harness.service.messages.count == all.count)
        #expect(stalls == 0)
    }

    @Test(
        "50 new messages land on a 1,000-message room's newest rows within budget", .tags(.budget),
        .enabled(if: budgetsEnabled))
    func appendBudget() async {
        let time = await fastest {
            let tag = UUID().uuidString
            let messages = busyConversation(1_050, roomID: Self.room.id, tag: tag)
            let harness = Harness(messages: Array(messages.prefix(1_000)))
            defer { harness.close() }
            await settle(harness)
            return await timeUntilShown(messages[1_049].body, in: harness) { harness.service.messages = messages }
        }
        #expect(time < .milliseconds(300), "\(time)")
    }
}

/// Rows on their own: no window needed.
@MainActor
struct MessageRowLayoutTests {
    @Test("A long message wraps at the column's width in a wide pane, and at the pane's in a narrow one")
    func wrapsAtTheColumn() {
        let message = ChatMessage(
            id: "$long", roomID: "!timeline:example.org", senderID: "@a:example.org", senderName: "Avery",
            body: String(repeating: "word ", count: 600), timestamp: Date(timeIntervalSince1970: 0))
        func height(pane: CGFloat) -> CGFloat {
            let row = MessageRow(message: message, grouped: false, own: false, hovered: false)
                .environmentObject(AppearanceStore())
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: pane, height: 10_000)).height
        }
        let column = height(pane: ConversationGrid.rowWidth)
        #expect(height(pane: 2 * ConversationGrid.rowWidth) == column)
        #expect(height(pane: 600) > column)
    }

    @Test("A sender's one-line message takes 55 pt with the gap above it, and each one under it 29")
    func rhythm() {
        let appearance = AppearanceStore()
        let saved = appearance.density
        defer { appearance.density = saved }
        appearance.density = .comfortable
        let message = ChatMessage(
            id: "$one", roomID: "!timeline:example.org", senderID: "@a:example.org", senderName: "Avery",
            body: "One line", timestamp: Date(timeIntervalSince1970: 0))
        func height(grouped: Bool) -> CGFloat {
            let row = MessageRow(message: message, grouped: grouped, own: false, hovered: false)
                .environmentObject(appearance)
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: 744, height: 10_000)).height
        }
        #expect(abs(height(grouped: false) - 55) <= 0.5, "\(height(grouped: false))")
        let grouped = height(grouped: true)
        #expect(abs(grouped - 29) <= 0.5, "\(grouped)")
        appearance.density = .compact
        #expect(height(grouped: true) < grouped, "Compact is the closer of the two")
    }

    @Test("A day takes the same room in both densities")
    func dayDivider() {
        let appearance = AppearanceStore()
        let saved = appearance.density
        defer { appearance.density = saved }
        func height(_ density: MessageDensity) -> CGFloat {
            appearance.density = density
            let day = TimelineDayDivider(label: "Today", isThread: false).environmentObject(appearance)
            return NSHostingController(rootView: day).sizeThatFits(in: CGSize(width: 744, height: 10_000)).height
        }
        #expect(height(.comfortable) == height(.compact))
    }

    @Test(
        "Hovering a message shows its time and add-reaction chip without changing its height",
        arguments: [CGFloat(360), 800], [MessageDensity.comfortable, .compact])
    func hoverKeepsHeight(width: CGFloat, density: MessageDensity) throws {
        let appearance = AppearanceStore()
        let saved = appearance.density
        defer { appearance.density = saved }
        appearance.density = density
        var message = ChatMessage(
            id: "$one", roomID: "!timeline:example.org", senderID: "@reader:example.org", senderName: "Reader",
            body: "One line", timestamp: Date(timeIntervalSince1970: 0))
        func height(hovered: Bool) -> CGFloat {
            let row = MessageRow(message: message, grouped: true, own: true, hovered: hovered, timeLabel: "12:00 AM")
                .environmentObject(appearance)
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        }
        let resting = height(hovered: false)
        #expect(height(hovered: true) == resting)
        // A comfortable one-line row stays under 36 pt.
        if density == .comfortable { #expect(resting < 36) }
        message.isEdited = true
        #expect(height(hovered: false) == resting, "(edited) sits on the last line")
        message.reactions = [MessageReaction(key: "👍", count: 1, mine: true)]
        message.replyCount = 2
        message.lastReply = ThreadReply(
            senderID: "@julia:example.org", senderName: "Julia", timestamp: Date(timeIntervalSince1970: 0))
        let decorated = height(hovered: false)
        #expect(height(hovered: true) == decorated)
    }
}

/// The timeline's table on its own: no window needed.
@MainActor
struct TimelineRowHeightTests {
    @Test("A day line keeps its height when its cell reports the height of the message it showed last")
    func reusedCellKeepsRowHeight() async throws {
        let context = TimelineRowContext()
        context.appearance = AppearanceStore()
        let coordinator = TimelineTableCoordinator()
        let scrollView = coordinator.makeView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let welcome = TimelineWelcome(
            name: "Timeline", topic: "", isDirect: false, isPrivate: false, isEncrypted: false)
        coordinator.update(
            TimelineTable(
                entries: [
                    TimelineEntry(id: "welcome", kind: .welcome(welcome)),
                    TimelineEntry(id: "day", kind: .day("Today", new: false)),
                ], context: context, live: true, bottomAligned: true, focusedEventID: nil, jumpID: nil,
                startsAtUnread: false, memoryKey: nil, canLoadOlder: false, canLoadNewer: false,
                scroller: TimelineScroller(), onLoadOlder: {}, onLoadNewer: {}, onScroll: { _, _ in }))
        scrollView.tile()
        let table = try #require(scrollView.documentView as? NSTableView)
        // Under the spacer and the welcome.
        let row = 2
        #expect((table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TimelineCell)?.entry?.id == "day")
        let height = table.rect(ofRow: row).height
        // As SwiftUI reports from a cell the table reused and has already sized for the day line.
        context.onHeight("day", height + 150)
        await drainMainActor()
        #expect(table.rect(ofRow: row).height == height)
    }

    @Test("Recycled cells drop their hosted SwiftUI rootView so idle cells do not retain or observe old timelines")
    func recycledCellsDropRootView() throws {
        let context = TimelineRowContext()
        context.appearance = AppearanceStore()
        let coordinator = TimelineTableCoordinator()
        let scrollView = coordinator.makeView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        coordinator.update(
            TimelineTable(
                entries: [TimelineEntry(id: "day", kind: .day("Today", new: false))], context: context, live: true,
                bottomAligned: true, focusedEventID: nil, jumpID: nil, startsAtUnread: false, memoryKey: nil,
                canLoadOlder: false, canLoadNewer: false, scroller: TimelineScroller(), onLoadOlder: {},
                onLoadNewer: {}, onScroll: { _, _ in }))
        scrollView.tile()
        let table = try #require(scrollView.documentView as? NSTableView)
        let cell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? TimelineCell)
        #expect(cell.row != nil)
        coordinator.recycleCells()
        #expect(cell.row == nil)
    }

    @Test("Reopening a conversation at the same width keeps cached row heights, and a new width invalidates them")
    func widePaneResizePreservesCachedRowHeights() throws {
        let matrix = MatrixService.scratch()
        let key = TimelineMemory.Key(
            sessionID: matrix.notificationSessionID, roomID: "!wide:example.org", threadRootID: nil)
        defer { TimelineMemory.heights.removeAll { $0.key == key } }
        let appearance = AppearanceStore()
        let topic = String(
            repeating: "A long channel topic that wraps across several lines inside the column. ", count: 6)
        let welcome = TimelineWelcome(
            name: "Wide", topic: topic, isDirect: false, isPrivate: false, isEncrypted: false)
        let entries: [TimelineEntry] =
            [TimelineEntry(id: "welcome", kind: .welcome(welcome))]
            + (0..<40).map { index in
                let message = ChatMessage(
                    id: "$w\(index)", roomID: "!wide:example.org", senderID: "@a:example.org", senderName: "Alice",
                    body: "Message \(index)", timestamp: Date(timeIntervalSince1970: Double(index) * 60))
                return TimelineEntry(
                    id: message.id,
                    kind: .message(
                        TimelineMessageEntry(
                            message: message, grouped: false, time: "10:00 AM", saved: false, pinned: false,
                            highlighted: false, sendBusy: false)))
            }

        func makeCoordinator(width: CGFloat) -> (TimelineTableCoordinator, NSScrollView, NSTableView) {
            let context = TimelineRowContext()
            context.matrix = matrix
            context.appearance = appearance
            let coordinator = TimelineTableCoordinator()
            let scrollView = coordinator.makeView()
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: 300)
            coordinator.update(
                TimelineTable(
                    entries: entries, context: context, live: true, bottomAligned: true, focusedEventID: nil,
                    jumpID: nil, startsAtUnread: false, memoryKey: key, canLoadOlder: false, canLoadNewer: false,
                    scroller: TimelineScroller(), onLoadOlder: {}, onLoadNewer: {}, onScroll: { _, _ in }))
            scrollView.tile()
            let table = scrollView.documentView as! NSTableView
            return (coordinator, scrollView, table)
        }

        // First open at 1100 pt: scroll to top so welcome is measured, then hold heights.
        let (first, scroll1, table1) = makeCoordinator(width: 1100)
        scroll1.contentView.scroll(to: .zero)
        scroll1.reflectScrolledClipView(scroll1.contentView)
        // Trigger exact measurement of the welcome row at row 1 (under spacer row 0).
        let welcomeCell = try #require(table1.view(atColumn: 0, row: 1, makeIfNecessary: true) as? TimelineCell)
        let measuredWelcome = ceil(welcomeCell.height(width: 1100))
        // Force coordinator to measure welcome via scroll-top settle.
        first.update(
            TimelineTable(
                entries: entries,
                context: {
                    let c = TimelineRowContext()
                    c.matrix = matrix
                    c.appearance = appearance
                    return c
                }(), live: true, bottomAligned: true, focusedEventID: nil, jumpID: nil, startsAtUnread: false,
                memoryKey: key, canLoadOlder: false, canLoadNewer: false, scroller: TimelineScroller(), onLoadOlder: {},
                onLoadNewer: {}, onScroll: { _, _ in }))
        // Only hold heights once row 1 has its real measured height.
        #expect(abs(table1.rect(ofRow: 1).height - measuredWelcome) < 1)
        first.holdHeights()

        // Reopen at the same width (1100 pt): off-screen welcome row keeps its measured height.
        let (_, _, tableSameWidth) = makeCoordinator(width: 1100)
        #expect(abs(tableSameWidth.rect(ofRow: 1).height - measuredWelcome) < 1)

        // Reopen at a narrower width (500 pt): rows span the pane width, so the 1100 pt height cache does not apply.
        let (_, _, tableNarrower) = makeCoordinator(width: 500)
        #expect(abs(tableNarrower.rect(ofRow: 1).height - measuredWelcome) > 1)
    }
}

/// The timeline's pointer tracking on its own: no window needed.
@MainActor
struct TimelineHoverTests {
    enum ExitSource: CaseIterable { case row, toolbar }

    /// AppKit's exit event for one tracking area, as it hands it to the area's owner.
    private func exit(_ area: NSTrackingArea) throws -> NSEvent {
        try #require(
            NSEvent.enterExitEvent(
                with: .mouseExited, location: NSPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0,
                trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil))
    }

    @Test(
        "The pointer leaving a control in a message, like the replies bar, or one on the hover toolbar keeps the hover",
        arguments: ExitSource.allCases)
    func innerExitKeepsHover(source: ExitSource) throws {
        let scrollView = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        // A row's SwiftUI content, and the toolbar floating over the rows.
        let row = NSHostingView(rootView: Color.clear)
        row.frame = scrollView.bounds
        scrollView.documentView = row
        let toolbar = TimelineToolbarView(rootView: nil)
        scrollView.addSubview(toolbar)
        scrollView.updateTrackingAreas()
        var hovering = true
        scrollView.onPointer = { hovering = $0 != nil }

        // SwiftUI tracks the pointer for a control's hover in an area its hosting view owns.
        let view: NSView = source == .row ? row : toolbar
        let control = NSTrackingArea(
            rect: NSRect(x: 0, y: 0, width: 80, height: 30), options: [.mouseEnteredAndExited, .activeInActiveApp],
            owner: view)
        view.mouseExited(with: try exit(control))
        #expect(hovering)

        // Leaving the timeline itself ends it.
        let timeline = try #require(scrollView.trackingAreas.first { $0.owner === scrollView })
        scrollView.mouseExited(with: try exit(timeline))
        #expect(!hovering)
    }
}

@MainActor
struct TimelinePointerTests {
    @Test("Resizing the timeline keeps its one pointer area, so the hovered message gets no exit and never blinks")
    func resizeKeepsHoverArea() throws {
        let scrollView = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scrollView.updateTrackingAreas()
        let area = try #require(scrollView.trackingAreas.first { $0.owner === scrollView })
        // A live resize or a pane drag, which has AppKit update tracking areas at every step.
        for width in [380.0, 440, 360, 420] {
            scrollView.setFrameSize(NSSize(width: width, height: 300))
            scrollView.updateTrackingAreas()
        }
        let areas = scrollView.trackingAreas.filter { $0.owner === scrollView }
        #expect(areas.count == 1 && areas.first === area)
    }

    @Test("A covered timeline clears hover and ignores pointer movement and text cursor updates beneath a modal")
    func coveredTimelineBlocksHoverAndCursor() throws {
        let window = offscreenWindow(NSSize(width: 400, height: 300))
        defer {
            window.contentView = nil
            window.close()
        }
        let scrollView = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let textView = MessageTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textStorage?.setAttributedString(
            NSAttributedString(
                string: "https://example.org",
                attributes: [
                    .link: URL(string: "https://example.org")!,
                    .font: NSFont.systemFont(ofSize: 14),
                ]))
        scrollView.documentView = textView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        var lastPointer: NSPoint? = NSPoint(x: 10, y: 10)
        scrollView.onPointer = { lastPointer = $0 }
        let layout = try #require(textView.layoutManager)
        let glyphPoint = textView.convert(NSPoint(x: 12, y: 8), to: nil)
        let move = try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved, location: glyphPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))

        scrollView.isCovered = true
        #expect(lastPointer == nil)
        #expect(textView.effectivelyCovered)
        scrollView.mouseMoved(with: move)
        #expect(lastPointer == nil)
        textView.mouseMoved(with: move)
        #expect(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 0, effectiveRange: nil) == nil)

        scrollView.isCovered = false
        #expect(!textView.effectivelyCovered)
        scrollView.mouseMoved(with: move)
        #expect(lastPointer == glyphPoint)
        textView.mouseMoved(with: move)
        #expect(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 0, effectiveRange: nil) != nil)
    }

    @Test("Compact message row estimates omit comfortable mode's separate sender header line")
    func compactEstimateMatchesDensity() {
        let message = ChatMessage(
            id: "$m1", roomID: "!r:example.org", senderID: "@a:example.org", senderName: "Alice",
            body: "Short line", timestamp: Date(timeIntervalSince1970: 0))
        let entry = TimelineEntry(
            id: "$m1",
            kind: .message(
                TimelineMessageEntry(
                    message: message, grouped: false, time: "10:00", saved: false, pinned: false, highlighted: false,
                    sendFailure: nil, sendBusy: false)))
        let m = Metrics()
        let comfortable = TimelineTableCoordinator.estimateHeight(
            for: entry, rowWidth: 600, metrics: m, compact: false, isThread: false)
        let compact = TimelineTableCoordinator.estimateHeight(
            for: entry, rowWidth: 600, metrics: m, compact: true, isThread: false)
        #expect(comfortable - compact >= 20)
    }
}

@MainActor
struct ReplyPreviewLayoutTests {
    @Test(
        "A reply keeps its height while its original loads, arrives or fails",
        arguments: [CGFloat(320), 800])
    func heightHolds(width: CGFloat) {
        let matrix = MatrixService.scratch()
        let appearance = AppearanceStore()
        let message = ChatMessage(
            id: "$reply", roomID: "!room:example.org", senderID: "@reader:example.org", senderName: "Reader",
            body: "Agreed", timestamp: Date(timeIntervalSince1970: 0))
        func height(_ preview: ChatReplyPreview) -> CGFloat {
            let view = ReplyPreviewView(matrix: matrix, message: message, preview: preview, origin: nil)
                .environmentObject(appearance)
            return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        }
        let loading = height(ChatReplyPreview(state: .pending, eventID: "$original"))
        let original = String(repeating: "The original message runs long enough to wrap at any width. ", count: 4)
        let loaded = ChatReplyPreview(
            state: .ready, eventID: "$original", senderID: "@alice:example.org", senderName: "Alice", body: original)
        #expect(height(loaded) == loading)
        #expect(height(ChatReplyPreview(state: .failed, eventID: "$original")) == loading)
        #expect(height(ChatReplyPreview(state: .unavailable, eventID: "$original")) == loading)
    }

    @Test("A channel copy of a thread reply keeps its label and height steady when its skeleton bar appears")
    func threadCopyHeightHolds() async throws {
        final class SlowOriginRoom: Room, @unchecked Sendable {
            let gate = Gate()
            init() { super.init(noHandle: .init()) }
            required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
            override func id() -> String { "!room:example.org" }
            override func loadOrFetchEvent(eventId: String) async throws -> TimelineEvent {
                await gate.wait()
                throw URLError(.cancelled)
            }
        }
        let zoom = Metrics(zoom: 1.25)
        let slowRoom = SlowOriginRoom()
        slowRoom.gate.arm()
        defer { slowRoom.gate.release() }
        let matrix = MatrixService.scratch()
        matrix.configureRoomOpenForChecks(
            client: FakeClient(rooms: [slowRoom]), roomList: FakeRoomListService(),
            user: ChatUser(id: "@reader:example.org", name: "Reader"))
        let appearance = AppearanceStore()
        var copy = ChatMessage(
            id: "$copy", roomID: "!room:example.org", senderID: "@reader:example.org", senderName: "Reader",
            body: "Also in channel", timestamp: Date(timeIntervalSince1970: 0))
        copy.repliedToThread = true
        let normal = ChatMessage(
            id: "$reply", roomID: "!room:example.org", senderID: "@reader:example.org", senderName: "Reader",
            body: "Normal reply", timestamp: Date(timeIntervalSince1970: 0))
        let ready = ChatReplyPreview(
            state: .ready, eventID: "$original", senderID: "@alice:example.org", senderName: "Alice", body: "Original")
        func host(_ message: ChatMessage) -> NSHostingController<AnyView> {
            NSHostingController(
                rootView: AnyView(
                    ReplyPreviewView(matrix: matrix, message: message, preview: ready, origin: nil)
                        .environmentObject(appearance).environment(\.metrics, zoom)))
        }
        let copyHost = host(copy)
        let readyHost = host(normal)
        let size = copyHost.sizeThatFits(in: CGSize(width: 500, height: 10_000))
        let readyHeight = readyHost.sizeThatFits(in: CGSize(width: 500, height: 10_000)).height
        #expect(size.height == readyHeight)

        let window = offscreenWindow(NSSize(width: 500, height: size.height))
        defer {
            window.contentView = nil
            window.close()
        }
        copyHost.view.frame = NSRect(origin: .zero, size: NSSize(width: 500, height: size.height))
        window.contentView = copyHost.view
        copyHost.view.layoutSubtreeIfNeeded()
        func pixels() -> NSBitmapImageRep? {
            guard let rep = copyHost.view.bitmapImageRepForCachingDisplay(in: copyHost.view.bounds) else { return nil }
            copyHost.view.cacheDisplay(in: copyHost.view.bounds, to: rep)
            return rep
        }
        let before = try #require(pixels())
        func diff() -> (yRange: ClosedRange<Int>, width: CGFloat)? {
            guard let after = pixels(), let old = before.bitmapData, let new = after.bitmapData else { return nil }
            let stride = after.bytesPerRow
            let bpp = after.bitsPerPixel / 8
            var minY: Int?
            var maxY: Int?
            var minX = stride
            var maxX = -1
            for y in 0..<after.pixelsHigh where memcmp(old + y * stride, new + y * stride, stride) != 0 {
                minY = minY ?? y
                maxY = y
                minX = min(minX, (0..<stride).first { old[y * stride + $0] != new[y * stride + $0] }!)
                maxX = max(maxX, (0..<stride).last { old[y * stride + $0] != new[y * stride + $0] }!)
            }
            guard let low = minY, let high = maxY, maxX >= minX else { return nil }
            let span = CGFloat(maxX / bpp - minX / bpp + 1) * copyHost.view.bounds.width / CGFloat(after.pixelsWide)
            return (low...high, span)
        }
        #expect(await eventually { (diff()?.width ?? 0) >= zoom(240) - 2 })
        #expect(copyHost.sizeThatFits(in: CGSize(width: 500, height: 10_000)).height == readyHeight)
        // Only the second-line skeleton bar may appear; the top half ("replied to a thread:") must stay completely still.
        let changed = try #require(diff())
        #expect(changed.yRange.lowerBound >= before.pixelsHigh / 2)
    }
}
