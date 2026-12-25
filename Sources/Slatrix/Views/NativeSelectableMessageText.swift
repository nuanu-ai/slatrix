import AppKit
import SwiftUI
import os

/// How mention pills look to this reader: a mention of `me`, or of the room, is the yellow one.
struct MentionPalette: Equatable {
    var me: String?
    var text: NSColor
    var fill: NSColor
    var ownText: NSColor
    var ownFill: NSColor
}

extension NSAttributedString.Key {
    /// A mention pill's fill, which `PillLayoutManager` draws rounded behind the text.
    static let mentionPill = NSAttributedString.Key("SlatrixMentionPill")
    /// Inline code's fill, which `PillLayoutManager` draws as it draws a mention's.
    static let codeSpan = NSAttributedString.Key("SlatrixCodeSpan")
}

/// Draws `.mentionPill` and `.codeSpan` runs as Slack's inline mentions and code: a rounded fill as tall as the font,
/// whatever the line holds, around the letters and a little past them. The fill is only paint; `makeRoom` widens the
/// spaces beside it. A mention that fits on the next line wraps there whole.
class PillLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    static let keys: [NSAttributedString.Key] = [.mentionPill, .codeSpan]

    override init() {
        super.init()
        delegate = self
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt charIndex: Int) -> Bool
    {
        guard let storage = textStorage, charIndex > 0, charIndex < storage.length else { return true }
        var mention = NSRange()
        if storage.attribute(.mentionPill, at: charIndex, effectiveRange: &mention) != nil,
            mention.location != charIndex
        {
            return false
        }
        let text = storage.string as NSString
        // A link starts with its site, never with a line of "https://" alone.
        if charIndex >= 3, text.substring(with: NSRange(location: charIndex - 3, length: 3)) == "://" { return false }
        guard let tied = Self.tied(text, around: charIndex),
            let container = textContainers.first,
            let style = storage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle
        else { return true }
        // Words that can't share a line would be torn in the middle instead.
        return storage.attributedSubstring(from: tied).size().width > container.size.width - style.headIndent
    }

    /// The words that stay on one line with the one starting at `index`; nil when a line may start there.
    private static func tied(_ text: NSString, around index: Int) -> NSRange? {
        guard joins(text, before: index) else { return nil }
        var (start, end) = (index, index)
        while end < text.length, ![0x20, 0x0A].contains(text.character(at: end)) {
            end += 1
            // Longer than any word: a link or a hash, which breaks where it can.
            if end - index > 60 { return nil }
        }
        repeat {
            start -= 1
            while start > 0, ![0x20, 0x0A].contains(text.character(at: start - 1)) { start -= 1 }
            if end - start > 120 { return nil }
        } while joins(text, before: start)
        return NSRange(location: start, length: end - start)
    }

    /// Whether the space before `index` ties its words together, as Russian is set: a preposition or conjunction of one
    /// or two letters stays with the next word, and a dash with the one before it. In any language a short last word
    /// brings the one before it along, so it's never alone on the last line.
    static func joins(_ text: NSString, before index: Int) -> Bool {
        guard index >= 2, text.character(at: index - 1) == 0x20 else { return false }
        if [0x2013, 0x2014].contains(text.character(at: index)) { return true }
        var end = index
        while end < text.length, end - index <= 8, ![0x20, 0x0A].contains(text.character(at: end)) { end += 1 }
        if end - index <= 8, end == text.length || text.character(at: end) == 0x0A { return true }
        var start = index - 1
        while start > 0, index - 1 - start < 3, (0x0400...0x04FF).contains(text.character(at: start - 1)) { start -= 1 }
        guard (1...2).contains(index - 1 - start) else { return false }
        guard start == 0 || [0x20, 0x0A, 0x28, 0xAB].contains(text.character(at: start - 1)) else { return false }
        return !["же", "ли", "бы"].contains(text.substring(with: NSRange(location: start, length: index - 1 - start)))
    }

    struct Pill {
        /// In text container coordinates, one per line the mention spans.
        var rect: NSRect
        var radius: CGFloat
        var fill: NSColor
    }

    /// How far a fill reaches past its letters into adjacent whitespace, scaled with the font so pills track zoom.
    static func padding(_ font: NSFont) -> CGFloat { font.pointSize * 0.20 }

    /// Widens each space in `range` that touches a pill, so the word or pill on its other side keeps a clear gap to
    /// the fill. Only spaces carry the kerning, so no letter moves away from another, and the text stays as written.
    static func makeRoom(_ text: NSMutableAttributedString, in range: NSRange) {
        let string = text.string as NSString
        let pillFont = { (index: Int) -> NSFont? in
            guard index >= 0, index < string.length,
                keys.contains(where: { text.attribute($0, at: index, effectiveRange: nil) != nil })
            else { return nil }
            return text.attribute(.font, at: index, effectiveRange: nil) as? NSFont
        }
        var search = range
        while search.length > 0 {
            let space = string.range(of: " ", options: .literal, range: search)
            guard space.location != NSNotFound else { return }
            let index = space.location
            search = NSRange(location: index + 1, length: NSMaxRange(range) - index - 1)
            guard pillFont(index) == nil else { continue }
            let fills = [pillFont(index - 1), pillFont(index + 1)].compactMap { $0 }
            let current = text.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat
            guard !fills.isEmpty, let font = text.attribute(.font, at: index, effectiveRange: nil) as? NSFont else {
                // The composer's space, whose pill went.
                if let current, current > 0 { text.removeAttribute(.kern, range: space) }
                continue
            }
            let width = (" " as NSString).size(withAttributes: [.font: font]).width
            let kern = max(0, font.pointSize * 3 / 14 + fills.reduce(0) { $0 + padding($1) } - width)
            // An unchanged space must not count as edited, or the caret jumps to its end.
            if current != kern { text.addAttribute(.kern, value: kern, range: space) }
        }
    }

    /// Side padding adapts to what borders the pill: generous into whitespace or line edges, and tight against adjacent
    /// punctuation (`@Alexey:`).
    private static func sidePadding(at adjacentIndex: Int, storage: NSTextStorage, font: NSFont) -> CGFloat {
        guard adjacentIndex >= 0, adjacentIndex < storage.length else { return font.pointSize * 0.24 }
        let text = storage.string as NSString
        let ch = text.character(at: adjacentIndex)
        if ch == 0x0A || ch == 0x0D { return font.pointSize * 0.24 }
        if ch == 0x20 || ch == 0x09 { return Self.padding(font) }
        return font.pointSize * 0.08
    }

    func pills(forCharacterRange characters: NSRange) -> [Pill] {
        guard let storage = textStorage else { return [] }
        var pills: [Pill] = []
        for key in Self.keys {
            storage.enumerateAttribute(key, in: characters) { value, range, _ in
                guard let fill = value as? NSColor,
                    let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                else { return }
                // 5 pt radius at the 14 pt reading size, scaled with the font. As tall as the letters' font, so no line's edge cuts it.
                let radius = font.pointSize * 5 / TextRole.reading.points
                let text = storage.string as NSString
                var glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                // One fill per line the pill spans, around its letters there as a selection encloses them, in either
                // direction, and kept on that line so a wrapped pill never paints past the column.
                while glyphs.length > 0 {
                    var line = NSRange()
                    let fragment = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &line)
                    guard let container = textContainer(forGlyphAt: glyphs.location, effectiveRange: nil) else { break }
                    let part = NSIntersectionRange(glyphs, line)
                    glyphs = NSRange(location: NSMaxRange(part), length: NSMaxRange(glyphs) - NSMaxRange(part))
                    // A pill that wraps ends the line at its last word.
                    var words = characterRange(forGlyphRange: part, actualGlyphRange: nil)
                    while words.length > 1, text.character(at: NSMaxRange(words) - 1) == 0x20 { words.length -= 1 }
                    var box = NSRect.null
                    enumerateEnclosingRects(
                        forGlyphRange: glyphRange(forCharacterRange: words, actualCharacterRange: nil),
                        withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
                    ) { rect, _ in box = box.union(rect) }
                    guard !box.isNull else { continue }
                    let leading = Self.sidePadding(at: words.location - 1, storage: storage, font: font)
                    let trailing = Self.sidePadding(at: NSMaxRange(words), storage: storage, font: font)
                    let startGlyph = glyphIndexForCharacter(at: words.location)
                    let endGlyph = glyphIndexForCharacter(at: NSMaxRange(words) - 1)
                    let isRTL: Bool =
                        if startGlyph != endGlyph {
                            location(forGlyphAt: startGlyph).x > location(forGlyphAt: endGlyph).x
                        } else if words.location > 0,
                            case let prevGlyph = glyphIndexForCharacter(at: words.location - 1),
                            NSLocationInRange(prevGlyph, line)
                        {
                            location(forGlyphAt: prevGlyph).x > location(forGlyphAt: startGlyph).x
                        } else if NSMaxRange(words) < storage.length,
                            case let nextGlyph = glyphIndexForCharacter(at: NSMaxRange(words)),
                            NSLocationInRange(nextGlyph, line)
                        {
                            location(forGlyphAt: nextGlyph).x < location(forGlyphAt: startGlyph).x
                        } else {
                            false
                        }
                    let leftPad = isRTL ? trailing : leading
                    let rightPad = isRTL ? leading : trailing
                    // A table's cell has room beside its lines.
                    let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
                    let inCell = (style as? NSParagraphStyle)?.textBlocks.isEmpty == false
                    let minX = inCell ? box.minX - leftPad : max(fragment.minX, box.minX - leftPad)
                    let maxX = inCell ? box.maxX + rightPad : min(fragment.maxX, box.maxX + rightPad)
                    // From the baseline, so taller glyphs elsewhere on the line or line spacing never stretch it.
                    let baseline = fragment.minY + location(forGlyphAt: part.location).y
                    let rect = NSRect(
                        x: minX, y: baseline - font.ascender, width: maxX - minX,
                        height: font.ascender - font.descender)
                    pills.append(Pill(rect: rect, radius: radius, fill: fill))
                }
            }
        }
        return pills
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawBlocks(forGlyphRange: glyphsToShow, at: origin)
        for pill in pills(forCharacterRange: characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)) {
            let rect = pill.rect.offsetBy(dx: origin.x, dy: origin.y)
            let path = NSBezierPath(roundedRect: rect, xRadius: pill.radius, yRadius: pill.radius)
            pill.fill.setFill()
            path.fill()
        }
        // After the pills, so a selection highlight covers them.
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }
}

