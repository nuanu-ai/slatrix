import AppKit
import MatrixRustSDK
import Quartz
import SwiftUI
import Testing

@testable import Slatrix

/// The media viewer in a real offscreen window, driven by the keys a person presses; needs an awake display.
@MainActor
@Suite(
    .serialized, .tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct MediaViewerHostedTests {
    private func media(_ id: String, kind: String, mime: String) -> ChatMessage {
        ChatMessage(
            id: id, roomID: "!r:example.org", senderID: "@a:example.org", senderName: "Alex", body: id,
            timestamp: Date(timeIntervalSince1970: 1_761_192_000), kind: kind,
            attachment: MessageAttachment(
                name: id, url: "mxc://example.org/\(id.dropFirst())", mimeType: mime, width: 800, height: 600))
    }

    private func press(
        _ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
        window.sendEvent(event)
    }

    /// Saves and restores the system pasteboard so tests that exercise AppKit's `copy(_:)` never clobber the user's clipboard.
    private func withPreservedPasteboard(_ body: () async throws -> Void) async throws {
        let pasteboard = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] =
            pasteboard.pasteboardItems?.map { item in
                var entry: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) { entry[type] = data }
                }
                return entry
            } ?? []
        defer {
            pasteboard.clearContents()
            let restored = saved.map { entry -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in entry { item.setData(data, forType: type) }
                return item
            }
            if !restored.isEmpty { pasteboard.writeObjects(restored) }
        }
        try await body()
    }

    // capability: message.media-viewer
    @Test("The arrow keys step through the conversation's images and videos, and Esc closes the viewer")
    func keys() async throws {
        _ = NSApplication.shared
        let matrix = MatrixService.scratch()
        matrix.messages = [
            media("$photo", kind: "m.image", mime: "image/png"),
            media("$report", kind: "m.file", mime: "application/pdf"),
            media("$clip", kind: "m.video", mime: "video/mp4"),
        ]
        let viewer = MediaViewerState()
        viewer.open(matrix.messages[0], surface: .conversation)
        let hosting = NSHostingView(
            rootView: MediaViewer(matrix: matrix, viewer: viewer, onForward: { _ in })
                .environmentObject(AppearanceStore()))
        let window = offscreenWindow(NSSize(width: 900, height: 600))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return window.firstResponder is MediaStageView
            })

        try press(124, "\u{F703}", in: window)
        #expect(await eventually { viewer.message?.eventID == "$clip" })
        try press(124, "\u{F703}", in: window)
        await drainMainActor()
        #expect(viewer.message?.eventID == "$clip")
        try press(123, "\u{F702}", in: window)
        #expect(await eventually { viewer.message?.eventID == "$photo" })
        try press(53, "\u{1B}", in: window)
        #expect(await eventually { viewer.message == nil })
    }

    // capability: message.file
    @Test(
        "Opening a Markdown attachment shows a selectable, copyable, searchable preview and Esc dismisses Find before closing"
    )
    func markdownPreviewSelectionCopyFindAndEsc() async throws {
        try await withPreservedPasteboard {
            _ = NSApplication.shared
            let roomID = "!docs:example.org"
            let client = FakeClient(rooms: [FakeRoom(roomInfo(id: roomID))])
            let sourceText = "# Release Notes\n\nCopy **this snippet** cleanly.\n"
            client.file = Data(sourceText.utf8)

            let matrix = MatrixService.scratch()
            matrix.configureMessageActionsForChecks(
                client: client, main: nil, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
                threadID: UUID())
            matrix.selectedRoomID = roomID
            matrix.projectMediaCaptionForChecks(
                [
                    FakeTimelineItem(
                        fileEvent("$md", source: try encryptedSource(), filename: "notes.md", mimeType: "text/markdown")
                    )
                ],
                roomID: roomID, inThread: false)
            let message = try #require(matrix.messages.first)

            let viewer = MediaViewerState()
            viewer.open(message, surface: .conversation)
            let hosting = NSHostingView(
                rootView: MediaViewer(matrix: matrix, viewer: viewer, onForward: { _ in })
                    .environmentObject(AppearanceStore()))
            let window = offscreenWindow(NSSize(width: 960, height: 640))
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            defer {
                window.contentView = nil
                window.close()
            }

            var foundTextView: DocumentPreviewTextView?
            #expect(
                await eventually {
                    hosting.layoutSubtreeIfNeeded()
                    foundTextView = Self.findSubview(DocumentPreviewTextView.self, in: hosting)
                    return foundTextView?.string.contains("Release Notes") == true
                })
            let textView = try #require(foundTextView)
            #expect(Self.findSubview(QLPreviewView.self, in: hosting) == nil)
            #expect(textView.isSelectable && !textView.isEditable && !textView.mouseDownCanMoveWindow)

            // Menu validation enables Edit ▸ Copy even with empty selection so ⌘C copies the full file.
            let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            #expect(textView.validateUserInterfaceItem(copyItem))
            NSPasteboard.general.clearContents()
            textView.copy(copyItem)
            #expect(NSPasteboard.general.string(forType: .string) == sourceText)

            // Selecting text copies only the selected rendered range.
            let snippetRange = (textView.string as NSString).range(of: "this snippet")
            try #require(snippetRange.location != NSNotFound)
            textView.setSelectedRange(snippetRange)
            NSPasteboard.general.clearContents()
            textView.copy(copyItem)
            #expect(NSPasteboard.general.string(forType: .string) == "this snippet")

            // ⌘F opens the native Find bar; first Esc hides Find without closing the viewer; ⌘G still routes to Find.
            let findEvent = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
                    isARepeat: false, keyCode: 3))
            #expect(DocumentPreviewKeyRouter.handle(findEvent, in: window))
            #expect(await eventually { textView.enclosingScrollView?.isFindBarVisible == true })

            let escEvent = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                    charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            #expect(DocumentPreviewKeyRouter.handle(escEvent, in: window))
            #expect(await eventually { textView.enclosingScrollView?.isFindBarVisible == false })
            #expect(viewer.message?.eventID == "$md")

            let findNextEvent = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "g", charactersIgnoringModifiers: "g",
                    isARepeat: false, keyCode: 5))
            #expect(DocumentPreviewKeyRouter.handle(findNextEvent, in: window))

            // Second Esc (relying on `hideFindBar()` having restored focus to `textView`) closes the viewer.
            #expect(!DocumentPreviewKeyRouter.handle(escEvent, in: window))
            try press(53, "\u{1B}", in: window)
            #expect(await eventually { viewer.message == nil })
        }
    }

    @Test("Hardware arrow keys step from a Markdown preview onto audio and onward while preserving keyboard focus")
    func steppingFromDocumentToAudioReclaimsStageFocus() async throws {
        _ = NSApplication.shared
        let roomID = "!files:example.org"
        let client = FakeClient(rooms: [FakeRoom(roomInfo(id: roomID))])
        client.file = Data("# Notes\n\nBody text.\n".utf8)
        let matrix = MatrixService.scratch()
        matrix.configureMessageActionsForChecks(
            client: client, main: nil, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        matrix.selectedRoomID = roomID
        matrix.projectMediaCaptionForChecks(
            [
                FakeTimelineItem(
                    fileEvent("$md", source: try encryptedSource(), filename: "notes.md", mimeType: "text/markdown"))
            ],
            roomID: roomID, inThread: false)
        let mdMessage = try #require(matrix.messages.first)
        let audioMessage = media("$voice", kind: "m.audio", mime: "audio/ogg")
        let photoMessage = media("$photo", kind: "m.image", mime: "image/png")

        let viewer = MediaViewerState()
        viewer.open(mdMessage, files: [mdMessage, audioMessage, photoMessage])
        let hosting = NSHostingView(
            rootView: MediaViewer(matrix: matrix, viewer: viewer, onForward: { _ in })
                .environmentObject(AppearanceStore()))
        let window = offscreenWindow(NSSize(width: 960, height: 640))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return window.firstResponder is DocumentPreviewTextView
            })

        // Real macOS arrow key events carry `.numericPad` and `.function` flags.
        try press(124, "\u{F703}", modifiers: [.numericPad, .function], in: window)
        #expect(await eventually { viewer.message?.eventID == "$voice" })
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return window.firstResponder is MediaStageView
            })

        // Stepping onward from audio proves `MediaStageView` reclaimed focus.
        try press(124, "\u{F703}", modifiers: [.numericPad, .function], in: window)
        #expect(await eventually { viewer.message?.eventID == "$photo" })
    }

    @Test(
        "Switching a Markdown preview to Raw via TabBar shows exact verbatim source and keeps keyboard focus, while PDF stays on Quick Look"
    )
    func rawModeAndPdfFallback() async throws {
        _ = NSApplication.shared
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let source = "# Title\n\n**bold** `code`\n"
        let doc = try #require(TextFilePreview.decode(Data(source.utf8), kind: .markdown))
        let hosting = NSHostingView(
            rootView: DocumentPreviewSheet(
                document: doc, documentID: "$raw-test",
                onStep: { _ in }, onClose: {}, onCopyText: { _, _ in }
            )
            .environmentObject(AppearanceStore()))
        let window = offscreenWindow(NSSize(width: 900, height: 600))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        var textView: DocumentPreviewTextView?
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                textView = Self.findSubview(DocumentPreviewTextView.self, in: hosting)
                return textView?.string.contains("bold code") == true
            })
        #expect(textView?.string.contains("**bold**") == false)

        // Press the real Raw tab in TabBar and confirm verbatim Markdown source + focus return to the text view.
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return accessible("Raw", in: hosting).contains { $0.accessibilityPerformPress?() == true }
            })
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return textView?.string == source
            })
        #expect(await eventually { window.firstResponder === textView })

        // PDF attachment still routes to Quick Look rather than the text document viewer.
        let roomID = "!pdf:example.org"
        let client = FakeClient(rooms: [FakeRoom(roomInfo(id: roomID))])
        client.file = Data("%PDF-1.4\n%%EOF\n".utf8)
        let matrix = MatrixService.scratch()
        matrix.configureMessageActionsForChecks(
            client: client, main: nil, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        matrix.selectedRoomID = roomID
        matrix.projectMediaCaptionForChecks(
            [
                FakeTimelineItem(
                    fileEvent("$pdf", source: try encryptedSource(), filename: "spec.pdf", mimeType: "application/pdf"))
            ],
            roomID: roomID, inThread: false)
        let pdfViewer = MediaViewerState()
        pdfViewer.open(try #require(matrix.messages.first), surface: .conversation)
        let pdfHosting = NSHostingView(
            rootView: MediaViewer(matrix: matrix, viewer: pdfViewer, onForward: { _ in })
                .environmentObject(AppearanceStore()))
        window.contentView = pdfHosting
        #expect(
            await eventually {
                pdfHosting.layoutSubtreeIfNeeded()
                return Self.findSubview(QLPreviewView.self, in: pdfHosting) != nil
            })
        #expect(Self.findSubview(DocumentPreviewTextView.self, in: pdfHosting) == nil)
    }

    private static func findSubview<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let found = findSubview(type, in: child) { return found }
        }
        return nil
    }
}
