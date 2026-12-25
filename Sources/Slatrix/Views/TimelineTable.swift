import AppKit
import SwiftUI

/// One row of a conversation or thread timeline: everything its cell shows, so an unchanged entry never redraws.
struct TimelineEntry: Identifiable, Hashable {
    enum Kind: Hashable {
        /// Fills a short conversation from the top, so its messages sit on the composer like Slack's.
        case spacer
        /// Room for a spinner while history beyond this end exists.
        case loading(Bool, immediate: Bool = false)
        case welcome(TimelineWelcome)
        case day(String, new: Bool)
        case unread
        case replies(Int)
        case message(TimelineMessageEntry)
        case system(TimelineSystemEntry)
        case end
    }
    let id: String
    var kind: Kind
}

struct TimelineSystemEntry: Hashable {
    var message: ChatMessage
    var time: String
}

struct TimelineWelcome: Hashable {
    var name: String
    var topic: String
    var isDirect: Bool
    var isPrivate: Bool
    var isEncrypted: Bool
}

struct TimelineMessageEntry: Hashable {
    var message: ChatMessage
    var grouped: Bool
    var followsAttachment: Bool = false
    var time: String
    var saved: Bool
    var pinned: Bool
    var highlighted: Bool
    var sendFailure: MessageSendFailure?
    var sendWaitStatus: SendWaitStatus? = nil
    var sendBusy: Bool
    /// The readers a group's first row shows by its time; nil where it shows no ticks.
    var seenBy: [String]? = nil
    /// The reader collapsed this message's image or video.
    var mediaCollapsed = false
    /// This message starts a thread with replies newer than the reader's receipt.
    var unreadReplies = false
    /// For a thread's root, the day its "Last reply" is counted to: a new day redraws the row.
    var repliesDay: Date? = nil
    /// The sheet the message lies on, and whether that stands apart from a message on the ground above it.
    var sheet: MessageSheet? = nil
    var apart = false
    /// The pictures after this one that show with it as one grid.
    var joined: [TimelineMessageEntry] = []
    /// Every message the row shows, from the oldest.
    var all: [TimelineMessageEntry] { [self] + joined }
    /// Whether the row hides its pictures. One that joins those the reader hid is hidden with them.
    var hidesMedia: Bool { mediaCollapsed || joined.contains(where: \.mediaCollapsed) }
    /// Whether the row itself is outlined for a jump; in an open grid the picture is.
    var marksRow: Bool { joined.isEmpty || hidesMedia ? all.contains(where: \.highlighted) : false }

    func space(_ m: Metrics, compact: Bool) -> MessageRow.Space {
        MessageRow.space(
            m, grouped: grouped, compact: compact, followsAttachment: followsAttachment, sheet: sheet != nil,
            apart: apart)
    }
}

/// Isolated pin-permission state read only by the active hover toolbar and menus, never by resting rows.
@Observable @MainActor final class PinPermissionState {
    var allowed = false
}

/// What every row of one timeline shares: the session and the actions rows call back into.
@MainActor final class TimelineRowContext {
    var matrix = MatrixService?.none
    var isThread = false
    var isEncrypted = false
    var threadRootID: String?
    /// Live pin permission, read lazily when a row's menu opens or the hover toolbar updates, never by resting rows.
    let pinPermission = PinPermissionState()
    var canPin: Bool {
        get { pinPermission.allowed }
        set { if pinPermission.allowed != newValue { pinPermission.allowed = newValue } }
    }
    /// Session-level action eligibility, read by resting rows without observing messages or action context.
    var canAct = false
    var metrics = Metrics()
    var displayScale: CGFloat = 1
    var appearance: AppearanceStore?
    var openURL = OpenURLAction { _ in .systemAction }
    var onThread: (ChatMessage) -> Void = { _ in }
    var onOpenReplies: (ChatMessage) -> Void = { _ in }
    var onReply: (ChatMessage) -> Void = { _ in }
    var onEdit: (MessageActionTarget) -> Void = { _ in }
    var onSave: (ChatMessage) -> Void = { _ in }
    var onDelete: (MessageActionTarget) -> Void = { _ in }
    /// Goes to a quoted message, from the reply that quotes it.
    var onShowReply: ((String, String) -> Void)?
    var onOpenProfile: ((String, ChatUser?) -> Void)?
    var onTogglePin: ((ChatMessage) -> Void)?
    var onForward: ((MessageActionTarget) -> Void)?
    var onEditCaption: ((MessageActionTarget) -> Void)?
    var onOpenMedia: (ChatMessage) -> Void = { _ in }
    /// The window's one inline video player.
    var inlineVideo: InlineVideo?
    /// The window's one inline audio/voice player.
    var inlineAudio: InlineAudio?
    var onReact: (MessageActionTarget, String) -> Void = { _, _ in }
    var onRetrySend: (ChatMessage) -> Void = { _ in }
    var onCancelSend: (ChatMessage) -> Void = { _ in }
    var onCopyLink: (MessagePermalinkTarget, MessagePermalinkFormat) -> Void = { _, _ in }
    var copyingLinkFormat: (String) -> MessagePermalinkFormat? = { _ in nil }
    /// Opens the emoji picker for a reaction.
    var onPickEmoji: (EmojiPick) -> Void = { _ in }
    /// A displayed row whose height no longer matches its measurement, after state of its own changed.
    var onHeight: (String, CGFloat) -> Void = { _, _ in }
    /// Where a hovered row's reaction sits in its cell: the row, the reaction and its frame.
    var onReactionFrame: (String, String, CGRect) -> Void = { _, _, _ in }
    /// Where each picture of a grid sits in its cell, by its message.
    var photoFrames: [String: CGRect] = [:]
    let photoAim = PhotoAim()
}

/// Lets the SwiftUI shell move the list without owning it.
@MainActor final class TimelineScroller {
    fileprivate var bottom: (() -> Void)?
    fileprivate var anchor: (() -> String?)?
    fileprivate var place: ((String) -> TimelineMemory.Anchor?)?
    func scrollToBottom() { bottom?() }
    /// Where on screen a message is; nil until the server has it.
    func place(of eventID: String) -> TimelineMemory.Anchor? { place?(eventID) }
    /// While the newest message is on screen, the oldest message the screen depends on: the one above the first on
    /// screen, whose sender and time decide how that one is grouped.
    var screenAnchorEventID: String? { anchor?() }
}

/// The timeline list: an AppKit table of SwiftUI rows with measured, cached heights. Every change to the rows, their
/// heights or the viewport is applied and the scroll position corrected in the same layout pass, before anything is
/// drawn, so content never jumps. `TimelineScrollPolicy` decides where the viewport goes.
struct TimelineTable: NSViewRepresentable {
    var entries: [TimelineEntry]
    var context: TimelineRowContext
    var live: Bool
    var bottomAligned: Bool
    /// False while a cold thread holds only its root awaiting replies, so `open()` waits before locking position.
    var canOpen = true
    var focusedEventID: String?
    /// New with each jump, so jumping to the message already focused scrolls back to it.
    var jumpID: UUID?
    /// Where the jump puts its message, when it goes back to where the reader left it.
    var jumpOffset: CGFloat? = nil
    /// New with each message or file you send here.
    var sends = 0
    var startsAtUnread: Bool
    /// Where to remember the reading position across visits.
    var memoryKey: TimelineMemory.Key?
    /// The timeline the rows come from, when the table shows one only.
    var timelineID: UUID? = nil
    /// Counts the older pages that landed, whoever asked for them: as each lands, the table looks for the next.
    var pagesLanded = 0
    var canLoadOlder: Bool
    var canLoadNewer: Bool
    var scroller: TimelineScroller
    var onLoadOlder: () -> Void
    var onLoadNewer: () -> Void
    /// The jump this table landed on, once it centres its message.
    var onLand: (UUID) -> Void = { _ in }
    /// Whether the newest message is on screen, and what the read checks need of what the table shows.
    var onScroll: (Bool, PaneReport) -> Void
    /// How many new messages are below, zero for only a way down to the newest, nil for neither.
    var onRecent: (Int?) -> Void = { _ in }
    /// Whether the reader can see the pane; what it shows otherwise isn't seen.
    var isRead = true
    /// What the read checks take the report for; when it changes, the table reports again.
    var readKey: AnyHashable? = nil
    /// The header's and the composer's heights: rows scroll under both, and the reader sees only what is between.
    var insets = EdgeInsets()
    /// Synchronous bar-height channel from `TimelineUnderBars`, measured before the table places or opens.
    var barInsets: TimelineBarInsets? = nil

    func makeCoordinator() -> TimelineTableCoordinator { TimelineTableCoordinator() }

    func makeNSView(context: Context) -> TimelineScrollView {
        context.coordinator.makeView()
    }

    func updateNSView(_ view: TimelineScrollView, context: Context) {
        context.coordinator.update(self, covered: context.environment.isCovered)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TimelineScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_ view: TimelineScrollView, coordinator: TimelineTableCoordinator) {
        coordinator.remember()
        coordinator.holdHeights()
        coordinator.stopLoading()
        coordinator.recycleCells()
    }
}

