import AppKit
import SwiftUI
import Testing

@testable import Slatrix

/// A message row measured without a window, as the timeline measures it before showing it.
@MainActor
struct MessageRowTests {
    private let m = Metrics(zoom: 1)

    private func message(_ reactions: [String]) -> ChatMessage {
        var message = ChatMessage(
            id: "$row", roomID: "!room:example.org", senderID: "@anna:example.org", senderName: "Anna",
            body: "Staging is green again", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        message.reactions = reactions.map { MessageReaction(key: $0, count: 2, mine: false) }
        return message
    }

    private func height(_ message: ChatMessage, width: CGFloat) -> CGFloat {
        NSHostingView(
            rootView: MessageRow(message: message).frame(width: width).environmentObject(AppearanceStore())
                .environment(\.metrics, m)
        ).fittingSize.height
    }

    /// The row as the timeline builds it, from the message alone.
    private func row(_ message: ChatMessage, hovered: Bool = false, context: TimelineRowContext) -> TimelineRow {
        context.matrix = context.matrix ?? MatrixService.scratch()
        context.appearance = context.appearance ?? AppearanceStore()
        let entry = TimelineEntry(
            id: message.id,
            kind: .message(
                TimelineMessageEntry(
                    message: message, grouped: false, time: "10:00 AM", saved: false, pinned: false,
                    highlighted: false, sendBusy: false)))
        return TimelineRow(entry: entry, hovered: hovered, context: context)
    }

    // capability: message.link-cards
    @Test(
        "In an encrypted conversation a card shows without its picture, whoever put one in", arguments: [false, true])
    func cardPictureStaysOut(encrypted: Bool) throws {
        let link = try #require(URL(string: "https://example.org/a"))
        func height(image: String?) -> CGFloat {
            let context = TimelineRowContext()
            context.isEncrypted = encrypted
            var message = message([])
            message.linkCard = LinkCard(link: link, title: "A page", detail: nil, image: image)
            return NSHostingView(rootView: row(message, context: context).frame(width: 600)).fittingSize.height
        }
        // A picture is taller than a title.
        #expect((height(image: "mxc://example.org/pic") > height(image: nil)) == !encrypted)
    }

    // capability: message.reactions.show
    @Test("Reactions that don't fit the column wrap onto more lines, and the row grows to hold them")
    func reactionsWrap() {
        let many = ["🔥", "🚀", "👏", "😍", "💯", "🙌", "👀", "✨", "🎯", "📈", "🤯", "❤️", "🥳", "☕️"]
        let one = height(message(["🔥"]), width: 360)
        #expect(height(message(many), width: 360) >= one + 2 * m.sp24)
    }

    // capability: message.reactions.show
    @Test("Reactions stand after the last word, where they add no height")
    func reactionsAfterLastWord() {
        let short = message([])
        #expect(height(message(["🔥", "🚀"]), width: 600) == height(short, width: 600))
        var item = message([])
        item.formattedBody = "<p>Staging:</p><ul><li>green</li><li>fast</li></ul>"
        var reacted = item
        reacted.reactions = message(["🔥"]).reactions
        #expect(height(reacted, width: 600) == height(item, width: 600))
    }

    // capability: message.reactions.show
    @Test(
        "Reactions take a line of their own under a card, code, a quote, a heading or big emoji",
        arguments: [
            "<p>See</p><pre><code>make test</code></pre>", "<p>He said</p><blockquote>it is out</blockquote>",
            "<p>Out</p><h3>Next</h3>", "🎉",
        ])
    func reactionsUnderBlock(html: String) {
        var message = message([])
        message.body = html
        message.formattedBody = html
        let plain = height(message, width: 600)
        message.reactions = self.message(["🔥"]).reactions
        #expect(height(message, width: 600) > plain + 20)
    }

    // capability: message.reactions.show
    @Test("At any width reactions lie beside the message's words, not on them, inside the column")
    func reactionsClearOfText() async throws {
        var message = message(["🔥", "🚀"])
        message.body = "Staging is green again after the second restart, so the release can go out before lunch"
        let context = TimelineRowContext()
        var frames: [String: CGRect] = [:]
        context.onReactionFrame = { _, key, frame in frames[key] = frame }
        let window = offscreenWindow(NSSize(width: 900, height: 400))
        defer { window.close() }
        var places = Set<Bool>()
        for width in stride(from: CGFloat(300), through: 900, by: 30) {
            frames = [:]
            let cell = TimelineCell(identifier: .init("cell"))
            cell.show(row(message, hovered: true, context: context), commands: nil)
            window.contentView = cell
            cell.frame = NSRect(x: 0, y: 0, width: width, height: ceil(cell.height(width: width)))
            #expect(
                await eventually {
                    cell.layoutSubtreeIfNeeded()
                    return frames.count == 2
                })
            func texts(in view: NSView) -> [MessageTextView] {
                (view as? MessageTextView).map { [$0] } ?? view.subviews.flatMap(texts)
            }
            let text = try #require(texts(in: cell).first)
            for (key, frame) in frames {
                // A line's height has a point of air over and under its letters.
                let chip = text.convert(frame.insetBy(dx: 0, dy: 1), from: cell.content)
                #expect(!text.hasText(in: chip), "\(key) on the words at \(width)")
                #expect(frame.maxX <= width - m.conversationInset(thread: false) + 0.5)
                places.insert(text.convert(text.bounds, to: cell.content).maxY > frame.midY)
            }
        }
        // Both places came up.
        #expect(places == [true, false])
    }

