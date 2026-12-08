import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
struct TimelineViewTests {
    @Test(
        "Clicking Jump to recent in a thread pane scrolls to the bottom even when the main channel is focused on an older message"
    )
    func threadJumpToRecentScrollsWithoutWipingThread() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }

        let room = ChatRoom(id: "!thread-jump:example.org", name: "general")
        let replies = (0..<40).map { i in
            var message = ChatMessage(
                id: "$r\(i)", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice",
                body: "Thread reply \(i) with enough text to occupy vertical space in the pane",
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 60))
            if i > 0 { message.threadRootID = "$r0" }
            return message
        }
        let service = MatrixService.scratch()
        service.rooms = [room]
        service.selectedRoomID = room.id
        // Main channel is focused on an older message while a thread pane is open.
        service.focusedEventID = "$older-main"
        service.threadMessages = replies

        let hosting = NSHostingView(
            rootView: TimelineView(
                matrix: service, room: room, thread: true, threadRootID: "$r0", savedIDs: [],
                onThread: { _ in }, onReply: { _ in }, onEdit: { _ in }, onSave: { _ in },
                insets: EdgeInsets(top: 40, leading: 0, bottom: 60, trailing: 0)
            )
            .environmentObject(AppearanceStore())
            .environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 480, height: 320))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }

        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        try #require(
            await eventually(timeout: .seconds(5)) {
                hosting.layoutSubtreeIfNeeded()
                guard let scroll = views(hosting).compactMap({ $0 as? TimelineScrollView }).first else { return false }
                return scroll.contentView.bounds.minY > 400
            })

        let scroll = try #require(views(hosting).compactMap { $0 as? TimelineScrollView }.first)
        let clip = scroll.contentView
        let bottomY = clip.bounds.minY
        clip.setBoundsOrigin(.zero)
        scroll.reflectScrolledClipView(clip)
        hosting.layoutSubtreeIfNeeded()

        try #require(await eventually(timeout: .seconds(5)) { !accessible("Jump to recent", in: hosting).isEmpty })
        let jumpButton = try #require(accessible("Jump to recent", in: hosting).first)
        #expect(jumpButton.accessibilityPerformPress?() == true)

        // Must scroll the thread back down without calling selectRoom or wiping threadMessages.
        #expect(
            await eventually(timeout: .seconds(5)) {
                hosting.layoutSubtreeIfNeeded()
                return clip.bounds.minY >= bottomY - 40
            })
        #expect(service.threadMessages.count == replies.count)
        #expect(service.focusedEventID == "$older-main")
    }

    @Test("Clicking Jump to recent in a main channel focused on an older message invokes onJumpToLatest")
    func mainChannelJumpToRecentInvokesLatestHandler() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }

        let room = ChatRoom(id: "!main-jump:example.org", name: "general")
        let messages = (0..<6).map { i in
            ChatMessage(
                id: "$m\(i)", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice",
                body: "Message \(i)", timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 60))
        }
        let service = MatrixService.scratch()
        service.rooms = [room]
        service.selectedRoomID = room.id
        service.messages = messages
        service.focusedEventID = messages.first?.id
        var jumpedToLatest = 0

        let hosting = NSHostingView(
            rootView: TimelineView(
                matrix: service, room: room, savedIDs: [],
                onThread: { _ in }, onReply: { _ in }, onEdit: { _ in }, onSave: { _ in },
                onJumpToLatest: { jumpedToLatest += 1 },
                insets: EdgeInsets(top: 40, leading: 0, bottom: 60, trailing: 0)
            )
            .environmentObject(AppearanceStore())
            .environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 480, height: 320))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }

        try #require(await eventually(timeout: .seconds(5)) { !accessible("Jump to recent", in: hosting).isEmpty })
        let jumpButton = try #require(accessible("Jump to recent", in: hosting).first)
        #expect(jumpButton.accessibilityPerformPress?() == true)
        #expect(jumpedToLatest == 1)
    }

    @Test(
        "Messages inside a thread pane omit Reply in thread from context menus and VoiceOver, while main channel messages keep it",
        arguments: [true, false])
    func replyInThreadMenuPresenceMatchesPaneKind(isThread: Bool) async throws {
        _ = NSApplication.shared
        let room = ChatRoom(id: "!menu-pane:example.org", name: "general")
        let message = ChatMessage(
            id: "$m1", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice",
            body: "Hello pane", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let service = MatrixService.scratch()
        service.rooms = [room]
        service.selectedRoomID = room.id
        if isThread {
            service.threadMessages = [message]
        } else {
            service.messages = [message]
        }

        let hosting = NSHostingView(
            rootView: TimelineView(
                matrix: service, room: room, thread: isThread, threadRootID: isThread ? "$m1" : nil, savedIDs: [],
                onThread: { _ in }, onReply: { _ in }, onEdit: { _ in }, onSave: { _ in },
                insets: EdgeInsets(top: 40, leading: 0, bottom: 60, trailing: 0)
            )
            .environmentObject(AppearanceStore())
            .environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 480, height: 320))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }

        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        try #require(
            await eventually(timeout: .seconds(5)) {
                hosting.layoutSubtreeIfNeeded()
                return views(hosting).compactMap { $0 as? MessageTextView }.contains { $0.string == "Hello pane" }
            })
        let text = try #require(
            views(hosting).compactMap { $0 as? MessageTextView }.first { $0.string == "Hello pane" })
        var ancestor: NSView? = text
        while let current = ancestor, !(current is TimelineCell) { ancestor = current.superview }
        let cell = try #require(ancestor as? TimelineCell)
        let frame = cell.convert(cell.bounds, to: nil)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: NSPoint(x: frame.maxX - 40, y: frame.midY), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))

        let rowMenuTitles = try #require(cell.menu(for: event)).items.map(\.title)
        let textMenuTitles = try #require(text.menu(for: event)).items.map(\.title)
        let voiceOverNames = try #require(cell.accessibilityCustomActions()).map(\.name)

        let expected = !isThread
        #expect(rowMenuTitles.contains("Reply in thread") == expected, "Row menu: \(rowMenuTitles)")
        #expect(textMenuTitles.contains("Reply in thread") == expected, "Text menu: \(textMenuTitles)")
        #expect(voiceOverNames.contains("Reply in thread") == expected, "VoiceOver: \(voiceOverNames)")
        #expect(rowMenuTitles.contains("Reply"))
        #expect(voiceOverNames.contains("Save for later"))
    }

    // capability: message.copy-text
    @Test("Context menu copies the active selection as Copy without Copy text, and restores Copy text without one")
    func contextMenuCopiesActiveSelectionAndHidesCopyText() async throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.general
        let savedClipboard: [[NSPasteboard.PasteboardType: Data]] =
            pasteboard.pasteboardItems?.map { item in
                var entry: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) { entry[type] = data }
                }
                return entry
            } ?? []
        defer {
            pasteboard.clearContents()
            let restored = savedClipboard.map { entry -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in entry { item.setData(data, forType: type) }
                return item
            }
            if !restored.isEmpty { pasteboard.writeObjects(restored) }
        }

        let room = ChatRoom(id: "!copy-sel:example.org", name: "general")
        let first = ChatMessage(
            id: "$m1", roomID: room.id, senderID: "@alice:example.org", senderName: "Alice",
            body: "Alpha beta gamma", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let second = ChatMessage(
            id: "$m2", roomID: room.id, senderID: "@bob:example.org", senderName: "Bob",
            body: "Before\n```swift\nlet answer = 42\n```\nAfter",
            formattedBody: "<p>Before</p><pre><code class=\"language-swift\">let answer = 42</code></pre><p>After</p>",
            timestamp: Date(timeIntervalSince1970: 1_800_000_060))
        let service = MatrixService.scratch()
        service.rooms = [room]
        service.selectedRoomID = room.id
        service.messages = [first, second]

        let hosting = NSHostingView(
            rootView: TimelineView(
                matrix: service, room: room, thread: false, savedIDs: [],
                onThread: { _ in }, onReply: { _ in }, onEdit: { _ in }, onSave: { _ in },
                insets: EdgeInsets(top: 40, leading: 0, bottom: 60, trailing: 0)
            )
            .environmentObject(AppearanceStore())
            .environment(\.metrics, Metrics(zoom: 1)))
        let window = offscreenWindow(NSSize(width: 480, height: 360))
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }

        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func enclosingCell(of view: NSView) -> TimelineCell? {
            var current: NSView? = view
            while let candidate = current {
                if let cell = candidate as? TimelineCell { return cell }
                current = candidate.superview
            }
            return nil
        }
        func rightClick(_ target: NSView) throws -> NSMenu {
            let frame = target.convert(target.bounds, to: nil)
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: 1))
            return try #require(target.menu(for: event))
        }
        func invoke(_ title: String, in menu: NSMenu) throws {
            let item = try #require(menu.items.first { $0.title == title })
            _ = item.target?.perform(item.action, with: item)
        }

        try #require(
            await eventually(timeout: .seconds(5)) {
                hosting.layoutSubtreeIfNeeded()
                let texts = views(hosting).compactMap { $0 as? MessageTextView }
                return texts.contains { $0.string == "Alpha beta gamma" }
                    && texts.contains { $0.string == "Before" }
                    && texts.contains { $0.string == "After" }
            })

        let firstText = try #require(
            views(hosting).compactMap { $0 as? MessageTextView }.first { $0.string == "Alpha beta gamma" })
        let firstCell = try #require(enclosingCell(of: firstText))
        let secondBefore = try #require(
            views(hosting).compactMap { $0 as? MessageTextView }.first { $0.string == "Before" })
        let secondAfter = try #require(
            views(hosting).compactMap { $0 as? MessageTextView }.first { $0.string == "After" })
        let secondCell = try #require(enclosingCell(of: secondBefore))

        // Without selection, both text and row menus offer Copy text and copy the whole message.
        let idleTitles = try rightClick(firstText).items.map(\.title)
        #expect(!idleTitles.contains("Copy"))
        #expect(idleTitles.contains("Copy text"))

        // Selecting part of the first message puts Copy at the top and hides Copy text on both text and cell clicks.
        #expect(window.makeFirstResponder(firstText))
        firstText.setSelectedRange(NSRange(location: 6, length: 4))  // "beta"
        for target in [firstText as NSView, firstCell as NSView] {
            let menu = try rightClick(target)
            let titles = menu.items.map(\.title).filter { !$0.isEmpty }
            #expect(titles.first == "Copy", "Expected Copy at top, got \(titles)")
            #expect(!titles.contains("Copy text"), "Copy text must be hidden when selected: \(titles)")
            pasteboard.clearContents()
            try invoke("Copy", in: menu)
            #expect(pasteboard.string(forType: .string) == "beta")
        }

        // Right-clicking another message while the first has a selection never offers the first message's selection.
        let otherMenu = try rightClick(secondCell)
        let otherTitles = otherMenu.items.map(\.title).filter { !$0.isEmpty }
        #expect(!otherTitles.contains("Copy"))
        #expect(otherTitles.contains("Copy text"))

        // Selecting in one text segment of a message applies to context menus anywhere in that message row.
        #expect(window.makeFirstResponder(secondBefore))
        secondBefore.setSelectedRange(NSRange(location: 0, length: 3))  // "Bef"
        for target in [secondAfter as NSView, secondCell as NSView] {
            let menu = try rightClick(target)
            let titles = menu.items.map(\.title).filter { !$0.isEmpty }
            #expect(titles.first == "Copy", "Expected Copy at top for segment selection, got \(titles)")
            #expect(!titles.contains("Copy text"))
            pasteboard.clearContents()
            try invoke("Copy", in: menu)
            #expect(pasteboard.string(forType: .string) == "Bef")
        }

        // Once focus leaves the first message, its stale selection no longer replaces Copy text.
        let staleMenu = try rightClick(firstText)
        let staleTitles = staleMenu.items.map(\.title).filter { !$0.isEmpty }
        #expect(!staleTitles.contains("Copy"))
        #expect(staleTitles.contains("Copy text"))
        pasteboard.clearContents()
        try invoke("Copy text", in: staleMenu)
        #expect(pasteboard.string(forType: .string) == "Alpha beta gamma")

        // Standalone MessageTextView without row commands (e.g. pinned/forward cards) offers Copy or Copy text.
        let standalone = MessageTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        standalone.string = "Alice  Standalone body"
        standalone.senderPrefixLength = ("Alice  " as NSString).length
        let standaloneEvent = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(standalone.menu(for: standaloneEvent)?.items.map(\.title) == ["Copy text"])
        standalone.setSelectedRange(NSRange(location: 0, length: 17))  // "Alice  Standalone"
        let standaloneMenu = try #require(standalone.menu(for: standaloneEvent))
        #expect(standaloneMenu.items.map(\.title) == ["Copy"])
        pasteboard.clearContents()
        try invoke("Copy", in: standaloneMenu)
        #expect(pasteboard.string(forType: .string) == "Standalone")
    }
}