@MainActor final class TimelineTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private typealias Policy = TimelineScrollPolicy
    /// Groups rows by structural view shape so recycled cells update text in place instead of tearing down and
    /// rebuilding SwiftUI subtrees (code cards, reaction rows, thread bars, avatars) mid-scroll.
    private static func cellID(for entry: TimelineEntry) -> NSUserInterfaceItemIdentifier {
        switch entry.kind {
        case .spacer: return NSUserInterfaceItemIdentifier("timeline-spacer")
        case .end: return NSUserInterfaceItemIdentifier("timeline-end")
        case .day: return NSUserInterfaceItemIdentifier("timeline-day")
        case .unread: return NSUserInterfaceItemIdentifier("timeline-unread")
        case .replies: return NSUserInterfaceItemIdentifier("timeline-replies")
        case .system: return NSUserInterfaceItemIdentifier("timeline-system")
        case .welcome: return NSUserInterfaceItemIdentifier("timeline-welcome")
        case .loading: return NSUserInterfaceItemIdentifier("timeline-loading")
        case .message(let row):
            if row.message.isRedacted || row.message.kind == "m.room.encrypted" {
                return NSUserInterfaceItemIdentifier("timeline-msg-special")
            }
            var mask = 0
            if row.grouped { mask |= 1 }
            if !row.message.reactions.isEmpty { mask |= 2 }
            if (row.message.replyCount ?? 0) > 0 { mask |= 4 }
            if row.message.attachment != nil { mask |= 8 }
            if row.message.replyPreview != nil { mask |= 16 }
            if row.message.formattedBody?.contains("<pre") == true || row.message.body.contains("```") {
                mask |= 32
            }
            return NSUserInterfaceItemIdentifier("timeline-msg-\(mask)")
        }
    }
    private struct Settings: Hashable {
        var zoom: CGFloat
        var displayScale: CGFloat
        var density: MessageDensity
        var showAvatars: Bool
        /// What the wallpaper makes way in for the rows, nil without one.
        var ground: Int?
        /// What the sheets are drawn in.
        var sheets: [SheetLook]
    }
    /// How far ahead of the reader rows are measured, in screens, and how long one pass between frames may take.
    private static let ahead: CGFloat = 2
    private static let prefetchSlice = Duration.milliseconds(4)
    private static let glideKey = "slatrix.glide"
    /// Starts the name of every animation on a row that ends with the row in its place.
    private static let travelKey = "slatrix.travel"
    private static let fadeKey = "slatrix.fade"
    private static let leaveKey = "slatrix.leave"
    /// A message older than this as it lands was sent while the app was away.
    private static let justSent: TimeInterval = 60
    private static let spareCells = 20
    private static let recycledCells = 40
    private static var recycled: [TimelineCell] = []

    private var configuration: TimelineTable?
    private var rows: [TimelineEntry] = []
    private var applied: [TimelineEntry]?
    private var index: [String: Int] = [:]
    private let scrollView = TimelineScrollView()
    private let table = TimelineTableView()
    /// Under the rows, the patches of canvas where the wallpaper makes way for them.
    private let clearings = TimelineClearingsView()
    /// Cells built and measured ahead of the reader, by row ID, and cells to build the next ones in.
    private var prepared: [String: TimelineCell] = [:]
    private var spares: [TimelineCell] = []
    private var width: CGFloat = 0
    private var viewportHeight: CGFloat = 0
    private var settings: Settings?
    private var spacerHeight: CGFloat = 0
    private var insets = NSEdgeInsets()
    private var opened = false
    private var covered = false
    private var pendingFocus: String?
    private var hoveredID: String?
    /// The pill of the day at the top, over the rows while the reader is on the move past its divider, which is an
    /// empty place then.
    private let floatingDay = TimelineFloatingDayView(rootView: nil)
    private let topFade = TimelineTopFadeView()
    private var floatingDayID: String?
    private var topDayID: String?
    private var dayGlimpse = Policy.DayGlimpse()
    private var dayRest: DispatchWorkItem?
    /// The rows of the day dividers.
    private var days: [Int] = []
    private let toolbar = TimelineToolbarView(rootView: nil)
    private var toolbarEntry: TimelineMessageEntry?
    /// The picture the pointer came to last, which its row's buttons and menu act on.
    private var pointedPhoto: String?
    private let tooltip = TooltipPresenter()
    /// The hovered row's reactions, by key, in its cell's coordinates.
    private var reactionFrames: [String: CGRect] = [:]
    private var pointer: NSPoint?
    /// Parts besides the text of the rows that report them, by row ID, in their cells' coordinates.
    /// The row under a pointer that the hovered row keeps for its buttons.
    private var underID: String?
    private var corridor = ToolbarCorridor()
    /// The buttons about to appear, or the row under a stopped pointer about to take over.
    private var hoverWait: DispatchWorkItem?
    /// Heights of this table's rows the table has been given, by row ID; the rest are estimates.
    private var known: [String: CGFloat] = [:]
    /// The column width each cached height in `known` was measured at, so a resize re-measures only visible rows
    /// immediately and lets offscreen rows refresh lazily without evicting cells or flashing selections.
    private var knownWidth: [String: CGFloat] = [:]
    /// How each open grid was laid out when the table took its row's height, by row ID: its lines are where that puts
    /// them until the table takes another.
    private var grids: [String: (layout: PhotoGridLayout, across: CGFloat, count: Int, below: CGFloat)] = [:]
    /// The row and place of each picture of a grid, by `picture(_:)`.
    private var pictures: [String: (row: Int, place: Int)] = [:]
    private static func picture(_ id: String) -> String { "picture " + id }
    private var prefetching = false
    private var scrollingUp = true
    private var lastTop: CGFloat = 0
    private var applying = false
    /// The reader's finger is on the trackpad, or its momentum and bounce are still running.
    private var liveScrolling = false
    /// The host window is in a live resize drag.
    private var isLiveResizing = false
    /// Whether the reader moved the view since the table last put it somewhere.
    private var scrolledByReader = false
    private var atOlderMessage = false
    private var reported: (atBottom: Bool, PaneReport)?
    private var recent: Int?
    /// What the reader has seen, once the table shows the newest messages, and whether rows changed since.
    private var place: ReadingPlace?
    /// What `place` counts, a grid's pictures one by one, and where each row's begin.
    private var readings: (messages: [ReadingPlace.Message?], starts: [Int]) = ([], [])
    private var placeIsStale = false
    /// The jump this table landed on.
    private var landedJump: UUID?
    /// Trailing debounce so pausing mid-drag over an unread item still publishes `PaneReport` without firing every frame.
    private var liveScrollReportTask: DispatchWorkItem?
    /// Where the reader was before the scroll view laid out its clip, which a new size has already moved.
    private var tiling: Policy.Position?
    /// While the table waits for its first rows.
    private var loading: Performance.Interval?

    func makeView() -> TimelineScrollView {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.gridStyleMask = []
        table.focusRingType = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        scrollView.documentView = table
        clearings.place = { [weak self] in self?.clearGround() }
        scrollView.contentView.addSubview(clearings, positioned: .below, relativeTo: table)
        floatingDay.isHidden = true
        scrollView.addSubview(topFade, positioned: .above, relativeTo: scrollView.contentView)
        scrollView.addSubview(floatingDay, positioned: .above, relativeTo: topFade)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView)
        scrollView.willTile = { [weak self] in self?.tiling = self?.opened == true ? self?.position() : nil }
        scrollView.onTile = { [weak self] in
            self?.placeTopFade()
            self?.viewportResized()
        }
        scrollView.onPointer = { [weak self] point in self?.pointerMoved(point) }
        scrollView.onLiveResize = { [weak self] active in self?.liveResizeChanged(active) }
        scrollView.onUserScroll = { [weak self] in self?.stopMotion() }
        return scrollView
    }

    func update(_ configuration: TimelineTable, covered: Bool = false) {
        let previous = self.configuration
        // The view this table leaves with may already describe the next timeline, which a table of its own shows.
        guard previous == nil || previous?.timelineID == configuration.timelineID else { return }
        self.configuration = configuration
        if self.covered != covered {
            self.covered = covered
            scrollView.isCovered = covered
            if covered { pointerMoved(nil) }
        }
        if previous == nil, !opened {
            loading = Performance.begin(configuration.context.isThread ? .threadLoading : .timelineLoading)
            // A table shows one timeline; the view it leaves with may already describe the next.
            atOlderMessage = !configuration.live && !restoresReadingPosition
        }
        placeTopFade()
        configuration.context.onHeight = { [weak self] id, height in self?.reported(height, for: id) }
        configuration.context.onReactionFrame = { [weak self] id, key, frame in
            guard let self, id == hoveredID else { return }
            reactionFrames[key] = frame
            // Reported from inside the row's layout, perhaps under a pointer that has stopped moving.
            DispatchQueue.main.async { [weak self] in self?.placeTooltip() }
        }
        configuration.scroller.bottom = { [weak self] in
            self?.glide(to: .bottom)
            self?.glimpseDay()
            self?.afterScroll()
        }
        configuration.scroller.anchor = { [weak self] in self?.screenAnchor() }
        configuration.scroller.place = { [weak self] id in
            guard let self, let shown = self.id(showing: id), savedEventID(shown) == id, let frame = frame(shown)
            else { return nil }
            return TimelineMemory.Anchor(eventID: id, offset: frame.top - viewport.top)
        }
        // A jump that landed and went changes nothing; a new one goes again.
        if previous?.focusedEventID != configuration.focusedEventID
            || configuration.jumpID != nil && previous?.jumpID != configuration.jumpID
        {
            pendingFocus = configuration.focusedEventID
        }
        if let barInsets = configuration.barInsets {
            barInsets.onChange = { [weak self] new in self?.inset(new) }
            if barInsets.measured { inset(barInsets.current) }
        } else {
            inset(configuration.insets)
        }
        // As in Slack, what you send brings a live conversation to it, however soon the server confirms it.
        if opened, configuration.live, let previous, previous.sends != configuration.sends {
            preservingPosition(keeping: .bottom) {}
        }
        apply(configuration.entries)
        if opened, let previous, previous.pagesLanded != configuration.pagesLanded { checkHistory() }
        if let previous, previous.readKey != configuration.readKey {
            reported = nil
        }
        // A jump within rows already shown changes none of them.
        if opened, pendingFocus != nil || reported == nil || previous?.isRead != configuration.isRead { afterScroll() }
    }

    // MARK: Rows

    private func apply(_ entries: [TimelineEntry]) {
        guard width > 0, let configuration, configuration.barInsets?.measured != false else { return }
        let settings = Settings(
            zoom: configuration.context.metrics.zoom, displayScale: configuration.context.displayScale,
            density: configuration.context.appearance?.density ?? .comfortable,
            showAvatars: configuration.context.appearance?.showAvatars ?? true,
            ground: ground?.hashValue,
            sheets: (configuration.context.appearance?.colors).map { colors in
                [MessageSheet.read, .new, .mention].map(colors.look)
            } ?? [])
        let settingsChanged = settings != self.settings
        self.settings = settings
        // The timeline hands back the same array while nothing in it changed, which makes this check instant.
        let needsOpen = !opened && configuration.canOpen
        guard entries != applied || settingsChanged || needsOpen else { return }
        applied = entries
        let next =
            [TimelineEntry(id: "spacer", kind: .spacer)] + entries + [TimelineEntry(id: "end", kind: .end)]
        guard next != rows || settingsChanged || needsOpen else { return }
        placeIsStale = true
        let interval = Performance.begin(.timelineApply)
        defer { Performance.end(interval, ["rows": next.count]) }
        // Until rows with content open the table, there is nothing on screen to keep in place.
        guard opened else {
            rows = next
            reindex()
            restoreHeights()
            table.reloadData()
            open()
            return
        }
        let difference = next.map(\.id).difference(from: rows.map(\.id))
        let me = configuration.context.matrix?.user?.id
        // As in Slack, what you send brings a live conversation to it, wherever you were reading.
        let sent =
            configuration.live
            && {
                var offsets = difference.insertions.map { if case .insert(let offset, _, _) = $0 { offset } else { 0 } }
                // A picture joins the grid that ends the conversation instead of adding a row.
                offsets.append(next.count - 2)
                return offsets.contains { offset in
                    guard case .message(let entry) = next[offset].kind else { return false }
                    return entry.all.contains {
                        $0.message.sendState != "sent" && $0.message.senderID == me && index[$0.message.id] == nil
                            && pictures[Self.picture($0.message.id)] == nil
                    }
                }
            }()
        let soloOlderInsert =
            difference.removals.isEmpty && difference.insertions.count == 1
            && {
                if case .insert(let offset, _, _) = difference.insertions.first { return next[offset].id == "older" }
                return false
            }()
        let soloOlderRemoval =
            difference.insertions.isEmpty && difference.removals.count == 1
            && {
                if case .remove(let offset, _, _) = difference.removals.first { return rows[offset].id == "older" }
                return false
            }()
        let keeping: Policy.Position? =
            if sent {
                .bottom
            } else if configuration.context.isThread && viewport.top <= 1 && (soloOlderInsert || soloOlderRemoval) {
                .top
            } else {
                nil
            }
        if settingsChanged { stopTravel() }
        // A jump that lands with the change shows the way itself.
        let jumps = pendingFocus.map { focus in next.contains { $0.shows(focus) } } ?? false
        let before =
            !settingsChanged && !jumps && (keeping == nil || position() == .bottom) && watched(difference, next)
            ? places() : nil
        var changed = IndexSet()
        var crossing = Set<String>()
        var replied: [Int: CGFloat] = [:]
        preservingPosition(keeping: keeping, contentChange: !settingsChanged) {
            if !difference.isEmpty {
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                table.beginUpdates()
                for case .remove(let offset, _, _) in difference.removals.reversed() {
                    rows.remove(at: offset)
                    table.removeRows(at: [offset], withAnimation: [])
                }
                for case .insert(let offset, _, _) in difference.insertions {
                    // A new timeline numbers its rows afresh: a height kept under this ID was another message's.
                    known[next[offset].id] = nil
                    knownWidth[next[offset].id] = nil
                    rows.insert(next[offset], at: offset)
                    table.insertRows(at: [offset], withAnimation: [])
                }
                table.endUpdates()
                NSAnimationContext.endGrouping()
                reindex()
                // The table guesses the height of a row inserted off screen from the rows around it until something
                // asks for the row's frame, and puts the real one in at a later layout, past this wrapper.
                for case .insert(let offset, _, _) in difference.insertions { _ = table.rect(ofRow: offset) }
                // That moves the rows below without moving the views it already shows for them.
                alignRowViews()
            }
            if settingsChanged {
                known = [:]
                knownWidth = [:]
                toolbarEntry = nil
            }
            var reordered = false
            for row in rows.indices where rows[row] != next[row] || settingsChanged {
                // A day that began with New leaves its row to the New line when earlier messages of it land above.
                reordered = reordered || rows[row].isGrid || next[row].isGrid || rows[row].isDay != next[row].isDay
                if rows[row].loses(to: next[row]) {
                    cell(ofRow: row)?.endFade()
                } else if before != nil, rows[row].crosses(to: next[row]) {
                    crossing.insert(rows[row].id)
                } else if before != nil, next[row].hasReplies {
                    replied[row] = table.rect(ofRow: row).height
                }
                rows[row] = next[row]
                known[rows[row].id] = nil
                knownWidth[rows[row].id] = nil
                changed.insert(row)
            }
            if reordered { reindex() }
            if !changed.isEmpty {
                noteHeights(changed)
                for row in changed { refresh(row, watched: before != nil) }
            }
        }
        if var before {
            // A day whose divider is back on screen goes on from where it floated.
            if let day = before.day, let row = index[day.id], row > (floatingDayID.flatMap { index[$0] } ?? -1) {
                before.tops[day.id] = day.top
                if let rowView = table.rowView(atRow: row, makeIfNecessary: false) {
                    for layer in Self.layers(of: rowView) { Self.follow(floatingDay.layer, with: layer) }
                }
            }
            var arrived = Set<String>()
            if before.following { for case .insert(_, let id, _) in difference.insertions { arrived.insert(id) } }
            // Reactions that take another line, or leave one, move the replies bar under them.
            for (row, height) in replied where table.rect(ofRow: row).height != height {
                crossing.insert(rows[row].id)
            }
            travel(from: before.tops, left: before.left, day: before.day, arrived: arrived, changed: crossing)
        }
        if settingsChanged { groundChanged() }
        if !opened { open() }
    }

    private func reindex() {
        index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
        pictures = [:]
        for (row, entry) in rows.enumerated() where entry.isGrid {
            guard case .message(let entry) = entry.kind else { continue }
            for (place, photo) in entry.all.enumerated() { pictures[Self.picture(photo.message.id)] = (row, place) }
        }
        days = rows.indices.filter { rows[$0].isDay }
    }

    private func refresh(_ row: Int, watched: Bool = false) {
        guard row < rows.count, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
        else { return }
        show(rows[row], in: cell, watched: watched)
    }

    /// Updates the cell's row in place unless it already shows exactly this.
    private func show(_ entry: TimelineEntry, in cell: TimelineCell, watched: Bool = false) {
        let id = Self.cellID(for: entry)
        if cell.identifier != id { cell.identifier = id }
        let hovered = entry.id == hoveredID
        let row = TimelineRow(
            entry: entry, hovered: hovered, reportsParts: ground != nil || hovered || entry.id == underID,
            watched: watched, dayFloats: entry.id == floatingDayID,
            context: configuration?.context ?? TimelineRowContext())
        guard row != cell.row else { return }
        let commands: ((NSPoint?) -> [MessageMenuCommand])? =
            if case .message(let row) = entry.kind, let context = configuration?.context {
                { [weak cell] point in
                    guard let point else {
                        // Each picture of a grid offers its own.
                        guard row.joined.isEmpty else { return [] }
                        let actions = context.actions(for: row, target: context.actionTarget(for: row.message))
                        return context.accessibilityCommands(for: row, actions: actions)
                    }
                    let row = cell?.photo(at: point) ?? row
                    return context.actions(for: row, target: context.actionTarget(for: row.message)).menu()
                }
            } else { nil }
        cell.show(row, commands: commands)
        cell.timelineRow?.groundChanged()
    }

    private func dequeue(for entry: TimelineEntry) -> TimelineCell {
        let id = Self.cellID(for: entry)
        if let cell = table.makeView(withIdentifier: id, owner: nil) as? TimelineCell { return cell }
        if let cell = spares.popLast() ?? Self.recycled.popLast() {
            cell.identifier = id
            return cell
        }
        return TimelineCell(identifier: id)
    }

    /// The next timeline, usually another room, shows its rows in these cells: updating a row's views in place costs
    /// a fraction of building them.
    func recycleCells() {
        var cells = Array(prepared.values) + spares
        table.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? TimelineCell { cells.append(cell) }
        }
        prepared = [:]
        spares = []
        for cell in cells {
            cell.clear()
            cell.removeFromSuperview()
            if Self.recycled.count < Self.recycledCells { Self.recycled.append(cell) }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 1 }
        let entry = rows[row]
        switch entry.kind {
        case .spacer: return max(1, spacerHeight)
        case .end:
            guard let context = configuration?.context else { return 8 }
            return context.isThread ? context.metrics.sp8 : context.metrics.conversationEnd
        default: break
        }
        let height = known[entry.id]
        grids[entry.id] = grid(entry, rowWidth: height == nil ? rowWidth : knownWidth[entry.id] ?? rowWidth)
        return height ?? estimate(entry)
    }

    private func grid(_ entry: TimelineEntry, rowWidth: CGFloat) -> (
        layout: PhotoGridLayout, across: CGFloat, count: Int, below: CGFloat
    )? {
        guard case .message(let row) = entry.kind, !row.joined.isEmpty, !row.hidesMedia,
            let context = configuration?.context
        else { return nil }
        let m = context.metrics
        return (
            PhotoGridLayout(m), Self.textWidth(rowWidth: rowWidth, m, compact: false, isThread: context.isThread),
            row.joined.count + 1, row.space(m, compact: false).bottom
        )
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = rows[row]
        let cell = prepared.removeValue(forKey: entry.id) ?? dequeue(for: entry)
        show(entry, in: cell)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("timeline-row")
        if let rowView = table.makeView(withIdentifier: id, owner: nil) as? TimelineRowView { return rowView }
        let rowView = TimelineRowView(clearings: clearings)
        rowView.identifier = id
        return rowView
    }

    /// What the wallpaper makes way in, nil without one.
    private var ground: NSColor? {
        guard let context = configuration?.context, let appearance = context.appearance, appearance.chatWallpaper
        else { return nil }
        return NSColor(appearance.colors.ground(thread: context.isThread))
    }

    private func placeTopFade() {
        guard let context = configuration?.context, let appearance = context.appearance else { return }
        topFade.ground = NSColor(appearance.colors.ground(thread: context.isThread))
        let frame = NSRect(x: 0, y: insets.top, width: scrollView.bounds.width, height: context.metrics.sp16)
        if topFade.frame != frame { topFade.frame = frame }
    }

    /// Has the wallpaper make way for what the rows show, once this change to them is laid out.
    private func groundChanged() {
        table.enumerateAvailableRowViews { rowView, _ in (rowView as? TimelineRowView)?.groundChanged() }
    }

    /// Lays the sheets of the rows that changed, and keeps the wallpaper from running under them and what the other
    /// rows show.
    private func clearGround() {
        guard let context = configuration?.context else { return }
        if clearings.frame != table.frame { clearings.frame = table.frame }
        let m = context.metrics
        let patch = ground.flatMap {
            WallpaperClearing.patch(canvas: $0, zoom: m.zoom, scale: context.displayScale)
        }
        let margin = CGSize(
            width: m(WallpaperClearing.reach.width + WallpaperClearing.fade / 2),
            height: m(WallpaperClearing.reach.height + WallpaperClearing.fade / 2))
        table.enumerateAvailableRowViews { rowView, _ in
            guard let rowView = rowView as? TimelineRowView, rowView.isGroundStale,
                let cell = rowView.view(atColumn: 0) as? TimelineCell
            else { return }
            rowView.isGroundStale = false
            var sheet: CGRect?
            if case .message(let entry)? = cell.entry?.kind, let lies = entry.sheet, let appearance = context.appearance
            {
                let space = entry.space(m, compact: appearance.density == .compact)
                let width = self.rowWidth - 2 * m.sp8
                let frame = CGRect(
                    x: (rowView.bounds.width - width) / 2, y: space.above, width: width,
                    height: rowView.bounds.height - space.above - space.below)
                rowView.lay(frame, look: appearance.colors.look(of: lies), radius: m.radiusLarge)
                sheet = frame
            } else {
                rowView.lay(nil, look: nil, radius: 0)
            }
            let parts = patch == nil ? [] : sheet.map { [$0] } ?? cell.parts + cell.textFrames
            rowView.clear(
                parts.map { $0.insetBy(dx: -margin.width, dy: -margin.height) }, with: patch,
                scale: context.displayScale)
            // The buttons keep clear of the same things.
            guard cell.entry?.id == self.hoveredID else { return }
            DispatchQueue.main.async { [weak self] in self?.placeToolbar() }
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    // MARK: Heights

    /// The width a row lays out at: the conversation's column, or its pane where that is narrower.
    private var rowWidth: CGFloat {
        min(width, (configuration?.context.metrics ?? Metrics())(ConversationGrid.rowWidth))
    }

    /// Builds and measures the row ahead of display. Returns whether its measured height changed.
    @discardableResult private func prepare(_ row: Int) -> Bool {
        let entry = rows[row]
        let shown = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
        let cell = shown ?? prepared[entry.id] ?? dequeue(for: entry)
        if shown == nil { prepared[entry.id] = cell }
        show(entry, in: cell)
        let previous = known[entry.id]
        // Measure the cell that will be shown; another timeline or a reused cell can have different local state.
        let height = max(1, ceil(cell.height(width: width)))
        known[entry.id] = height
        knownWidth[entry.id] = rowWidth
        if shown == nil { cell.frame = NSRect(x: 0, y: 0, width: width, height: height) }
        return previous != height
    }

    /// Rows the reader left behind give their cells back for the next ones.
    private func releasePrepared(outside near: NSRange) {
        for (id, cell) in prepared where index[id].map({ !NSLocationInRange($0, near) }) ?? true {
            prepared[id] = nil
            cell.clear()
            if spares.count < Self.spareCells { spares.append(cell) }
        }
    }

    /// Rough, cheap and never shown: a row is measured before it is drawn.
    private func estimate(_ entry: TimelineEntry) -> CGFloat {
        Self.estimateHeight(
            for: entry, rowWidth: rowWidth, metrics: configuration?.context.metrics ?? Metrics(),
            compact: configuration?.context.appearance?.density == .compact,
            isThread: configuration?.context.isThread == true)
    }

    private static func textWidth(rowWidth: CGFloat, _ m: Metrics, compact: Bool, isThread: Bool) -> CGFloat {
        let beside = compact ? m(52) + m.sp8 : m.conversationText(thread: isThread)
        return max(m(120), rowWidth - 2 * m.conversationInset(thread: isThread) - beside)
    }

    static func estimateHeight(
        for entry: TimelineEntry, rowWidth: CGFloat, metrics m: Metrics, compact: Bool, isThread: Bool
    ) -> CGFloat {
        switch entry.kind {
        case .spacer, .end, .loading: return m.sp40
        case .welcome: return m(220)
        case .day: return m(TimelineDayDivider.gap + 18)
        case .replies: return m(28)
        case .unread: return m(26)
        case .system: return compact ? m(22) : m(28)
        case .message(let row):
            let line = m.lineHeight(.reading)
            let textWidth = textWidth(rowWidth: rowWidth, m, compact: compact, isThread: isThread)
            let perLine = max(20, textWidth / (m.size(.reading) * 0.5))
            // Characters counted as UTF-8 lead bytes: a whole room is estimated at once, and grapheme breaking costs
            // more than this guess is worth. In compact mode the sender name flows inline on the first line.
            var lines: CGFloat = 0
            var breaks: CGFloat = 0
            var characters: CGFloat = compact && !row.grouped ? CGFloat(row.message.senderName.count + 2) : 0
            for byte in row.message.body.utf8 {
                if byte == 10 {
                    lines += max(1, ceil(characters / perLine))
                    breaks += 1
                    characters = 0
                } else if byte & 0xC0 != 0x80 {
                    characters += 1
                }
            }
            lines += max(1, ceil(characters / perLine))
            // The last line has no line spacing under it, and a header is one more line.
            let space = row.space(m, compact: compact)
            let overhead =
                space.above + space.top + space.bottom + space.below - m.lineSpacing(.reading)
                + (compact || row.grouped ? 0 : m(18))
            var height = overhead + lines * line + breaks * MessageBlocks.lineBreakSpacing(m.size(.reading))
            if !row.message.isRedacted {
                // Reactions, each some six characters wide, stand after the last word where they fit.
                let count = CGFloat(row.message.reactions.count)
                let last = characters.truncatingRemainder(dividingBy: perLine)
                if count > 0, compact || row.message.attachment != nil || last + 6 * (count + 1) > perLine {
                    height += m(27)
                }
                if !row.joined.isEmpty {
                    height += PhotoGridLayout(m).size(of: row.joined.count + 1, across: textWidth).height
                } else if row.message.attachment != nil {
                    height += m(300)
                }
                if row.message.replyPreview != nil { height += m(48) }
                if (row.message.replyCount ?? 0) > 0 { height += m(28) }
            }
            return height
        }
    }

    /// Measures the estimated or stale-width rows on screen, keeping `position` (or the first measured row on screen)
    /// where it is. Rows near the screen are measured ahead, between frames while idle.
    private func settle(keeping position: Policy.Position?) {
        defer { prefetchSoon() }
        while measurePending(in: scrollView.contentView.bounds, keeping: position) {}
    }

    /// Measures the estimated or stale-width rows in `rect`. Returns false when there were none.
    private func measurePending(in rect: NSRect, keeping position: Policy.Position?) -> Bool {
        let pending = IndexSet(
            (Range(table.rows(in: rect)) ?? 0..<0).filter {
                let id = rows[$0].id
                return rows[$0].kind != .spacer && rows[$0].kind != .end
                    && (known[id] == nil || knownWidth[id] != rowWidth)
            })
        guard !pending.isEmpty else { return false }
        let anchor = position ?? self.position(excluding: pending)
        Performance.measure(.rowsMeasure, ["rows": pending.count]) { for row in pending { prepare(row) } }
        noteHeights(pending)
        updateSpacer()
        scroll(to: anchor)
        return true
    }

    private func prefetchSoon() {
        guard !prefetching, !liveScrolling, !isLiveResizing else { return }
        prefetching = true
        // Once the frame in progress is on screen: Core Animation commits it as the run loop is about to wait, and the
        // timer wakes it again at once.
        let drawn = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, .max) {
            [weak self] _, _ in
            RunLoop.main.add(
                Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated { self?.prefetch() } },
                forMode: .common)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), drawn, .commonModes)
    }

    /// Prepares the cells of rows within `Self.ahead` screens of the viewport, nearest first, for a few milliseconds
    /// a pass while idle, so scrolling finds them built and measured and no frame waits on many at once.
    private func prefetch() {
        prefetching = false
        guard opened, viewportHeight > 0, !leaving, !liveScrolling, !isLiveResizing else { return }
        let bounds = scrollView.contentView.bounds
        // Ahead of the reader, and a little behind in case they turn back.
        let ahead = viewportHeight * Self.ahead
        let behind = viewportHeight / 2
        let near = table.rows(
            in: NSRect(
                x: 0, y: bounds.minY - (scrollingUp ? ahead : behind), width: bounds.width,
                height: bounds.height + ahead + behind))
        releasePrepared(outside: near)
        let shown = table.rows(in: bounds)
        let pending = (Range(near) ?? 0..<0).filter {
            // A loading row logs how long it is on screen; it is cheap to build when it gets there.
            switch rows[$0].kind {
            case .spacer, .end, .loading: return false
            default: break
            }
            let id = rows[$0].id
            let needsHeight = known[id] == nil || knownWidth[id] != rowWidth
            return (needsHeight || prepared[id]?.entry != rows[$0])
                && table.view(atColumn: 0, row: $0, makeIfNecessary: false) == nil
        }.sorted { abs($0 - shown.location) < abs($1 - shown.location) }
        guard !pending.isEmpty else { return }
        let deadline = ContinuousClock.now + Self.prefetchSlice
        var done = 0
        var measured = IndexSet()
        let interval = Performance.begin(.rowsMeasure)
        for row in pending where done == 0 || ContinuousClock.now < deadline {
            if prepare(row) { measured.insert(row) }
            done += 1
        }
        Performance.end(interval, ["rows": done])
        if measured.isEmpty { prefetchSoon() } else { preservingPosition { noteHeights(measured) } }
    }

    /// A row's own state (a revealed spoiler, an error under an attachment) changed its height.
    private func reported(_ reported: CGFloat, for id: String) {
        guard let measured = known[id], abs(ceil(reported) - measured) > 0.5 else { return }
        // Not inside the SwiftUI update that reported it.
        DispatchQueue.main.async { [weak self] in
            guard let self, let row = index[id], known[id] == measured,
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell,
                cell.entry?.id == id
            else { return }
            // The report only says to look: a reused cell, already sized for this row, first reports the height of
            // the row it showed last.
            let height = max(1, ceil(cell.height(width: width)))
            guard height != measured else { return }
            preservingPosition(contentChange: true) {
                self.known[id] = height
                self.knownWidth[id] = self.rowWidth
                self.noteHeights([row])
            }
        }
    }

    /// Measures visible rows at the new width in place without discarding cached heights first, keeping visible cells
    /// mounted and selections steady. Offscreen rows keep their previous heights until idle prefetch or scroll reaches
    /// them, avoiding full-table height churn on every pixel of a resize.
    private func remeasure() {
        guard !rows.isEmpty else { return }
        preservingPosition(keeping: tiling) {
            let shown = Range(table.rows(in: scrollView.contentView.bounds)) ?? 0..<0
            var changed = IndexSet()
            var measured = 0
            let interval = Performance.begin(.rowsMeasure)
            for row in shown {
                switch rows[row].kind {
                case .spacer, .end: continue
                default: break
                }
                if prepare(row) { changed.insert(row) }
                measured += 1
            }
            Performance.end(interval, ["rows": measured])
            if !changed.isEmpty { noteHeights(changed) }
        }
    }

    /// Without an explicit zero duration the table animates row heights, drawing rows where they no longer are.
    private func noteHeights(_ rows: IndexSet) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        table.noteHeightOfRows(withIndexesChanged: rows)
        NSAnimationContext.endGrouping()
    }

    /// Puts the rows on screen where the table's geometry says they are; left where a guessed height put them, they
    /// overlap the rows the table adds next to them, or leave a gap.
    private func alignRowViews() {
        table.enumerateAvailableRowViews { rowView, row in
            let rect = table.rect(ofRow: row)
            if rowView.frame != rect { rowView.frame = rect }
        }
    }

    // MARK: Position

    private var viewport: Policy.Viewport {
        Policy.Viewport(
            clip: scrollView.contentView.bounds, covered: (insets.top, insets.bottom),
            contentHeight: rows.isEmpty ? 0 : table.rect(ofRow: rows.count - 1).maxY)
    }

    /// The viewport in the table's coordinates.
    private var visible: NSRect {
        let viewport = viewport
        return NSRect(x: 0, y: viewport.top, width: scrollView.contentView.bounds.width, height: viewport.height)
    }

    /// The rows the reader can see, any part of each.
    private var rowsInView: [Int] {
        let visible = visible
        return (Range(table.rows(in: visible)) ?? 0..<0).filter {
            let rect = table.rect(ofRow: $0)
            return ReadStatePolicy.isSeen(
                top: rect.minY, bottom: rect.maxY, screenTop: visible.minY, screenBottom: visible.maxY)
        }
    }

    private func report(_ inView: [Int]) -> PaneReport {
        PaneReport(
            newestInView: inView.reversed().lazy.filter { self.rows[$0].messageEventID != nil }
                .compactMap { self.seen(self.rows[$0].anchorEventIDs, inRow: $0).last }.first,
            laidOut: rows.last { $0.messageEventID != nil }?.messageEventID)
    }

    /// Follows what the reader has seen, by what the read checks count as seen.
    private func followReading(_ inView: [Int]) {
        guard opened, let configuration, configuration.live else { return }
        let matrix = configuration.context.matrix
        let me = matrix?.user?.id
        if place == nil || placeIsStale {
            readings = ([], [])
            for row in rows {
                readings.starts.append(readings.messages.count)
                readings.messages += row.readings(me: me)
            }
            readings.starts.append(readings.messages.count)
        }
        let messages = readings.messages
        if place == nil {
            // The replies of a thread that shows only its root may still be loading, which doesn't make them new.
            guard !startsAtTop else { return }
            // Another table may have shown some of it already.
            let kept = configuration.memoryKey.flatMap { matrix?.seenMarks[$0] }
            let line = index["unread"].flatMap { rows[$0...].lazy.compactMap(\.persistentAnchorEventID).first }
            place = ReadingPlace(seen: kept ?? ReadingPlace.opening(messages, line: line), in: messages)
        } else if placeIsStale {
            place?.update(messages)
        }
        placeIsStale = false
        if configuration.isRead, let first = inView.first, let last = inView.last {
            let from = readings.starts[first] + seen(inRow: first).lowerBound
            let to = readings.starts[last] + seen(inRow: last).upperBound - 1
            if from <= to { place?.show(from...to, atEnd: viewport.isAtBottom, of: messages) }
        }
        if let key = configuration.memoryKey { matrix?.saw(place?.seen, in: key) }
    }

    /// Ends the ways back to what is on screen again.
    private func followWaysBack(_ inView: [Int]) {
        guard opened, pendingFocus == nil, let configuration, configuration.isRead, !configuration.context.isThread,
            let matrix = configuration.context.matrix, let jump = matrix.jump
        else { return }
        // The service hears that this jump landed after this.
        let landing = jump.id == landedJump && !jump.landed.contains(nil)
        let back = landing ? WayBack.opened(jump.way, jump.back) : jump.back
        let shown = Set(inView.flatMap { seen(rows[$0].anchorEventIDs, inRow: $0) })
        let newest =
            configuration.live
            && rows.last { $0.anchorEventID != nil }?.anchorEventIDs.last.map(shown.contains) == true
        guard WayBack.showed(back, onScreen: shown, newest: newest) != back else { return }
        // SwiftUI state; never changed from inside its own update or layout.
        DispatchQueue.main.async { matrix.showed(shown, newest: newest, since: jump.id) }
    }

    /// Floats the day of what is at the top under the header while the reader is on the move. `step` is how far they
    /// just scrolled.
    private func placeDay(scrolledBy step: CGFloat? = nil) {
        let top = dayAtTop()
        if let step {
            dayGlimpse.scrolled(by: step, intoAnotherDay: top?.id != topDayID)
            restDay()
        }
        topDayID = top?.id
        let day = dayGlimpse.shows ? top : nil
        if let day, let context = configuration?.context, let appearance = context.appearance {
            let frame = scrollView.convert(day.frame, from: table)
            if floatingDay.frame != frame { floatingDay.frame = frame }
            let pill = TimelineFloatingDay(
                label: day.label, isThread: context.isThread, metrics: context.metrics,
                displayScale: context.displayScale, appearance: appearance)
            if floatingDay.rootView != pill { floatingDay.rootView = pill }
        }
        guard day?.id != floatingDayID else { return }
        let previous = floatingDayID
        floatingDayID = day?.id
        for id in [previous, day?.id] { if let row = id.flatMap({ index[$0] }) { refresh(row) } }
        if let day {
            floatingDay.isHidden = false
            // Where the word already is, it would blink.
            floatingDay.layer?.removeAnimation(forKey: Self.fadeKey)
            if previous == nil, !day.frame.intersects(day.place) { fadeInDay() }
        } else {
            // Above the first divider's place the day is that divider again.
            if let top { leaveDay(top) }
            floatingDay.isHidden = true
        }
    }

    /// The day of what is at the top, its divider's `place`, and the `frame` that has it stop under the header until
    /// the next divider pushes it up.
    private func dayAtTop() -> (id: String, label: String, place: NSRect, frame: NSRect)? {
        guard opened, let context = configuration?.context else { return nil }
        let rest = viewport.top + context.metrics.sp8 - context.metrics(TimelineDayDivider.gap)
        let top = table.row(at: NSPoint(x: 1, y: rest))
        guard let day = Policy.day(at: top, in: days), case .day(let label, _) = rows[days[day]].kind else {
            return nil
        }
        let place = table.rect(ofRow: days[day])
        let next = days.dropFirst(day + 1).first.map { table.rect(ofRow: $0).minY - place.height }
        var frame = place
        frame.origin.y = min(rest, next ?? rest)
        return (rows[days[day]].id, label, place, frame)
    }

    /// The reader is somewhere else at once.
    private func glimpseDay() {
        dayGlimpse.jumped()
        restDay()
    }

    private func restDay() {
        dayRest?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.dayGlimpse.rested()
                self?.placeDay()
            }
        }
        dayRest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Policy.DayGlimpse.rest, execute: work)
    }

    private func fadeInDay() {
        guard Motion.hoverInDuration > 0 else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.hoverInDuration
        fade.fillMode = .backwards
        fade.timingFunction = Motion.curve
        floatingDay.layer?.add(fade, forKey: Self.fadeKey)
    }

    /// Fades the pill as the reader rests. Next to its own word it goes back to the word's place, the two as one, or
    /// the day would show twice.
    private func leaveDay(_ day: (id: String, label: String, place: NSRect, frame: NSRect)) {
        if day.frame.intersects(day.place), Motion.travelDuration > 0,
            let row = index[day.id], let rowView = table.rowView(atRow: row, makeIfNecessary: false)
        {
            stirred = true
            floatingDay.frame = scrollView.convert(day.place, from: table)
            // The unread messages' line in the word's row stays where it is.
            var layers = [floatingDay.layer].compactMap(\.self)
            if case .day(_, new: false) = rows[row].kind { layers += Self.layers(of: rowView) }
            for layer in layers {
                Self.slide(layer, from: day.frame.minY - day.place.minY, key: "day")
            }
        }
        Self.fadeOut(floatingDay, over: Motion.hoverOutDuration)
    }

    /// The list moves: a pill on its way out would stay behind, over its word again or beside it.
    private func dropLeavingDay() {
        guard let layer = floatingDay.layer, layer.animation(forKey: Self.leaveKey) != nil else { return }
        layer.removeAnimation(forKey: Self.leaveKey)
        Self.follow(nil, with: layer)
    }

    /// Where the floating day is drawn, from the pane's top as `places` has the rows.
    private var floatingDayTop: CGFloat {
        table.convert(floatingDay.frame, from: scrollView).minY - scrollView.contentView.bounds.minY
    }

    /// Where a row is, or for `picture(_:)` its line in the grid that shows it.
    private func frame(_ id: String) -> Policy.RowFrame? {
        if let picture = pictures[id] {
            guard let grid = grid(inRow: picture.row) else { return nil }
            let line = grid.layout.line(of: picture.place, across: grid.across)
            return Policy.RowFrame(id: id, top: grid.top + line.top, height: line.height)
        }
        guard let row = index[id] else { return nil }
        let rect = table.rect(ofRow: row)
        return Policy.RowFrame(id: id, top: rect.minY, height: rect.height)
    }

    /// The open grid a row shows, and where in the table it begins. The grid ends its row.
    private func grid(inRow row: Int) -> (layout: PhotoGridLayout, across: CGFloat, count: Int, top: CGFloat)? {
        // The table may take the row's height only now.
        let end = table.rect(ofRow: row).maxY
        guard let grid = grids[rows[row].id] else { return nil }
        let height = grid.layout.size(of: grid.count, across: grid.across).height
        return (grid.layout, grid.across, grid.count, end - grid.below - height)
    }

    /// The places of the pictures of a grid that are on screen, for a row that is; everything in any other.
    private func seen(inRow row: Int) -> Range<Int> {
        guard case .message(let entry) = rows[row].kind, !entry.joined.isEmpty else { return 0..<1 }
        guard let grid = grid(inRow: row) else { return 0..<entry.joined.count + 1 }
        let (top, bottom) = (visible.minY - grid.top, visible.maxY - grid.top)
        let places = 0..<grid.count
        let first =
            places.first {
                let line = grid.layout.line(of: $0, across: grid.across)
                return line.top + line.height > top
            } ?? grid.count
        let end = places[first...].first { grid.layout.line(of: $0, across: grid.across).top >= bottom } ?? grid.count
        return first..<end
    }

    private func seen(_ ids: [String], inRow row: Int) -> ArraySlice<String> {
        let places = seen(inRow: row)
        return ids.dropFirst(places.lowerBound).prefix(places.count)
    }

    /// The row that shows an event, or its picture in an open grid.
    private func id(showing eventID: String) -> String? {
        guard let row = rows.firstIndex(where: { $0.shows(eventID) }) else { return nil }
        guard grid(inRow: row) != nil, case .message(let entry) = rows[row].kind,
            let picture = entry.all.first(where: { $0.message.eventID == eventID })
        else { return rows[row].id }
        return Self.picture(picture.message.id)
    }

    /// The event by which `id(showing:)` finds a row or a picture again, once the server has it.
    private func savedEventID(_ id: String) -> String? {
        if let picture = pictures[id], case .message(let entry) = rows[picture.row].kind {
            let message = entry.all[picture.place].message
            return message.sendState == "sent" ? message.eventID : nil
        }
        guard let row = index[id], grid(inRow: row) == nil else { return nil }
        return rows[row].persistentAnchorEventID
    }

    /// The rows on screen that hold the view still: the first message, which unlike a day divider never moves among
    /// its neighbours, or the first row when no message is there; then the messages after it to stand in for it, as
    /// only a message's ID never passes to another row. Rows about to be measured hold it only when nothing else is on
    /// screen.
    private func visibleRows(excluding excluded: IndexSet) -> [Int] {
        guard let range = Range(table.rows(in: visible)) else { return [] }
        let shown = range.filter { rows[$0].kind != .spacer && rows[$0].kind != .end }
        // After a jump into rows never measured, the first of them holds its place while they are.
        let measured = shown.filter { !excluded.contains($0) }
        let candidates = measured.isEmpty ? shown : measured
        let messages = candidates.filter { if case .message = rows[$0].kind { true } else { false } }
        guard let first = messages.first ?? candidates.first else { return [] }
        let held = [first] + messages.drop { $0 <= first }
        // A thread's older replies land under its root and line: the first reply on screen holds still, not the root.
        let boundary: Int? =
            if let older = index["older"] {
                older
            } else if let context = configuration?.context, context.isThread {
                index["replies"]
                    ?? context.threadRootID.flatMap { rootID in
                        rows.firstIndex { $0.messageEventID == rootID }
                    }
            } else { nil }
        guard let boundary, held.contains(where: { $0 > boundary && rows[$0].anchorEventID != nil }) else {
            return held
        }
        return held.filter { $0 > boundary }
    }

    private func screenAnchor() -> String? {
        guard viewport.isAtBottom, let row = visibleRows(excluding: []).first else { return nil }
        return rows[..<row].last { $0.anchorEventID != nil }?.anchorEventID ?? rows[row].anchorEventID
    }

    private func position(
        excluding excluded: IndexSet = [], standIns: Bool = true, live: Bool? = nil
    ) -> Policy.Position {
        Policy.position(
            of: viewport, live: live ?? configuration?.live ?? true,
            visibleRows: visibleRows(excluding: excluded).prefix(standIns ? .max : 1).flatMap(frames(ofRow:)))
    }

    /// What of a row holds the view still: the row, or in an open grid a picture of each line on screen, as the lines
    /// move in their row when it is laid out for another width or pictures join and leave.
    private func frames(ofRow row: Int) -> [Policy.RowFrame] {
        guard let grid = grid(inRow: row), case .message(let entry) = rows[row].kind else {
            return [frame(rows[row].id)].compactMap(\.self)
        }
        var lines: [Policy.RowFrame] = []
        let all = entry.all
        for place in seen(inRow: row) {
            let top = grid.top + grid.layout.line(of: place, across: grid.across).top
            guard top != lines.last?.top, let line = frame(Self.picture(all[place].message.id)) else { continue }
            lines.append(line)
        }
        return lines.isEmpty ? [frame(rows[row].id)].compactMap(\.self) : lines
    }

    /// Applies a change to rows or heights and puts the viewport back where the policy says, before display: where
    /// it is now, or `kept` when the viewport has already moved.
    private func preservingPosition(
        keeping kept: Policy.Position? = nil, contentChange: Bool = false, _ change: () -> Void
    ) {
        var held = opened ? kept ?? position() : nil
        let before: (height: CGFloat, entry: TimelineMessageEntry)?
        if contentChange, case .anchored(let id, _, _) = held, knownWidth[id] == rowWidth,
            let height = known[id], let row = index[id], case .message(let entry) = rows[row].kind
        {
            before = (height, entry)
        } else {
            before = nil
        }
        applying = true
        change()
        updateSpacer()
        if let before, case .anchored(let id, let offset, let next) = held,
            let row = index[id], case .message(let entry) = rows[row].kind, let metrics = configuration?.context.metrics
        {
            measureAnchor(id)
            let regrouped =
                before.entry.grouped != entry.grouped
                || before.entry.followsAttachment != entry.followsAttachment || before.entry.apart != entry.apart
                || before.entry.sheet != entry.sheet
            if let height = known[id], height != before.height || regrouped {
                // If just the tail of the message remains, keep the next message still across day dividers too.
                // A reaction below a readable paragraph must not scroll that paragraph away.
                let line = metrics.lineHeight(.reading)
                let tail = min(before.height, height) + offset
                let nearTop = offset < 0 && (next.first.map { $0.offset < viewportHeight / 2 } ?? false)
                let changed = before.entry.message != entry.message
                // An edit can leave the lines on screen intact. Prefer those lines unless only the
                // last one remains and most of the row has gone past the header.
                let limit = changed ? min(-offset, line + metrics.sp4) : 3 * line
                if nearTop && tail <= limit {
                    held = .anchored(rowID: id, offset: offset + before.height - height, next: next)
                } else if regrouped {
                    // A reaction can arrive in the same update. Only what is above the text moves it: the sender, and
                    // not the room a sheet takes below.
                    let compact = configuration?.context.appearance?.density == .compact
                    func below(_ entry: TimelineMessageEntry) -> CGFloat {
                        let space = entry.space(metrics, compact: compact)
                        return space.bottom + space.below
                    }
                    let shift =
                        (changed ? groupingShift(id, entry, before.entry) : before.height - height)
                        + below(entry) - below(before.entry)
                    held = .anchored(rowID: id, offset: offset + shift, next: next)
                }
            }
        }
        if let held { scroll(to: held) }
        settle(keeping: held)
        applying = false
        noteJump(from: held, checkReflow: contentChange)
        afterScroll()
    }

    private func groupingShift(
        _ id: String, _ current: TimelineMessageEntry, _ previous: TimelineMessageEntry
    ) -> CGFloat {
        var message = current
        message.grouped = previous.grouped
        message.followsAttachment = previous.followsAttachment
        (message.sheet, message.apart) = (previous.sheet, previous.apart)
        let entry = TimelineEntry(id: id, kind: .message(message))
        let cell = TimelineCell(identifier: Self.cellID(for: entry))
        show(entry, in: cell)
        // Compare the two layouts in the same cell. A fresh cell can have a spoiler hidden that
        // the reader has revealed in the live one.
        let previousHeight = ceil(cell.height(width: width))
        show(TimelineEntry(id: id, kind: .message(current)), in: cell)
        return previousHeight - ceil(cell.height(width: width))
    }

    /// The policy holds the reader's row, or the newest message they follow, still through every change; this counts
    /// each time it did not.
    private func noteJump(from position: Policy.Position?, checkReflow: Bool = false) {
        guard let position else { return }
        let viewport = viewport
        if let moved = Policy.jump(from: position, to: viewport, frame: frame) {
            Performance.event(
                .timelineJump,
                [
                    "px": Int(moved.rounded()), "bottom": position == .bottom ? 1 : 0,
                    "live": configuration?.live == false ? 0 : 1,
                ])
        } else if checkReflow, case .anchored(_, _, let next) = position {
            // A reaction can move the messages below it even when the first one held still.
            var largest: CGFloat = 0
            for anchor in next {
                guard let row = frame(anchor.rowID) else { continue }
                largest = max(largest, abs(row.top - viewport.top - anchor.offset))
            }
            if largest >= 1 { Performance.event(.timelineReflow, ["pt": Int(largest.rounded())]) }
        }
    }

    /// A thread pane holding only its root opens at the top so a tall root is never cut off.
    private var startsAtTop: Bool {
        guard configuration?.context.isThread == true else { return false }
        let rootID = configuration?.context.threadRootID
        return !rows.contains {
            if case .message(let row) = $0.kind { return row.message.eventID != rootID }
            return false
        }
    }

    private func open() {
        guard let configuration else { return }
        let hasContent = rows.contains {
            switch $0.kind {
            case .message, .welcome: true
            default: false
            }
        }
        applying = true
        updateSpacer()
        defer {
            applying = false
            afterScroll()
        }
        let openAtTop = startsAtTop
        let fallback: Policy.Position = openAtTop ? .top : .bottom
        guard hasContent && configuration.canOpen else {
            scroll(to: fallback)
            return settle(keeping: fallback)
        }
        opened = true
        let focused = pendingFocus.flatMap(id(showing:))
        if focused != nil { landed() }
        let remembered = configuration.live || restoresReadingPosition ? rememberedPosition : nil
        var opening = Policy.opening(
            focusedRowID: restoresReadingPosition ? nil : focused, unreadRowID: index["unread"] == nil ? nil : "unread",
            startsAtUnread: configuration.startsAtUnread, remembered: remembered, startsAtTop: openAtTop,
            contains: { index[$0] != nil || pictures[$0] != nil })
        let held = known.count
        if let offset = configuration.jumpOffset, case .centered(let id) = opening {
            measureAnchor(id)
            if let row = frame(id) { opening = Policy.landing(on: row, in: viewport, offset: offset) ?? opening }
        }
        scroll(to: opening)
        settle(keeping: opening)
        stopLoading()
        // Check the settled result after deferred AppKit layout as well as the opening pass.
        let start =
            switch opening {
            case .bottom: 0
            case .centered: 3
            case _ where configuration.jumpOffset != nil: 3
            case _ where opening == remembered: 1
            case .top: 4
            default: 2
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.logFit(opening: start) }
        if !configuration.context.isThread {
            // Rows that come with heights from an earlier visit are not measured again.
            Performance.finishOnScreen(.roomOpen, ["rows": rows.count, "measured": known.count - held])
            Performance.finishOnScreen(.launchConversation, ["rows": rows.count])
        }
    }

    private func logFit(opening: Int) {
        guard scrollView.window != nil else { return }
        let shown = Range(table.rows(in: scrollView.contentView.bounds)) ?? 0..<0
        let differences = shown.compactMap { row -> CGFloat? in
            guard case .message = rows[row].kind,
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
            else { return nil }
            let difference = ceil(cell.height(width: width)) - cell.frame.height
            return abs(difference) >= 1 ? difference : nil
        }
        let largest = differences.max { abs($0) < abs($1) } ?? 0
        let newest = rows.lastIndex { if case .message = $0.kind { true } else { false } }
        let below = newest.map { viewport.contentHeight - table.rect(ofRow: $0).maxY } ?? 0
        // A short top-aligned thread intentionally leaves empty space below its replies.
        let past =
            configuration?.bottomAligned == false && viewport.contentHeight <= viewport.height
            ? 0 : Int(viewport.overshoot.rounded())
        Performance.event(
            .timelineFit,
            [
                "misfit": differences.count, "px": Int(largest), "bottom": Int(viewport.distanceFromBottom.rounded()),
                "opening": opening, "live": configuration?.live == false ? 0 : 1, "below": Int(below.rounded()),
                "past": past, "inset": Int(insets.bottom.rounded()),
            ])
    }

    /// Rows that fill the screen (or any bottom-aligned conversation) never leave space under the newest message.
    /// AppKit can leave the table taller than its rows and the view at the table's end, past the newest message.
    private func closeGap() {
        guard opened, !applying, !liveScrolling else { return }
        let bottomAligned = configuration?.bottomAligned == true
        table.tile()
        let viewport = viewport
        guard bottomAligned || viewport.contentHeight > viewport.height, viewport.overshoot >= 1 else { return }
        Performance.event(
            .timelineGap,
            [
                "px": Int(viewport.overshoot.rounded()), "inset": Int(insets.bottom.rounded()),
                "frame": Int((table.frame.height - viewport.contentHeight).rounded()),
            ])
        let wasApplying = applying
        applying = true
        if bottomAligned { updateSpacer() }
        scroll(to: .bottom)
        applying = wasApplying
    }

    func stopLoading() {
        liveScrollReportTask?.cancel()
        liveScrollReportTask = nil
        if let loading { Performance.end(loading) }
        loading = nil
    }

    /// The next settle may never see the original anchor after it changes height.
    private func measureAnchor(_ id: String) {
        guard let row = index[id] ?? pictures[id]?.row,
            known[rows[row].id] == nil || knownWidth[rows[row].id] != rowWidth
        else { return }
        prepare(row)
        noteHeights([row])
    }

    private func scroll(to position: Policy.Position) {
        if case .anchored(let id, _, _) = position { measureAnchor(id) }
        table.tile()
        let viewport = viewport
        guard
            let top = Policy.top(
                for: position, contentHeight: viewport.contentHeight, viewportHeight: viewport.height, frame: frame)
        else { return }
        let clip = scrollView.contentView
        let origin = top - insets.top
        guard abs(clip.bounds.minY - origin) > 0.01 else { return }
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: origin))
        scrollView.reflectScrolledClipView(clip)
    }

    /// The view is where it belongs and what the screen shows is still easing into it.
    private var gliding: Bool { table.easing != 0 }
    private var glides = 0

    /// Goes to `position` at once and eases the screen into it. Only the drawing lags: bounds and rows are final from
    /// the first frame, so a change landing meanwhile still finds the reader's place.
    private func glide(to position: Policy.Position) {
        clearHover()
        dropLeavingDay()
        applying = true
        stopGliding()
        let start = self.position(live: false)
        scroll(to: position)
        settle(keeping: position)
        if opened, Motion.travelDuration > 0 {
            // The rows it passes are measured first, which can change how far the start was.
            repeat {
                let viewport = viewport
                let from = Policy.top(
                    for: start, contentHeight: viewport.contentHeight, viewportHeight: viewport.height, frame: frame)
                table.easing = Policy.glide(
                    from: from ?? viewport.top, to: viewport.top, viewportHeight: viewport.height)
            } while measurePending(in: table.visibleRect, keeping: position)
            ease()
        }
        applying = false
    }

    private func ease() {
        guard abs(table.easing) >= 1, let layer = scrollView.contentView.layer else {
            table.easing = 0
            return
        }
        let animation = CABasicAnimation(keyPath: "bounds.origin.y")
        animation.isAdditive = true
        animation.fromValue = -table.easing
        animation.toValue = 0
        animation.duration = Motion.travelDuration
        // As in `travel`.
        animation.fillMode = .backwards
        animation.timingFunction = Motion.curve
        glides += 1
        let glide = glides
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                // A newer jump may be easing in its place.
                guard let self, self.glides == glide else { return }
                self.table.easing = 0
                self.updateHover()
            }
        }
        layer.add(animation, forKey: Self.glideKey)
        CATransaction.commit()
    }

    /// The reader takes over: the view stays where the screen shows it.
    private func stopGliding() {
        let clip = scrollView.contentView
        guard gliding, let layer = clip.layer else { return }
        let shown = layer.presentation()?.bounds.minY ?? clip.bounds.minY
        layer.removeAnimation(forKey: Self.glideKey)
        table.easing = 0
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: shown))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Whether the reader sees this change happen. Rows under a scroll, and messages from before the ones here or from
    /// while the app was away, are in place at once.
    private func watched(_ difference: CollectionDifference<String>, _ next: [TimelineEntry]) -> Bool {
        guard !liveScrolling, !isLiveResizing else { return false }
        let inserted = IndexSet(
            difference.insertions.compactMap {
                if case .insert(let offset, _, _) = $0, !next[offset].isDivider { offset } else { nil }
            })
        let removed = difference.removals.compactMap {
            if case .remove(let offset, _, _) = $0, !rows[offset].isDivider { rows[offset] } else { nil }
        }
        // Only messages leave in front of the reader, and none for another to take its place.
        guard removed.allSatisfy({ $0.sentAt != nil }), inserted.isEmpty || removed.isEmpty else { return false }
        guard let first = inserted.first else { return true }
        return !next[first...].indices.dropLast().contains { !next[$0].isDivider && !inserted.contains($0) }
            && inserted.allSatisfy { next[$0].sentAt.map { $0.timeIntervalSinceNow > -Self.justSent } ?? false }
    }

    /// Where the rows on screen are, from the pane's top, how far from there at most they are still drawn, where the
    /// floating day is, and whether the reader follows the newest message.
    private func places() -> (
        tops: [String: CGFloat], left: ClosedRange<CGFloat>, day: (id: String, top: CGFloat)?, following: Bool
    ) {
        let top = scrollView.contentView.bounds.minY
        var tops: [String: CGFloat] = [:]
        for row in Range(table.rows(in: table.visibleRect)) ?? 0..<0 where rows[row].hasContent {
            tops[rows[row].id] = table.rect(ofRow: row).minY - top
        }
        var left: ClosedRange<CGFloat> = 0...0
        if table.travel != left {
            table.enumerateAvailableRowViews { rowView, _ in
                guard let lag = rowView.layer.map(Self.left) else { return }
                left = min(left.lowerBound, lag.lowerBound)...max(left.upperBound, lag.upperBound)
            }
        }
        return (tops, left, floatingDayID.map { ($0, floatingDayTop) }, position() == .bottom)
    }

    /// How far from its place at most a row's animations still draw it.
    private static func left(of layer: CALayer) -> ClosedRange<CGFloat> {
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        var above: CGFloat = 0
        var below: CGFloat = 0
        for key in layer.animationKeys() ?? [] where key.hasPrefix(travelKey) {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation,
                let way = animation.fromValue as? CGFloat
            else { continue }
            // It starts with the frame it is first drawn in. `Motion.curve` is never behind a straight line.
            let done = animation.beginTime == 0 ? 0 : (now - animation.beginTime) / animation.duration
            let rest = way * (1 - min(1, max(0, done)))
            above += min(0, rest)
            below += max(0, rest)
        }
        return above...below
    }

    private var travels = 0
    /// Whether rows have moved or faded since they were last stopped.
    private var stirred = false
    /// Rows still fading in, some of which the table has yet to add.
    private var arriving = Set<String>()

    /// Draws the rows moving to their places from the ones in `tops`, and those that arrived fading in. Only the
    /// drawing lags, as in `glide`. Each change adds its own way to what is left of the last one's, so the rows go on
    /// from where they are drawn. A change that would leave rows drawn a pane or more from their places, past the ones
    /// the table keeps, is in place at once.
    private func travel(
        from tops: [String: CGFloat], left: ClosedRange<CGFloat>, day: (id: String, top: CGFloat)?,
        arrived: Set<String>, changed: Set<String>
    ) {
        let top = scrollView.contentView.bounds.minY
        var ways: [Int: CGFloat] = [:]
        if Motion.travelDuration > 0 {
            for (id, was) in tops {
                if let row = index[id] { ways[row] = was - (table.rect(ofRow: row).minY - top) }
            }
        }
        let up = max(0, ways.values.max() ?? 0)
        let down = min(0, ways.values.min() ?? 0)
        let reach = left.lowerBound + down...left.upperBound + up
        guard max(-reach.lowerBound, reach.upperBound) < viewportHeight else { return stopTravel() }
        for cell in changed.compactMap({ index[$0].flatMap(cell(ofRow:)) }) {
            stirred = true
            cell.fade()
        }
        guard up > 0 || down < 0 || !arrived.isEmpty else { return }
        dropLeavingDay()
        stirred = true
        table.travel = reach
        arriving.formUnion(arrived)
        travels += 1
        let travel = travels
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                // A newer change may still be on its way.
                guard let self, self.travels == travel else { return }
                self.table.travel = 0...0
                self.arriving = []
            }
        }
        func slide(_ way: CGFloat, _ layer: CALayer?) { Self.slide(layer, from: way, key: "\(travel)") }
        // A day that floats from now on goes on from where its divider is drawn.
        if let id = floatingDayID, Motion.travelDuration > 0, let layer = floatingDay.layer {
            if day?.id != id {
                let row = index[id].flatMap { table.rowView(atRow: $0, makeIfNecessary: false) }
                Self.follow(row?.layer, with: layer)
            }
            // A divider on its way back down has the day before it follow right above, as it does under a scroll.
            let above = day.map { $0.top - floatingDay.frame.height }
            if let was = day?.id == id ? day?.top : tops[id] ?? above, was != floatingDayTop {
                slide(was - floatingDayTop, layer)
            }
        }
        var others: [Int] = []
        table.enumerateAvailableRowViews { rowView, row in
            guard let way = ways[row] else { return others.append(row) }
            guard way != 0 else { return }
            for layer in Self.layers(of: rowView) { slide(way, layer) }
        }
        let first = ways.keys.min() ?? 0
        for row in others where row > first { join(row, from: -1) }
        for row in others.reversed() where row <= first { join(row, from: 1) }
        CATransaction.commit()
        placeToolbar()
    }

    private static func slide(_ layer: CALayer?, from way: CGFloat, key: String) {
        let animation = CABasicAnimation(keyPath: "position.y")
        animation.isAdditive = true
        animation.fromValue = way
        animation.toValue = 0
        animation.duration = Motion.travelDuration
        // A frame rounded to just before the start still shows the row where it was.
        animation.fillMode = .backwards
        animation.timingFunction = Motion.curve
        layer?.add(animation, forKey: "\(travelKey).\(key)")
    }

    /// Has a row that came in with a change move with the nearest one shown above (`side` -1) or below it, and one that
    /// arrived fade in.
    private func join(_ row: Int, from side: Int) {
        guard let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { return }
        let layers = Self.layers(of: rowView)
        if let neighbor = shown(from: row, side) {
            for layer in layers { Self.follow(neighbor.layer, with: layer) }
        }
        guard rows.indices.contains(row), arriving.remove(rows[row].id) != nil else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.arrivalDuration
        fade.fillMode = .backwards
        fade.timingFunction = Motion.curve
        for layer in layers { layer.add(fade, forKey: Self.fadeKey) }
    }

    /// What moves and fades as the row does: the row and the ground it keeps clear.
    private static func layers(of rowView: NSTableRowView) -> [CALayer] {
        rowView.wantsLayer = true
        return [rowView.layer].compactMap(\.self) + ((rowView as? TimelineRowView)?.under ?? [])
    }

    private func shown(from row: Int, _ side: Int) -> NSTableRowView? {
        (1...Self.spareCells).lazy.map { row + $0 * side }.filter(rows.indices.contains)
            .compactMap { self.table.rowView(atRow: $0, makeIfNecessary: false) }.first
    }

    private func cell(ofRow row: Int) -> TimelineCell? {
        table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
    }

    /// Has `layer` move exactly as `leader` does from now on.
    private static func follow(_ leader: CALayer?, with layer: CALayer) {
        for key in layer.animationKeys() ?? [] where key.hasPrefix(travelKey) { layer.removeAnimation(forKey: key) }
        for key in leader?.animationKeys() ?? [] where key.hasPrefix(travelKey) {
            if let animation = leader?.animation(forKey: key) { layer.add(animation, forKey: key) }
        }
    }

    /// The rows are drawn in their places from now on.
    private func stopTravel() {
        dropLeavingDay()
        guard stirred else { return }
        stirred = false
        table.travel = 0...0
        arriving = []
        table.enumerateAvailableRowViews { rowView, _ in Self.rest(rowView) }
        for layer in [toolbar.layer, floatingDay.layer] { if let layer { Self.follow(nil, with: layer) } }
    }

    private static func rest(_ rowView: NSTableRowView) {
        for layer in layers(of: rowView) {
            follow(nil, with: layer)
            layer.removeAnimation(forKey: fadeKey)
        }
        (rowView.view(atColumn: 0) as? TimelineCell)?.endFade()
    }

    /// The reader takes over.
    private func stopMotion() {
        stopTravel()
        stopGliding()
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        (rowView as? TimelineRowView)?.groundChanged()
        guard table.travel != 0...0 || !arriving.isEmpty else { return }
        join(row, from: shown(from: row, -1) == nil ? 1 : -1)
    }

    // A row view on its way out may come back as another message's.
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) { Self.rest(rowView) }

    /// Conversations start at their composer: a spacer above short content keeps the newest message at the bottom.
    private func updateSpacer() {
        guard !rows.isEmpty, configuration?.bottomAligned == true else { return }
        table.tile()
        let content = table.rect(ofRow: rows.count - 1).maxY - table.rect(ofRow: 0).height
        // Whole points, so every row below it stays on the pixel grid.
        let height = max(0, (viewportHeight - content).rounded(.down))
        guard abs(height - spacerHeight) > 0.25 else { return }
        spacerHeight = height
        noteHeights([0])
    }

    /// The header or the composer changed height: rows scroll under the new one, the reader's place kept.
    private func inset(_ new: EdgeInsets) {
        let changed = new.top != insets.top || new.bottom != insets.bottom
        if changed {
            let kept = opened ? position() : nil
            insets = NSEdgeInsets(top: new.top, left: 0, bottom: new.bottom, right: 0)
            // Before the scroll view tiles for them, so that tile finds the viewport already this size.
            if width > 0 { viewportHeight = visible.height }
            applying = true
            scrollView.contentInsets = insets
            scrollView.scrollerInsets = insets
            applying = false
            guard width > 0 else { return }
            if opened {
                preservingPosition(keeping: kept) {}
            } else if let configuration {
                apply(configuration.entries)
            }
        } else if !opened, width > 0, let configuration {
            apply(configuration.entries)
        }
    }

    private func viewportResized() {
        let size = visible.size
        guard size.width > 0, size != NSSize(width: width, height: viewportHeight) else { return }
        stopTravel()
        let previousRowWidth = rowWidth
        let first = width == 0
        width = size.width
        viewportHeight = size.height
        table.tableColumns.first?.width = width
        if first, let configuration { return apply(configuration.entries) }
        if rowWidth != previousRowWidth {
            remeasure()
        } else {
            preservingPosition(keeping: tiling) {}
        }
    }

    @objc private func liveScrollStarted() {
        liveScrolling = true
        stopMotion()
        clearHover()
    }

    @objc private func liveScrollEnded() {
        liveScrolling = false
        liveScrollReportTask?.cancel()
        liveScrollReportTask = nil
        afterScroll()
        prefetchSoon()
    }

    private func liveResizeChanged(_ active: Bool) {
        guard isLiveResizing != active else { return }
        isLiveResizing = active
        if active {
            clearHover()
        } else {
            afterScroll()
            prefetchSoon()
        }
    }

    @objc private func boundsChanged() {
        guard !applying, visible.size == NSSize(width: width, height: viewportHeight) else { return }
        stopTravel()
        // The reader moved: a linked message that has not loaded yet no longer takes over the view.
        pendingFocus = nil
        scrolledByReader = true
        let top = scrollView.contentView.bounds.minY
        let step = top - lastTop
        if step != 0 { scrollingUp = step < 0 }
        let reading = opened ? position() : nil
        applying = true
        settle(keeping: nil)
        applying = false
        noteJump(from: reading)
        afterScroll(by: step)
    }

    /// Reports the viewport's state, keeps the hover with the pointer and loads history ahead of the reader. `step` is
    /// how far the reader scrolled, nil for the app's own moves.
    private func afterScroll(by step: CGFloat? = nil) {
        guard let configuration else { return }
        closeGap()
        if let shown = pendingFocus.flatMap(id(showing:)) {
            landed()
            if let frame = frame(shown),
                let position = Policy.landing(on: frame, in: viewport, offset: configuration.jumpOffset)
            {
                scrolledByReader = false
                glide(to: position)
            }
            if !configuration.context.isThread { Performance.finishOnScreen(.roomOpen, ["rows": rows.count]) }
        }
        lastTop = scrollView.contentView.bounds.minY
        placeDay(scrolledBy: step)
        updateHover()
        let inView = rowsInView
        followReading(inView)
        followWaysBack(inView)
        showRecent(configuration)
        let atBottom = viewport.isAtBottom
        // During trackpad momentum, only dispatch SwiftUI state updates immediately when the newest message comes on
        // screen or leaves it; a 150 ms trailing debounce still reports read-state if the reader pauses with
        // a scrollbar thumb held down, without firing on every 120 Hz scroll frame.
        if liveScrolling {
            liveScrollReportTask?.cancel()
            liveScrollReportTask = nil
            if reported?.atBottom != atBottom {
                let state = (atBottom, report(inView))
                reported = state
                DispatchQueue.main.async { configuration.onScroll(state.0, state.1) }
            } else {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.liveScrolling, let configuration = self.configuration else { return }
                        self.liveScrollReportTask = nil
                        let state = (self.viewport.isAtBottom, self.report(self.rowsInView))
                        if self.reported.map({ $0 != state }) ?? true {
                            self.reported = state
                            configuration.onScroll(state.0, state.1)
                        }
                    }
                }
                liveScrollReportTask = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            }
        } else {
            liveScrollReportTask?.cancel()
            liveScrollReportTask = nil
            let state = (atBottom, report(inView))
            if reported.map({ $0 != state }) ?? true {
                reported = state
                // SwiftUI state; never changed from inside its own update or layout.
                DispatchQueue.main.async { configuration.onScroll(state.0, state.1) }
            }
        }
        checkHistory()
    }

    /// Apart from the report, which every message passed in a flick would otherwise send.
    private func showRecent(_ configuration: TimelineTable) {
        let viewport = viewport
        let far = Policy.showsJumpToLatest(viewport, live: configuration.live, scrolledByReader: scrolledByReader)
        let new = viewport.isAtBottom ? nil : place?.count(around: !configuration.live)
        let now = opened ? new ?? (far ? 0 : nil) : nil
        guard now != recent else { return }
        recent = now
        // SwiftUI state; never changed from inside its own update or layout.
        DispatchQueue.main.async { configuration.onRecent(now) }
    }

    /// The focus is on screen; a jump that put it there landed, once.
    private func landed() {
        pendingFocus = nil
        guard let configuration, let jump = configuration.jumpID else { return }
        landedJump = jump
        glimpseDay()
        // SwiftUI state; never changed from inside its own update or layout.
        DispatchQueue.main.async { [weak self] in
            guard self?.scrollView.window != nil else { return }
            configuration.onLand(jump)
        }
    }

    /// Also before a main timeline opens: history of only hidden events leaves nothing to open at until a page shows
    /// some. A thread waits until it has opened so initial pagination never races with `loadThread` or target search.
    private func checkHistory() {
        guard let configuration else { return }
        if configuration.context.isThread && !opened { return }
        let viewport = viewport
        // A thread's root and line sit over its older replies; only the replies under them count toward the distance.
        let above: CGFloat =
            if let older = index["older"] {
                table.rect(ofRow: older).minY - table.rect(ofRow: 1).minY
            } else if configuration.context.isThread,
                let boundary = index["replies"]
                    ?? configuration.context.threadRootID.flatMap({ rootID in
                        rows.firstIndex { $0.messageEventID == rootID }
                    })
            {
                table.rect(ofRow: boundary).maxY - table.rect(ofRow: 1).minY
            } else { 0 }
        if configuration.canLoadOlder && Policy.needsOlder(viewport, above: above) {
            DispatchQueue.main.async { configuration.onLoadOlder() }
        } else if configuration.canLoadNewer && Policy.needsNewer(viewport) {
            DispatchQueue.main.async { configuration.onLoadNewer() }
        }
    }

    func remember() {
        guard let key = configuration?.memoryKey else { return }
        // Coming back from a timeline opened at an older message lands at the newest one.
        guard !atOlderMessage else {
            TimelineMemory.positions[key] = nil
            return
        }
        guard opened else { return }
        if case .anchored(let id, let offset, let next) = position(standIns: true) {
            if let eventID = savedEventID(id) {
                TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: eventID, offset: offset)
            } else if let fallback = next.first(where: { savedEventID($0.rowID) != nil }),
                let eventID = savedEventID(fallback.rowID)
            {
                TimelineMemory.positions[key] = TimelineMemory.Anchor(eventID: eventID, offset: fallback.offset)
            } else {
                TimelineMemory.positions[key] = nil
            }
        } else if startsAtTop, viewport.top >= 1, let row = visibleRows(excluding: []).first,
            let eventID = rows[row].persistentAnchorEventID, let rowFrame = frame(rows[row].id)
        {
            // A standalone root defaults to top when unremembered, so persist a scrolled-to-bottom offset.
            TimelineMemory.positions[key] = TimelineMemory.Anchor(
                eventID: eventID, offset: rowFrame.top - viewport.top)
        } else {
            TimelineMemory.positions[key] = nil
        }
    }

    /// The pane is moving on to another timeline, or has, so this table has nothing left to scroll to.
    private var leaving: Bool {
        guard let configuration else { return true }
        let current =
            configuration.context.isThread
            ? configuration.context.matrix?.threadSelection
            : configuration.context.matrix?.shownTimelineID
        return scrollView.window == nil || configuration.timelineID != nil && configuration.timelineID != current
    }

    /// Keeps what this table measured for the next table on the same timeline.
    func holdHeights() {
        // A session signed out has nothing to come back to.
        guard let configuration, let key = configuration.memoryKey, width > 0,
            key.sessionID == configuration.context.matrix?.notificationSessionID
        else { return }
        var heights: [String: (fingerprint: Int, height: CGFloat)] = [:]
        for (id, height) in known where knownWidth[id] == rowWidth {
            if let row = index[id] { heights[id] = (fingerprint(rows[row]), height) }
        }
        TimelineMemory.heights.removeAll { $0.key == key }
        TimelineMemory.heights.append((key, heights))
        // The open conversations, their threads and the recent timelines kept live.
        if TimelineMemory.heights.count > 20 { TimelineMemory.heights.removeFirst() }
    }

    /// Rows this timeline showed last, unchanged and at the same width, keep the heights they were measured at.
    private func restoreHeights() {
        guard let key = configuration?.memoryKey, let held = TimelineMemory.heights.first(where: { $0.key == key })
        else { return }
        for row in rows {
            if let kept = held.rows[row.id], kept.fingerprint == fingerprint(row) {
                known[row.id] = kept.height
                knownWidth[row.id] = rowWidth
            }
        }
    }

    /// What a row's height depends on: the row, and the row column width, settings and pane.
    private func fingerprint(_ row: TimelineEntry) -> Int {
        var hasher = Hasher()
        hasher.combine(row)
        hasher.combine(rowWidth)
        hasher.combine(settings)
        hasher.combine(configuration?.context.isThread)
        return hasher.finalize()
    }

    private var restoresReadingPosition: Bool {
        guard let configuration, !configuration.startsAtUnread, configuration.jumpID == nil,
            let key = configuration.memoryKey, let anchor = TimelineMemory.positions[key]
        else { return false }
        return configuration.focusedEventID == anchor.eventID
    }

    private var rememberedPosition: Policy.Position? {
        guard let key = configuration?.memoryKey, let anchor = TimelineMemory.positions[key],
            let id = id(showing: anchor.eventID)
        else { return nil }
        return .anchored(rowID: id, offset: anchor.offset)
    }

    // MARK: Hover

    /// Rows pass under a pointer that isn't pointing at any of them.
    private var movingRows: Bool { liveScrolling || isLiveResizing || gliding }

    private func clearHover(fading: Bool = false) {
        pointer = nil
        corridor.release()
        tooltip.hide()
        hover(nil, fading: fading)
        hideToolbar(fading: fading)
    }

    /// `fading`: the buttons fade where they are, as the rows are where they were. When the rows moved instead, buttons
    /// left behind would be over another message.
    private func pointerMoved(_ point: NSPoint?, fading: Bool = true) {
        if movingRows {
            clearHover()
            return
        }
        // Under a modal or drawer, or over the header's/composer's glass, the pointer does not hover rows.
        let point = covered ? nil : point.flatMap { visible.contains(table.convert($0, from: nil)) ? $0 : nil }
        guard let point, let context = configuration?.context else { return clearHover(fading: fading) }
        let moved = point != pointer
        pointer = point
        // Measures the tooltip, so not where rows move under the pointer inside SwiftUI's own layout.
        DispatchQueue.main.async { [weak self] in self?.placeTooltip() }
        let place = scrollView.convert(point, from: nil)
        let verdict = corridor.moved(
            to: place, at: CACurrentMediaTime(), row: hoveredID.flatMap { index[$0] }.map(frame(ofRow:)),
            buttons: toolbar.isHidden ? nil : toolbar.columns, reach: context.metrics(ToolbarCorridor.reach))
        toolbar.point(at: toolbar.isHidden ? nil : place, reaching: verdict == .keep)
        aimPhoto()
        var row = table.row(at: table.convert(point, from: nil))
        lookUnder(verdict == .keep && rows.indices.contains(row) ? rows[row].id : nil)
        guard verdict == .follow else {
            if moved || hoverWait == nil { waitForPointer() }
            return
        }
        if !toolbar.isHidden { stopWaiting() }
        // A toolbar hung on its row's edge covers the row above; the pointer on it still means its own row.
        if !toolbar.isHidden, toolbar.buttons.contains(place) { return }
        // Slack's dividers let the pointer through: over one, it hovers the message the divider introduces.
        while rows.indices.contains(row), rows[row].isDivider { row += 1 }
        if rows.indices.contains(row), case .message = rows[row].kind {
            hover(rows[row].id, fading: fading)
            if let photo = cell(ofRow: row)?.photo(at: point)?.message.id, photo != pointedPhoto {
                // On its way to the buttons the pointer may cross other pictures; one it stops on has them.
                if !toolbar.isHidden, corridor.approaches(toolbar.buttons) {
                    wait(ToolbarCorridor.patience) { [weak self] in self?.point(at: photo) }
                } else {
                    self.point(at: photo)
                }
            }
        } else {
            hover(nil, fading: fading)
        }
    }

    private func point(at photo: String) {
        pointedPhoto = photo
        placeToolbar()
        if toolbar.isHidden, hoverWait == nil { wait(ToolbarCorridor.settle) { [weak self] in self?.showToolbar() } }
    }

    /// Has the row under a kept pointer say what it holds there.
    private func lookUnder(_ id: String?) {
        guard id != underID else { return }
        let previous = underID.flatMap { index[$0] }
        underID = id
        if let previous { refresh(previous) }
        if let id, let row = index[id] { refresh(row) }
    }

    /// Gives a pointer that stops outside its row to the row under it, unless it stops for a button and that row has
    /// nothing there.
    private func waitForPointer() {
        wait(ToolbarCorridor.patience) { [weak self] in
            guard let self else { return }
            // A press or an open menu still belongs to the button it began on.
            if NSEvent.pressedMouseButtons != 0 || RunLoop.main.currentMode == .eventTracking {
                return waitForPointer()
            }
            if toolbar.aim.reaching, !pointerIsOverContent { return }
            corridor.release()
            pointerMoved(pointer)
        }
    }

    /// Whether the row under a kept pointer has text, a link or another part right there.
    private var pointerIsOverContent: Bool {
        guard let pointer, let id = underID, let row = index[id],
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
        else { return false }
        let place = scrollView.convert(pointer, from: nil)
        return occupied(NSRect(origin: place, size: CGSize(width: 1, height: 1)), in: cell)
    }

    /// The row's band fades in at once; its buttons wait for the pointer to stay on it.
    private func hover(_ id: String?, fading: Bool) {
        guard id != hoveredID else { return }
        let previous = hoveredID.flatMap { index[$0] }
        hoveredID = id
        toolbarEntry = nil
        reactionFrames = [:]
        hideToolbar(fading: fading)
        if let previous { refresh(previous) }
        guard let id, let row = index[id] else { return }
        refresh(row)
        wait(ToolbarCorridor.settle) { [weak self] in self?.showToolbar() }
    }

    private func stopWaiting() {
        hoverWait?.cancel()
        hoverWait = nil
    }

    private func wait(_ delay: TimeInterval, then act: @escaping @MainActor () -> Void) {
        stopWaiting()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.hoverWait = nil
                act()
            }
        }
        hoverWait = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Follows the pointer as rows move under it, and the hovered row as it changes.
    private func updateHover() {
        // Buttons on their way out stay where their row no longer is.
        toolbar.layer?.removeAnimation(forKey: Self.leaveKey)
        guard let window = scrollView.window, !movingRows else { return }
        let point = window.mouseLocationOutsideOfEventStream
        let inside = scrollView.bounds.contains(scrollView.convert(point, from: nil))
        // First where the buttons went with their row, then what the pointer means there.
        placeToolbar()
        pointerMoved(inside ? point : nil, fading: false)
    }

    private func frame(ofRow row: Int) -> NSRect { scrollView.convert(table.rect(ofRow: row), from: table) }

    private func hideToolbar(fading: Bool = false) {
        stopWaiting()
        if fading, !toolbar.isHidden {
            // Nearly gone by the time they can show in the next row.
            Self.fadeOut(toolbar, over: Motion.hoverOutDuration / 2)
        } else if !fading {
            toolbar.layer?.removeAnimation(forKey: Self.leaveKey)
        }
        toolbar.isHidden = true
        toolbar.point(at: nil, reaching: false)
        aimPhoto()
        lookUnder(nil)
    }

    /// Fades out a view about to hide. It is hidden to everything but the eye, so nothing waits for it.
    private static func fadeOut(_ view: NSView, over duration: TimeInterval) {
        guard duration > 0 else { return }
        let seen = CABasicAnimation(keyPath: "hidden")
        seen.fromValue = false
        seen.toValue = false
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = view.layer?.presentation()?.opacity ?? 1
        fade.toValue = 0
        let leave = CAAnimationGroup()
        leave.animations = [seen, fade]
        leave.duration = duration
        // As in `slide`, or it would be gone for a frame first.
        leave.fillMode = .backwards
        leave.timingFunction = Motion.curve
        view.layer?.add(leave, forKey: leaveKey)
    }

    /// The message of a row that the pointer means: a grid's picture under it, or the last one it came to there.
    private func pointed(in entry: TimelineMessageEntry) -> TimelineMessageEntry {
        entry.joined.first { $0.message.id == pointedPhoto } ?? entry
    }

    /// Outlines the picture of a grid that the buttons act on while the pointer is on them.
    private func aimPhoto() {
        let onButtons = !toolbar.isHidden && toolbar.aim.column != nil
        let entry: TimelineMessageEntry? =
            if onButtons, let id = hoveredID, let row = index[id], case .message(let entry) = rows[row].kind,
                !entry.joined.isEmpty
            {
                pointed(in: entry)
            } else { nil }
        configuration?.context.photoAim.aim(at: entry?.message.id)
    }

    private func showToolbar() {
        guard toolbar.isHidden else { return }
        toolbar.layer?.removeAnimation(forKey: Self.leaveKey)
        toolbar.isHidden = false
        if let row = hoveredID.flatMap({ index[$0] }) {
            table.view(atColumn: 0, row: row, makeIfNecessary: false)?.layoutSubtreeIfNeeded()
        }
        placeToolbar()
        let duration = Motion.overlayDuration
        guard !toolbar.isHidden, duration > 0 else { return }
        toolbar.alphaValue = 0
        NSAnimationContext.runAnimationGroup { animation in
            animation.duration = duration
            animation.timingFunction = Motion.curve
            toolbar.animator().alphaValue = 1
        }
    }

    /// Keeps the showing toolbar in the hovered row's band beside its first line, or hung on the row's top edge where
    /// that line has no room for it or is out of view.
    ///
    /// Goes by the row as last laid out, and never lays it out itself: this also runs inside SwiftUI's own layout, as
    /// when a zoom resizes the header and composer, and SwiftUI aborts the app over a layout within a layout. A row that
    /// changes places the buttons again once it is laid out.
    private func placeToolbar() {
        guard !toolbar.isHidden else { return }
        guard let id = hoveredID, let row = index[id], case .message(let entry) = rows[row].kind,
            !entry.message.isRedacted, let context = configuration?.context,
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell
        else { return hideToolbar() }
        let m = context.metrics
        let reach = m(ToolbarCorridor.reach)
        let target = pointed(in: entry)
        if let was = toolbarEntry?.message.id, was != target.message.id, target.message.id != pointedPhoto {
            // The picture they were for left the grid; the one the pointer goes to next has them.
            pointedPhoto = nil
            return hideToolbar()
        }
        var content = HoveredMessageToolbar(entry: target, context: context, reach: reach, aim: toolbar.aim)
        let width = CGFloat(content.toolbar?.columns ?? 0) * m(MessageToolbar.column)
        let compact = context.appearance?.density == .compact
        // The band the row draws, and the space in it above the first line.
        var band = frame(ofRow: row)
        let space = entry.space(m, compact: compact)
        band.origin.y += space.above
        band.size.height -= space.above + space.below
        let edge = band.midX + rowWidth / 2 - m.conversationInset(thread: context.isThread)
        // In the scroll view's flipped coordinates, from the viewport's top down, between the header and composer.
        let clip = scrollView.contentView.frame
        let visible = NSRect(
            x: clip.minX, y: clip.minY + insets.top, width: clip.width,
            height: clip.height - insets.top - insets.bottom)

        // Past the text's edge, so the last icon lines up with it; a compact row has its ticks there.
        let end = edge + (compact ? (context.isThread ? -m(2) : 0) : m(6))
        let line = NSRect(
            x: end - width - m.sp12, y: band.minY + space.top, width: width + m.sp12, height: m.naturalLine(.reading))
        let beside = MessageRow.toolbarBand(m, band: band, firstLine: line)
        var frame: NSRect
        if visible.minY <= beside.minY, beside.maxY <= visible.maxY, !occupied(line, in: cell) {
            content.band = MessageToolbar.Band(height: beside.height, line: line.midY - beside.minY)
            frame = NSRect(x: end - width, y: beside.minY, width: width, height: beside.height)
        } else {
            // Around the same columns as in the row, so no icon shifts from one row to the next.
            let padding = m(MessageToolbar.cardPadding)
            let size = NSSize(width: width + 2 * padding, height: m(MessageToolbar.cardHeight))
            let top = line.minY - size.height
            frame = NSRect(
                x: max(visible.minX + m.sp4, end + padding - size.width),
                y: min(max(top, visible.minY + m.sp4), visible.maxY - size.height), width: size.width,
                height: size.height)
            // Under the header the card comes down over the message, where a reaction may be waiting for a click.
            // The button that adds one stands in line with them.
            let reactions = cell.parts.filter { part in
                reactionFrames.values.contains { abs($0.midY - part.midY) < 1 }
            }.map { scrollView.convert($0, from: cell.content) }
            if reactions.contains(where: frame.intersects) {
                let clear = reactions.reduce(frame.minY) { max($0, $1.maxY + m.sp4) }
                frame.origin.y = min(clear, visible.maxY - size.height)
            }
        }
        if toolbarEntry != target || toolbar.rootView?.band != content.band {
            toolbarEntry = target
            toolbar.rootView = content
        }
        if toolbar.superview == nil {
            toolbar.clipsToBounds = false
            scrollView.addSubview(toolbar)
        }
        toolbar.reach = reach
        toolbar.columnWidth = m(MessageToolbar.column)
        toolbar.frame = frame.insetBy(dx: 0, dy: -reach)
        if let layer = toolbar.layer { Self.follow(cell.superview?.layer, with: layer) }
        // They may have come to a pointer that isn't moving.
        toolbar.point(at: pointer.map { scrollView.convert($0, from: nil) }, reaching: toolbar.aim.reaching)
        aimPhoto()
    }

    /// Whether the row holds anything in `area`, from what it has laid out: its parts' frames and its text's lines.
    private func occupied(_ area: NSRect, in cell: TimelineCell) -> Bool {
        let part = cell.content.convert(area, from: scrollView)
        func hasText(_ view: NSView) -> Bool {
            if let text = view as? MessageTextView { return text.hasText(in: text.convert(area, from: scrollView)) }
            return view.subviews.contains(where: hasText)
        }
        return cell.parts.contains { $0.intersects(part) } || hasText(cell.content)
    }

    /// Slack's tooltip over the reaction under the pointer, naming who reacted.
    private func placeTooltip() {
        guard !reactionFrames.isEmpty, let pointer, let window = scrollView.window, let id = hoveredID,
            let row = index[id], case .message(let entry) = rows[row].kind,
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell,
            case (let key, let frame)? = reactionFrames.lazy.map({ ($0, cell.content.convert($1, to: nil)) })
                .first(where: { $1.contains(pointer) }),
            let reaction = entry.message.reactions.first(where: { $0.key == key }),
            let context = configuration?.context, let appearance = context.appearance
        else { return tooltip.hide() }
        let members = context.matrix?.members ?? []
        let text = reaction.tooltip(me: context.matrix?.user?.id) { id in members.first { $0.id == id }?.name }
        let m = context.metrics
        tooltip.show(text, above: frame, in: window, metrics: m) {
            Tooltip(text: text) { Text(key).font(m.font(.largeTitle)) }
                .environment(\.metrics, m).environmentObject(appearance)
        }
    }
}