/// Compact mode's sender name flowing at the start of a plain or inline message.
struct InlineSenderPrefix: Equatable {
    var name: String
    var color: NSColor
}

/// Where a message's last line ends at each width its text was measured at, for what stands after it.
final class LastLine: Sendable {
    struct End {
        /// How far across the line reaches, and how far its middle is above the text's bottom.
        var x, up: CGFloat
    }
    private let ends = OSAllocatedUnfairLock(initialState: [CGFloat: End]())

    /// Text is laid out at whole points.
    static func layoutWidth(_ width: CGFloat) -> CGFloat { floor(width) }

    subscript(width: CGFloat) -> End? {
        get { ends.withLock { $0[Self.layoutWidth(width)] } }
        set { ends.withLock { $0[Self.layoutWidth(width)] = newValue } }
    }
    func clear() { ends.withLock { $0 = [:] } }
}

struct NativeSelectableMessageText: NSViewRepresentable {
    /// Layout width until SwiftUI proposes one; never seen on screen.
    private static let fallbackWidth: CGFloat = 480
    fileprivate static let senderURL = URL(string: "slatrix-sender://profile")!
    var runs: [MessageBodyRun]
    var fontSize: Double
    var textColor: NSColor
    var headingColor: NSColor? = nil
    var quoteColor: NSColor? = nil
    var linkColor: NSColor
    var mentions: MentionPalette? = nil
    /// Compact mode's sender name flowing before the first word.
    var senderPrefix: InlineSenderPrefix? = nil
    var onOpenSender: (() -> Void)? = nil
    /// Muted text after the last word, such as "(edited)".
    var suffix: NSAttributedString? = nil
    var lastLine: LastLine? = nil
    var menuCommands: () -> [MessageMenuCommand]
    var onOpenURL: (URL) -> Void
    @Environment(\.lineLimit) private var lineLimit

