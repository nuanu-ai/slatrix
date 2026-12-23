import AppKit
import SwiftUI

/// Slack's empty state: one short line and, when there is something to do, one action.
struct EmptyStateView<Action: View>: View {
    private static var textWidth: CGFloat { 360 }
    @Environment(\.metrics) private var m
    @ThemeColors private var colors
    let symbol: String
    let title: String
    @ViewBuilder var action: () -> Action
    var body: some View {
        VStack(spacing: m.sp12) {
            Image(systemName: symbol).font(m.font(.title1)).foregroundStyle(colors.textSecondary)
            Text(title).font(m.font(.body, .semibold)).multilineTextAlignment(.center).frame(
                maxWidth: m(Self.textWidth))
            action().buttonStyle(.textLink).font(m.font(.body))
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(m.sp32)
    }
}

extension EmptyStateView where Action == EmptyView {
    init(symbol: String, title: String) { self.init(symbol: symbol, title: title) { EmptyView() } }
}

struct InlineErrorView: View {
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    private var colors: AppColors { appearance.colors }
    let message: String
    var dismiss: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: m.sp8) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(colors.warning)
            Text(message).font(m.font(.caption)).textSelection(.enabled).frame(
                maxWidth: .infinity, alignment: .leading)
            if let dismiss { CloseButton(label: "Dismiss error", action: dismiss) }
        }.padding(.horizontal, m.sp12).padding(.vertical, m.sp8).background(colors.warning.opacity(0.08))
            .accessibilityElement(
                children: .combine)
    }
}

/// Configures the main window as soon as it exists, before its first frame: the saved frame is restored and the
/// background already matches the theme, so the window neither jumps nor flashes dark in light mode.
struct WindowConfiguration: NSViewRepresentable {
    var background: NSColor
    var registerWindowPresentation: (OpenWindowAction) -> Void

    func makeNSView(context: Context) -> ConfigurationView {
        registerWindowPresentation(context.environment.openWindow)
        return ConfigurationView()
    }
    func updateNSView(_ view: ConfigurationView, context: Context) {
        view.background = background
        view.window?.backgroundColor = background
    }

    final class ConfigurationView: NSView {
        var background = NSColor.windowBackgroundColor
        private weak var configured: NSWindow?

        override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            guard let window, window !== configured else { return }
            configured = window
            window.title = "Slatrix"
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.backgroundColor = background
            window.setFrameAutosaveName("SlatrixMainWindow")
        }
    }
}

/// The window a view is in, for what asks that window rather than the app.
@MainActor final class WindowReference { weak var window: NSWindow? }

/// Keeps `reference` on the window this view is in, and says when it changes.
struct WindowReader: NSViewRepresentable {
    let reference: WindowReference
    var onChange: () -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(reference: reference, onChange: onChange) }
    func updateNSView(_ view: ReaderView, context: Context) { view.onChange = onChange }

    final class ReaderView: NSView {
        let reference: WindowReference
        var onChange: () -> Void
        init(reference: WindowReference, onChange: @escaping () -> Void) {
            self.reference = reference
            self.onChange = onChange
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // SwiftUI can make this view again: the new one joins the window before the old one leaves it.
            if let window { reference.window = window }
            // SwiftUI state; never changed from inside its own update.
            DispatchQueue.main.async { [onChange] in onChange() }
        }
    }
}

struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView { override var mouseDownCanMoveWindow: Bool { true } }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Centers the window's close, minimize and zoom buttons in this view, inset from the corner, the title bar along the window's top edge, as
/// Slack's title bar does at every zoom. AppKit's own title bar is shorter and fixed, and AppKit lays it out again on a
/// resize, a full screen change and whenever else it likes, so each time it does, this lays the buttons back out.
struct WindowButtonsCentering: NSViewRepresentable {
    func makeNSView(context: Context) -> CenteringView { CenteringView() }
    func updateNSView(_ view: CenteringView, context: Context) {}

    final class CenteringView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window, let close = window.standardWindowButton(.closeButton) else { return }
            // Not at once: AppKit moves a button from inside the button's own move, which ignores another until it
            // returns. The window lays out before it draws, so the buttons never show where AppKit put them.
            let recenter: @Sendable (Notification) -> Void = { [weak self] _ in
                MainActor.assumeIsolated { self?.needsLayout = true }
            }
            let laidOut = [close, close.superview?.superview].compactMap { $0 }
            for view in laidOut { view.postsFrameChangedNotifications = true }
            observers = laidOut.map {
                NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: $0, queue: nil, using: recenter)
            }
            // Full screen lends the buttons to another window and hands them back as they were.
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didExitFullScreenNotification, object: window, queue: nil, using: recenter))
            needsLayout = true
        }

        override func layout() {
            super.layout()
            // In full screen the buttons drop down with the menu bar, where AppKit places them.
            guard let window, !window.styleMask.contains(.fullScreen), !bounds.isEmpty,
                let close = window.standardWindowButton(.closeButton), let container = close.superview?.superview,
                let frame = container.superview, frame === window.contentView?.superview
            else { return }
            // As tall as the title bar, so the buttons' container still takes their clicks.
            let bar = NSRect(
                x: 0, y: frame.bounds.height - bounds.height, width: frame.bounds.width, height: bounds.height)
            if container.frame != bar { container.frame = bar }
            // As far in from the window's left edge as from its top, as Mail's are, at the spacing AppKit gave them.
            guard let mini = window.standardWindowButton(.miniaturizeButton) else { return }
            let spacing = mini.frame.minX - close.frame.minX
            for (index, type) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                guard let button = window.standardWindowButton(type) else { continue }
                let y = ((bar.height - button.frame.height) / 2).rounded()
                let origin = NSPoint(x: y + CGFloat(index) * spacing, y: y)
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
        }
    }
}

extension View {
    /// Takes the space offered without asking this view its size, so a change inside it lays out only itself, not
    /// the whole window. For content that fills whatever it is given.
    func layoutIsolated(alignment: Alignment = .center) -> some View {
        Color.clear.overlay(alignment: alignment) { self }
    }

    /// Times how long this loading state is on screen, for the performance report.
    func loadingInterval(_ name: Performance.Name?, while shown: Bool = true) -> some View {
        modifier(LoadingInterval(name: name, shown: shown))
    }
}

private struct LoadingInterval: ViewModifier {
    let name: Performance.Name?
    let shown: Bool
    @State private var interval: Performance.Interval?

    func body(content: Content) -> some View {
        content.onAppear { show(shown) }.onDisappear { show(false) }.onChange(of: shown) { _, shown in show(shown) }
    }

    private func show(_ shown: Bool) {
        if shown, interval == nil, let name {
            interval = Performance.begin(name)
        } else if !shown, let interval {
            Performance.end(interval)
            self.interval = nil
        }
    }
}