extension TimelineEntry {
    /// Real message event ID for read receipts and Activity seen tracking — excludes system notices so viewing only
    /// a tall notice never marks offscreen messages above it as read.
    fileprivate var messageEventID: String? {
        switch kind {
        case .message(let entry): (entry.joined.last ?? entry).message.eventID
        default: nil
        }
    }

    /// Stable event ID for scroll anchoring, remembered positions, and jumps (includes channel system notices).
    fileprivate var anchorEventID: String? {
        switch kind {
        case .message(let entry): entry.message.eventID
        case .system(let entry): entry.message.eventID
        default: nil
        }
    }

    /// `anchorEventID`, with those of the pictures that joined it.
    fileprivate var anchorEventIDs: [String] {
        if case .message(let entry) = kind { return entry.all.map(\.message.eventID) }
        return anchorEventID.map { [$0] } ?? []
    }

    fileprivate func shows(_ eventID: String) -> Bool {
        if anchorEventID == eventID { return true }
        guard case .message(let entry) = kind else { return false }
        return entry.joined.contains { $0.message.eventID == eventID }
    }

    /// Confirmed event ID safe to persist in `TimelineMemory` (excludes unsent local-echo transaction IDs).
    fileprivate var persistentAnchorEventID: String? {
        switch kind {
        case .message(let entry): entry.message.sendState == "sent" ? entry.message.eventID : nil
        case .system(let entry): entry.message.eventID
        default: nil
        }
    }