    /// `make` puts a text view on the container it gets.
    static func textView<View: MessageTextView>(_ make: (NSTextContainer) -> View) -> View {
        let container = NSTextContainer(
            size: NSSize(width: fallbackWidth, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        // SwiftUI snaps NSView frames to the pixel grid; tracking the frame would narrow the container past the width
        // `sizeThatFits` measured and push an extra line past the view's bottom edge.
        container.widthTracksTextView = false
        let layout = PillLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        // Nothing but the view keeps the storage.
        let view = withExtendedLifetime(storage) { make(container) }
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        // A text view that gets narrower keeps what it drew past its new edge.
        view.clipsToBounds = true
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.importsGraphics = false
        view.allowsImageEditing = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.textContainerInset = .zero
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        // Each run styles its own link, so a mention pill isn't underlined until the pointer is over it.
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.setAccessibilityLabel("Message")
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func makeNSView(context: Context) -> MessageTextView {
        let view = Self.textView { MessageTextView(frame: .zero, textContainer: $0) }
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MessageTextView, context: Context) {
        let maxLines = max(0, lineLimit ?? 0)
        let limitChanged = context.coordinator.maximumNumberOfLines != maxLines
        let textChanged =
            context.coordinator.runs != runs || context.coordinator.fontSize != fontSize
            || context.coordinator.textColor != textColor || context.coordinator.headingColor != headingColor
            || context.coordinator.quoteColor != quoteColor || context.coordinator.linkColor != linkColor
            || context.coordinator.mentions != mentions || context.coordinator.senderPrefix != senderPrefix
            || context.coordinator.senderLinkable != (onOpenSender != nil) || context.coordinator.suffix != suffix
        if textChanged || limitChanged || context.coordinator.lastLine !== lastLine {
            context.coordinator.lastLine = lastLine
            lastLine?.clear()
            context.coordinator.sizes = [:]
            context.coordinator.singleLine = nil
        }
        context.coordinator.onOpenURL = onOpenURL
        context.coordinator.onOpenSender = onOpenSender
        view.menuCommands = menuCommands
        view.isCovered = context.environment.isCovered
        if limitChanged {
            view.textContainer?.maximumNumberOfLines = maxLines
            view.textContainer?.lineBreakMode = lineLimit == nil ? .byWordWrapping : .byTruncatingTail
            context.coordinator.maximumNumberOfLines = maxLines
        }
        if textChanged {
            let attributed = NSMutableAttributedString(
                attributedString: Self.attributed(
                    runs, fontSize: fontSize, textColor: textColor, headingColor: headingColor,
                    quoteColor: quoteColor, linkColor: linkColor, mentions: mentions))
            var prefixLength = 0
            if let senderPrefix {
                let style =
                    (attributed.length > 0
                        ? attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil)
                    ?? MessageBlocks.paragraph(
                        quote: false, list: 0, code: false, marker: 0, heading: false, fontSize: fontSize,
                        lineSpacing: MessageBlocks.readingLineSpacing(fontSize))
                var nameAttributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .foregroundColor: senderPrefix.color,
                    .paragraphStyle: style,
                ]
                if onOpenSender != nil { nameAttributes[.link] = Self.senderURL }
                let prefix = NSMutableAttributedString(string: senderPrefix.name, attributes: nameAttributes)
                prefix.append(
                    NSAttributedString(
                        string: "  ",
                        attributes: [.font: NSFont.systemFont(ofSize: fontSize), .paragraphStyle: style]))
                prefixLength = prefix.length
                attributed.insert(prefix, at: 0)
            }
            if let suffix {
                attributed.append(suffix)
                PillLayoutManager.makeRoom(
                    attributed, in: NSRange(location: attributed.length - suffix.length, length: suffix.length))
            }
            let oldText = view.string as NSString
            let oldPrefix = min(view.senderPrefixLength, oldText.length)
            let newText = attributed.string as NSString
            let sameBody = oldText.substring(from: oldPrefix) == newText.substring(from: prefixLength)
            let delta = prefixLength - oldPrefix
            let selection: [NSValue] =
                if sameBody {
                    view.selectedRanges.map { value in
                        let range = value.rangeValue
                        if range.length == 0 { return NSValue(range: NSRange(location: 0, length: 0)) }
                        let start = min(max(0, range.location + delta), newText.length)
                        let length = min(range.length, newText.length - start)
                        return NSValue(range: NSRange(location: start, length: length))
                    }
                } else {
                    [NSValue(range: NSRange(location: 0, length: 0))]
                }
            view.senderPrefixLength = prefixLength
            view.textStorage?.setAttributedString(attributed)
            view.selectedRanges = selection
            context.coordinator.runs = runs
            context.coordinator.fontSize = fontSize
            context.coordinator.textColor = textColor
            context.coordinator.headingColor = headingColor
            context.coordinator.quoteColor = quoteColor
            context.coordinator.linkColor = linkColor
            context.coordinator.mentions = mentions
            context.coordinator.senderPrefix = senderPrefix
            context.coordinator.senderLinkable = onOpenSender != nil
            context.coordinator.suffix = suffix
        }
        if textChanged || limitChanged { view.timelineRow?.groundChanged() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MessageTextView, context: Context) -> CGSize? {
        let isProbe = proposal.width == nil
        let width = max(1, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? Self.fallbackWidth)
        let layoutWidth = LastLine.layoutWidth(width)
        let line = CGFloat(ceil(fontSize + 3))
        // Stacks probe with a zero width; laying text out a glyph per line would be the costliest layout of all.
        guard layoutWidth >= fontSize * 2 else { return CGSize(width: width, height: line) }
        // Check cached widths and single-line short-circuit BEFORE mutating the text container, so SwiftUI probes and
        // live resizes never invalidate glyph layout or flash text selection highlights.
        if let size = context.coordinator.sizes[layoutWidth] {
            return CGSize(width: width, height: size.height)
        }
        if let single = context.coordinator.singleLine, layoutWidth >= single.minWidth {
            let size = CGSize(width: width, height: single.height)
            context.coordinator.sizes[layoutWidth] = size
            lastLine?[layoutWidth] = single.end
            return size
        }
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else {
            return CGSize(width: width, height: fontSize + 4)
        }
        let previousWidth = container.containerSize.width
        let liveWidth = floor(nsView.bounds.width)
        let restoreLive = isProbe && liveWidth > 0 && previousWidth == liveWidth && liveWidth != layoutWidth
        if previousWidth != layoutWidth {
            nsView.isMeasuring = true
            container.containerSize = NSSize(width: layoutWidth, height: CGFloat.greatestFiniteMagnitude)
            nsView.isMeasuring = false
            if !restoreLive { nsView.needsLayout = true }
        }
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let height = max(line, ceil(used.height))
        let size = CGSize(width: width, height: height)
        context.coordinator.sizes[layoutWidth] = size
        var end: LastLine.End?
        if layout.numberOfGlyphs > 0 {
            let last = layout.lineFragmentUsedRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
            end = LastLine.End(x: last.maxX, up: height - last.midY)
        }
        lastLine?[layoutWidth] = end
        // Plain single-line text stays the exact same height at any wider column width without re-running TextKit.
        if context.coordinator.maximumNumberOfLines == 0,
            let storage = nsView.textStorage, storage.length > 0, !storage.string.contains("\n"),
            storage.attribute(.codeBlock, at: 0, effectiveRange: nil) == nil,
            used.maxX + 4 < layoutWidth, layout.numberOfGlyphs > 0
        {
            var firstLine = NSRange()
            _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
            if let end, NSMaxRange(firstLine) >= layout.numberOfGlyphs {
                context.coordinator.singleLine = (minWidth: ceil(used.maxX) + 4, height: height, end: end)
            }
        }
        if restoreLive {
            nsView.isMeasuring = true
            container.containerSize = NSSize(width: previousWidth, height: CGFloat.greatestFiniteMagnitude)
            nsView.isMeasuring = false
        }
        return size
    }

    func makeCoordinator() -> Coordinator { Coordinator(onOpenURL: onOpenURL) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var runs: [MessageBodyRun]?
        var fontSize: Double?
        var textColor: NSColor?
        var headingColor: NSColor?
        var quoteColor: NSColor?
        var linkColor: NSColor?
        var mentions: MentionPalette?
        var senderPrefix: InlineSenderPrefix?
        var senderLinkable = false
        var maximumNumberOfLines: Int?
        var suffix: NSAttributedString?
        /// Laid-out sizes by width for the current text; a timeline row is measured at one or two widths, many times.
        var sizes: [CGFloat: CGSize] = [:]
        /// When the message fits on a single unwrapped line, any width at or above `minWidth` has this exact height.
        var singleLine: (minWidth: CGFloat, height: CGFloat, end: LastLine.End)?
        var lastLine: LastLine?
        var onOpenURL: (URL) -> Void
        var onOpenSender: (() -> Void)?
        init(onOpenURL: @escaping (URL) -> Void) { self.onOpenURL = onOpenURL }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let source = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
            if source == NativeSelectableMessageText.senderURL.absoluteString {
                onOpenSender?()
                return true
            }
            if let url = MessageBodyRenderer.safeLink(source) { onOpenURL(url) }
            return true
        }
    }

    static func attributed(
        _ runs: [MessageBodyRun], fontSize: Double, textColor: NSColor, headingColor: NSColor? = nil,
        quoteColor: NSColor? = nil, linkColor: NSColor, mentions: MentionPalette? = nil
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        let lineSpacing = MessageBlocks.readingLineSpacing(fontSize)
        var paragraph = NSParagraphStyle()
        var lineStart = true
        var hasCodeBlock = false
        var hasPill = false
        var markerSpaces: [NSRange] = []
        var hasParagraphBreak = false
        for run in runs {
            let base = run.block.heading > 0 ? MessageBlocks.headingSize(run.block.heading, fontSize) : fontSize
            let size = run.style.contains(.code) ? max(10, base * 0.89) : base
            let isBold = run.style.contains(.bold)
            let isItalic = run.style.contains(.italic)
            let weight: NSFont.Weight =
                isBold && !isItalic ? .bold : (run.mention != nil && !isItalic ? .medium : .regular)
            var font =
                run.style.contains(.code)
                ? NSFont.monospacedSystemFont(ofSize: size, weight: isBold && !isItalic ? .bold : .regular)
                : NSFont.systemFont(ofSize: size, weight: weight)
            if isItalic {
                var traits = font.fontDescriptor.symbolicTraits
                if isBold { traits.insert(.bold) }
                traits.insert(.italic)
                font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: size) ?? font
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            if run.block.heading > 0 {
                if let headingColor { attributes[.foregroundColor] = headingColor }
            }
            if run.block.quote > 0, let quoteColor {
                attributes[.foregroundColor] = textColor.blended(withFraction: 0.6, of: quoteColor) ?? quoteColor
            }
            if run.style.contains(.strike) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if run.style.contains(.underline) { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.block.code {
                hasCodeBlock = true
                attributes[.codeBlock] = textColor.withAlphaComponent(0.04)
            } else if run.style.contains(.code) {
                hasPill = true
                attributes[.codeSpan] = textColor.withAlphaComponent(0.09)
            }
            if run.block.quote > 0 { attributes[.quoteBar] = textColor.withAlphaComponent(0.18) }
            if let link = run.link.flatMap({ MessageBodyRenderer.safeLink($0.absoluteString) }) {
                attributes[.link] = link
                attributes[.foregroundColor] = linkColor
            }
            if let mention = run.mention, let mentions {
                let own = mention == mentions.me || mention == "@room"
                attributes[.foregroundColor] = own ? mentions.ownText : mentions.text
                attributes[.underlineStyle] = nil
                hasPill = true
                attributes[.mentionPill] = own ? mentions.ownFill : mentions.fill
            }
            let style = { (marker: CGFloat) in
                MessageBlocks.paragraph(
                    quote: run.block.quote > 0, list: run.block.list, code: run.block.code, marker: marker,
                    heading: run.block.heading > 0 && result.length > 0, fontSize: fontSize, lineSpacing: lineSpacing)
            }
            if run.marker {
                // The marker and its space end at the list indent, so bullets and numbers sit the same distance from
                // their text, and a wrapped line starts under the item's first word.
                let marker = MessageBlocks.marker(run.text, attributes: attributes)
                paragraph = style(marker.size().width)
                marker.addAttribute(
                    .paragraphStyle, value: paragraph, range: NSRange(location: 0, length: marker.length))
                result.append(marker)
                markerSpaces.append(NSRange(location: result.length - 1, length: 1))
                lineStart = false
                continue
            }
            if lineStart { paragraph = style(0) }
            attributes[.paragraphStyle] = paragraph
            if run.endsParagraph { attributes[.paragraphEnd] = true }
            // The run's later lines are lines of their own, which never start with a marker.
            let text = run.text as NSString
            let firstBreak = text.range(of: "\n")
            if !hasParagraphBreak,
                firstBreak.location != NSNotFound || run.text.unicodeScalars.contains(where: Self.isParagraphBreak)
            {
                hasParagraphBreak = true
            }
            let head = firstBreak.location == NSNotFound ? text.length : NSMaxRange(firstBreak)
            result.append(NSAttributedString(string: text.substring(to: head), attributes: attributes))
            if head < text.length {
                paragraph = style(0)
                attributes[.paragraphStyle] = paragraph
                result.append(NSAttributedString(string: text.substring(from: head), attributes: attributes))
            }
            lineStart = run.text.hasSuffix("\n")
        }
        let all = NSRange(location: 0, length: result.length)
        if hasCodeBlock { MessageBlocks.padCodeBlocks(result, in: all, fontSize: fontSize) }
        if hasParagraphBreak {
            MessageBlocks.spaceLines(result, in: all, fontSize: fontSize)
            MessageBlocks.shrinkBlankLines(result, fontSize: fontSize)
        }
        if hasPill {
            PillLayoutManager.makeRoom(result, in: all)
            // The room before an item's text is the marker's own, and its wrapped lines are indented by it.
            for space in markerSpaces { result.removeAttribute(.kern, range: space) }
        }
        return result
    }

    private static func isParagraphBreak(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{0085}" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }
}

class MessageTextView: NSTextView {
    var menuCommands: () -> [MessageMenuCommand] = { [] }
    /// UTF-16 length of the compact inline sender prefix ("Name  "), excluded when copying body text.
    var senderPrefixLength = 0

    /// Watches for clicks elsewhere while this has the keyboard, and with it the selection.
    private var clicks: Any?

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        // Most of the window takes no focus, so AppKit alone would leave the selection through a click there.
        clicks =
            clicks
            ?? NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.clicked(event)
                return event
            }
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        clicks.map(NSEvent.removeMonitor)
        clicks = nil
        // AppKit would keep it, gray, next to one made in another message.
        setSelectedRange(NSRange(location: 0, length: 0))
        return true
    }

    private func clicked(_ event: NSEvent) {
        // A click that brings the window forward, opens a menu or scrolls leaves the selection to be copied.
        guard let window, event.window === window, window.isKeyWindow, !event.modifierFlags.contains(.control),
            let hit = window.contentView?.superview?.hitTest(event.locationInWindow), hit !== self,
            !(hit is NSScroller)
        else { return }
        window.makeFirstResponder(nil)
    }

    func copyableText(for range: NSRange) -> String {
        let text = string as NSString
        let prefix = min(senderPrefixLength, text.length)
        if range.length == 0 { return text.substring(from: prefix) }
        let end = min(NSMaxRange(range), text.length)
        guard range.location < end else { return "" }
        let start = (prefix > 0 && range.location < prefix && end > prefix) ? prefix : range.location
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    override func copy(_ sender: Any?) {
        guard senderPrefixLength > 0 else { return super.copy(sender) }
        let range = selectedRange()
        guard range.location != NSNotFound, range.length > 0 else { return super.copy(sender) }
        let copied = copyableText(for: range)
        guard !copied.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copied, forType: .string)
    }

    /// What its lines take up of it. A reused view's `usedRect` can still be as wide as the text it showed before.
    var usedFrame: NSRect {
        guard let layoutManager, let textContainer else { return .zero }
        var lines = NSRect.null
        layoutManager.enumerateLineFragments(forGlyphRange: layoutManager.glyphRange(for: textContainer)) {
            _, used, _, _, _ in lines = lines.union(used)
        }
        return lines.isNull ? .zero : lines.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// Whether any laid-out line reaches into `rect`, asking only for the lines level with it.
    func hasText(in rect: NSRect) -> Bool {
        guard let layoutManager, let textContainer, bounds.intersects(rect) else { return false }
        let area = rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: area, in: textContainer)
        var found = false
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, stop in
            found = used.intersects(area)
            stop.pointee = ObjCBool(found)
        }
        return found
    }

    /// A message never scrolls the timeline: AppKit asks a resized text view to reveal its selection, which would
    /// pull a resizing conversation away from its newest message.
    override func scrollToVisible(_ rect: NSRect) -> Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    // AppKit drops what a text view has drawn outside the pane, though a row leaving it is still drawn on its way out.
    override var visibleRect: NSRect {
        // Asked even when it isn't the answer: a text view keeps track of what it has to draw as it works this out, and
        // one that came in below the pane unasked stays blank when it's scrolled to.
        let visible = super.visibleRect
        // A table in a message scrolls sideways in a scroll view of its own.
        var pane = enclosingScrollView
        while let inner = pane, !(inner is TimelineScrollView) { pane = inner.enclosingScrollView }
        guard let table = pane?.documentView as? TimelineTableView, table.moves else { return visible }
        return NSUnionRect(visible, NSIntersectionRect(bounds, convert(table.visibleRect, from: table)))
    }

    /// True while `sizeThatFits` temporarily adjusts the text container width, preventing re-entrant frame syncs.
    var isMeasuring = false

    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width { needsDisplay = true }
        if newSize != frame.size { timelineRow?.groundChanged() }
        super.setFrameSize(newSize)
        syncContainerWidth()
    }

