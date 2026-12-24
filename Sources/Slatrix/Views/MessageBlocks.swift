import AppKit

extension NSAttributedString.Key {
    /// The bar beside a quote's lines, which `PillLayoutManager` draws.
    static let quoteBar = NSAttributedString.Key("SlatrixQuoteBar")
    /// The fill behind a code block's lines, which `PillLayoutManager` draws.
    static let codeBlock = NSAttributedString.Key("SlatrixCodeBlock")
    /// On the line break that ends a paragraph, `true`.
    static let paragraphEnd = NSAttributedString.Key("SlatrixParagraphEnd")
}

/// Slack's blocks, shared by messages and the composer: a quote indents past a grey bar, a list item's wrapped lines
/// line up past its marker, and a code block sits on a padded, rounded fill. Sizes follow the font, so zoom scales
/// them.
enum MessageBlocks {
    static func listIndent(_ fontSize: CGFloat) -> CGFloat { fontSize * 1.6 }
    static func quoteIndent(_ fontSize: CGFloat) -> CGFloat { fontSize }
    static func barWidth(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.145 }
    static func codePadding(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.5 }
    /// Line spacing for reading text, shared by timeline and composer: lines of one and a half times the font, on whole
    /// points, so they sit evenly on the pixel grid.
    static func readingLineSpacing(_ fontSize: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize)
        return (fontSize * 1.5).rounded() - (font.ascender - font.descender + font.leading).rounded(.up)
    }
    /// Space after a heading, less than before it, so it belongs to what it heads.
    static func headingSpacing(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.2 }
    /// Space around a list and at a quote's edge.
    static func blockSpacing(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.43 }
    /// Space between a list's items, less than around the list, so it holds together.
    static func itemSpacing(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.14 }
    /// Space after a line break (`\n`) in prose: enough to tell the next line from a wrapped one at a glance.
    static func lineBreakSpacing(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.2 }
    /// Height of the blank line between two paragraphs of prose, which with the line break before it leaves less room
    /// than there is between two messages.
    static func blankLine(_ fontSize: CGFloat) -> CGFloat { fontSize * 0.37 }

    /// h1 and h2 on the macOS title sizes, and h3 to h6 a step above the reading size, scaled from `fontSize`, the
    /// reading size at the current zoom.
    static func headingSize(_ level: Int, _ fontSize: CGFloat) -> CGFloat {
        let role: TextRole = level == 1 ? .title1 : level == 2 ? .title2 : .title3
        return fontSize * role.points / TextRole.reading.points
    }

    /// A list marker and the space after it, in `attributes`, with a bullet in a heavier weight so it reads at any
    /// zoom.
    static func marker(_ text: String, attributes: [NSAttributedString.Key: Any]) -> NSMutableAttributedString {
        let marker = NSMutableAttributedString(string: text, attributes: attributes)
        if text.hasPrefix("•"), let font = attributes[.font] as? NSFont {
            marker.addAttribute(
                .font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .heavy),
                range: NSRange(location: 0, length: 1))
        }
        if let font = attributes[.font] as? NSFont, text.hasSuffix(" ") {
            marker.addAttribute(
                .kern, value: font.pointSize * 0.15, range: NSRange(location: marker.length - 1, length: 1))
        }
        return marker
    }

    /// A line's style. `marker`: the width of the list marker the line starts with, which hangs in the indent.
    /// `heading`: the line is a heading below other lines, with a gap above it.
    static func paragraph(
        quote: Bool, list: Int, code: Bool, marker: CGFloat = 0, heading: Bool = false, fontSize: CGFloat,
        lineSpacing: CGFloat
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        if !code {
            style.paragraphSpacing = list > 0 ? blockSpacing(fontSize) : lineBreakSpacing(fontSize)
            style.lineBreakStrategy = .pushOut
        }
        let indent =
            (quote ? quoteIndent(fontSize) : 0) + CGFloat(list) * listIndent(fontSize)
            + (code ? codePadding(fontSize) : 0)
        // A marker wider than its list's indent pushes the item's text over, clear of what is outside the list.
        style.firstLineHeadIndent = indent - min(marker, listIndent(fontSize))
        style.headIndent = max(indent, style.firstLineHeadIndent + marker)
        if code { style.tailIndent = -codePadding(fontSize) }
        if heading { style.paragraphSpacingBefore = fontSize * Metrics().sp12 / TextRole.reading.points }
        return style
    }

    /// Only a heading's text is larger than the reading size.
    private static func isHeading(_ text: NSAttributedString, at index: Int, fontSize: CGFloat) -> Bool {
        ((text.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize ?? 0) > fontSize
    }

    /// Whether the line starting at `index` is prose, in a quote or not, rather than a list item, heading or code.
    private static func isProse(_ text: NSAttributedString, at index: Int, fontSize: CGFloat) -> Bool {
        let attributes = text.attributes(at: index, effectiveRange: nil)
        let indent = (attributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
        return attributes[.codeBlock] == nil && indent == (attributes[.quoteBar] == nil ? 0 : quoteIndent(fontSize))
            // Only a heading's text is larger than the reading size.
            && ((attributes[.font] as? NSFont)?.pointSize ?? 0) <= fontSize
    }

    /// Sets how far apart the lines in `range` sit, leaving code to `padCodeBlocks`. In prose a line break is a small
    /// step past a wrapped line and a paragraph a larger one; lists, headings and a quote's edges have `blockSpacing`.
    static func spaceLines(_ text: NSMutableAttributedString, in range: NSRange, fontSize: CGFloat) {
        let string = text.string as NSString
        string.enumerateSubstrings(
            in: string.paragraphRange(for: range), options: [.byParagraphs, .substringNotRequired]
        ) { _, _, line, _ in
            guard line.length > 0, text.attribute(.codeBlock, at: line.location, effectiveRange: nil) == nil,
                let style =
                    (text.attribute(.paragraphStyle, at: line.location, effectiveRange: nil)
                    as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
            else { return }
            let next = NSMaxRange(line)
            let quoted = { text.attribute(.quoteBar, at: $0, effectiveRange: nil) != nil }
            let isItem = { (index: Int) -> Bool in
                let attributes = text.attributes(at: index, effectiveRange: nil)
                let indent = (attributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
                return attributes[.codeBlock] == nil
                    && indent > (attributes[.quoteBar] == nil ? 0 : quoteIndent(fontSize))
            }
            let spacing =
                if isItem(line.location), next < text.length, isItem(next) {
                    itemSpacing(fontSize)
                } else if isHeading(text, at: line.location, fontSize: fontSize) {
                    headingSpacing(fontSize)
                } else if !isProse(text, at: line.location, fontSize: fontSize)
                    || next < text.length && !isProse(text, at: next, fontSize: fontSize)
                {
                    blockSpacing(fontSize)
                } else if text.attribute(.paragraphEnd, at: next - 1, effectiveRange: nil) != nil
                    || next < text.length && quoted(line.location) != quoted(next)
                {
                    lineBreakSpacing(fontSize) + blankLine(fontSize)
                } else {
                    lineBreakSpacing(fontSize)
                }
            // An unchanged line must not count as edited, or the caret jumps to its end.
            guard style.paragraphSpacing != spacing else { return }
            style.paragraphSpacing = spacing
            text.addAttribute(.paragraphStyle, value: style, range: line)
        }
    }

    /// Shrinks each blank line between paragraphs to a small gap, as Slack spaces them, keeping the text as written so
    /// a copy still has its blank lines. Code blocks keep theirs.
    static func shrinkBlankLines(_ text: NSMutableAttributedString, fontSize: CGFloat) {
        let string = text.string as NSString
        string.enumerateSubstrings(
            in: NSRange(location: 0, length: string.length), options: [.byParagraphs, .substringNotRequired]
        ) { _, line, enclosing, _ in
            guard line.length == 0, enclosing.length > 0,
                text.attribute(.codeBlock, at: enclosing.location, effectiveRange: nil) == nil,
                let style =
                    (text.attribute(.paragraphStyle, at: enclosing.location, effectiveRange: nil)
                    as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
            else { return }
            let next = NSMaxRange(enclosing)
            let prose =
                isProse(text, at: enclosing.location, fontSize: fontSize)
                && (next >= text.length || isProse(text, at: next, fontSize: fontSize))
            let height = prose ? blankLine(fontSize) : fontSize * 0.5
            style.lineSpacing = 0
            style.paragraphSpacing = 0
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            text.addAttribute(.paragraphStyle, value: style, range: enclosing)
        }
    }

    /// Pads the first and last lines of each code block in `range`, inside its fill.
    static func padCodeBlocks(_ text: NSMutableAttributedString, in range: NSRange, fontSize: CGFloat) {
        let string = text.string as NSString
        string.enumerateSubstrings(
            in: string.paragraphRange(for: range), options: [.byParagraphs, .substringNotRequired]
        ) { _, _, paragraph, _ in
            guard paragraph.length > 0, text.attribute(.codeBlock, at: paragraph.location, effectiveRange: nil) != nil,
                let style =
                    (text.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil)
                    as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
            else { return }
            let end = NSMaxRange(paragraph)
            let first =
                paragraph.location == 0
                || text.attribute(.codeBlock, at: paragraph.location - 1, effectiveRange: nil) == nil
            let last = end >= text.length || text.attribute(.codeBlock, at: end, effectiveRange: nil) == nil
            let before = first ? codePadding(fontSize) : 0
            let after = last ? codePadding(fontSize) : 0
            // An unchanged block must not count as edited, or the caret jumps to its end.
            guard style.paragraphSpacingBefore != before || style.paragraphSpacing != after else { return }
            style.paragraphSpacingBefore = before
            style.paragraphSpacing = after
            text.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
    }

    /// A quote's bar or a code block's fill beside or behind `lines`, the union of the block's line fragments.
    /// `trailingSpacing` is the spacing TextKit actually appended to the final line fragment (zero on a final line with
    /// no following paragraph or on an empty composer line).
    static func draw(
        _ key: NSAttributedString.Key, color: NSColor, lines: NSRect, style: NSParagraphStyle?, fontSize: CGFloat,
        trailingSpacing: CGFloat = 0
    ) {
        let height = max(1, lines.height - trailingSpacing)
        if key == .codeBlock {
            let padding = style.map { -$0.tailIndent } ?? codePadding(fontSize)
            let left = (style?.headIndent ?? padding) - padding
            let path = NSBezierPath(
                roundedRect: NSRect(
                    x: lines.minX + left + 0.5, y: lines.minY + 0.5, width: max(1, lines.width - left - 1),
                    height: height - 1),
                xRadius: padding * 0.6, yRadius: padding * 0.6)
            color.setFill()
            path.fill()
            // The border is the fill, stronger.
            color.withAlphaComponent(min(1, color.alphaComponent * 4)).setStroke()
            path.stroke()
        } else {
            let width = barWidth(fontSize)
            color.setFill()
            NSBezierPath(
                roundedRect: NSRect(x: lines.minX, y: lines.minY, width: width, height: height),
                xRadius: width / 2, yRadius: width / 2
            ).fill()
        }
    }
}

extension PillLayoutManager {
    /// Quote bars and code block fills, under the pills and the text.
    func drawBlocks(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let all = NSRange(location: 0, length: storage.length)
        let text = storage.string as NSString
        for key in [NSAttributedString.Key.codeBlock, .quoteBar] {
            storage.enumerateAttribute(key, in: characters) { value, range, _ in
                guard let color = value as? NSColor else { return }
                var block = NSRange()
                _ = storage.attribute(key, at: range.location, longestEffectiveRange: &block, in: all)
                var lines = NSRect.null
                var lastFragment = NSRect.zero
                var lastUsed = NSRect.zero
                var lastGlyphRange = NSRange(location: 0, length: 0)
                enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: block, actualCharacterRange: nil)) {
                    fragment, used, _, glyphRange, _ in
                    lines = lines.union(fragment)
                    lastFragment = fragment
                    lastUsed = used
                    lastGlyphRange = glyphRange
                }
                guard !lines.isNull else { return }
                let style =
                    storage.attribute(.paragraphStyle, at: block.location, effectiveRange: nil)
                    as? NSParagraphStyle
                let font = storage.attribute(.font, at: block.location, effectiveRange: nil) as? NSFont
                let endsWithNewline: Bool =
                    if lastGlyphRange.length > 0 {
                        text.character(
                            at: min(storage.length - 1, characterIndexForGlyph(at: NSMaxRange(lastGlyphRange) - 1)))
                            == 0x0A
                    } else { false }
                let hasTrailingLineSpacing = NSMaxRange(lastGlyphRange) < numberOfGlyphs || endsWithNewline
                let trailingParagraphSpacing = key == .codeBlock ? 0 : max(0, lastFragment.height - lastUsed.height)
                let trailingSpacing =
                    trailingParagraphSpacing + (hasTrailingLineSpacing ? (style?.lineSpacing ?? 0) : 0)
                MessageBlocks.draw(
                    key, color: color, lines: lines.offsetBy(dx: origin.x, dy: origin.y),
                    style: style, fontSize: font?.pointSize ?? NSFont.systemFontSize,
                    trailingSpacing: trailingSpacing)
            }
        }
    }
}