    /// What the row holds of what the reader has seen, at least one: a message or notice the server has, or nil.
    fileprivate func readings(me: String?) -> [ReadingPlace.Message?] {
        guard case .message(let entry) = kind else {
            return [persistentAnchorEventID.map { ReadingPlace.Message(id: $0, counts: false) }]
        }
        return entry.all.map { entry in
            let message = entry.message
            guard message.sendState == "sent" else { return nil }
            return ReadingPlace.Message(id: message.eventID, counts: message.senderID != me && !message.isRedacted)
        }
    }

    /// When a message or notice was sent; nil for other rows.
    fileprivate var sentAt: Date? {
        switch kind {
        case .message(let entry): entry.message.timestamp
        case .system(let entry): entry.message.timestamp
        default: nil
        }
    }

    /// Whether something besides what animates by itself, the reactions and the highlight, differs in a message's row.
    fileprivate func crosses(to next: TimelineEntry) -> Bool {
        guard case .message(let old) = kind, case .message(let new) = next.kind else { return false }
        guard old.joined.count == new.joined.count else { return true }
        return zip(old.all, new.all).contains { old, new in
            var old = old
            old.message.reactions = new.message.reactions
            // The row shows them only as `seenBy`.
            old.message.readBy = new.message.readBy
            old.highlighted = new.highlighted
            old.joined = new.joined
            return old != new
        }
    }

