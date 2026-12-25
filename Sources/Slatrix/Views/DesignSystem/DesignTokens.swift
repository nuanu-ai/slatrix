import AppKit
import SwiftUI

/// Text roles at 100% zoom: the macOS text styles, plus Reading for messages. Views pick a role, never a point size.
enum TextRole: CaseIterable {
    /// 11/14: times, section titles, day dividers, badges, (edited).
    case subheadline
    /// 12/16: channel topics, reply previews, inline errors, thread previews.
    case caption
    /// 13/16: the sidebar, lists, buttons and fields. Unread is semibold.
    case body
    /// 14/19: messages and the composer. A step above the macOS scale, whose lines are set for labels.
    case reading
    /// 15/20: window, thread and sheet titles; the space name. A message's h3 to h6.
    case title3
    /// 17/22: a message's h2.
    case title2
    /// 22/26: page headers and large icons. A message's h1.
    case title1
    /// 26/32: empty states and sign-in.
    case largeTitle
    /// 40: hero glyphs in empty states and sign-in.
    case hero

    var points: CGFloat {
        switch self {
        case .subheadline: 11
        case .caption: 12
        case .body: 13
        case .reading: 14
        case .title3: 15
        case .title2: 17
        case .title1: 22
        case .largeTitle: 26
        case .hero: 40
        }
    }

    /// The style's line height, which AppKit text and multi-line SwiftUI text both keep.
    var lineHeight: CGFloat {
        switch self {
        case .subheadline: 14
        case .caption, .body: 16
        case .reading: 19
        case .title3: 20
        case .title2: 22
        case .title1: 26
        case .largeTitle: 32
        case .hero: 48
        }
    }
}

/// Every size in the UI, scaled by the window zoom. Read it with `@Environment(\.metrics) private var m`.
struct Metrics: Equatable {
    var zoom: CGFloat = 1

    /// Scales a named one-off constant that lives beside its view.
    func callAsFunction(_ points: CGFloat) -> CGFloat { points * zoom }

    func size(_ role: TextRole) -> CGFloat { role.points * zoom }
    func font(_ role: TextRole, _ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        // The one place a point size becomes a Font; views pick a role.
        .system(
            size: size(role), weight: weight, design: design)
    }
    func nsFont(_ role: TextRole) -> NSFont { .systemFont(ofSize: size(role)) }
    /// Monospace font optically balanced with reading prose (~12.5 pt at 14 pt reading size).
    var codeFont: Font { .system(size: max(10, size(.reading) * 0.89), weight: .regular, design: .monospaced) }
    func lineHeight(_ role: TextRole) -> CGFloat { role.lineHeight * zoom }
    /// A line of the role's text on its own, without the spacing that follows it in a paragraph.
    func naturalLine(_ role: TextRole) -> CGFloat {
        let font = nsFont(role)
        return (font.ascender - font.descender + font.leading).rounded(.up)
    }
    /// The gap SwiftUI adds between wrapped lines, so they sit at the role's line height.
    func lineSpacing(_ role: TextRole) -> CGFloat {
        max(0, lineHeight(role) - naturalLine(role))
    }

    // 4-pt spacing scale (2 is the hairline half-step).
    var sp2: CGFloat { 2 * zoom }
    var sp4: CGFloat { 4 * zoom }
    var sp8: CGFloat { 8 * zoom }
    var sp12: CGFloat { 12 * zoom }
    var sp16: CGFloat { 16 * zoom }
    var sp20: CGFloat { 20 * zoom }
    var sp24: CGFloat { 24 * zoom }
    var sp32: CGFloat { 32 * zoom }
    var sp40: CGFloat { 40 * zoom }

    /// Radii nest: a row inside the sidebar inside the window. Code spans, mention pills and tags.
    var radiusSmall: CGFloat { 4 * zoom }
    /// Sidebar and list rows, menu items, tiles.
    var radius: CGFloat { 8 * zoom }
    /// Cards, attachments, popovers and menus.
    var radiusLarge: CGFloat { 12 * zoom }
    /// Composer outer card: concentric with `radius` (8 pt) inner buttons at a 6 pt inset.
    var composerRadius: CGFloat { 14 * zoom }
    /// The sidebar, the switcher and modals.
    var radiusPanel: CGFloat { 16 * zoom }
    /// A space's tile at avatar size: spaces are rounded squares, people are round.
    var radiusSpace: CGFloat { 10 * zoom }