    // capability: message.reactions.show
    @Test("A pill is its emoji and count however few reacted: knowing the two people changes nothing")
    func pillShowsCount() {
        let emoji = ["🔥", "🚀", "👏", "😍", "💯", "🙌", "👀", "✨", "🎯", "📈", "🤯"]
        func width(_ senders: [String], count: Int = 2) -> CGFloat {
            var message = message([])
            message.reactions = emoji.map { MessageReaction(key: $0, count: count, mine: false, senders: senders) }
            return NSHostingView(rootView: row(message, context: TimelineRowContext())).fittingSize.width
        }
        #expect(width(["@a:example.org", "@b:example.org"]) == width([]))
        #expect(width([], count: 22) > width([]), "The count shows")
    }

    @Test("A reaction with a very long key stays inside a narrow thread's column")
    func longReactionKey() async throws {
        let key = String(repeating: "W", count: 80)
        var message = message([])
        message.reactions = [MessageReaction(key: key, count: 2, mine: false)]
        let context = TimelineRowContext()
        context.isThread = true
        var frames: [String: CGRect] = [:]
        context.onReactionFrame = { _, key, frame in frames[key] = frame }
        let width: CGFloat = 280
        let window = offscreenWindow(NSSize(width: width, height: 400))
        defer { window.close() }
        let cell = TimelineCell(identifier: .init("cell"))
        cell.show(row(message, hovered: true, context: context), commands: nil)
        cell.frame = NSRect(x: 0, y: 0, width: width, height: ceil(cell.height(width: width)))
        window.contentView = cell
        #expect(
            await eventually {
                cell.layoutSubtreeIfNeeded()
                return frames[key] != nil
            })
        #expect(try #require(frames[key]).maxX <= width - m.conversationInset(thread: true))
    }

    @Test("A quote takes the same height while its original loads as once it has, at a fractional zoom too")
    func quoteKeepsHeight() async throws {
        let zoom = Metrics(zoom: 1.25)
        func cell(_ state: ChatReplyPreview.State) -> TimelineCell {
            var message = message([])
            message.replyToID = "$quoted"
            message.replyPreview = ChatReplyPreview(
                state: state, eventID: "$quoted", senderID: "@bo:example.org", senderName: "Bo",
                body: "The deploy is out")
            let context = TimelineRowContext()
            context.metrics = zoom
            let cell = TimelineCell(identifier: .init("cell"))
            cell.show(row(message, context: context), commands: nil)
            return cell
        }
        let window = offscreenWindow(NSSize(width: 600, height: 400))
        defer { window.close() }
        let pending = cell(.pending)
        pending.frame = NSRect(x: 0, y: 0, width: 600, height: ceil(pending.height(width: 600)))
        window.contentView = pending
        pending.layoutSubtreeIfNeeded()
        func pixels() -> NSBitmapImageRep? {
            guard let image = pending.bitmapImageRepForCachingDisplay(in: pending.bounds) else { return nil }
            pending.cacheDisplay(in: pending.bounds, to: image)
            return image
        }
        let before = try #require(pixels())
        // The bars, once the loading delay has passed: how wide a span of the row they changed.
        func bars() -> CGFloat {
            guard let after = pixels(), let old = before.bitmapData, let new = after.bitmapData else { return 0 }
            let row = after.bytesPerRow
            var (first, last) = (row, -1)
            for y in 0..<after.pixelsHigh where memcmp(old + y * row, new + y * row, row) != 0 {
                first = min(first, (0..<row).first { old[y * row + $0] != new[y * row + $0] }!)
                last = max(last, (0..<row).last { old[y * row + $0] != new[y * row + $0] }!)
            }
            let pixel = after.bitsPerPixel / 8
            return CGFloat(last / pixel - first / pixel + 1) * pending.bounds.width / CGFloat(after.pixelsWide)
        }
        #expect(await eventually { bars() >= zoom(240) }, "The bars take the column's width, as the quote's lines will")
        #expect(pending.height(width: 600) == cell(.ready).height(width: 600))
    }

    @Test("A skeleton's bars never run past the width they are offered")
    func skeletonFits() async {
        let window = offscreenWindow(NSSize(width: 400, height: 200))
        defer { window.close() }
        let host = NSHostingController(
            rootView: SkeletonLines().environment(\.metrics, m).environmentObject(AppearanceStore()))
        window.contentView = host.view
        let offered = CGSize(width: 150, height: 0)
        // It draws once the loading delay has passed.
        #expect(await eventually { host.sizeThatFits(in: offered).height > 0 })
        #expect(host.sizeThatFits(in: offered).width <= offered.width)
    }

    @Test("Wait-status transitions (sending, reconnecting, blocked, pending edit) never change a row's height")
    func waitStatusesKeepRowHeightStable() {
        let sentHeight = height(message([]), width: 400)
        var sending = message([])
        sending.sendState = "sending"
        for status: SendWaitStatus in [.sending, .waitingToReconnect, .blockedByEarlierFailure] {
            let rowHeight = NSHostingView(
                rootView: MessageRow(message: sending, own: true, sendWaitStatus: status).frame(width: 400)
                    .environmentObject(AppearanceStore()).environment(\.metrics, m)
            ).fittingSize.height
            #expect(rowHeight == sentHeight, "Row height shifted for \(status)")
        }

        let groupedSent = NSHostingView(
            rootView: MessageRow(message: message([]), grouped: true, own: true).frame(width: 400)
                .environmentObject(AppearanceStore()).environment(\.metrics, m)
        ).fittingSize.height
        let groupedBlocked = NSHostingView(
            rootView: MessageRow(message: sending, grouped: true, own: true, sendWaitStatus: .blockedByEarlierFailure)
                .frame(width: 400).environmentObject(AppearanceStore()).environment(\.metrics, m)
        ).fittingSize.height
        #expect(groupedBlocked == groupedSent)

        var editing = message([])
        editing.pendingChange = .editing
        let editingHeight = NSHostingView(
            rootView: MessageRow(message: editing, own: true, sendWaitStatus: .savingEdit).frame(width: 400)
                .environmentObject(AppearanceStore()).environment(\.metrics, m)
        ).fittingSize.height
        #expect(editingHeight == sentHeight)

        // Compact density also keeps row height invariant across wait statuses, even near a wrap boundary.
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let compactAppearance = AppearanceStore()
        compactAppearance.density = .compact
        let compactSent = ChatMessage(
            id: "$compact-wait", roomID: "!room:example.org", senderID: "@me:example.org", senderName: "Anna",
            body: "Checking whether a compact sending indicator ever narrows this text enough to wrap a word",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let compactSentHeight = NSHostingView(
            rootView: MessageRow(message: compactSent, own: true, timeLabel: "10:00").frame(width: 340)
                .environmentObject(compactAppearance).environment(\.metrics, m)
        ).fittingSize.height
        var compactPending = compactSent
        compactPending.sendState = "sending"
        for status: SendWaitStatus in [.sending, .waitingToReconnect, .blockedByEarlierFailure, .savingEdit] {
            let h = NSHostingView(
                rootView: MessageRow(
                    message: compactPending, own: true, sendWaitStatus: status, timeLabel: "10:00"
                ).frame(width: 340).environmentObject(compactAppearance).environment(\.metrics, m)
            ).fittingSize.height
            #expect(
                abs(h - compactSentHeight) < 0.5,
                "Compact height shifted for \(status): \(h) vs \(compactSentHeight)")
        }
    }

    @Test("Compact density takes less vertical space than comfortable for both grouped bursts and distinct senders")
    func compactIsShorterThanComfortable() {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let burst = (0..<5).map { i in
            ChatMessage(
                id: "$b\(i)", roomID: "!room:example.org", senderID: "@anna:example.org", senderName: "Anna",
                body: "Follow-up message number \(i + 1)", timestamp: base.addingTimeInterval(Double(i) * 30))
        }
        let mixed = ["Anna", "Bo", "Cara", "Dan", "Eve"].enumerated().map { i, name in
            ChatMessage(
                id: "$m\(i)", roomID: "!room:example.org", senderID: "@\(name.lowercased()):example.org",
                senderName: name, body: "Short reply from \(name)",
                timestamp: base.addingTimeInterval(Double(i) * 30))
        }
        func totalHeight(_ messages: [ChatMessage], density: MessageDensity, groupedInCompact: Bool) -> CGFloat {
            let appearance = AppearanceStore()
            appearance.density = density
            let rows = TimelineLayout.rows(
                messages, unreadBoundaryEventID: nil, groups: density == .comfortable || groupedInCompact,
                now: base, calendar: .current, locale: .current)
            return rows.reduce(0) { sum, row in
                guard case .message(let msg, let grouped, let time) = row.kind else { return sum }
                let h = NSHostingView(
                    rootView: MessageRow(message: msg, grouped: grouped, timeLabel: time)
                        .frame(width: 600).environmentObject(appearance).environment(\.metrics, m)
                ).fittingSize.height
                return sum + h
            }
        }
        let burstComfortable = totalHeight(burst, density: .comfortable, groupedInCompact: false)
        let burstCompact = totalHeight(burst, density: .compact, groupedInCompact: false)
        #expect(
            burstCompact < burstComfortable,
            "Compact burst (\(burstCompact)) must be shorter than comfortable (\(burstComfortable))")

        let mixedComfortable = totalHeight(mixed, density: .comfortable, groupedInCompact: false)
        let mixedCompact = totalHeight(mixed, density: .compact, groupedInCompact: false)
        #expect(
            mixedCompact < mixedComfortable,
            "Compact mixed (\(mixedCompact)) must be shorter than comfortable (\(mixedComfortable))")
    }

    @Test("Compact mode gives attachments full row width regardless of sender name length")
    func compactAttachmentsKeepFullWidth() {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let appearance = AppearanceStore()
        appearance.density = .compact
        let matrix = MatrixService.scratch()
        func rowHeight(senderName: String) -> CGFloat {
            let attachment = MessageAttachment(
                name: "chart.png", url: "mxc://example.org/chart", mimeType: "image/png", width: 800, height: 600)
            let message = ChatMessage(
                id: "$att-\(senderName)", roomID: "!room:example.org", senderID: "@a:example.org",
                senderName: senderName, body: "chart.png", timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                kind: "m.image", attachment: attachment)
            let view = AttachmentView(matrix: matrix, message: message, attachment: attachment)
            return NSHostingView(
                rootView: MessageRow(message: message, grouped: false, timeLabel: "10:00", attachment: view)
                    .frame(width: 420).environmentObject(appearance).environment(\.metrics, m)
            ).fittingSize.height
        }
        let shortName = rowHeight(senderName: "Bo")
        let longName = rowHeight(senderName: "Alexandria Bartholomew-Wellington")
        #expect(
            abs(shortName - longName) < 1,
            "Long sender name squeezed compact attachment: short=\(shortName) long=\(longName)")
    }

    @Test("Compact mode aligns body text and extras on one rail to the right of the timestamp gutter")
    func compactAlignsBodyAndExtrasOnOneRail() throws {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let appearance = AppearanceStore()
        appearance.density = .compact
        let matrix = MatrixService.scratch()
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func measure(senderName: String) throws -> (bodyX: CGFloat, bodyWidth: CGFloat, extraX: CGFloat) {
            var msg = ChatMessage(
                id: "$rail-\(senderName)", roomID: "!room:example.org", senderID: "@a:example.org",
                senderName: senderName,
                body: "A compact message long enough to wrap cleanly onto a second line inside the content rail",
                timestamp: Date(timeIntervalSince1970: 1_800_000_000))
            msg.reactions = [MessageReaction(key: "🔥", count: 2, mine: false)]
            msg.replyCount = 2
            let attachment = MessageAttachment(
                name: "notes.txt", url: "mxc://example.org/notes", mimeType: "text/plain", size: 2_048)
            msg.kind = "m.file"
            msg.mediaCaption = msg.body
            msg.attachment = attachment
            let hosting = NSHostingView(
                rootView: MessageRow(
                    message: msg, grouped: false, timeLabel: "10:00",
                    attachment: AttachmentView(matrix: matrix, message: msg, attachment: attachment)
                ).frame(width: 440).environmentObject(appearance).environment(\.metrics, m))
            let rowHeight = ceil(hosting.fittingSize.height)
            hosting.frame = NSRect(x: 0, y: 0, width: 440, height: rowHeight)
            let window = offscreenWindow(NSSize(width: 440, height: rowHeight))
            defer {
                window.contentView = nil
                window.close()
            }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            let text = try #require(views(in: hosting).compactMap { $0 as? MessageTextView }.first)
            let textFrame = text.convert(text.bounds, to: nil)
            // The FileCard's button sits directly inside messageExtras below the body.
            let extra = try #require(
                views(in: hosting).first {
                    let frame = $0.convert($0.bounds, to: nil)
                    return frame.maxY < textFrame.minY && frame.width >= FileCard.minWidth - 1 && frame.width < 360
                })
            let extraFrame = extra.convert(extra.bounds, to: nil)
            return (textFrame.minX, textFrame.width, extraFrame.minX)
        }
        let short = try measure(senderName: "Bo")
        let long = try measure(senderName: "Alexandria Bartholomew-Wellington")
        let minRail = m.conversationInset(thread: false) + m(40)
        #expect(short.bodyX >= minRail, "Compact body must clear the fixed timestamp gutter: \(short.bodyX)")
        #expect(
            abs(short.bodyX - long.bodyX) < 1,
            "Sender name length shifted body rail: \(short.bodyX) vs \(long.bodyX)")
        #expect(
            abs(short.bodyWidth - long.bodyWidth) < 1,
            "Sender name length narrowed compact body: \(short.bodyWidth) vs \(long.bodyWidth)")
        #expect(
            abs(short.extraX - short.bodyX) < 2,
            "Compact extras must align on the content rail (\(short.bodyX)), not under the timestamp (\(short.extraX))")
    }

    @Test("Compact mode stacks sender name above block-starting bodies while flowing inline for plain text")
    func compactBlockVsInlineSender() {
        let plain = MessageBodyRenderer().render(body: "Regular inline message", formattedBody: nil)
        let codeBlock = MessageBodyRenderer().render(
            body: "let x = 1", formattedBody: "<pre><code>let x = 1</code></pre>")
        let quote = MessageBodyRenderer().render(body: "> quoted", formattedBody: "<blockquote>quoted</blockquote>")
        let list = MessageBodyRenderer().render(body: "- item", formattedBody: "<ul><li>item</li></ul>")
        let heading = MessageBodyRenderer().render(body: "Title", formattedBody: "<h2>Title</h2>")
        let emoji = MessageBodyRenderer().render(body: "🎉", formattedBody: nil)
        let leadingBlank = MessageBodyRenderer().render(body: "\nStarts after blank line", formattedBody: nil)
        #expect(NativeMessageBody.canFlowInlineSender(plain))
        #expect(!NativeMessageBody.canFlowInlineSender(codeBlock))
        #expect(!NativeMessageBody.canFlowInlineSender(quote))
        #expect(!NativeMessageBody.canFlowInlineSender(list))
        #expect(!NativeMessageBody.canFlowInlineSender(heading))
        #expect(!NativeMessageBody.canFlowInlineSender(emoji))
        #expect(!NativeMessageBody.canFlowInlineSender(leadingBlank))

        let textView = MessageTextView()
        textView.string = "Alice  Body text"
        textView.senderPrefixLength = ("Alice  " as NSString).length
        #expect(
            textView.copyableText(for: NSRange(location: 0, length: (textView.string as NSString).length))
                == "Body text")
        #expect(textView.copyableText(for: NSRange(location: 0, length: 0)) == "Body text")
        #expect(textView.copyableText(for: NSRange(location: 7, length: 4)) == "Body")
    }

    @Test("Bookmarking a compact message does not narrow or rewrap its body text")
    func compactBookmarkDoesNotRewrap() {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let appearance = AppearanceStore()
        appearance.density = .compact
        let message = ChatMessage(
            id: "$bm", roomID: "!room:example.org", senderID: "@a:example.org", senderName: "Anna",
            body: "Checking whether saving this compact message ever narrows its body enough to push a word down",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        func height(saved: Bool) -> CGFloat {
            NSHostingView(
                rootView: MessageRow(message: message, grouped: false, isSaved: saved, timeLabel: "10:00")
                    .frame(width: 340).environmentObject(appearance).environment(\.metrics, m)
            ).fittingSize.height
        }
        let unsaved = height(saved: false)
        let bookmarked = height(saved: true)
        #expect(abs(unsaved - bookmarked) < 0.5, "Compact bookmark changed row height: \(unsaved) vs \(bookmarked)")
    }

    @Test("A grouped message immediately after an attachment gets structural breathing room above it")
    func groupedRowAfterAttachmentHasBreathingRoom() {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let appearance = AppearanceStore()
        appearance.density = .comfortable
        func over(grouped: Bool, followsAttachment: Bool) -> CGFloat {
            let space = MessageRow.space(m, grouped: grouped, compact: false, followsAttachment: followsAttachment)
            return space.above + space.top
        }
        let regularGrouped = over(grouped: true, followsAttachment: false)
        let afterAttachment = over(grouped: true, followsAttachment: true)
        let newSender = over(grouped: false, followsAttachment: false)
        #expect(afterAttachment > regularGrouped + 4)
        #expect(afterAttachment <= newSender)

        let groupedHeight = NSHostingView(
            rootView: MessageRow(message: message([]), grouped: true, followsAttachment: false)
                .frame(width: 500).environmentObject(appearance).environment(\.metrics, m)
        ).fittingSize.height
        let afterAttachmentHeight = NSHostingView(
            rootView: MessageRow(message: message([]), grouped: true, followsAttachment: true)
                .frame(width: 500).environmentObject(appearance).environment(\.metrics, m)
        ).fittingSize.height
        #expect(afterAttachmentHeight >= groupedHeight + 6)
    }

    @Test("FileCard hugs short filenames at minWidth, caps long filenames at maxWidth, and fits narrow panes")
    func fileCardCompactWidthBounds() {
        let matrix = MatrixService.scratch()
        let appearance = AppearanceStore()
        func cardWidth(name: String, offered: CGFloat) -> CGFloat {
            let attachment = MessageAttachment(
                name: name, url: "mxc://example.org/\(name)", mimeType: "text/plain", size: 1_024)
            let msg = ChatMessage(
                id: "$file-\(name)", roomID: "!room:example.org", senderID: "@a:example.org", senderName: "Anna",
                body: name, timestamp: Date(timeIntervalSince1970: 1_800_000_000), kind: "m.file",
                attachment: attachment)
            let host = NSHostingController(
                rootView: FileCard(matrix: matrix, message: msg, attachment: attachment)
                    .environmentObject(appearance).environment(\.metrics, m))
            return host.sizeThatFits(in: CGSize(width: offered, height: 200)).width
        }
        let short = cardWidth(name: "a.txt", offered: 680)
        let long = cardWidth(
            name: "Q4-2026-Comprehensive-Architecture-Design-Specification-Final-v12.txt", offered: 680)
        let narrow = cardWidth(name: "a.txt", offered: 200)
        #expect(abs(short - FileCard.minWidth) < 1, "Short file card should hug minWidth, got \(short)")
        #expect(short < FileCard.maxWidth - 60)
        #expect(abs(long - FileCard.maxWidth) < 1, "Long file card should cap at maxWidth, got \(long)")
        #expect(narrow <= 200.5, "FileCard must clamp inside narrow panes, got \(narrow)")
    }

    @Test("ThreadRepliesBar fits its content without stretching across wide panes and keeps constant height on hover")
    func threadRepliesBarCompactAndStableHeight() {
        let appearance = AppearanceStore()
        let reply = ThreadReply(
            senderID: "@bo:example.org", senderName: "Bo", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        func size(hovering: Bool, unread: Bool = false, offered: CGFloat) -> CGSize {
            let host = NSHostingController(
                rootView: ThreadRepliesBar(
                    count: 3, lastReply: reply, avatar: AvatarView(name: "Bo", size: m.avatarSmall), isUnread: unread,
                    prepare: {}, action: {}, hovering: hovering
                ).environmentObject(appearance).environment(\.metrics, m))
            return host.sizeThatFits(in: CGSize(width: offered, height: 100))
        }
        let rest = size(hovering: false, offered: 700)
        let hovered = size(hovering: true, offered: 700)
        let unread = size(hovering: false, unread: true, offered: 700)
        let narrow = size(hovering: false, offered: 170)
        let narrowUnread = size(hovering: false, unread: true, offered: 170)
        #expect(rest.width <= ThreadRepliesBar.maxWidth + 1)
        #expect(hovered.width <= ThreadRepliesBar.maxWidth + 1)
        #expect(unread.width <= ThreadRepliesBar.maxWidth + 1)
        #expect(abs(rest.width - hovered.width) < 0.5, "Hovering must not shrink the hit area under the pointer")
        #expect(abs(rest.height - hovered.height) < 0.5)
        #expect(abs(rest.height - unread.height) < 0.5, "Unread dot must never change the row height")
        #expect(abs(narrow.height - narrowUnread.height) < 0.5)
        #expect(rest.height >= 26 - 0.5)
        #expect(
            abs(narrow.height - rest.height) < 0.5,
            "Narrow panes must truncate the trailing timestamp rather than wrapping the reply count onto two lines")
    }

    @Test("Reading a thread takes the dot off its replies bar and moves nothing else in it")
    func threadRepliesBarStaysPut() throws {
        let appearance = AppearanceStore()
        func picture(unread: Bool, width: CGFloat) throws -> [UInt8] {
            let bar = ThreadRepliesBar(
                count: 3,
                lastReply: ThreadReply(
                    senderID: "@bo:example.org", senderName: "Bo", timestamp: Date(timeIntervalSince1970: 1_800_000_000)
                ),
                avatar: AvatarView(name: "Bo", size: m.avatarSmall), isUnread: unread, prepare: {}, action: {}
            )
            let host = NSHostingView(
                rootView: bar.frame(width: 340, height: 30, alignment: .leading).environmentObject(appearance)
                    .environment(\.metrics, m))
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 30)
            host.layoutSubtreeIfNeeded()
            let labels = NSRect(x: 0, y: 0, width: width, height: 30)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: labels))
            host.cacheDisplay(in: labels, to: image)
            return Array(UnsafeBufferPointer(start: image.bitmapData, count: image.bytesPerPlane))
        }
        // The avatar and "3 replies".
        let read = try picture(unread: false, width: 90)
        #expect(Set(read).count > 1, "Something is drawn")
        #expect(try picture(unread: true, width: 90) == read)
        #expect(try picture(unread: true, width: 340) != picture(unread: false, width: 340), "The dot shows")
    }

    @Test("A hovered message lights up inside the pane's edges, and what is behind it still shows")
    func hoveredRowTint() throws {
        let savedMode = UserDefaults.standard.object(forKey: "appearance.mode")
        let savedTheme = UserDefaults.standard.object(forKey: "appearance.theme")
        defer {
            UserDefaults.standard.set(savedMode, forKey: "appearance.mode")
            UserDefaults.standard.set(savedTheme, forKey: "appearance.theme")
        }
        let appearance = AppearanceStore()
        appearance.mode = .dark
        appearance.theme = .aubergine
        appearance.systemIsDark = true
        let width: CGFloat = 500
        func sample(hovered: Bool, backdrop: NSColor, x: CGFloat) throws -> NSColor {
            let hosting = NSHostingView(
                rootView: ZStack {
                    Color(nsColor: backdrop)
                    MessageRow(message: message([]), hovered: hovered)
                        .environmentObject(appearance).environment(\.metrics, m)
                }.frame(width: width))
            let height = ceil(hosting.fittingSize.height)
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = offscreenWindow(NSSize(width: width, height: height))
            defer {
                window.contentView = nil
                window.close()
            }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
            return try #require(rep.colorAt(x: Int(x * scale), y: Int((height / 2) * scale))?.usingColorSpace(.sRGB))
        }
        func far(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(
                abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let inside = width / 2
        #expect(
            far(
                try sample(hovered: true, backdrop: .black, x: inside),
                try sample(hovered: false, backdrop: .black, x: inside))
                > 0.02)
        #expect(
            far(try sample(hovered: true, backdrop: .black, x: 2), try sample(hovered: false, backdrop: .black, x: 2))
                < 0.005)
        #expect(
            far(
                try sample(hovered: true, backdrop: .systemRed, x: inside),
                try sample(hovered: true, backdrop: .systemBlue, x: inside))
                > 0.3)
    }

    // capability: message.deleted
    @Test("A deleted message hides reactions, reply previews, attachments and thread bars in both densities")
    func redactedHidesAllExtras() {
        let saved = UserDefaults.standard.object(forKey: "appearance.density")
        defer { UserDefaults.standard.set(saved, forKey: "appearance.density") }
        let matrix = MatrixService.scratch()
        var plain = ChatMessage(
            id: "$deleted", roomID: "!room:example.org", senderID: "@anna:example.org", senderName: "Anna",
            body: ChatMessage.deletedBody, timestamp: Date(timeIntervalSince1970: 1_800_000_000), isRedacted: true)
        var polluted = plain
        polluted.reactions = [MessageReaction(key: "🔥", count: 2, mine: true, senders: ["@anna:example.org"])]
        polluted.replyCount = 4
        polluted.replyToID = "$orig"
        polluted.replyPreview = ChatReplyPreview(
            state: .ready, eventID: "$orig", senderID: "@bo:example.org", senderName: "Bo", body: "Original")
        let attachment = MessageAttachment(
            name: "photo.png", url: "mxc://example.org/photo", mimeType: "image/png", width: 800, height: 600)
        polluted.kind = "m.image"
        polluted.attachment = attachment

        for density: MessageDensity in [.comfortable, .compact] {
            let appearance = AppearanceStore()
            appearance.density = density
            let cleanHeight = NSHostingView(
                rootView: MessageRow(message: plain, timeLabel: "10:00").frame(width: 420)
                    .environmentObject(appearance).environment(\.metrics, m)
            ).fittingSize.height
            let pollutedHeight = NSHostingView(
                rootView: MessageRow(
                    message: polluted, timeLabel: "10:00",
                    replyPreview: ReplyPreviewView(
                        matrix: matrix, message: polluted, preview: polluted.replyPreview!, origin: nil),
                    attachment: AttachmentView(matrix: matrix, message: polluted, attachment: attachment)
                ).frame(width: 420).environmentObject(appearance).environment(\.metrics, m)
            ).fittingSize.height
            #expect(
                abs(pollutedHeight - cleanHeight) < 0.5,
                "Deleted row grew in \(density): \(pollutedHeight) vs \(cleanHeight)")
        }
        plain.isRedacted = false
        let liveWithReactions = height(message(["🔥"]), width: 420)
        #expect(liveWithReactions > height(plain, width: 420))
    }
}