    /// Whether words in a message's row, its own or a quote, were deleted. They are gone at once, never drawn under the
    /// line that says so.
    fileprivate func loses(to next: TimelineEntry) -> Bool {
        guard case .message(let old) = kind, case .message(let new) = next.kind else { return false }
        return !old.message.isRedacted && new.message.isRedacted
            || old.message.replyPreview?.isRedacted != true && new.message.replyPreview?.isRedacted == true
    }

    fileprivate var hasReplies: Bool {
        if case .message(let entry) = kind { (entry.message.replyCount ?? 0) > 0 } else { false }
    }

    fileprivate var isGrid: Bool {
        if case .message(let entry) = kind { !entry.joined.isEmpty } else { false }
    }

    fileprivate var isDay: Bool {
        if case .day = kind { true } else { false }
    }

    /// The space at a conversation's ends has no place of its own.
    fileprivate var hasContent: Bool { kind != .spacer && kind != .end }

    fileprivate var isDivider: Bool {
        switch kind {
        case .day, .unread, .replies: true
        case .spacer, .loading, .welcome, .message, .system, .end: false
        }
    }
}

final class TimelineScrollView: NSScrollView {
    var willTile: (() -> Void)?
    var onTile: (() -> Void)?
    var onPointer: ((NSPoint?) -> Void)?
    var onLiveResize: ((Bool) -> Void)?
    /// Fired on direct wheel input, so a discrete scroll wheel takes over from a jump still easing in.
    var onUserScroll: (() -> Void)?
    private weak var observedWindow: NSWindow?
    /// True while a modal, drawer, or covering pane sits above this timeline.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            if isCovered { onPointer?(nil) }
            syncCoveredTextViews(in: self)
            window?.invalidateCursorRects(for: self)
        }
    }
    /// One area for the view's life: `.inVisibleRect` follows every resize, and replacing it would send the hovered
    /// message an exit and an enter at each step of a live resize or a pane drag, blinking its highlight.
    private lazy var tracking = NSTrackingArea(
        rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)

    private func syncCoveredTextViews(in view: NSView) {
        for subview in view.subviews {
            if let textView = subview as? MessageTextView {
                textView.syncCoveredCursor()
            } else {
                syncCoveredTextViews(in: subview)
            }
        }
    }

    override func tile() {
        willTile?()
        super.tile()
        onTile?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(tracking) { addTrackingArea(tracking) }
    }

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !isCovered else { return }
        onPointer?(event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isCovered else { return }
        onPointer?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // Rows and the toolbar pass their controls' exits up the responder chain; only this view's own means the
        // pointer left.
        if event.trackingArea?.owner === self { onPointer?(nil) }
    }

    // Takes the hover, and any tooltip over the window, along when the timeline goes.
    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if let observedWindow {
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.willStartLiveResizeNotification, object: observedWindow)
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didEndLiveResizeNotification, object: observedWindow)
            self.observedWindow = nil
        }
        if window == nil {
            onLiveResize?(false)
            onPointer?(nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        observedWindow = window
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillStartLiveResize),
            name: NSWindow.willStartLiveResizeNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidEndLiveResize),
            name: NSWindow.didEndLiveResizeNotification, object: window)
        if window.inLiveResize { onLiveResize?(true) }
    }

    @objc private func windowWillStartLiveResize() { onLiveResize?(true) }
    @objc private func windowDidEndLiveResize() { onLiveResize?(false) }
}