    var avatarSmall: CGFloat { 20 * zoom }
    var avatarMedium: CGFloat { 24 * zoom }
    var avatar: CGFloat { 32 * zoom }
    /// You, at the foot of the sidebar.
    var avatarFooter: CGFloat { 22 * zoom }
    /// Where a sidebar list fades into the row above its foot. A list's end stops above this too, so its last row
    /// stays clear.
    var sidebarFade: CGFloat { 36 * zoom }
    /// The air under a conversation's newest message, above the composer's own margin.
    var conversationEnd: CGFloat { 22 * zoom }
    /// From a row's edge to its avatar, and from its text to its other edge.
    func conversationInset(thread: Bool) -> CGFloat { ConversationGrid.inset(thread: thread) * zoom }
    /// From a column's leading edge to its text: the avatar and the gap after it.
    func conversationText(thread: Bool) -> CGFloat { avatar + ConversationGrid.gap(thread: thread) * zoom }
    var avatarLarge: CGFloat { 72 * zoom }
    /// The photo at the top of a profile.
    var profilePhoto: CGFloat { 240 * zoom }
    /// The photo on a person's profile card.
    var contactPhoto: CGFloat { 96 * zoom }
    /// The rounded square behind the icon that labels a detail, such as a profile's contact rows.
    var iconTile: CGFloat { 32 * zoom }
    /// Sidebar rows, list rows, menu-like buttons.
    var row: CGFloat { 28 * zoom }
    /// Square hit target of an icon-only button.
    var iconButton: CGFloat { 28 * zoom }
    /// Text fields, push buttons and the toolbar's capsules.
    var control: CGFloat { 32 * zoom }
    /// A row in a menu-like list: the ⌘K switcher and the search menu.
    var menuRow: CGFloat { 32 * zoom }
    /// Small buttons in dense rows.
    var controlSmall: CGFloat { 28 * zoom }
    /// Modal footers, sign-in, and the composer's single line.
    var controlLarge: CGFloat { 40 * zoom }
    /// Where a tooltip's text wraps.
    var tooltipText: CGFloat { 200 * zoom }
    /// Anchored cards such as the emoji picker.
    var popoverWidth: CGFloat { 320 * zoom }
    /// Modal widths: confirmations, forms, and tabbed or two-column modals.
    var modalSmall: CGFloat { 440 * zoom }
    var modalMedium: CGFloat { 560 * zoom }
    var modalLarge: CGFloat { 680 * zoom }
    var tabBar: CGFloat { 40 * zoom }
    /// A person in a list: a 32 pt photo beside two lines.
    var personRow: CGFloat { 48 * zoom }
    /// How far the sidebar floats in from the window's edges.
    var sidebarInset: CGFloat { 8 * zoom }
    /// The toolbar over the conversation and side panes, and the window buttons' row in the sidebar with the inset
    /// above it, so the window buttons sit at one height whether the sidebar shows or not.
    var paneHeader: CGFloat { 52 * zoom }
}

/// How far a surface floats above the one under it: a hairline edge and a soft shadow, darker in dark mode where
/// shadows barely show.
enum Elevation {
    /// The toolbar's capsules, the sidebar and subtle chips.
    case e1
    /// Hover action bars and focused composer: crisp lift clear of the message canvas without modal weight.
    case floating
    /// Menus, popovers, the switcher, toasts and the jump pill.
    case e2
    /// Modals.
    case e3

    fileprivate var shadow: (opacity: Double, radius: CGFloat, y: CGFloat) {
        switch self {
        case .e1: (0.06, 1.5, 1)
        case .floating: (0.14, 9, 4)
        case .e2: (0.18, 24, 16)
        case .e3: (0.24, 32, 20)
        }
    }

    fileprivate var edge: Double { self == .e1 ? 0.1 : 0.14 }
}

/// Durations and curves. Under Reduce Motion each is nil, so the change is instant, unless it says otherwise.
enum Motion {
    /// Whether the system Reduce Motion accessibility preference is active.
    static var isReduced: Bool { reduced }
    /// Eases out over enough frames to be seen: under half the way after two of them, for AppKit's animations as for
    /// SwiftUI's.
    static var curve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1) }
    private static func ease(_ duration: TimeInterval) -> Animation {
        .timingCurve(0.22, 0.61, 0.36, 1, duration: duration)
    }
    /// Overlays, popovers and modals fading in.
    static var overlay: Animation? { reduced ? nil : ease(overlayDuration) }
    /// `overlay`'s length, for AppKit views; zero under Reduce Motion.
    static var overlayDuration: TimeInterval { reduced ? 0 : 0.16 }
    /// What the pointer lights up fades in as it comes and more slowly as it goes, so crossing a list never blinks.
    static func hover(_ hovering: Bool) -> Animation? {
        reduced ? nil : ease(hovering ? hoverInDuration : hoverOutDuration)
    }
    /// How long what the pointer comes to takes to light up, for AppKit views; zero under Reduce Motion.
    static var hoverInDuration: TimeInterval { reduced ? 0 : 0.14 }
    /// How long what the pointer left takes to fade, for AppKit views; zero under Reduce Motion.
    static var hoverOutDuration: TimeInterval { reduced ? 0 : 0.24 }
    /// The timeline easing into the place it jumped to, and its rows into theirs; zero under Reduce Motion.
    static var travelDuration: TimeInterval { reduced ? 0 : arrivalDuration }
    /// A new message fading in, under Reduce Motion too.
    static let arrivalDuration: TimeInterval = 0.22
    /// `arrivalDuration` for a part of a message.
    static let arrival = ease(arrivalDuration)
    /// Marks and edited text fading in over a message, under Reduce Motion too.
    static let markDuration: TimeInterval = 0.18
    /// Photos fading in over initials.
    static var content: Animation? { reduced ? nil : ease(contentDuration) }
    private static let contentDuration: TimeInterval = 0.18
    /// What `content` faded in over, going once it is covered, so nothing behind both shows through.
    static var uncovered: Animation? { reduced ? nil : ease(contentDuration).delay(contentDuration) }
    /// A picture that was waited on since `start`: a late one fades in, a quick one is simply there.
    static func arrival(since start: ContinuousClock.Instant) -> Animation? {
        LoadingPresentation.fadesIn(waited: .now - start) ? content : nil
    }
    /// A message jumped to losing its highlight, slowly enough to follow.
    static var highlight: Animation? { reduced ? nil : ease(1) }
    /// Side panes easing in beside the conversation.
    static var pane: Animation? { reduced ? nil : ease(0.22) }
    private static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

