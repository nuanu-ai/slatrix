import AppKit
import SwiftUI
import Testing

@testable import Slatrix

@MainActor
struct NativeMessageTextTests {
    private let link = URL(string: "https://example.org/message")!
    private var text: NSAttributedString {
        NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "Bold", style: .bold), MessageBodyRun(text: "Italic", style: .italic),
                MessageBodyRun(text: "Code", style: [.bold, .code]),
                MessageBodyRun(text: "Strike", style: [.strike, .underline]), MessageBodyRun(text: "Link", link: link),
                MessageBodyRun(text: "Unsafe", link: URL(string: "file:///private/fixture")),
                MessageBodyRun(text: "\n› Quote\n• Item"),
            ], fontSize: 15, textColor: .labelColor, linkColor: .systemBlue)
    }
    private func traits(at position: Int) -> NSFontDescriptor.SymbolicTraits? {
        (text.attribute(.font, at: position, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits
    }

    @Test("Run text, including quotes and list markers, is kept as is")
    func keepsText() {
        #expect(text.string == "BoldItalicCodeStrikeLinkUnsafe\n› Quote\n• Item")
    }

    // capability: message.rich-text
    @Test("Bold and italic runs get bold and italic fonts")
    func emphasis() {
        #expect(traits(at: 0)?.contains(.bold) == true)
        #expect(traits(at: 4)?.contains(.italic) == true)
    }

    @Test("Code is monospaced and keeps nested bold")
    func code() {
        #expect(traits(at: 10)?.contains(.monoSpace) == true)
        #expect(traits(at: 10)?.contains(.bold) == true)
    }

    @Test("Strikethrough and underline are both applied")
    func strikeAndUnderline() {
        #expect(text.attribute(.strikethroughStyle, at: 14, effectiveRange: nil) as? Int == 1)
        #expect(text.attribute(.underlineStyle, at: 14, effectiveRange: nil) as? Int == 1)
    }

    @Test("A safe link is clickable in the link color without an underline, and a file link is not")
    func links() {
        #expect(text.attribute(.link, at: 20, effectiveRange: nil) as? URL == link)
        #expect(text.attribute(.foregroundColor, at: 20, effectiveRange: nil) as? NSColor == .systemBlue)
        #expect(text.attribute(.underlineStyle, at: 20, effectiveRange: nil) == nil)
        #expect(text.attribute(.link, at: 24, effectiveRange: nil) == nil)
    }

    @Test("A link is underlined only while the pointer is over it")
    func linkHover() throws {
        let view = MessageTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        view.textStorage?.setAttributedString(
            NativeSelectableMessageText.attributed(
                [MessageBodyRun(text: "Read "), MessageBodyRun(text: "the notes", link: link)], fontSize: 15,
                textColor: .labelColor, linkColor: .systemBlue))
        let window = offscreenWindow(NSSize(width: 400, height: 40))
        defer { window.close() }
        window.contentView = view
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        layout.ensureLayout(for: container)
        func move(toCharacter index: Int) throws {
            let glyph = layout.glyphIndexForCharacter(at: index)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let point = view.convert(
                NSPoint(x: rect.midX + view.textContainerOrigin.x, y: rect.midY + view.textContainerOrigin.y), to: nil)
            view.mouseMoved(
                with: try #require(
                    NSEvent.mouseEvent(
                        with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        }
        func underlined(_ index: Int) -> Bool {
            layout.temporaryAttribute(.underlineStyle, atCharacterIndex: index, effectiveRange: nil) != nil
        }
        try move(toCharacter: 7)
        #expect(underlined(7) && underlined(5) && !underlined(2))
        try move(toCharacter: 1)
        #expect(!underlined(7))
    }

    @Test("Text measurement cache survives unchanged updates and clears when lineLimit or text changes")
    func sizeCacheSurvivesUnchangedUpdates() async throws {
        struct Host: View {
            var runs: [MessageBodyRun]
            var lineLimit: Int?
            var tick: Int
            var body: some View {
                NativeSelectableMessageText(
                    runs: runs, fontSize: 14, textColor: .labelColor, linkColor: .systemBlue,
                    menuCommands: { [] }, onOpenURL: { _ in }
                )
                .lineLimit(lineLimit)
                .accessibilityIdentifier("\(tick)")
            }
        }
        let longRuns = [MessageBodyRun(text: String(repeating: "Wrapping message text across lines. ", count: 12))]
        let window = offscreenWindow(NSSize(width: 320, height: 300))
        defer {
            window.contentView = nil
            window.close()
        }
        let hosting = NSHostingView(rootView: Host(runs: longRuns, lineLimit: nil, tick: 0))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        func findTextView(_ view: NSView) -> MessageTextView? {
            if let text = view as? MessageTextView { return text }
            for child in view.subviews { if let found = findTextView(child) { return found } }
            return nil
        }
        let textView = try #require(findTextView(hosting))
        let coordinator = try #require(textView.delegate as? NativeSelectableMessageText.Coordinator)
        let sentinel = CGSize(width: 999, height: 999)
        coordinator.sizes[999] = sentinel

        // An unrelated parent redraw keeps the cached layout sizes intact.
        hosting.rootView = Host(runs: longRuns, lineLimit: nil, tick: 1)
        hosting.layoutSubtreeIfNeeded()
        #expect(coordinator.sizes[999] == sentinel)

        // Changing lineLimit invalidates cached sizes and shrinks the laid-out height.
        let unlimitedHeight = hosting.fittingSize.height
        hosting.rootView = Host(runs: longRuns, lineLimit: 1, tick: 2)
        hosting.layoutSubtreeIfNeeded()
        #expect(coordinator.sizes[999] == nil)
        #expect(hosting.fittingSize.height < unlimitedHeight)
    }

    // capability: message.mention-pills
    @Test("A mention of someone else is a blue pill; one of you, or of the room, is yellow; none is underlined")
    func mentionPills() {
        let profile = URL(string: "https://matrix.to/#/@alice:example.org")!
        let pills = MentionPalette(
            me: "@me:example.org", text: .systemBlue, fill: .systemTeal, ownText: .systemBrown, ownFill: .systemYellow)
        let text = NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "@Alice", link: profile, mention: "@alice:example.org"),
                MessageBodyRun(text: " "), MessageBodyRun(text: "@Me", mention: "@me:example.org"),
                MessageBodyRun(text: " "), MessageBodyRun(text: "@room", mention: "@room"),
            ], fontSize: 15, textColor: .labelColor, linkColor: .systemBlue, mentions: pills)
        #expect(text.attribute(.mentionPill, at: 0, effectiveRange: nil) as? NSColor == .systemTeal)
        #expect(text.attribute(.mentionPill, at: 7, effectiveRange: nil) as? NSColor == .systemYellow)
        #expect(text.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor == .systemBrown)
        #expect(text.attribute(.mentionPill, at: 11, effectiveRange: nil) as? NSColor == .systemYellow)
        #expect(text.attribute(.mentionPill, at: 6, effectiveRange: nil) == nil)
        #expect(text.attribute(.link, at: 0, effectiveRange: nil) as? URL == profile)
        #expect(text.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil)
        let mentionFont = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let plainFont = NSFont.systemFont(ofSize: 15, weight: .regular)
        let mediumFont = NSFont.systemFont(ofSize: 15, weight: .medium)
        #expect(mentionFont == mediumFont && mentionFont != plainFont)

        // Pill geometry: 5 pt-scaled radius, tight edge before punctuation, and gap between adjacent pills.
        let punctuated = laidOut([
            MessageBodyRun(text: "Hi "), mention("Alice"), MessageBodyRun(text: ": "), mention("Bob"),
            MessageBodyRun(text: " "), mention("Cara"),
        ])
        let layout = punctuated.layoutManagers[0] as! PillLayoutManager
        let found = layout.pills(forCharacterRange: NSRange(location: 0, length: punctuated.length))
        #expect(found.count == 3)
        let aliceGlyphs = glyphs(punctuated, (punctuated.string as NSString).range(of: "@Alice"))
        let colonGlyphs = glyphs(punctuated, (punctuated.string as NSString).range(of: ":"))
        #expect(found[0].radius > 15 * 4.5 / 14)
        #expect(found[0].rect.maxX < colonGlyphs.midX)
        #expect((aliceGlyphs.minX - found[0].rect.minX) > (found[0].rect.maxX - aliceGlyphs.maxX))
        #expect(found[1].rect.maxX < found[2].rect.minX)
    }

    private func style(_ text: NSAttributedString, at index: Int) -> NSParagraphStyle? {
        text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle
    }

    /// Where the glyph for `character` lands once `text` is laid out `width` points wide.
    private func positions(_ text: NSAttributedString, width: CGFloat) -> (Int) -> NSPoint {
        let storage = NSTextStorage(attributedString: text)
        let layout = PillLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return { character in
            _ = storage  // A layout manager holds its storage weakly.
            let glyph = layout.glyphIndexForCharacter(at: character)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return NSPoint(x: line.minX + layout.location(forGlyphAt: glyph).x, y: line.minY)
        }
    }

    @Test("Headings step down in size from h1 to h3, all above the body, and h4 to h6 share h3's size")
    func headings() throws {
        let runs = MessageBodyRenderer().render(
            body: "", formattedBody: "<h1>A</h1><h2>B</h2><h3>C</h3><h4>D</h4><h6>E</h6><p>f</p>"
        ).runs
        let text = NativeSelectableMessageText.attributed(
            runs, fontSize: 14, textColor: .labelColor, linkColor: .systemBlue)
        let sizes = try ["A", "B", "C", "D", "E", "f"].map { letter in
            let font =
                text.attribute(
                    .font, at: (text.string as NSString).range(of: letter).location, effectiveRange: nil) as? NSFont
            return try #require(font).pointSize
        }
        #expect(sizes[0] > sizes[1] && sizes[1] > sizes[2] && sizes[2] > sizes[5])
        #expect(sizes[3] == sizes[2] && sizes[4] == sizes[2])
    }

    @Test("A paragraph is a small gap however it was written; a list holds together, and a heading stays with its text")
    func paragraphGap() {
        /// How far the baseline of the line starting `second` is below that of the one starting `first`.
        func gap(_ html: String, _ first: String, _ second: String) -> CGFloat {
            let text = NativeSelectableMessageText.attributed(
                MessageBodyRenderer().render(body: html, formattedBody: html.contains("<") ? html : nil).runs,
                fontSize: 14, textColor: .labelColor, linkColor: .systemBlue)
            let string = text.string as NSString
            let storage = NSTextStorage(attributedString: text)
            let layout = PillLayoutManager()
            let container = NSTextContainer(size: NSSize(width: 400, height: 10_000))
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            layout.ensureLayout(for: container)
            let baselines = [first, second].map { word in
                let glyph = layout.glyphIndexForCharacter(at: string.range(of: word).location)
                return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                    + layout.location(forGlyphAt: glyph).y
            }
            return baselines[1] - baselines[0]
        }
        let line = gap("One\nTwo", "One", "Two")
        let paragraph = gap("One\n\nTwo", "One", "Two")
        #expect((3...6).contains(paragraph - line))
        #expect(gap("One<br>Two", "One", "Two") == line)
        #expect(abs(gap("<p>One</p><p>Two</p>", "One", "Two") - paragraph) < 0.5)
        let list = "Intro<ul><li>One</li><li>Two</li></ul>Outro"
        let item = gap(list, "One", "Two")
        #expect(gap(list, "Intro", "One") > item + 3 && gap(list, "Two", "Outro") > item + 3)
        let headed = "<p>Intro</p><h3>One</h3><p>Two</p>"
        #expect(gap(headed, "Intro", "One") > gap(headed, "One", "Two") + 3)
        #expect(gap("<pre>One\n\nTwo</pre>", "One", "Two") > gap("<pre>One\nTwo</pre>", "One", "Two") + 14)
    }

    @Test("Prose lines use pushOut line breaking; code blocks keep tight default breaks")
    func lineBreakStrategy() throws {
        let text = NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "First paragraph\nSecond paragraph\n"),
                MessageBodyRun(text: "let a = 1\nlet b = 2\n", style: .code, block: MessageBlock(code: true)),
                MessageBodyRun(text: "Trailing prose"),
            ], fontSize: 14, textColor: .labelColor, linkColor: .systemBlue)
        let normal = try #require(style(text, at: 0))
        #expect(normal.lineBreakStrategy == .pushOut)

        let codeStart = (text.string as NSString).range(of: "let a = 1").location
        let codeFirst = try #require(style(text, at: codeStart))
        #expect(codeFirst.paragraphSpacing == 0)
        #expect(codeFirst.lineBreakStrategy == [])
    }

    @Test("A single-line quote draws its bar across the full line height down past the baseline")
    func singleLineQuoteBarCoversFullLineHeight() throws {
        let storage = laidOut([MessageBodyRun(text: "Quoted line", block: MessageBlock(quote: 1))], width: 300)
        let layout = try #require(storage.layoutManagers.first as? PillLayoutManager)
        let size = NSSize(width: 300, height: 40)
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        context.cgContext.translateBy(x: 0, y: size.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        layout.drawBlocks(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs), at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        let barColumn = Int(MessageBlocks.barWidth(15) / 2)
        let paintedY = (0..<Int(size.height)).filter { y in
            (rep.colorAt(x: barColumn, y: y)?.alphaComponent ?? 0) > 0.05
        }
        let barHeight = (paintedY.last ?? 0) - (paintedY.first ?? 0) + 1
        let font = try #require(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(
            CGFloat(barHeight) >= font.ascender,
            "Quote bar height (\(barHeight) px) ended above the baseline (ascender \(font.ascender))")
    }

    @Test("A quote indents past its bar, and the text after it does not")
    func quoteLayout() {
        let text = NativeSelectableMessageText.attributed(
            [MessageBodyRun(text: "said\nthis\n", block: MessageBlock(quote: 1)), MessageBodyRun(text: "after")],
            fontSize: 15, textColor: .labelColor, linkColor: .systemBlue)
        let at = positions(text, width: 400)
        #expect(at(0).x >= MessageBlocks.barWidth(15) * 2 && at(5).x == at(0).x)
        #expect(text.attribute(.quoteBar, at: 9, effectiveRange: nil) is NSColor)
        #expect(at(10).x == 0 && text.attribute(.quoteBar, at: 10, effectiveRange: nil) == nil)
    }

    @Test("A quote sits as far from the text under it as from the text over it")
    func quoteSpacing() throws {
        let body = MessageBodyRenderer().render(
            body: "Intro\n\n> Quote\n\nOutro",
            formattedBody: "<p>Intro</p><blockquote>Quote</blockquote><p>Outro</p>"
        ).runs
        let text = NativeSelectableMessageText.attributed(
            body, fontSize: 14, textColor: .labelColor, linkColor: .systemBlue)
        func space(after word: String) throws -> CGFloat {
            try #require(style(text, at: (text.string as NSString).range(of: word).location)).paragraphSpacing
        }
        #expect(try space(after: "Quote") == space(after: "Intro"))
    }

    @Test("A selection ends as the keyboard goes to another message")
    func selectionFollowsFocus() {
        let window = offscreenWindow(NSSize(width: 400, height: 100))
        defer { window.close() }
        let messages = (0..<2).map { index in
            let view = MessageTextView(frame: NSRect(x: 0, y: CGFloat(index) * 50, width: 400, height: 40))
            view.string = "Some words"
            window.contentView?.addSubview(view)
            return view
        }
        window.makeFirstResponder(messages[0])
        messages[0].setSelectedRange(NSRange(location: 0, length: 4))
        window.makeFirstResponder(messages[1])
        #expect(messages[0].selectedRange().length == 0)
    }

    @Test(
        "A list item's wrapped lines start under its first word, not under its marker, wherever it has code",
        arguments: [nil, 0, 1])
    func listLayout(code: Int?) throws {
        let list = MessageBlock(list: 1)
        let item = String(repeating: "word ", count: 30)
        let text = NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "• ", block: list, marker: true),
                MessageBodyRun(text: "code", style: code == 0 ? .code : [], block: list),
                MessageBodyRun(text: " " + item, block: list),
                MessageBodyRun(text: "code", style: code == 1 ? .code : [], block: list),
            ], fontSize: 15, textColor: .labelColor, linkColor: .systemBlue)
        let at = positions(text, width: 200)
        let wrapped = try #require((2..<text.length).first { at($0).y > at(2).y })
        #expect(at(0).x < at(2).x)
        #expect(abs(at(wrapped).x - at(2).x) < 0.5)
    }

    @Test("A bullet and a number end the same distance before their item's text, which starts at one indent")
    func listMarkers() {
        let list = MessageBlock(list: 1)
        let storage = laidOut([
            MessageBodyRun(text: "• ", block: list, marker: true), MessageBodyRun(text: "one\n", block: list),
            MessageBodyRun(text: "12. ", block: list, marker: true), MessageBodyRun(text: "two", block: list),
        ])
        func at(_ index: Int) -> NSRect { glyphs(storage, NSRange(location: index, length: 1)) }
        let bulletGap = at(2).minX - at(0).maxX
        let numberGap = at(10).minX - at(8).maxX
        #expect(abs(bulletGap - numberGap) < 0.5)
        #expect(at(2).minX == at(10).minX)
    }

    @Test(
        "A number wider than its list's indent pushes the item's text over, wrapped lines too, clear of the quote's bar"
    )
    func wideMarkerInQuote() {
        let item = "one two three four five six seven eight nine ten eleven twelve"
        let runs = MessageBodyRenderer().render(
            body: "", formattedBody: "<blockquote><ol start=\"1000000\"><li>\(item)</li></ol></blockquote>"
        ).runs
        let storage = laidOut(runs, width: 200)
        let text = storage.string as NSString
        let marker = glyphs(storage, text.range(of: "1000000."))
        let first = glyphs(storage, text.range(of: "one"))
        #expect(marker.minX >= MessageBlocks.quoteIndent(15) && first.minX > marker.maxX)
        let layout = storage.layoutManagers[0]
        var line = NSRange()
        layout.lineFragmentRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: &line)
        let wrapped = glyphs(storage, NSRange(location: layout.characterIndexForGlyph(at: line.location), length: 1))
        #expect(wrapped.minY > first.minY && abs(wrapped.minX - first.minX) < 0.5)
    }

    @Test("A code block sits on a padded fill instead of inline code's background")
    func codeBlockLayout() {
        let text = NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "before\n"),
                MessageBodyRun(text: "let x\nlet y\n", style: .code, block: MessageBlock(code: true)),
                MessageBodyRun(text: "after"),
            ], fontSize: 15, textColor: .labelColor, linkColor: .systemBlue)
        let at = positions(text, width: 400)
        #expect(text.attribute(.codeBlock, at: 7, effectiveRange: nil) is NSColor)
        #expect(text.attribute(.backgroundColor, at: 7, effectiveRange: nil) == nil)
        #expect(at(7).x > 0 && at(13).x == at(7).x && at(19).x == 0)
        // Padding above the first line and below the last, none between them.
        #expect((style(text, at: 7)?.paragraphSpacingBefore ?? 0) > 0 && style(text, at: 7)?.paragraphSpacing == 0)
        #expect(style(text, at: 13)?.paragraphSpacingBefore == 0 && (style(text, at: 13)?.paragraphSpacing ?? 0) > 0)
    }

    /// `runs` laid out in a message's text system; the storage owns the layout manager.
    private func laidOut(_ runs: [MessageBodyRun], width: CGFloat = 400, fontSize: Double = 15) -> NSTextStorage {
        let pills = MentionPalette(
            me: nil, text: .systemBlue, fill: .systemTeal, ownText: .systemBrown, ownFill: .systemYellow)
        let storage = NSTextStorage(
            attributedString: NativeSelectableMessageText.attributed(
                runs, fontSize: fontSize, textColor: .labelColor, linkColor: .systemBlue, mentions: pills))
        let layout = PillLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return storage
    }
    private func mention(_ name: String) -> MessageBodyRun {
        MessageBodyRun(text: "@" + name, mention: "@\(name.lowercased()):example.org")
    }
    private func pills(_ storage: NSTextStorage) -> [NSRect] {
        let layout = storage.layoutManagers[0] as! PillLayoutManager
        return layout.pills(forCharacterRange: NSRange(location: 0, length: storage.length)).map(\.rect)
    }
    /// Where the characters in `range` sit on their line, in text container coordinates, as a selection encloses them.
    private func glyphs(_ storage: NSTextStorage, _ range: NSRange) -> NSRect {
        let layout = storage.layoutManagers[0]
        var box = NSRect.null
        layout.enumerateEnclosingRects(
            forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: layout.textContainers[0]
        ) { rect, _ in box = box.union(rect) }
        return box
    }

    @Test(
        "A word beside inline code or a mention, and another pill, keeps a clear gap to it",
        arguments: [11.2, 14, 15.4, 28])
    func pillsLeaveSpaces(fontSize: Double) throws {
        let code = { MessageBodyRun(text: $0, style: .code) }
        let storage = laidOut(
            [
                MessageBodyRun(text: "Set "), code("A"), MessageBodyRun(text: ", "), code("B"),
                MessageBodyRun(text: " and "), code("C"), MessageBodyRun(text: " "), code("D"),
                MessageBodyRun(text: " for "), mention("Alice"), MessageBodyRun(text: " "), mention("Bob"),
                MessageBodyRun(text: " now"),
            ], width: 2_000, fontSize: fontSize)
        let text = storage.string as NSString
        #expect(text == "Set A, B and C D for @Alice @Bob now")
        let words = ["Set", ",", "and", "for", "now"].map { glyphs(storage, text.range(of: $0)) }
        let boxes = (pills(storage) + words).sorted { $0.minX < $1.minX }
        for (left, right) in zip(boxes, boxes.dropFirst()) where left != words[1] && right != words[1] {
            #expect(right.minX - left.maxX > fontSize * 0.19, "\(left) then \(right)")
        }
        let comma = try #require(boxes.firstIndex(of: words[1]))
        #expect(boxes[comma + 1].minX - boxes[comma].maxX > fontSize * 0.19)
    }

    @Test("A mention's pill is as tall beside an emoji or a taller script, or above another line, as on a plain line")
    func pillHeight() throws {
        let plain = try #require(pills(laidOut([MessageBodyRun(text: "Thanks "), mention("Alice")])).first)
        let tall = try #require(pills(laidOut([MessageBodyRun(text: "Thanks 🎉 สวัสดี "), mention("Alice")])).first)
        let above = try #require(pills(laidOut([mention("Alice"), MessageBodyRun(text: "\nThanks")])).first)
        #expect(abs(tall.height - plain.height) < 0.5)
        #expect(abs(above.height - plain.height) < 0.5)
    }

    @Test("A mention that fits on a line moves to the next one whole instead of breaking inside the name")
    func mentionKeepsTogether() throws {
        let name = mention("Евгения Красносельская-Тихомирова")
        let alone = laidOut([name], width: 2_000)
        let width = glyphs(alone, NSRange(location: 0, length: alone.length)).width + 20
        let storage = laidOut([MessageBodyRun(text: "Reviewers this week: "), name], width: width)
        let mentionRange = NSRange(location: 21, length: storage.length - 21)
        #expect(pills(storage).count == 1)
        #expect(glyphs(storage, mentionRange).minX < 1)
    }

    @Test(
        "A line ends where the sense allows: not in a short word of the next one, before a dash or over one last word",
        arguments: [
            ("Возражения пишите в тред", "пишите в"), ("Отчёт готов — смотрите", "Отчёт готов"),
            ("Moved the retro so Lisbon can join us", "Moved the retro so Lisbon can join"),
            ("Вики: https://wiki.example/page", "Вики: https://wiki."),
        ])
    func linesBreakBySense(text: String, fits: String) throws {
        // Just wide enough for `fits`, where the line would end by width alone.
        let whole = laidOut([MessageBodyRun(text: text)], width: 2_000)
        let end = (text as NSString).range(of: fits)
        let width = glyphs(whole, NSRange(location: 0, length: NSMaxRange(end))).width + 1
        let storage = laidOut([MessageBodyRun(text: text)], width: width)
        let layout = try #require(storage.layoutManagers.first)
        var lines: [String] = []
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) {
            _, _, _, range, _ in
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            lines.append((text as NSString).substring(with: characters).trimmingCharacters(in: .whitespaces))
        }
        for line in lines.dropLast() {
            #expect(![" в", "://"].contains { line.hasSuffix($0) }, "\(lines)")
        }
        for line in lines.dropFirst() { #expect(!line.hasPrefix("—"), "\(lines)") }
        #expect(lines.last != "us", "\(lines)")
    }

    @Test("Words that belong on one line still break where they can't fit it")
    func tiedWordsBreakWhenTooWide() throws {
        let storage = laidOut([MessageBodyRun(text: "и достопримечательность")], width: 120)
        let layout = try #require(storage.layoutManagers.first)
        var first = NSRange()
        layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &first)
        #expect(first.length == 2, "The long word starts a line of its own instead of being torn")
    }

    /// `storage`'s glyphs as drawn into a bitmap `size` points large, one pixel a point.
    private func drawn(_ storage: NSTextStorage, _ size: NSSize) throws -> NSBitmapImageRep {
        let layout = try #require(storage.layoutManagers.first)
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        context.cgContext.translateBy(x: 0, y: size.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        layout.drawGlyphs(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs), at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
    private func inked(_ rep: NSBitmapImageRep, x: Range<Int>, y: Range<Int>) -> [Int] {
        x.filter { x in y.contains { y in (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 } }
    }

    @Test("Only a space widens beside a fill: no letter moves, even where many code spans border one accented letter")
    func pillsAddNoKern() {
        let runs = MessageBodyRenderer().render(
            body: "", formattedBody: "a<code>\u{0301}</code>\u{0301}<code>\u{0301}</code> b"
        ).runs
        let text = NativeSelectableMessageText.attributed(
            runs, fontSize: 15, textColor: .labelColor, linkColor: .systemBlue,
            mentions: MentionPalette(
                me: nil, text: .systemBlue, fill: .systemTeal, ownText: .systemBrown, ownFill: .systemYellow))
        var kerned = false
        text.enumerateAttribute(.kern, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            kerned = kerned || value != nil && (text.string as NSString).substring(with: range) != " "
        }
        #expect(!kerned)
    }

    @Test("Inline code too long for a line wraps with its fill and letters inside the column")
    func inlineCodeWraps() throws {
        let code = MessageBodyRun(text: String(repeating: "M", count: 60), style: .code)
        let font = try #require(laidOut([code]).attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let width = 24 * NSAttributedString(string: "M", attributes: [.font: font]).size().width + 1
        let storage = laidOut([code], width: width)
        let found = pills(storage)
        #expect(found.count > 1 && found.allSatisfy { $0.minX >= 0 && $0.maxX <= width + 0.01 })
        let rep = try drawn(storage, NSSize(width: width + 40, height: 160))
        #expect(inked(rep, x: Int(width.rounded(.up))..<Int(width) + 40, y: 0..<160).isEmpty)
    }

    @Test("Inline code in right-to-left text sits on a fill around its letters, clear of the words beside it")
    func inlineCodeRightToLeft() throws {
        let runs = MessageBodyRenderer().render(body: "", formattedBody: "<p>לפני <code>אבג</code> אחרי</p>").runs
        let storage = laidOut(runs)
        let fill = try #require(pills(storage).first)
        let text = storage.string as NSString
        let code = glyphs(storage, text.range(of: "אבג"))
        #expect(fill.minX <= code.minX + 0.01 && fill.maxX >= code.maxX - 0.01)
        for neighbor in [text.range(of: "לפני"), text.range(of: "אחרי")] {
            #expect(!glyphs(storage, neighbor).intersects(fill))
        }

        // A single-glyph RTL code span still detects RTL from its neighbors and keeps the tight edge against punctuation.
        let singleRuns = MessageBodyRenderer().render(body: "", formattedBody: "<p>שלום <code>א</code>. כן</p>").runs
        let singleStorage = laidOut(singleRuns)
        let singleFill = try #require(pills(singleStorage).first)
        let singleText = singleStorage.string as NSString
        let period = glyphs(singleStorage, singleText.range(of: "."))
        let letter = glyphs(singleStorage, singleText.range(of: "א"))
        #expect(singleFill.minX > period.midX)
        #expect((singleFill.maxX - letter.maxX) > (letter.minX - singleFill.minX))
    }

    @Test("A message of only emoji shows them larger than text, but a preview keeps them at text size")
    func emojiSize() throws {
        func size(_ body: String, large: Bool = true) throws -> CGFloat {
            let hosting = NSHostingView(
                rootView: NativeMessageBody(body: body, formattedBody: nil, largeEmoji: large)
                    .environmentObject(AppearanceStore()))
            hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
            hosting.layoutSubtreeIfNeeded()
            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            let text = try #require(views(hosting).compactMap { $0 as? MessageTextView }.first)
            let font = text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            return try #require(font).pointSize
        }
        let reading = Metrics().size(.reading)
        #expect(try size("🎉") > reading)
        #expect(try size("Nice 🎉") == reading)
        #expect(try size("🎉", large: false) == reading)
    }

    @Test("A menu item runs only its own enabled command")
    func menuActions() {
        var ran: [String] = []
        NativeMessageMenuAction(MessageMenuCommand(id: "pin", title: "Pin") { ran.append("second") }).invoke(nil)
        NativeMessageMenuAction(MessageMenuCommand(id: "pin", title: "Pin") { ran.append("first") }).invoke(nil)
        NativeMessageMenuAction(
            MessageMenuCommand(id: "delete", title: "Delete", isEnabled: false) { ran.append("disabled") }
        ).invoke(nil)
        NativeMessageMenuAction(MessageMenuCommand(id: "separator", isSeparator: true) { ran.append("separator") })
            .invoke(nil)
        #expect(ran == ["second", "first"])
    }

    @Test("Laid-out message text stays inside its SwiftUI frame across fractional zoom and incremental resizes")
    func laidOutTextStaysInsideFrame() throws {
        struct RowFixture: View {
            var bodyText: String
            var zoom: CGFloat
            var body: some View {
                let m = Metrics(zoom: zoom)
                HStack(alignment: .top, spacing: m(ConversationGrid.gap(thread: false))) {
                    Circle().frame(width: m.avatar, height: m.avatar)
                    VStack(alignment: .leading, spacing: m.sp2) {
                        Text("Dmitry Ukhanov").font(m.font(.reading, .semibold))
                        NativeMessageBody(body: bodyText, formattedBody: nil)
                        Text("4 replies").font(m.font(.body, .semibold)).padding(.top, m.sp4)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, m.conversationInset(thread: false))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .top)
                .environment(\.metrics, m)
                .environmentObject(AppearanceStore())
            }
        }
        func textView(in view: NSView) -> MessageTextView? {
            if let text = view as? MessageTextView { return text }
            for child in view.subviews { if let found = textView(in: child) { return found } }
            return nil
        }

        let body = """
            Я почти закончил то что планировал для закрытой беты, осталось довести счетчик
            до 4, назвать это закрытой бетой и выпустить.

            Всего 98 изменений с альфы, в основном касаются того, о чем я давно
            планировал - цепочки событий. На уровне ядра уже почти все
            будет готово.

            Когда закончу, вероятно будет еще одно изменение в интерфейсе.

            После выпуска планирую большой прогон с проверкой всех сценариев.
            """

        let window = offscreenWindow(NSSize(width: 700, height: 600))
        let stage = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        window.contentView = stage
        defer {
            window.contentView = nil
            window.close()
        }

        // Fresh cells at fractional zoom (110%) where SwiftUI proposes fractional text widths.
        for width in [CGFloat(435), CGFloat(618.5)] {
            let host = NSHostingController(rootView: RowFixture(bodyText: body, zoom: 1.1))
            host.sizingOptions = []
            let height = ceil(host.sizeThatFits(in: CGSize(width: width, height: 0)).height)
            host.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            stage.subviews = [host.view]
            host.view.layoutSubtreeIfNeeded()
            let text = try #require(textView(in: host.view))
            let layout = try #require(text.layoutManager)
            let container = try #require(text.textContainer)
            layout.ensureLayout(for: container)
            #expect(
                ceil(layout.usedRect(for: container).height) <= text.frame.height + 0.5,
                "Text overflowed its frame on fresh layout at width \(width)")
        }

        // Incremental 0.5 pt narrowing (crosses sub-point widths) and widening back to a cached width.
        let host = NSHostingController(rootView: RowFixture(bodyText: body, zoom: 1.1))
        host.sizingOptions = []
        stage.subviews = [host.view]
        for width in stride(from: CGFloat(630), through: CGFloat(550), by: -0.5) {
            let height = ceil(host.sizeThatFits(in: CGSize(width: width, height: 0)).height)
            host.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.view.layoutSubtreeIfNeeded()
            let text = try #require(textView(in: host.view))
            let layout = try #require(text.layoutManager)
            let container = try #require(text.textContainer)
            layout.ensureLayout(for: container)
            #expect(
                ceil(layout.usedRect(for: container).height) <= text.frame.height + 0.5,
                "Text overflowed its frame after resizing to \(width)")
        }
        // Returning to a previously cached wider width restores the text container width as well.
        let wide: CGFloat = 630
        let wideHeight = ceil(host.sizeThatFits(in: CGSize(width: wide, height: 0)).height)
        host.view.frame = NSRect(x: 0, y: 0, width: wide, height: wideHeight)
        host.view.layoutSubtreeIfNeeded()
        let text = try #require(textView(in: host.view))
        let layout = try #require(text.layoutManager)
        let container = try #require(text.textContainer)
        layout.ensureLayout(for: container)
        #expect(ceil(layout.usedRect(for: container).height) <= text.frame.height + 0.5)
    }

    @Test("Quotes have calmer ink and inline code compact mono sizing, and headings the system font's own tracking")
    func opticalTypography() throws {
        let text = NativeSelectableMessageText.attributed(
            [
                MessageBodyRun(text: "Heading\n", style: .bold, block: MessageBlock(heading: 2)),
                MessageBodyRun(text: "Quoted line\n", block: MessageBlock(quote: 1)),
                MessageBodyRun(text: "Body with "),
                MessageBodyRun(text: "code", style: .code),
            ], fontSize: 14, textColor: NSColor(AppColors(dark: true).textBody),
            quoteColor: NSColor(AppColors(dark: true).textSecondary),
            linkColor: NSColor(AppColors(dark: true).accent))
        let string = text.string as NSString
        let headingLoc = string.range(of: "Heading").location
        let quoteLoc = string.range(of: "Quoted").location
        let bodyLoc = string.range(of: "Body").location
        let codeLoc = string.range(of: "code").location

        #expect(text.attribute(.kern, at: headingLoc, effectiveRange: nil) == nil)

        let quoteColor = try #require(text.attribute(.foregroundColor, at: quoteLoc, effectiveRange: nil) as? NSColor)
        let bodyColor = try #require(text.attribute(.foregroundColor, at: bodyLoc, effectiveRange: nil) as? NSColor)
        #expect(quoteColor != bodyColor)

        let codeFont = try #require(text.attribute(.font, at: codeLoc, effectiveRange: nil) as? NSFont)
        #expect(codeFont.pointSize < 13.0 && codeFont.pointSize >= 12.0)
    }

    @Test("MessageBodySegment splits top-level fenced code blocks out of prose while keeping nested code inline")
    func segmentsSplitTopLevelCodeBlocks() throws {
        let rendered = MessageBodyRenderer().render(
            body: "",
            formattedBody:
                "<p>Intro</p><pre><code class=\"language-swift\">let a = 1\nlet b = 2</code></pre><p>Outro</p>")
        let segments = MessageBodySegment.split(rendered.runs)
        try #require(segments.count == 3)
        if case .text(let before) = segments[0] {
            #expect(before.map(\.text).joined() == "Intro")
        } else {
            Issue.record("Expected leading prose segment")
        }
        #expect(segments[1] == .codeBlock(code: "let a = 1\nlet b = 2", language: "swift"))
        if case .text(let after) = segments[2] {
            #expect(after.map(\.text).joined() == "Outro")
        } else {
            Issue.record("Expected trailing prose segment")
        }

        // Adjacent code blocks stay separate cards and preserve literal leading whitespace/blank lines.
        let adjacent = MessageBodyRenderer().render(
            body: "", formattedBody: "<pre><code>a</code></pre><pre><code>\n  b</code></pre>")
        let adjacentSegments = MessageBodySegment.split(adjacent.runs)
        #expect(
            adjacentSegments == [
                .codeBlock(code: "a", language: nil),
                .codeBlock(code: "\n  b", language: nil),
            ])

        // Code blocks nested inside quotes or lists stay inline so quote bars and list markers remain intact.
        let nested = MessageBodyRenderer().render(
            body: "", formattedBody: "<blockquote><pre><code>quoted code</code></pre></blockquote>")
        let nestedSegments = MessageBodySegment.split(nested.runs)
        try #require(nestedSegments.count == 1)
        if case .codeBlock = nestedSegments[0] { Issue.record("Nested code block should remain inline") }
    }

    @Test(
        "CodeSyntaxHighlighter preserves raw source text, scopes # comments by language, and scales linearly")
    func syntaxHighlighterPreservesTextAndTintsTokens() {
        let colors = AppColors(dark: true)
        let source = "let size = sizeThatFits(NSSize(width: 42, height: 10)) // \"note\""
        let attributed = CodeSyntaxHighlighter.attributed(
            source, language: "swift", colors: colors, font: Metrics().codeFont)
        #expect(String(attributed.characters) == source)

        func color(of token: String, in text: AttributedString) -> Color? {
            guard let range = text.range(of: token) else { return nil }
            return text[range].foregroundColor
        }
        #expect(color(of: "let", in: attributed) == colors.fileGlyph(.video))
        #expect(color(of: "sizeThatFits", in: attributed) == colors.fileGlyph(.image))
        #expect(color(of: "NSSize", in: attributed) == colors.accent)
        #expect(color(of: "42", in: attributed) == colors.warning)
        #expect(color(of: "// \"note\"", in: attributed) == colors.textSecondary)

        // Swift `#if` is not treated as a comment, while Python `# note` is.
        let swiftDirective = CodeSyntaxHighlighter.attributed(
            "#if DEBUG", language: "swift", colors: colors, font: Metrics().codeFont)
        #expect(color(of: "#if", in: swiftDirective) != colors.textSecondary)
        let pythonComment = CodeSyntaxHighlighter.attributed(
            "# note", language: "python", colors: colors, font: Metrics().codeFont)
        #expect(color(of: "# note", in: pythonComment) == colors.textSecondary)

        // Single-pass index scanning stays linear even on large non-ASCII code blocks.
        let large = String(repeating: "é 1\n", count: 12_000)
        let start = ContinuousClock.now
        let highlighted = CodeSyntaxHighlighter.attributed(
            large, language: "swift", colors: colors, font: Metrics().codeFont)
        let elapsed = ContinuousClock.now - start
        #expect(String(highlighted.characters).count == large.count)
        #expect(elapsed < .seconds(2), "Syntax highlighting took \(elapsed)")
    }

    @Test("Code tints a number only when it stands alone, and nothing at all without a language")
    func syntaxHighlighterNumbers() {
        let colors = AppColors(dark: true)
        func numbers(_ code: String, language: String? = "yaml") -> [String] {
            let text = CodeSyntaxHighlighter.attributed(
                code, language: language, colors: colors, font: Metrics().codeFont)
            return text.runs.filter { $0.foregroundColor == colors.warning }.map { String(text[$0.range].characters) }
        }
        #expect(numbers("wait 300s, 5in, v2 or 10 at 3.14, 0xFF, 1_000") == ["10", "3.14", "0xFF", "1_000"])
        #expect(numbers("report-2026-11-18.log build/42/out 1.2.3 a-1") == [])
        #expect(numbers("f(-5, 7). Then 8.") == ["5", "7", "8"])
        #expect(numbers("0..<10 and 1...5") == ["0", "10", "1", "5"])
        let plain = CodeSyntaxHighlighter.attributed(
            "let x = 300 // \"note\"", colors: colors, font: Metrics().codeFont)
        #expect(plain.runs.allSatisfy { $0.foregroundColor == colors.textBody })
    }

    @Test("A code block without a language has no header, and Copy still answers to VoiceOver")
    func codeBlockWithoutLanguage() throws {
        var copied: [String] = []
        func card(_ language: String?) -> NSHostingView<some View> {
            NSHostingView(
                rootView: CodeBlockView(code: "a\nb\nc\n", language: language) { copied.append($0) }
                    .frame(width: 300).environmentObject(AppearanceStore()))
        }
        let bare = card(nil)
        #expect(bare.fittingSize.height + 20 < card("swift").fittingSize.height)
        let window = offscreenWindow(bare.fittingSize)
        defer { window.close() }
        window.contentView = bare
        VoiceOver.listen()
        defer { VoiceOver.done() }
        let pressed = accessible("Copy code", in: bare).contains { $0.accessibilityPerformPress?() == true }
        #expect(pressed)
        #expect(copied == ["a\nb\nc\n"])
    }

    @Test(
        "Unconstrained sizing probes preserve a live message text view's container width and single-line sizing wraps accurately"
    )
    func unconstrainedProbePreservesLiveContainerWidth() throws {
        let longText =
            "Checking that unconstrained SwiftUI layout probes never clobber a live message text view column width."
        let view = NativeSelectableMessageText(
            runs: [MessageBodyRun(text: longText)],
            fontSize: 14, textColor: .labelColor, linkColor: .linkColor,
            menuCommands: { [] }, onOpenURL: { _ in })
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 120)
        host.layoutSubtreeIfNeeded()
        func findTextView(in root: NSView) -> MessageTextView? {
            if let tv = root as? MessageTextView { return tv }
            for child in root.subviews { if let found = findTextView(in: child) { return found } }
            return nil
        }
        let textView = try #require(findTextView(in: host))
        let container = try #require(textView.textContainer)
        #expect(abs(container.containerSize.width - 240) < 1)

        // Probing intrinsic/unconstrained fittingSize passes proposal.width == nil; live width must remain intact.
        _ = host.fittingSize
        #expect(abs(container.containerSize.width - 240) < 1)

        // Single-line messages stay one line across wider widths and still wrap once narrowed below their text width.
        let short = NSHostingController(
            rootView: NativeSelectableMessageText(
                runs: [MessageBodyRun(text: "Short status update message")],
                fontSize: 14, textColor: .labelColor, linkColor: .linkColor,
                menuCommands: { [] }, onOpenURL: { _ in }))
        let wide = short.sizeThatFits(in: CGSize(width: 600, height: 0)).height
        let medium = short.sizeThatFits(in: CGSize(width: 360, height: 0)).height
        let narrow = short.sizeThatFits(in: CGSize(width: 90, height: 0)).height
        #expect(wide == medium)
        #expect(narrow > wide)

        // CR and Unicode paragraph separators still compact blank paragraphs the same as LF.
        for separator in ["\r", "\u{2029}"] {
            let text = NativeSelectableMessageText.attributed(
                [MessageBodyRun(text: "one\(separator)\(separator)two")],
                fontSize: 14, textColor: .labelColor, linkColor: .linkColor)
            let style = text.attribute(.paragraphStyle, at: 4, effectiveRange: nil) as? NSParagraphStyle
            #expect((3...6).contains(style?.maximumLineHeight ?? 0))
        }
    }
}