final class TimelineToolbarView: NSHostingView<HoveredMessageToolbar?> {
    let aim = ToolbarAim()
    /// How far the view goes past its buttons above and below, for a pointer that drifted out of the row on its way.
    var reach: CGFloat = 0
    var columnWidth: CGFloat = 0
    /// What shows, in the superview's coordinates.
    var buttons: NSRect { frame.insetBy(dx: 0, dy: reach) }

    /// The buttons' columns, without the card's sides.
    var columns: NSRect {
        let width = columnWidth > 0 ? (frame.width / columnWidth).rounded(.down) * columnWidth : 0
        return buttons.insetBy(dx: (frame.width - width) / 2, dy: 0)
    }

    /// The button `point` means: the one that lights up there and takes the click.
    private func column(at point: NSPoint, reaching: Bool) -> Int? {
        guard ToolbarCorridor.zone(columns, reach: reaching ? reach : 0).contains(point) else { return nil }
        return Int((point.x - columns.minX) / columnWidth)
    }

    func point(at place: NSPoint?, reaching: Bool) {
        aim.aim(at: place.flatMap { column(at: $0, reaching: reaching) }, reaching: reaching)
    }

    // Past the buttons the rows there keep every other click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        buttons.contains(point) || column(at: point, reaching: aim.reaching) != nil ? super.hitTest(point) : nil
    }

    // Clicks between its buttons stay with the toolbar; the window moves by its background.
    override var mouseDownCanMoveWindow: Bool { false }
}