    override func layout() {
        super.layout()
        syncContainerWidth()
    }

    private func syncContainerWidth() {
        guard !isMeasuring, let container = textContainer, !container.widthTracksTextView else { return }
        let target = floor(bounds.width)
        guard target > 0, container.containerSize.width != target else { return }
        container.containerSize = NSSize(width: target, height: CGFloat.greatestFiniteMagnitude)
    }

    // AppKit hands the text view the pointer across its whole visible rect, including where SwiftUI draws a control
    // on top of it (the hover toolbar, a toast, or an in-window modal), so the I-beam applies only when uncovered and
    // under the pointer.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            syncCoveredCursor()
        }
    }
    var effectivelyCovered: Bool {
        isCovered
            // A table's own scroll view may be between.
            || sequence(first: enclosingScrollView, next: { $0?.enclosingScrollView }).prefix { $0 != nil }
                .contains { ($0 as? TimelineScrollView)?.isCovered == true }
    }
    func syncCoveredCursor() {
        if effectivelyCovered {
            pointerOverText = false
            underlineMention(at: nil)
            if NSCursor.current == .iBeam { NSCursor.arrow.set() }
        }
        window?.invalidateCursorRects(for: self)
    }
    private var pointerOverText: Bool?
    override func resetCursorRects() {
        guard !effectivelyCovered else { return }
        super.resetCursorRects()
    }
    override func cursorUpdate(with event: NSEvent) {
        guard !effectivelyCovered else {
            pointerOverText = false
            return
        }
        pointerOverText = isUnderPointer(event)
        if pointerOverText == true { super.cursorUpdate(with: event) } else { NSCursor.arrow.set() }
    }
    override func mouseMoved(with event: NSEvent) {
        guard !effectivelyCovered else {
            pointerOverText = false
            underlineMention(at: nil)
            return
        }
        super.mouseMoved(with: event)
        underlineMention(at: event)
        let over = isUnderPointer(event)
        guard over != pointerOverText else { return }
        pointerOverText = over
        (over ? NSCursor.iBeam : NSCursor.arrow).set()
    }

    // Slack underlines the mention or link under the pointer, and only that one.
    private var underlinedMention: NSRange?
    private lazy var exitTracking = NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(exitTracking) { addTrackingArea(exitTracking) }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        underlineMention(at: nil)
    }
    private func underlineMention(at event: NSEvent?) {
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage else { return }
        var mention: NSRange?
        if let event {
            let point = convert(event.locationInWindow, from: nil)
            let glyph = layout.glyphIndex(for: point, in: container)
            var range = NSRange()
            if glyph < layout.numberOfGlyphs,
                layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point)
            {
                let index = layout.characterIndexForGlyph(at: glyph)
                let all = NSRange(location: 0, length: storage.length)
                if storage.attribute(.mentionPill, at: index, longestEffectiveRange: &range, in: all) != nil
                    || storage.attribute(.link, at: index, longestEffectiveRange: &range, in: all) != nil
                {
                    mention = range
                }
            }
        }
        guard mention != underlinedMention else { return }
        if let old = underlinedMention {
            let valid = NSIntersectionRange(old, NSRange(location: 0, length: storage.length))
            layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: valid)
        }
        if let mention {
            layout.addTemporaryAttribute(
                .underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: mention)
        }
        underlinedMention = mention
    }

    private func isUnderPointer(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        return content.hitTest(point)?.isDescendant(of: self) == true
    }

    private var enclosingTimelineCell: TimelineCell? {
        var current = superview
        while let view = current {
            if let cell = view as? TimelineCell { return cell }
            current = view.superview
        }
        return nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = menuCommands()
        if let selection = NativeMessageMenu.selectedText(in: enclosingTimelineCell ?? self) {
            return NativeMessageMenu.make(commands: NativeMessageMenu.commands(base, selection: selection))
        }
        if base.isEmpty {
            let whole = copyableText(for: NSRange(location: 0, length: 0))
            return NativeMessageMenu.make(commands: [
                MessageMenuCommand(id: "native-copy-selection", title: "Copy text", isEnabled: !whole.isEmpty) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(whole, forType: .string)
                }
            ])
        }
        return NativeMessageMenu.make(commands: base)
    }
}
