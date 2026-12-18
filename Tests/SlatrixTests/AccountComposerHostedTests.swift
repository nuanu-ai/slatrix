import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
@Suite(.tags(.hosted), .enabled(if: ProcessInfo.processInfo.environment["SLATRIX_HOSTED_UI_CHECKS"] != nil))
struct AccountComposerHostedTests {
    // capability: accounts.switch
    @Test(
        "Adding an account from Settings preserves drafts and unfinished edits", .serialized, arguments: [false, true])
    func addFromSettings(editing: Bool) async throws {
        _ = NSApplication.shared
        let folder = try TemporaryDirectory()
        let accounts = Accounts(
            credentials: SecureSessionStore(file: folder.path("credentials")),
            roots: [folder.path("support"), folder.path("cache")])
        let matrix = accounts.current
        matrix.user = ChatUser(id: "@owner:example.org", name: "Owner")
        matrix.status = .ready
        matrix.rooms = [ChatRoom(id: "!general:example.org", name: "general")]
        matrix.selectedRoomID = matrix.rooms.first?.id
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let key = try SecureSessionStore.generateStoreKey()
        let view = AccountWindow(
            accounts: accounts, localStore: ProtectedLocalStateStore(directory: folder.path("drafts")) { _ in key },
            attachmentDrafts: AttachmentDraftStore(directory: folder.path("files")) { _ in
                key
            })
        let hosting = NSHostingView(rootView: view.environmentObject(AppearanceStore()).environment(accounts))
        let window = offscreenWindow(NSSize(width: 1280, height: 900))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        func editor(_ view: NSView) -> NSTextView? {
            if let field = view as? NSTextView, !(field is MessageTextView), !field.isFieldEditor { return field }
            return view.subviews.lazy.compactMap { editor($0) }.first
        }
        try #require(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return editor(hosting)?.isEditable == true
            })
        let field = try #require(editor(hosting))
        if editing {
            matrix.configureMessageActionsForChecks(
                client: ActionClient([]), main: ActionTimeline(), thread: nil, rootID: nil,
                sessionID: matrix.notificationSessionID, selectionID: UUID(), threadID: UUID())
            matrix.messages = [
                ChatMessage(
                    id: "$mine", roomID: "!general:example.org", senderID: "@owner:example.org",
                    senderName: "Owner", body: "Original", timestamp: Date())
            ]
            window.makeFirstResponder(field)
            field.keyDown(
                with: try #require(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber,
                        context: nil, characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}", isARepeat: false,
                        keyCode: 126)))
            try #require(await eventually { editor(hosting)?.string == "Original" })
        }
        let input = try #require(editor(hosting))
        input.selectAll(nil)
        input.insertText("keep this", replacementRange: input.selectedRange())
        NotificationCenter.default.post(name: .menuAction, object: nil, userInfo: ["action": "manage-accounts"])
        try #require(await eventually { !accessible("Add Account", in: hosting).isEmpty })
        let add = try #require(accessible("Add Account", in: hosting).first)
        _ = add.accessibilityPerformPress?()
        if editing {
            #expect(await eventually { !accessible("Finish editing", in: hosting).isEmpty })
            #expect(!accessible("Add Account", in: hosting).isEmpty)
            #expect(!accounts.isAdding && editor(hosting)?.string == "keep this")
            return
        }
        try #require(await eventually { accounts.isAdding && !accessible("Cancel", in: hosting).isEmpty })
        accounts.cancelAdding()
        #expect(
            await eventually {
                hosting.layoutSubtreeIfNeeded()
                return editor(hosting)?.isEditable == true && editor(hosting)?.string == "keep this"
            })
    }
}