final class TimelineTableView: NSTableView {
    // Rows are messages, not selectable records; text inside them stays selectable.
    override var acceptsFirstResponder: Bool { false }

    /// How far the screen still has to ease to where the view is. The table keeps only the rows in its visible part, and
    /// until the ease ends that is also what the screen passes on the way.
    var easing: CGFloat = 0
    /// How far above (negative) and below their places rows are still drawn after a change.
    var travel: ClosedRange<CGFloat> = 0...0
    /// Whether rows are drawn away from their places.
    var moves: Bool { easing != 0 || travel != 0...0 }
    override var visibleRect: NSRect {
        var visible = super.visibleRect
        let above = max(0, easing) + travel.upperBound
        visible.origin.y -= above
        visible.size.height += above - min(0, easing) - travel.lowerBound
        return visible
    }
}

extension NSView {
    /// The timeline row this is in.
    var timelineRow: TimelineRowView? { superview.flatMap { $0 as? TimelineRowView ?? $0.timelineRow } }
}

/// Holds what lies under the rows, in the table's coordinates: their clearings, then the shadows of their sheets, then
/// the sheets, so nothing of one row lies on another's sheet.
final class TimelineClearingsView: NSView {
    fileprivate let layers = [CALayer(), CALayer(), CALayer()]
    /// Places them, after the layout of the rows they are for and before the same frame shows both.
    var place: () -> Void = {}
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for under in layers { layer?.addSublayer(under) }
    }

    override func updateLayer() { place() }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// How a sheet is drawn.
struct SheetLook: Hashable {
    var fill, edge: NSColor
    /// Nil for one that lies flat.
    var shadow: Shadow?
    struct Shadow: Hashable {
        var color: NSColor
        var opacity: Float
        var radius, y: CGFloat
    }
}

/// A row, with the ground it keeps clear of the wallpaper and its sheet: under every row, since they reach past this
/// one's edges.
final class TimelineRowView: NSTableRowView {
    /// Moves as the row does, and so do the sheet's shadow and the sheet.
    let clearing = CALayer()
    private let lift = CALayer()
    private let paper = CALayer()
    var under: [CALayer] { [clearing, lift, paper] }
    /// The sheet itself; fades as `patches` do.
    let sheet = CALayer()
    /// Fades as the cell does. A transition on the layer that moves would draw what it fades from out of place.
    let patches = CALayer()
    private weak var clearings: TimelineClearingsView?
    private var cleared: [CGRect] = []
    private var patch: CGImage?
    /// Whether what the row shows, or where, may have changed since its ground was last cleared.
    var isGroundStale = true

    init(clearings: TimelineClearingsView) {
        self.clearings = clearings
        super.init(frame: .zero)
        clearing.addSublayer(patches)
        paper.addSublayer(sheet)
        sheet.isHidden = true
        lift.shadowOpacity = 0
    }

    required init?(coder: NSCoder) { nil }

    /// The row clears its ground anew with the next frame, once it is laid out.
    func groundChanged() {
        isGroundStale = true
        clearings?.needsDisplay = true
    }

    /// Draws the sheet the row's message lies on, or none.
    func lay(_ frame: CGRect?, look: SheetLook?, radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        sheet.isHidden = frame == nil
        lift.shadowOpacity = look?.shadow?.opacity ?? 0
        guard let frame, let look else { return }
        sheet.frame = frame
        sheet.cornerRadius = radius
        sheet.cornerCurve = .continuous
        sheet.backgroundColor = look.fill.cgColor
        sheet.borderColor = look.edge.cgColor
        sheet.borderWidth = 1
        guard let shadow = look.shadow else { return }
        lift.shadowPath = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        lift.shadowColor = shadow.color.cgColor
        lift.shadowRadius = shadow.radius
        lift.shadowOffset = CGSize(width: 0, height: shadow.y)
    }

    func clear(_ frames: [CGRect], with patch: CGImage?, scale: CGFloat) {
        guard frames != cleared || patch !== self.patch else { return }
        cleared = frames
        self.patch = patch
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var layers = patches.sublayers ?? []
        while layers.count > frames.count { layers.removeLast().removeFromSuperlayer() }
        while layers.count < frames.count {
            let layer = CALayer()
            layer.contentsCenter = CGRect(x: 0.5, y: 0.5, width: 0, height: 0)
            patches.addSublayer(layer)
            layers.append(layer)
        }
        for (layer, frame) in zip(layers, frames) {
            layer.contents = patch
            layer.contentsScale = scale
            layer.frame = frame
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // The holders are no view's layers, so what joins or leaves them would fade.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard superview != nil, let clearings else {
            for layer in under { layer.removeFromSuperlayer() }
            return
        }
        for (layer, holder) in zip(under, clearings.layers) { holder.addSublayer(layer) }
        follow()
    }

    override func setFrameSize(_ size: NSSize) {
        let changes = size != frame.size
        super.setFrameSize(size)
        // The sheet is as tall as the row.
        if changes, !sheet.isHidden { groundChanged() }
    }

    override func setFrameOrigin(_ origin: NSPoint) {
        super.setFrameOrigin(origin)
        follow()
    }

    private func follow() {
        guard clearing.position != frame.origin else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in under { layer.position = frame.origin }
        CATransaction.commit()
    }
}

