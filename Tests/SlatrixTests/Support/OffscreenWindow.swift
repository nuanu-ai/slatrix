import AppKit

/// A window far off every screen, so hosted tests never flash on the screen of whoever runs them. Borderless unless
/// `styleMask` asks for the title bar and its window buttons. With `key`, it says it is the key window, as the app's
/// front window would, though the test process never becomes the active app.
func offscreenWindow(_ size: NSSize, styleMask: NSWindow.StyleMask = .borderless, key: Bool = false)
    -> OffscreenWindow
{
    // A press sent to an earlier test's window can stay the app's current event, and a table goes by it when asked what
    // is under a point.
    NSApplication.shared.setValue(nil, forKey: "currentEvent")
    let window = OffscreenWindow(
        contentRect: NSRect(origin: OffscreenWindow.origin, size: size), styleMask: styleMask, backing: .buffered,
        defer: false)
    window.isKey = key
    window.isReleasedWhenClosed = false
    // AppKit starts a titled window on a screen, whatever the content rect says.
    window.setFrameOrigin(OffscreenWindow.origin)
    return window
}

/// Borderless windows refuse key status by default, and focus and key events need it.
final class OffscreenWindow: NSWindow {
    fileprivate static let origin = NSPoint(x: -20_000, y: -20_000)

    fileprivate(set) var isKey = false
    /// Where the pointer is for a view that asks instead of waiting for an event; the real one when nil.
    var pointer: NSPoint?
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer ?? super.mouseLocationOutsideOfEventStream }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { isKey || super.isKeyWindow }
    /// Off every screen, nothing can be seen of it; the key window says it can, as the app's front window would.
    override var occlusionState: NSWindow.OcclusionState { isKey ? [.visible] : super.occlusionState }

    // AppKit moves a titled window onto a screen when it orders it in, and a resize keeps the top edge where it was.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: flag)
    }

    override func orderFrontRegardless() {
        precondition(offscreen, "\(frame) is on a screen")
        super.orderFrontRegardless()
        precondition(offscreen, "\(frame) is on a screen")
    }
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWindow: Int) {
        precondition(place == .out || offscreen, "\(frame) is on a screen")
        super.order(place, relativeTo: otherWindow)
        precondition(offscreen, "\(frame) is on a screen")
    }

    private var offscreen: Bool { !NSScreen.screens.contains { $0.frame.intersects(frame) } }
}

/// `windows`, front to back, as the window server composites them now, mid-animation too; nil until it has a frame of
/// them. A window must be ordered in.
@MainActor func composited(_ windows: [NSWindow]) -> CGImage? {
    var ids = windows.map { UnsafeRawPointer(bitPattern: $0.windowNumber) }
    let list = ids.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
    // Ignore framing (1), best resolution (8).
    return list.flatMap { windowsImage(.null, $0, 1 | 8)?.takeRetainedValue() }
}

/// `CGWindowListCreateImageFromArray`, unavailable in the SDK but still in the OS; reading the process's own windows
/// needs no screen recording permission, which ScreenCaptureKit would.
@MainActor private let windowsImage = unsafeBitCast(
    dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray"),
    to: (@convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?).self)
