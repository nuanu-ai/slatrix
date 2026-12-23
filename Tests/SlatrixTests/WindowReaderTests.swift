import SwiftUI
import Testing

@testable import Slatrix

/// What the window knows about itself decides whether anything in it is read.
@MainActor struct WindowReaderTests {
    // capability: conversation.read
    @Test("A window's content that SwiftUI makes again still knows its window")
    func madeAgain() async throws {
        let reference = WindowReference()
        let window = offscreenWindow(NSSize(width: 100, height: 100))
        defer { window.close() }
        func content(_ id: Int) -> some View { Color.clear.background(WindowReader(reference: reference) {}.id(id)) }
        let hosting = NSHostingView(rootView: AnyView(content(0)))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        #expect(reference.window === window)
        hosting.rootView = AnyView(content(1))
        hosting.layoutSubtreeIfNeeded()
        #expect(await eventually { views(in: hosting).count == 1 })
        #expect(reference.window === window)
    }

    private func views(in view: NSView) -> [WindowReader.ReaderView] {
        [view].compactMap { $0 as? WindowReader.ReaderView } + view.subviews.flatMap(views)
    }
}