/// A row's cell. It answers for the row's context menu and VoiceOver actions, as SwiftUI's own modifiers would, without
/// every row at rest carrying them.
final class TimelineCell: NSView {
    private let host = NSHostingController(rootView: TimelineRow?.none)
    /// The row's SwiftUI content, in whose coordinates it reports where its parts are.
    var content: NSView { host.view }
    /// What the cell shows, so showing the same row again is free.
    var row: TimelineRow? { host.rootView }
    var entry: TimelineEntry? { host.rootView?.entry }
    /// Where its parts besides its text are, in `content`'s coordinates, while the row reports them.
    private(set) var parts: [CGRect] = [] {
        didSet { timelineRow?.groundChanged() }
    }
    /// Where its texts' lines are, in `content`'s coordinates.
    var textFrames: [CGRect] {
        func frames(in view: NSView) -> [CGRect] {
            // A table's words scroll under its card, which is a part.
            if view is TableTextView { return [] }
            if let text = view as? MessageTextView { return [text.convert(text.usedFrame, to: host.view)] }
            return view.subviews.flatMap(frames)
        }
        return frames(in: host.view)
    }
    /// A message's menu at a point in the window, or without one its VoiceOver actions; nil for other rows.
    private var commands: ((NSPoint?) -> [MessageMenuCommand])?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        host.sizingOptions = []
        // A row never sits under the toolbar, and following the safe area would update every row on every scroll.
        host.safeAreaRegions = []
        host.view.frame = bounds
        host.view.autoresizingMask = [.width, .height]
        // Every text view in the app hears every frame change posted; rows move on every scroll step.
        postsFrameChangedNotifications = false
        host.view.postsFrameChangedNotifications = false
        addSubview(host.view)
    }

    required init?(coder: NSCoder) { nil }

    /// The picture of a grid at `point` in the window.
    func photo(at point: NSPoint) -> TimelineMessageEntry? {
        guard let row, case .message(let entry) = row.entry.kind, !entry.joined.isEmpty else { return nil }
        let place = content.convert(point, from: nil)
        return entry.all.first { row.context.photoFrames[$0.message.id]?.contains(place) == true }
    }

    func show(_ row: TimelineRow, commands: ((NSPoint?) -> [MessageMenuCommand])?) {
        var row = row
        // Told only when they move, so a cell going on to another message keeps the ones it has.
        row.onParts = { [weak self] in self?.parts = $0 }
        host.rootView = row
        self.commands = commands
    }

    /// Drops the hosted row so idle spare and recycled cells neither retain old contexts nor stay subscribed.
    func clear() {
        host.rootView = nil
        commands = nil
        parts = []
    }

    /// Fades what changes in the row over what it showed; the rest of it looks the same throughout.
    func fade() {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.markDuration
        fade.timingFunction = Motion.curve
        for layer in fading { layer.add(fade, forKey: kCATransition) }
    }

    func endFade() { for layer in fading { layer.removeAnimation(forKey: kCATransition) } }

    private var fading: [CALayer] { [layer, timelineRow?.patches, timelineRow?.sheet].compactMap(\.self) }

    /// The row's height at `width`, from the same views it is drawn with.
    func height(width: CGFloat) -> CGFloat { host.sizeThatFits(in: CGSize(width: width, height: 0)).height }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let commands else { return super.menu(for: event) }
        let items = NativeMessageMenu.commands(
            commands(event.locationInWindow), selection: NativeMessageMenu.selectedText(in: self))
        let menu = NativeMessageMenu.make(commands: items)
        // As SwiftUI's context menu drew them: a destructive item is not red here.
        for item in menu.items { item.attributedTitle = nil }
        return menu
    }

    override func isAccessibilityElement() -> Bool { commands != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { commands != nil ? .group : super.accessibilityRole() }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let commands else { return super.accessibilityCustomActions() }
        return commands(nil).filter { $0.isEnabled && !$0.isSeparator }.map { command in
            NSAccessibilityCustomAction(name: command.title) {
                command.perform()
                return true
            }
        }
    }
}

/// A timeline row's SwiftUI content, measured and shown in the same cell. Equal rows draw the same.
struct TimelineRow: View, Equatable {
    /// The cell's coordinates, as SwiftUI names them.
    static let space = "TimelineRow"
    let entry: TimelineEntry
    let hovered: Bool
    /// It says where its parts are, so the hovered row's buttons keep clear of them; rows at rest do no work for that.
    let reportsParts: Bool
    /// The reader sees the row change into this, so what is new in it eases in. Not part of what it shows.
    let watched: Bool
    /// A day divider whose pill floats over the rows, so it draws only its rules.
    let dayFloats: Bool
    /// Copy both values so changing zoom or moving the window to another display redraws the row.
    let metrics: Metrics
    let displayScale: CGFloat
    let context: TimelineRowContext
    /// Where its parts are, for the cell that shows it.
    var onParts: ([CGRect]) -> Void = { _ in }

    init(
        entry: TimelineEntry, hovered: Bool, reportsParts: Bool = false, watched: Bool = false, dayFloats: Bool = false,
        context: TimelineRowContext
    ) {
        self.entry = entry
        self.hovered = hovered
        self.reportsParts = reportsParts
        self.watched = watched
        self.dayFloats = dayFloats
        metrics = context.metrics
        displayScale = context.displayScale
        self.context = context
    }

    static func == (a: Self, b: Self) -> Bool {
        a.entry == b.entry && a.hovered == b.hovered && a.reportsParts == b.reportsParts && a.dayFloats == b.dayFloats
            && a.metrics == b.metrics && a.displayScale == b.displayScale && a.context === b.context
    }

    var body: some View {
        if let appearance = context.appearance {
            content.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                // The content's own height, inside the cell's frame: the frame never gets shorter than the cell, so
                // read there a row whose content shrank (names landing, a preview going) would keep a gap under it.
                .background {
                    GeometryReader { geometry in
                        // From the first layout too: a row measured off screen can change before it is shown.
                        Color.clear.onChange(of: geometry.size.height, initial: true) { _, height in
                            context.onHeight(entry.id, height)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                // A cell measured before it enters the window would round text to a different pixel grid.
                .environment(\.displayScale, displayScale)
                .environment(\.metrics, metrics).environmentObject(appearance)
                .environment(\.openURL, context.openURL)
                .environment(
                    \.mentions, MentionContext(me: context.matrix?.user?.id, members: context.matrix?.members ?? [])
                )
                .environment(\.reportsRowParts, reportsParts)
                .onPreferenceChange(RowPartFrames.self) { [onParts] frames in
                    MainActor.assumeIsolated { onParts(frames) }
                }
                .coordinateSpace(.named(Self.space))
        }
    }

    @ViewBuilder private var content: some View {
        switch entry.kind {
        case .spacer, .end: Color.clear
        case .loading(let loading, let immediate):
            TimelineLoadingRow(
                loading: loading, offline: context.matrix?.connectionState == .offline, immediate: immediate)
        case .welcome(let welcome):
            TimelineWelcomeRow(welcome: welcome).conversationRow(metrics, isThread: context.isThread)
        case .day(let label, let new):
            TimelineDayDivider(label: label, isThread: context.isThread, new: new, part: dayFloats ? .place : nil)
                .conversationRow(metrics, isThread: context.isThread)
        case .unread:
            TimelineUnreadLine().frame(height: metrics(18))
                .padding(.horizontal, TimelineUnreadLine.inset(metrics, isThread: context.isThread))
                .padding(.top, metrics.sp8).conversationRow(metrics, isThread: context.isThread)
                .accessibilityElement(children: .ignore).accessibilityLabel(TimelineUnreadLine.label)
        case .replies(let count): TimelineRepliesDivider(count: count)
        case .system(let row):
            SystemNoticeRow(
                message: row.message, timeLabel: row.time, isThread: context.isThread,
                onOpenProfile: context.onOpenProfile
            ).conversationRow(metrics, isThread: context.isThread)
        case .message(let row):
            if let matrix = context.matrix {
                let message = row.message
                let own = message.senderID == matrix.user?.id
                let waiting = row.all.first { $0.sendWaitStatus != nil }
                MessageRow(
                    message: message, grouped: row.grouped, followsAttachment: row.followsAttachment,
                    sheet: row.sheet, apart: row.apart, isThread: context.isThread,
                    own: own, highlighted: row.marksRow,
                    isSaved: row.all.contains(where: \.saved),
                    isPinned: row.all.contains(where: \.pinned), hasUnreadReplies: row.unreadReplies,
                    sendFailure: row.sendFailure,
                    sendWaitStatus: waiting?.sendWaitStatus,
                    waitingSince: waiting?.message.timestamp,
                    sendBusy: row.sendBusy, hovered: hovered, watched: watched,
                    timeLabel: row.time,
                    seen: row.seenBy.map { readers in
                        (
                            !readers.isEmpty,
                            readers.isEmpty
                                ? nil
                                : SeenPolicy.tooltip(readers) { id in matrix.members.first { $0.id == id }?.name }
                        )
                    },
                    avatar: AvatarView(
                        name: message.senderName, size: metrics.avatar, matrix: matrix, source: message.avatarURL),
                    replierAvatar: message.lastReply.map {
                        AvatarView(
                            name: $0.senderName, size: metrics.avatarSmall, matrix: matrix, source: $0.avatarURL)
                    },
                    replyPreview: message.replyPreview.map { preview in
                        let needsOrigin = preview.state == .unavailable || preview.state == .failed
                        return ReplyPreviewView(
                            matrix: matrix, message: message, preview: preview,
                            origin: needsOrigin ? context.actionTarget(for: message) : nil,
                            onOpen: context.onShowReply.map { show in { show($0, message.eventID) } },
                            onOpenThread: context.onThread)
                    },
                    attachment: message.attachment.map {
                        AttachmentView(
                            matrix: matrix, message: message, attachment: $0, collapsed: row.mediaCollapsed,
                            pendingSend: own && message.sendState != "sent",
                            actions: context.rowAttachmentActions(for: message))
                    },
                    linkCard: message.linkCard.map {
                        LinkCardView(matrix: matrix, card: context.isEncrypted ? $0.withoutImage : $0)
                    },
                    photos: row.joined.isEmpty
                        ? nil
                        : PhotoGrid(photos: row.all, matrix: matrix, context: context),
                    actions: context.rowActions(for: row),
                    reactionFrame: { context.onReactionFrame(entry.id, $0, $1) })
            }
        }
    }
}

extension View {
    /// Keeps a row to the conversation's column, centered in a wider pane.
    func conversationRow(_ m: Metrics, isThread: Bool) -> some View {
        frame(maxWidth: m(ConversationGrid.rowWidth)).frame(maxWidth: .infinity)
    }

    /// Keeps this view between the edges of `ConversationGrid`'s column, as the composer does under the messages.
    func conversationColumn(_ m: Metrics, isThread: Bool) -> some View {
        padding(.horizontal, m.conversationInset(thread: isThread)).conversationRow(m, isThread: isThread)
    }
}

private struct TimelineLoadingRow: View {
    @Environment(\.metrics) private var m
    let loading: Bool
    let offline: Bool
    var immediate = false
    var body: some View {
        DelayedProgress(active: loading, offline: offline, interval: .historyLoading, immediate: immediate)
            .frame(maxWidth: .infinity).frame(height: m.sp40)
    }
}

private struct TimelineWelcomeRow: View {
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    let welcome: TimelineWelcome
    var body: some View {
        let colors = appearance.colors
        VStack(alignment: .leading, spacing: m.sp8) {
            Text(welcome.name)
                .font(m.font(.largeTitle, .bold)).foregroundStyle(colors.textPrimary).rowPart()
            Text(
                !welcome.topic.isEmpty
                    ? welcome.topic
                    : welcome.isDirect
                        ? "This is the beginning of your conversation with \(welcome.name)."
                        : "This is the beginning of the \(welcome.name) channel."
            ).font(m.font(.reading)).foregroundStyle(colors.textSecondary).lineSpacing(m.lineSpacing(.reading))
                .rowPart()
            if welcome.isEncrypted {
                Label("End-to-end encrypted", systemImage: "lock.shield")
                    .font(m.font(.caption)).foregroundStyle(colors.textSecondary).rowPart()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, m.sp20).padding(.top, m.sp40)
            .padding(.bottom, m.sp12)
    }
}

struct TimelineDayDivider: View {
    enum Part { case place, pill }
    /// The space over the pill in its row.
    static let gap: CGFloat = 12
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    let label: String
    let isThread: Bool
    /// Whether the unread messages begin with the day, so their line runs through its row.
    var new = false
    /// The capsule that floats, or the empty place it left; nil draws the word in its row.
    var part: Part? = nil
    var body: some View {
        HStack(spacing: 0) {
            if new { TimelineUnreadLine(named: false).frame(maxWidth: .infinity) }
            word
            if new { TimelineUnreadLine().frame(maxWidth: .infinity) }
        }
        .frame(maxWidth: .infinity)
        .frame(height: m(18))
        .padding(
            .horizontal,
            new ? TimelineUnreadLine.inset(m, isThread: isThread) : m.conversationInset(thread: isThread)
        )
        .padding(.top, m(Self.gap))
        // The divider says its day wherever its pill is drawn.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(new ? "\(label). \(TimelineUnreadLine.label)" : label)
        .accessibilityAddTraits([.isHeader, .isStaticText])
    }
    private var word: some View {
        let colors = appearance.colors
        return Text(label).font(m.font(.subheadline, .medium))
            .foregroundStyle(part == .pill ? colors.textSecondary : colors.textTertiary).padding(.horizontal, m(10))
            .frame(height: m(18))
            // Over messages it is a capsule lifted off them; in its own row it is a word on the page.
            .background { if part == .pill { Capsule().fill(colors.surfaceCard) } }
            .elevation(part == .pill ? .floating : nil, cornerRadius: m(9))
            .rowPart()
            .opacity(part == .place ? 0 : 1)
    }
}

/// A day divider's pill where it would be in the divider's row, for the row's frame floating over the others.
struct TimelineFloatingDay: View, Equatable {
    let label: String
    let isThread: Bool
    let metrics: Metrics
    let displayScale: CGFloat
    let appearance: AppearanceStore

    static func == (a: Self, b: Self) -> Bool {
        a.label == b.label && a.isThread == b.isThread && a.metrics == b.metrics && a.displayScale == b.displayScale
            && a.appearance === b.appearance
    }

    var body: some View {
        TimelineDayDivider(label: label, isThread: isThread, part: .pill)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.metrics, metrics).environment(\.displayScale, displayScale).environmentObject(appearance)
            // The divider in the list says it.
            .accessibilityHidden(true)
    }
}

/// The conversation's end under the header, where it fades into the ground rather than being cut.
final class TimelineTopFadeView: NSView {
    var ground: NSColor? {
        didSet {
            guard ground != oldValue, let ground else { return }
            (layer as? CAGradientLayer)?.colors = [ground.cgColor, ground.withAlphaComponent(0).cgColor]
        }
    }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer { CAGradientLayer() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class TimelineFloatingDayView: NSHostingView<TimelineFloatingDay?> {
    required init(rootView: TimelineFloatingDay?) {
        super.init(rootView: rootView)
        sizingOptions = []
        // It moves with every scroll step; as in `TimelineCell`.
        safeAreaRegions = []
        postsFrameChangedNotifications = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    // The rows under it keep their clicks and hover.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Under a thread's root, Slack's count of its replies with a rule running on to the pane's edge.
private struct TimelineRepliesDivider: View {
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    let count: Int
    var body: some View {
        let colors = appearance.colors
        HStack(spacing: m.sp8) {
            Text("\(count) \(count == 1 ? "reply" : "replies")").font(m.font(.subheadline, .semibold))
                .foregroundStyle(colors.textSecondary).rowPart()
            Rectangle().fill(colors.border).frame(height: 1)
        }
        .frame(height: m.sp16).padding(.horizontal, m.conversationInset(thread: true)).padding(.top, m.sp12)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The line over the first unread message, in the accent, with "New" at its right end when it is `named`.
private struct TimelineUnreadLine: View {
    static let label = "New messages begin here"
    var named = true
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    /// From the row's edge to the line's: as wide as the sheets under it.
    static func inset(_ m: Metrics, isThread: Bool) -> CGFloat { isThread ? m.conversationInset(thread: true) : m.sp8 }
    var body: some View {
        let colors = appearance.colors
        HStack(spacing: m.sp4) {
            Rectangle().fill(colors.accentLine).frame(height: 1)
            if named { Text("New").font(m.font(.subheadline, .semibold)).foregroundStyle(colors.accent) }
        }.rowPart()
    }
}
