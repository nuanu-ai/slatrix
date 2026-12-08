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

    private func press(_ keyCode: UInt16, _ characters: String, in window: NSWindow) throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: keyCode))
        window.sendEvent(event)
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
                    fileEvent("$md", source: try encryptedSource(), filename: "notes.md", mimeType: "text/markdown"))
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

        // Drag-selection / Copy copies selected rendered text to the pasteboard.
        let snippetRange = (textView.string as NSString).range(of: "this snippet")
        try #require(snippetRange.location != NSNotFound)
        textView.setSelectedRange(snippetRange)
        NSPasteboard.general.clearContents()
        textView.copy(nil)
        #expect(NSPasteboard.general.string(forType: .string) == "this snippet")

        // ⌘F opens the native Find bar via the app's key router; first Esc hides Find without closing the viewer.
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

        // Second Esc (with Find bar hidden) closes the viewer.
        #expect(!DocumentPreviewKeyRouter.handle(escEvent, in: window))
        window.makeFirstResponder(textView)
        try press(53, "\u{1B}", in: window)
        #expect(await eventually { viewer.message == nil })
    }

    @Test("Switching a Markdown preview to Raw shows exact verbatim source, while PDF attachments stay on Quick Look")
    func rawModeAndPdfFallback() async throws {
        _ = NSApplication.shared
        let source = "# Title\n\n**bold** `code`\n"
        let doc = try #require(TextFilePreview.decode(Data(source.utf8), kind: .markdown))
        final class ModeBox {
            var mode: DocumentPreviewMode = .preview
            var zoom: CGFloat = 1.0
        }
        let state = ModeBox()
        func makeSheet() -> some View {
            DocumentPreviewSheet(
                document: doc, documentID: "$raw-test",
                mode: Binding(get: { state.mode }, set: { state.mode = $0 }),
                zoomScale: Binding(get: { state.zoom }, set: { state.zoom = $0 }),
                onStep: { _ in }, onClose: {}, onCopyText: { _, _ in }
            )
            .environmentObject(AppearanceStore())
        }
        let hosting = NSHostingView(rootView: makeSheet())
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

        state.mode = .raw
        hosting.rootView = makeSheet()
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return textView?.string == source
            })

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