extension View {
    /// Lifts a surface to `level`: a shadow, plus a hairline in dark mode where shadows barely show.
    /// Nil draws nothing and keeps the view's identity, for a surface that lifts in some places only.
    func elevation(_ level: Elevation?, cornerRadius: CGFloat, drawsBorder: Bool = true) -> some View {
        modifier(ElevationModifier(level: level, cornerRadius: cornerRadius, drawsBorder: drawsBorder))
    }

    /// Subtle top inner highlight in dark mode so flat cards and controls catch light without heavy shadows.
    func surfaceSheen(cornerRadius: CGFloat, active: Bool = true) -> some View {
        modifier(SurfaceSheenModifier(cornerRadius: cornerRadius, active: active))
    }

    /// Shared surface for floating action toolbars over messages, media, and file rows.
    func floatingToolbarSurface(cornerRadius: CGFloat) -> some View {
        modifier(FloatingToolbarSurfaceModifier(cornerRadius: cornerRadius))
    }
}

private struct ElevationModifier: ViewModifier {
    let level: Elevation?
    let cornerRadius: CGFloat
    var drawsBorder = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.metrics) private var m

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            // Draw the drop shadow behind the surface and mask out its interior instead of wrapping `content` in
            // `.compositingGroup()`, which would offscreen-rasterize AppKit vibrancy and text views on every resize.
            .background {
                if let level {
                    let shadow = level.shadow
                    let radius = m(shadow.radius)
                    let y = m(shadow.y)
                    let outset = ceil(radius * 3 + abs(y) + 4)
                    shape
                        .fill(Color.black)
                        .shadow(
                            color: .black.opacity(dark ? min(shadow.opacity * 2.5, 0.6) : shadow.opacity),
                            radius: radius, y: y
                        )
                        .padding(outset)
                        .mask {
                            OuterShadowMask(cornerRadius: cornerRadius, inset: outset)
                                .fill(style: FillStyle(eoFill: true))
                        }
                        .padding(-outset)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if let level {
                    ZStack {
                        if drawsBorder {
                            shape.strokeBorder((dark ? Color.white : Color.black).opacity(level.edge), lineWidth: 0.5)
                        }
                        // Subtle top inner sheen in dark mode defines lifted cards without heavy shadows.
                        if dark {
                            shape.strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(0.06), .clear], startPoint: .top, endPoint: .center),
                                lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
    }
}

private struct SurfaceSheenModifier: ViewModifier {
    let cornerRadius: CGFloat
    let active: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.overlay {
            if active && scheme == .dark {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.055), .clear], startPoint: .top, endPoint: .center),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct FloatingToolbarSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @ThemeColors private var colors

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background(colors.overlay, in: shape)
            .overlay(shape.strokeBorder(colors.borderStrong, lineWidth: 1).allowsHitTesting(false))
            .elevation(.floating, cornerRadius: cornerRadius, drawsBorder: false)
    }
}

/// Everything outside a rounded rectangle inset by `inset`, keeping an elevation shadow strictly outside its surface.
private struct OuterShadowMask: Shape {
    let cornerRadius: CGFloat
    let inset: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        let inner = rect.insetBy(dx: inset, dy: inset)
        if inner.width > 0, inner.height > 0 {
            let r = min(cornerRadius, inner.width / 2, inner.height / 2)
            path.addRoundedRect(in: inner, cornerSize: CGSize(width: r, height: r))
        }
        return path
    }
}

/// Fits its child to its natural width, clamped between `min` and `max` (and never wider than the parent proposal).
struct FitWidthLayout: Layout {
    var min: CGFloat = 0
    var max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ceiling = Swift.min(max, proposal.width ?? max)
        let natural = child.sizeThatFits(ProposedViewSize(width: nil, height: proposal.height))
        let width = Swift.min(ceiling, Swift.max(Swift.min(min, ceiling), natural.width))
        let height = child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct MetricsKey: EnvironmentKey { static let defaultValue = Metrics() }

extension EnvironmentValues {
    var metrics: Metrics {
        get { self[MetricsKey.self] }
        set { self[MetricsKey.self] = newValue }
    }
}
