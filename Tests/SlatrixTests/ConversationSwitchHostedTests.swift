import AppKit
import MatrixRustSDK
import SwiftUI
import Testing

@testable import Slatrix

/// Switching conversations in the whole window, offscreen, against SDK fakes whose timelines the test holds back;
/// needs an awake display. A recorder samples the window after every run-loop pass, once Core Animation has committed
/// it: which conversation the header shows, which conversation's rows are on screen and where, whether placeholder rows
/// or a spinner show, which table shows the rows, and how many rows the pass measured. The header and the placeholder
/// rows are read from the window's pixels, as drawn.
@MainActor
@Suite(
    .serialized, .tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct ConversationSwitchHostedTests {
    struct Frame: CustomStringConvertible {
        var at: Duration
        var date = Date()
        /// The conversation whose header the frame shows, told apart by its pixels once the recording ends.
        var header: String?
        var headerPixels: [Int] = []
        /// Visible message rows by event ID, with their top in the window.
        var rows: [String: CGFloat]
        var rooms: Set<String>
        var loading: Bool
        /// Placeholder rows drawn in the message pane, holding the place of rows being read.
        var placeholder = false
        /// The conversation's introduction, which tops one read back to its start.
        var intro = false
        /// The timeline's table; a new one builds its cells and measures every row it shows afresh.
        var table: ObjectIdentifier?
        /// Rows measured in the pass that drew this frame.
        var measured = 0
        var description: String {
            let ms = Int((at / .milliseconds(1)).rounded())
            let table = table.map { String(UInt(bitPattern: $0.hashValue) % 10_000) } ?? "-"
            return
                "\(ms) ms header=\(header ?? "-") rows=\(rows.count) of \(rooms.sorted()) loading=\(loading) placeholder=\(placeholder) intro=\(intro) table=\(table) measured=\(measured)"
        }
    }

    @MainActor final class Harness {
        let rooms: [FakeOpenRoom]
        /// Credentials and vaults of its own, so the window never reaches the development build's.
        private let folder: TemporaryDirectory
        let matrix: MatrixService
        let window: NSWindow
        let hosting: NSHostingView<AnyView>
        var frames: [Frame] = []
        /// What the app logged about its speed from the click on.
        var log: [String] = []
        private var observer: CFRunLoopObserver?
        private let wallpaper: Any?
        private var clicked = ContinuousClock.now
        private var clickDate = Date()
        private var passes = 0

        init() throws {
            _ = NSApplication.shared
            folder = try TemporaryDirectory()
            let credentials = SecureSessionStore(file: folder.path("credentials.json"))
            // Signed in as far as the drafts vault can tell, so it can make the account's key.
            try credentials.save(
                StoredSession(
                    accessToken: "synthetic-token", userId: "@me:example.org", deviceId: "FIXTURE",
                    homeserverUrl: "https://example.org", storeID: UUID().uuidString,
                    storeKey: Data(repeating: 0x31, count: 32)))
            let key: @Sendable (String) async throws -> Data = { try credentials.localStateKey(accountID: $0) }
            matrix = MatrixService(
                credentials: credentials, storeRoots: [folder.path("support"), folder.path("caches")])
            // Every window opens as it first would, on the first conversation, whatever an earlier test chose.
            for key in ["layout.paneWidth", "layout.sidebarHidden", "room.@me:example.org"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            wallpaper = UserDefaults.standard.object(forKey: "appearance.chatWallpaper")
            let rooms = (0..<4).map { index in
                FakeOpenRoom(
                    "!switch\(index):example.org",
                    cached: (0..<40).map { message in
                        FakeTimelineItem(
                            textEvent(
                                "$s\(index)-\(message)",
                                body: "Room \(index) message \(message). "
                                    + String(repeating: "Words that wrap the line. ", count: message % 4 * 3),
                                sender: message % 3 == 0 ? "@alice:example.org" : "@bob:example.org",
                                timestamp: 1_700_000_000_000 + UInt64(message) * 60_000))
                    })
            }
            self.rooms = rooms
            // Older pages wait on the server throughout, so the rows only change when the switch changes them.
            for room in rooms { room.pageGate.arm() }
            matrix.configureRoomOpenForChecks(
                client: FakeClient(rooms: rooms), roomList: FakeRoomListService(),
                user: ChatUser(id: "@me:example.org", name: "Me"))
            matrix.status = .ready
            // Its doodles are as faint as the placeholder rows `tinted` looks for.
            let appearance = AppearanceStore()
            appearance.chatWallpaper = false
            hosting = NSHostingView(
                rootView: AnyView(
                    RootView(
                        matrix: matrix,
                        localStore: ProtectedLocalStateStore(
                            directory: ProtectedLocalStateStore.directory(in: folder.url), keyProvider: key),
                        attachmentDrafts: AttachmentDraftStore(
                            directory: AttachmentDraftStore.directory(in: folder.url), keyProvider: key)
                    ).environmentObject(appearance)
                        .environment(\.metrics, Metrics(zoom: 1))))
            window = offscreenWindow(
                NSSize(width: 1_440, height: 900),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = hosting
            window.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
            // As sync delivers them, once the window is up.
            matrix.rooms = rooms.indices.map { ChatRoom(id: rooms[$0].id(), name: "room-\($0)") }
            matrix.roomsLoaded = true
        }

        func close() {
            for room in rooms { room.pageGate.release() }
            UserDefaults.standard.set(wallpaper, forKey: "appearance.chatWallpaper")
            if let observer { CFRunLoopObserverInvalidate(observer) }
            window.contentView = nil
            window.close()
        }

        func name(_ index: Int) -> String { "room-\(index)" }

        static func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

        /// What the window shows now, without laying anything out.
        func sample() -> Frame {
            let views = Self.views(in: hosting).filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
            var rows: [String: CGFloat] = [:]
            var rooms = Set<String>()
            var intro = false
            for case let cell as TimelineCell in views {
                guard let scroll = cell.enclosingScrollView, cell.frame.height > 1,
                    cell.convert(cell.bounds, to: nil).intersects(scroll.convert(scroll.bounds, to: nil))
                else { continue }
                switch cell.entry?.kind {
                case .message(let entry):
                    rows[entry.message.eventID] = cell.convert(cell.bounds, to: nil).minY
                    rooms.insert(entry.message.roomID)
                case .welcome: intro = true
                default: break
                }
            }
            // The timeline's own; the composer has a spinner of its own.
            let loading = views.contains { $0 is NSProgressIndicator && $0.enclosingScrollView is TimelineScrollView }
            var frame = Frame(
                at: ContinuousClock.now - clicked, rows: rows, rooms: rooms, loading: loading, intro: intro,
                table: views.first { $0 is TimelineTableView }.map(ObjectIdentifier.init))
            // The header runs over the timeline's top and the composer over its bottom; between them is the pane.
            if let scroll = views.first(where: { $0 is TimelineScrollView }) as? NSScrollView {
                let column = scroll.convert(scroll.bounds, to: nil)
                let insets = scroll.contentInsets
                // Its left part, the conversation's name, without the controls whose state changes as one moves about.
                frame.headerPixels = pixels(
                    in: CGRect(
                        x: column.minX, y: column.maxY - insets.top, width: column.width * 0.4, height: insets.top),
                    every: 1)
                if rows.isEmpty {
                    let pane = pixels(
                        in: CGRect(
                            x: column.minX, y: column.minY + insets.bottom, width: column.width,
                            height: column.height - insets.top - insets.bottom), every: 4)
                    // Eight placeholder rows tint about 4% of it.
                    frame.placeholder = Self.tinted(pane) > 0.02
                }
            }
            return frame
        }

        /// The window's pixels in `rect`, a frame in the window, as drawn, one every `points`: red, green and blue, a
        /// byte each.
        func pixels(in rect: CGRect, every points: Int) -> [Int] {
            let local = hosting.convert(rect, from: nil).integral
            // Drawn at one pixel to the step, as drawing the whole pane at the screen's scale takes several frames.
            guard local.width >= CGFloat(points), local.height >= CGFloat(points),
                let image = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(local.width) / points,
                    pixelsHigh: Int(local.height) / points, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0),
                let data = image.bitmapData
            else { return [] }
            image.size = local.size
            hosting.cacheDisplay(in: local, to: image)
            let bytes = image.bitsPerPixel / 8
            var pixels: [Int] = []
            pixels.reserveCapacity(image.pixelsHigh * image.pixelsWide)
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    let at = y * image.bytesPerRow + x * bytes
                    pixels.append(Int(data[at]) << 16 | Int(data[at + 1]) << 8 | Int(data[at + 2]))
                }
            }
            return pixels
        }

        /// How far apart two pixels are in each channel: the furthest and the nearest.
        static func apart(_ a: Int, _ b: Int) -> (most: Int, least: Int) {
            let red = abs(a >> 16 - b >> 16)
            let green = abs((a >> 8 & 0xFF) - (b >> 8 & 0xFF))
            let blue = abs((a & 0xFF) - (b & 0xFF))
            return (max(red, green, blue), min(red, green, blue))
        }

        /// The share of `pixels` tinted a shade off the background, the commonest one, as placeholder rows are filled;
        /// text, banners and cards stand out further.
        static func tinted(_ pixels: [Int]) -> Double {
            var counts: [Int: Int] = [:]
            for index in stride(from: 0, to: pixels.count, by: 16) { counts[pixels[index], default: 0] += 1 }
            guard let background = counts.max(by: { $0.value < $1.value })?.key else { return 0 }
            let tinted = pixels.count { pixel in
                let apart = apart(pixel, background)
                return apart.least >= 4 && apart.most <= 24
            }
            return Double(tinted) / Double(pixels.count)
        }

        /// The header's pixels for each conversation, read when the window settles on it.
        private var headers: [String: [Int]] = [:]

        /// Samples the window after every run-loop pass from now on.
        func record() {
            frames = []
            let observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
            ) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.frames.append(self.sample())
                    markPerformanceLog("frame")
                }
            }
            self.observer = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        /// Records a few more passes, for anything that lands late, then counts the rows each pass measured from the
        /// app's performance log.
        func stop() async -> [Frame] {
            let count = frames.count
            _ = await eventually { frames.count >= count + 10 }
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
            let start = clickDate
            frames.removeAll { $0.date < start }
            let messages = await performanceMessages(since: start - 1).map(\.message)
            log = Array(messages[(messages.lastIndex(of: "event=test.click") ?? 0)...])
            let passes = log.split(separator: "event=test.frame", omittingEmptySubsequences: false)
            #expect(passes.count > frames.count, "The log lacks some of the frames")
            for index in frames.indices { frames[index].header = header(frames[index].headerPixels) }
            for (index, pass) in zip(frames.indices, passes) {
                frames[index].measured = pass.filter { $0.hasPrefix("interval=rows.measure ") }
                    .compactMap { $0.split(separator: " ").first { $0.hasPrefix("rows=") } }
                    .compactMap { Int($0.dropFirst(5)) }.reduce(0, +)
            }
            return frames
        }

        /// As the app's menu sends it, woken from the run loop's wait as an event is: main-actor work the action queues
        /// runs before the frame is drawn, as after a real click. Sent from a main-actor job instead, that work would
        /// wait for the frame after.
        func menu(_ action: String) {
            let click = Timer(timeInterval: 0, repeats: false) { _ in
                MainActor.assumeIsolated {
                    self.clicked = .now
                    self.clickDate = Date()
                    markPerformanceLog("click")
                    NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": action])
                }
            }
            RunLoop.main.add(click, forMode: .common)
        }

        /// Clicks a notification for `eventID` in conversation `index`, as the OS hands its payload back.
        func notify(_ index: Int, _ eventID: String) throws {
            let sent = try #require(
                MatrixNotificationTarget(accountID: "@me:example.org", roomID: rooms[index].id(), eventID: eventID))
            PlatformIntegration.shared.open(try #require(MatrixNotificationTarget(userInfo: sent.userInfo)))
        }

        /// Until ten run-loop passes go by without a row measured, so the rows measured after a click are the click's
        /// and not those the conversation on screen was still preparing for a scroll.
        func idle() async {
            let counter = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
            ) { [weak self] _, _ in MainActor.assumeIsolated { self?.passes += 1 } }
            CFRunLoopAddObserver(CFRunLoopGetMain(), counter, .commonModes)
            defer { CFRunLoopObserverInvalidate(counter) }
            for _ in 0..<20 {
                let since = Date()
                let start = passes
                _ = await eventually { passes >= start + 10 }
                let measured = await performanceMessages(since: since).contains {
                    $0.message.hasPrefix("interval=rows.measure ")
                }
                if !measured { return }
            }
        }

        /// Until the window shows `index`'s newest message and nothing more is loading, then keeps its header.
        func settled(on index: Int) async -> Bool {
            let newest = "$s\(index)-39"
            var frame = sample()
            let settled = await eventually(timeout: .seconds(20)) {
                frame = sample()
                return frame.rows[newest] != nil && frame.rooms.count == 1 && !frame.loading
                    && Self.views(in: hosting).contains { ($0 as? NSTextView)?.isEditable == true }
            }
            headers[name(index)] = frame.headerPixels
            return settled
        }

        /// The conversation whose header `pixels` are closest to.
        private func header(_ pixels: [Int]) -> String? {
            headers.filter { $0.value.count == pixels.count }.min { a, b in
                distance(a.value, pixels) < distance(b.value, pixels)
            }?.key
        }

        private func distance(_ a: [Int], _ b: [Int]) -> Int {
            zip(a, b).reduce(0) { $0 + Self.apart($1.0, $1.1).most }
        }
    }

    /// What the reader would see wrong in `frames`, a switch to `to`.
    static func faults(_ frames: [Frame], to: String, held: Bool) -> [String] {
        func roomID(_ name: String?) -> String? { name.map { "!switch\($0.dropFirst(5)):example.org" } }
        var faults: [String] = []
        var firstSeen: [String: CGFloat] = [:]
        var loadingSince: Duration?
        for frame in frames {
            if Set([roomID(frame.header)].compactMap { $0 }).union(frame.rooms).count > 1 {
                faults.append("mixes conversations: \(frame)")
            }
            if frame.intro && frame.rows.isEmpty {
                faults.append("introduces a conversation it has not read: \(frame)")
            }
            // A conversation not held goes up empty, and placeholder rows hold its rows' place only past the delay
            // any loading state waits, which most reads never reach. The wait starts with the pane, up to 75 ms after the
            // click, and ends a frame or two before they are drawn.
            let delay = LoadingPresentation.indicatorDelay
            if frame.rows.isEmpty && held {
                faults.append("empty pane: \(frame)")
            } else if frame.rows.isEmpty && frame.placeholder && frame.at < delay {
                faults.append("placeholder rows before the loading delay: \(frame)")
            } else if frame.rows.isEmpty, !frame.placeholder, !frame.loading, frame.at > delay + .milliseconds(200) {
                faults.append("empty pane past the loading delay: \(frame)")
            }
            for (id, top) in frame.rows where frame.header == to {
                if let first = firstSeen[id], abs(first - top) > 0.5 {
                    faults.append("\(id) moved \(Int(top - first)) pt: \(frame)")
                }
                firstSeen[id] = firstSeen[id] ?? top
            }
            if frame.loading {
                loadingSince = loadingSince ?? frame.at
            } else if let since = loadingSince {
                if frame.at - since < LoadingPresentation.indicatorDelay {
                    faults.append("loading state for \(Int((frame.at - since) / .milliseconds(1))) ms: \(frame)")
                }
                loadingSince = nil
            }
        }
        for (before, after) in zip(frames, frames.dropFirst())
        where before.header == after.header && before.table != nil && before.table != after.table {
            faults.append("a new table for the conversation on screen: \(after)")
        }
        // The click's frame shows the next conversation.
        if let click = frames.first, click.header != to {
            faults.append("the click's frame still shows the previous conversation: \(click)")
        }
        if frames.isEmpty { faults.append("no frame recorded") }
        // Rows already held come with their heights; others are measured for the first screen only, once they are read.
        if let click = frames.first, click.rows.isEmpty, click.measured > 0 {
            faults.append("measured \(click.measured) rows before any were read: \(click)")
        }
        if let first = frames.first(where: { $0.header == to && !$0.rows.isEmpty }),
            first.measured > (held ? 0 : first.rows.count + 2)
        {
            faults.append("measured \(first.measured) rows to show \(first.rows.count): \(first)")
        }
        return faults
    }

    static func report(_ faults: [String], _ frames: [Frame]) -> Comment {
        "\(faults.joined(separator: "\n"))\nframes:\n\(frames.map(\.description).joined(separator: "\n"))"
    }

    @Test("Coming back to a conversation still open shows it whole in the frame of the click, and nothing moves")
    func heldSwitch() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        harness.menu("next-conversation")
        try #require(await harness.settled(on: 1))
        await harness.idle()
        harness.record()
        harness.menu("back")
        #expect(await harness.settled(on: 0))
        let frames = await harness.stop()
        let faults = Self.faults(frames, to: harness.name(0), held: true)
        #expect(faults.isEmpty, Self.report(faults, frames))
        // The performance report counts it too.
        #expect(harness.log.contains { $0.hasPrefix("interval=room.open ") && $0.hasSuffix(" measured=0") })
    }

    /// A cache read of a few frames, as on disk, and a slow one.
    @Test(
        "Opening a conversation not held shows it at once, and its rows land where they stay",
        arguments: [200, 600])
    func coldSwitch(read milliseconds: Int) async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        await harness.idle()
        harness.rooms[1].buildGate.arm()
        harness.record()
        harness.menu("next-conversation")
        let read = ContinuousClock.now + .milliseconds(milliseconds)
        _ = await eventually { ContinuousClock.now >= read }
        harness.rooms[1].buildGate.release()
        #expect(await harness.settled(on: 1))
        let frames = await harness.stop()
        let faults = Self.faults(frames, to: harness.name(1), held: false)
        #expect(faults.isEmpty, Self.report(faults, frames))
        // Frames drawn while the read was held, with placeholder rows once it outlasted the loading delay.
        let reading = frames.filter { $0.at < .milliseconds(milliseconds) && $0.rows.isEmpty }
        let outlasted = Duration.milliseconds(milliseconds) > LoadingPresentation.indicatorDelay
        #expect(!reading.isEmpty && reading.contains(where: \.placeholder) == outlasted, Self.report([], frames))
    }

    @Test("A jump to a message the conversation on screen lacks keeps its table while it checks the live timeline")
    func jumpKeepsPane() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        await harness.idle()
        let before = harness.sample()
        let room = harness.rooms[0]
        room.focusedItems = [FakeTimelineItem(textEvent("$far", body: "Far back"))]
        room.buildGate.arm()
        let jumping = Task { await harness.matrix.jumpToMessage(roomID: room.id(), eventID: "$far") }
        #expect(await eventually { room.buildGate.isWaiting })
        // Long enough for the window to draw whatever the jump changed.
        await harness.idle()
        let held = harness.sample()
        #expect(before.table != nil && held.table == before.table && held.rows == before.rows, "\(before)\n\(held)")
        room.buildGate.release()
        await jumping.value
    }

    /// Conversation 0 with 120 messages, some quoting others by index, scrolled `up` from the newest.
    private func quoting(_ quotes: [Int: String], up: CGFloat = 0) async throws -> Harness {
        let harness = try Harness()
        try #require(await harness.settled(on: 0))
        let items = (0..<120).map { index in
            FakeTimelineItem(
                textEvent(
                    "$q-\(index)", body: "Message \(index)", sender: "@bob:example.org",
                    timestamp: 1_700_000_000_000 + UInt64(index) * 600_000,
                    replyTo: quotes[index].map {
                        ReplyDetails(
                            id: $0,
                            details: .ready(
                                content: textEvent($0, body: "Quoted").content, sender: "@alice:example.org",
                                senderProfile: .unavailable, timestamp: 1_000,
                                eventOrTransactionId: .eventId(eventId: $0)))
                    }))
        }
        try #require(harness.rooms[0].timelines.all.first).emit([.reset(values: items)])
        try #require(await eventually { harness.sample().rows["$q-119"] != nil })
        // As in the active window.
        harness.matrix.readsConversation = true
        await harness.idle()
        scroll(harness, by: -up)
        return harness
    }

    private func scroll(_ harness: Harness, by way: CGFloat) {
        guard let scroll = Harness.views(in: harness.hosting).compactMap({ $0 as? TimelineScrollView }).first else {
            return
        }
        let clip = scroll.contentView
        clip.setBoundsOrigin(clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: way)).origin)
        scroll.reflectScrolledClipView(clip)
        harness.hosting.layoutSubtreeIfNeeded()
    }

    private func press(_ title: String, in view: NSView) throws {
        let button = try #require(accessible(title, in: view).first { $0.accessibilityRole?() == .button })
        try #require(button.accessibilityPerformPress?() == true)
    }

    /// Clicks the quote in the message `id`.
    private func follow(_ id: String, _ harness: Harness) throws {
        let cell = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                guard case .message(let entry) = $0.entry?.kind else { return false }
                return $0.window != nil && entry.message.eventID == id
            })
        try press("Quoted", in: cell)
    }

    private func leadsBack(_ harness: Harness) -> Bool {
        !accessible("Back to reply", in: harness.hosting).isEmpty
    }

    /// The ways back change with the landing, which the service hears a turn after the row shows.
    private func landed(_ harness: Harness) -> Bool { harness.matrix.jump?.landed.contains(nil) == true }

    // capability: conversation.back-from-quote
    @Test(
        "After following a quote, Back to reply returns the reply to where it was on screen",
        arguments: ["$q-40", "$far-20"])
    func backToReply(quoted: String) async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([110: quoted], up: 150)
        defer { harness.close() }
        // What the open timeline lacks opens in one around it.
        harness.rooms[0].focusedItems = (0..<40).map {
            FakeTimelineItem(textEvent("$far-\($0)", body: "Far \($0)", timestamp: UInt64($0) * 600_000))
        }
        try #require(harness.rooms[0].timelines.all.first).emit([
            .append(values: (120..<122).map { FakeTimelineItem(textEvent("$q-\($0)", body: "Message \($0)")) })
        ])
        let counts = { !accessible("2 new messages", in: harness.hosting).isEmpty }
        #expect(await eventually { counts() })
        let place = try #require(harness.sample().rows["$q-110"])
        #expect(!leadsBack(harness))
        try follow("$q-110", harness)
        #expect(await eventually { harness.sample().rows[quoted] != nil && leadsBack(harness) })
        #expect(harness.sample().rows["$q-110"] == nil)
        // Reading on around it keeps the way back.
        scroll(harness, by: -300)
        #expect(leadsBack(harness))
        try press("Back to reply", in: harness.hosting)
        #expect(await eventually { harness.sample().rows["$q-110"] != nil && !leadsBack(harness) })
        #expect(abs(try #require(harness.sample().rows["$q-110"]) - place) < 0.5)
        #expect(await eventually { counts() })
    }

    // capability: conversation.back-from-quote
    @Test("A quote of a message on the same screen offers no way back, not even for a moment")
    func quoteOnScreen() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([112: "$q-109"], up: 150)
        defer { harness.close() }
        try #require(harness.sample().rows["$q-109"] != nil)
        try follow("$q-112", harness)
        var offered = false
        #expect(
            await eventually {
                offered = offered || leadsBack(harness)
                return harness.matrix.jump?.landed.contains(nil) == true && harness.matrix.jump?.back.isEmpty == true
            })
        #expect(!offered)
    }

    // capability: conversation.back-from-quote
    @Test("Quotes followed one after another lead back one at a time, and the newest message ends it")
    func quotesLeadBackInTurn() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([110: "$q-60", 60: "$q-10"])
        defer { harness.close() }
        try follow("$q-110", harness)
        try #require(await eventually { harness.sample().rows["$q-60"] != nil && leadsBack(harness) })
        try follow("$q-60", harness)
        try #require(await eventually { harness.sample().rows["$q-10"] != nil && landed(harness) })
        try press("Back to reply", in: harness.hosting)
        #expect(await eventually { harness.sample().rows["$q-60"] != nil && landed(harness) })
        #expect(leadsBack(harness))
        try press("Back to reply", in: harness.hosting)
        #expect(await eventually { harness.sample().rows["$q-110"] != nil && !leadsBack(harness) })
        try follow("$q-110", harness)
        try #require(await eventually { harness.sample().rows["$q-60"] != nil && leadsBack(harness) })
        scroll(harness, by: 100_000)
        #expect(await eventually { !leadsBack(harness) })
        scroll(harness, by: -100_000)
        #expect(await eventually { harness.sample().rows["$q-119"] == nil } && !leadsBack(harness))
    }

    // capability: conversation.back-from-quote
    @Test("A reply back on screen where the reader can't see it keeps the way back until they can")
    func unseenReplyKeepsWayBack() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([110: "$q-40"], up: 150)
        defer { harness.close() }
        try follow("$q-110", harness)
        try #require(await eventually { harness.sample().rows["$q-40"] != nil && leadsBack(harness) })
        harness.matrix.readsConversation = false
        await harness.idle()
        scroll(harness, by: 100_000)
        try #require(harness.sample().rows["$q-110"] != nil)
        await harness.idle()
        #expect(leadsBack(harness))
        harness.matrix.readsConversation = true
        #expect(await eventually { !leadsBack(harness) })
    }

    // capability: conversation.new-below
    @Test("Jump to recent drops a quote still loading, and the conversation is at once open for a reply")
    func recentDropsQuote() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([110: "$q-60", 60: "$far"])
        defer { harness.close() }
        let room = harness.rooms[0]
        room.focusedItems = [FakeTimelineItem(textEvent("$far", body: "Far"))]
        try follow("$q-110", harness)
        try #require(await eventually { harness.sample().rows["$q-60"] != nil && leadsBack(harness) })
        // The button comes once the reader scrolls.
        scroll(harness, by: -20)
        room.eventGate.arm()
        defer { room.eventGate.release() }
        try follow("$q-60", harness)
        try #require(await eventually { room.eventGate.isWaiting })
        try #require(await eventually { !accessible("Jump to recent", in: harness.hosting).isEmpty })
        try press("Jump to recent", in: harness.hosting)
        #expect(await eventually { harness.sample().rows["$q-119"] != nil && !leadsBack(harness) })
        let cell = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineCell }.first {
                guard case .message(let entry) = $0.entry?.kind else { return false }
                return $0.window != nil && entry.message.eventID == "$q-118"
            })
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let item = try #require(cell.menu(for: event)?.items.first { $0.identifier?.rawValue == "reply" })
        _ = item.target?.perform(item.action, with: item)
        #expect(await eventually { !accessible("Cancel reply", in: harness.hosting).isEmpty })
        room.eventGate.release()
        await harness.idle()
        #expect(harness.sample().rows["$q-119"] != nil && harness.sample().rows["$far"] == nil)
        #expect(!leadsBack(harness))
    }

    // capability: conversation.jump-to-message
    @Test("A quote still loading as the reader leaves for another screen is dropped, and changes nothing once back")
    func leavingDropsQuote() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try await quoting([110: "$far"])
        defer { harness.close() }
        // The DMs screen goes back to the direct message on screen as it is.
        harness.matrix.rooms[0].isDirect = true
        let room = harness.rooms[0]
        room.focusedItems = [FakeTimelineItem(textEvent("$far", body: "Far"))]
        room.eventGate.arm()
        defer { room.eventGate.release() }
        try follow("$q-110", harness)
        try #require(await eventually { room.eventGate.isWaiting })
        func menu(_ action: String) {
            NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": action])
        }
        menu("later")
        try #require(await eventually { harness.sample().rows.isEmpty })
        menu("dms")
        try #require(await eventually { harness.sample().rows["$q-119"] != nil })
        room.eventGate.release()
        await harness.idle()
        #expect(harness.sample().rows["$q-119"] != nil && harness.sample().rows["$far"] == nil)
        #expect(harness.matrix.errorMessage == nil)
    }

    // capability: conversation.new-below
    @Test("Nothing shown in a window that isn't active counts as seen until the conversation opens again")
    func inactiveWindowSeesNothing() async throws {
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        scroll(harness, by: -300)
        let timeline = try #require(harness.rooms[0].timelines.all.first)
        timeline.emit([
            .append(
                values: (40..<42).map {
                    FakeTimelineItem(textEvent("$s0-\($0)", body: "Message \($0)", timestamp: 1_800_000_000_000))
                })
        ])
        let count = { !accessible("2 new messages", in: harness.hosting).isEmpty }
        #expect(await eventually { count() })
        scroll(harness, by: 100_000)
        try #require(await eventually { harness.sample().rows["$s0-41"] != nil && !count() })
        scroll(harness, by: -40)
        #expect(await eventually { count() })
        // Opened again, what it opens with counts as seen, so the count isn't left over.
        harness.rooms[1].buildGate.arm()
        defer { harness.rooms[1].buildGate.release() }
        let matrix = harness.matrix
        harness.menu("next-conversation")
        try #require(await eventually { matrix.selectedRoomID == harness.rooms[1].id() })
        harness.menu("back")
        try #require(
            await eventually {
                matrix.selectedRoomID == harness.rooms[0].id() && harness.sample().rows["$s0-41"] != nil
            })
        scroll(harness, by: -40)
        await drainMainActor()
        #expect(!count())
    }

    /// Room `index` with a thread on its message `root` holding `$reply`.
    private func thread(_ harness: Harness, _ index: Int, root: String) {
        let room = harness.rooms[index]
        room.threadRoots["$reply"] = root
        room.threadItems = [
            FakeTimelineItem(textEvent(root, body: "Root")), FakeTimelineItem(textEvent("$reply", body: "Reply")),
        ]
    }

    // capability: thread.from-notification
    @Test("A notification for a thread reply opens its conversation with the reply in its thread beside it")
    func notificationOpensReply() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        thread(harness, 1, root: "$s1-30")
        try harness.notify(1, "$reply")
        #expect(await eventually(timeout: .seconds(20)) { harness.sample().rows["$reply"] != nil })
        #expect(harness.matrix.selectedRoomID == harness.rooms[1].id())
    }

    @Test("Cold launch of the first conversation already has header and composer insets on its first frame with rows")
    func coldLaunchZeroInsetJump() async throws {
        let harness = try Harness()
        defer { harness.close() }
        var firstInsets: NSEdgeInsets?
        var firstRows: [String: CGFloat]?
        var moved: [String] = []
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                let sample = harness.sample()
                guard !sample.rows.isEmpty else { return }
                if firstInsets == nil,
                    let sv = Harness.views(in: harness.hosting).compactMap({ $0 as? TimelineScrollView }).first
                {
                    firstInsets = sv.contentInsets
                }
                if let baseline = firstRows {
                    for (id, top) in sample.rows {
                        if let before = baseline[id], abs(before - top) > 0.5 {
                            moved.append("\(id): \(before) -> \(top)")
                        }
                    }
                } else {
                    firstRows = sample.rows
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }
        try #require(await harness.settled(on: 0))
        await harness.idle()
        let insets = try #require(firstInsets)
        #expect(insets.top > 0 && insets.bottom > 0, "firstInsets=\(insets), moved=\(moved)")
        #expect(moved.isEmpty, "moved=\(moved), firstInsets=\(insets)")
    }

    @Test("Switching from a room with a multi-line draft to a held room with an empty composer moves no rows")
    func warmSwitchDifferentComposerHeight() async throws {
        let harness = try Harness()
        defer { harness.close() }
        try #require(await harness.settled(on: 0))
        // Visit Room 1 so it is held in recentTimelines, then return to Room 0.
        harness.menu("next-conversation")
        try #require(await harness.settled(on: 1))
        harness.menu("back")
        try #require(await harness.settled(on: 0))
        // Type a 5-line draft into Room 0's composer so its footer is much taller than Room 1's.
        let editor = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? NSTextView }.first {
                $0.window != nil && $0.isEditable
            })
        editor.string = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5"
        editor.didChangeText()
        let scrollBefore = try #require(
            Harness.views(in: harness.hosting).compactMap { $0 as? TimelineScrollView }.first)
        let tallBottom = scrollBefore.contentInsets.bottom
        #expect(
            await eventually {
                harness.hosting.layoutSubtreeIfNeeded()
                return scrollBefore.contentInsets.bottom > tallBottom + 20
            })
        await harness.idle()
        harness.record()
        harness.menu("next-conversation")
        #expect(await harness.settled(on: 1))
        let frames = await harness.stop()
        let faults = Self.faults(frames, to: harness.name(1), held: true)
        #expect(faults.isEmpty, Self.report(faults, frames))
    }
}
