import AppKit
import SwiftUI
import Testing

@testable import Slatrix

/// Which messages lie on a sheet, by their text alone, and what a sheet does to the rows around it.
@MainActor
struct MessageSheetTests {
    private nonisolated static let now = Date(timeIntervalSince1970: 1_761_192_000)
    private nonisolated static let report =
        "<h3>Release check</h3><ul><li>Build is green</li><li>Tests passed</li></ul><p>Ready to ship.</p>"

    private func message(
        _ id: String, _ sender: String = "@agent:example.org", minutesAgo: Double = 10, html: String? = nil,
        body: String = "Short"
    ) -> ChatMessage {
        ChatMessage(
            id: id, roomID: "!room:example.org", senderID: sender, senderName: sender, body: body, formattedBody: html,
            timestamp: Self.now.addingTimeInterval(-minutesAgo * 60))
    }

    // capability: conversation.sheets
    @Test(
        "Eight lines make a sheet, or four under a title; blank lines don't count",
        arguments: [
            ("One line", nil, false),
            ("Anna\nBoris\nClara\nDan", nil, false),
            ("1\n2\n3\n4\n5\n6\n7", nil, false),
            ("1\n2\n3\n4\n5\n6\n7\n8", nil, true),
            ("1\n\n2\n\n3\n\n4", nil, false),
            ("1\r\n\r\n2\r\n\r\n3\r\n\r\n4\r\n\r\n5", nil, false),
            (String(repeating: "a", count: 700), nil, false),
            (String(repeating: "a", count: 701), nil, true),
            ("", report, true),
            ("", "<p><b>Release check</b></p><ul><li>Build is green</li><li>Tests passed</li></ul><p>Ship it.</p>", true),
            ("", "<p><b>Release:</b> ready</p><ul><li>Build is green</li><li>Tests passed</li></ul><p>Ship it.</p>", false),
            ("", "<ul><li>Build is green</li><li>Tests passed</li><li>Docs</li><li>Done</li></ul>", false),
            ("", "<pre><code>a = 1\n\nb = 2\nc = 3</code></pre>", false),
            ("", "<pre><code>1\n2\n3\n\n5\n6\n7\n8</code></pre>", true),
            ("", "<h3>Two lines</h3><p>only</p>", false),
        ] as [(String, String?, Bool)])
    func longText(body: String, html: String?, long: Bool) {
        let runs = MessageBodyRenderer.shared.render(body: html == nil ? body : "report", formattedBody: html).runs
        #expect(MessageSheet.isLong(runs) == long)
    }

    private func sheets(
        _ cache: TimelineLayoutCache, _ messages: [ChatMessage], unread: String? = nil, anchor: String? = nil,
        now: Date = Self.now
    ) -> [String] {
        _ = cache.rows(
            messages, firstUnreadEventID: unread, unreadAnchor: anchor, me: "@me:example.org", groups: true, now: now)
        return messages.map { message in cache.sheets[message.eventID].map { "\($0)" } ?? "ground" }
    }

    // capability: conversation.sheets
    @Test("A sheet under the unread line is new, one above it is read, and your own long message has none")
    func paint() {
        let cache = TimelineLayoutCache()
        let own = message("$own", "@me:example.org", minutesAgo: 3, html: Self.report)
        #expect(
            sheets(
                cache,
                [
                    message("$old", minutesAgo: 9, html: Self.report),
                    message("$new", minutesAgo: 5, html: Self.report),
                    own, message("$short", minutesAgo: 2),
                ], unread: "$new") == ["read", "new", "ground", "ground"])
    }

    // capability: conversation.sheets
    @Test("A message that comes while the conversation is open is new, even if where it was read to never loads")
    func arrivesWithoutAnchor() {
        let cache = TimelineLayoutCache()
        let messages = [
            message("$a", minutesAgo: 9, html: Self.report), message("$b", minutesAgo: -1, html: Self.report),
        ]
        #expect(sheets(cache, [messages[0]], anchor: "$elsewhere") == ["read"])
        #expect(sheets(cache, messages, anchor: "$elsewhere") == ["read", "new"])
    }

    @Test("What a message lies on is settled once for as long as the conversation stays open")
    func settled() {
        let cache = TimelineLayoutCache()
        let first = message("$a", minutesAgo: 9, html: Self.report)
        #expect(sheets(cache, [first]) == ["read"])
        // One arrives, one comes from history, and the first is edited down to a line.
        let arrived = message("$b", minutesAgo: -1, html: Self.report)
        let older = message("$z", minutesAgo: 60, html: Self.report)
        var edited = first
        (edited.formattedBody, edited.isEdited) = (nil, true)
        #expect(sheets(cache, [older, edited, arrived], unread: "$b") == ["read", "read", "new"])
        let reopened = Self.now.addingTimeInterval(3_600)
        #expect(sheets(TimelineLayoutCache(), [older, edited, arrived], now: reopened) == ["read", "ground", "read"])
    }

    // capability: conversation.sheets
    @Test("A new message that names the reader has a warm sheet at any length, and stands on the ground once read")
    func mention() {
        let html = "<a href=\"https://matrix.to/#/@me:example.org\">Me</a>, a look?"
        let messages = [message("$a", minutesAgo: 5, html: html)]
        #expect(sheets(TimelineLayoutCache(), messages, unread: "$a") == ["mention"])
        #expect(sheets(TimelineLayoutCache(), messages) == ["ground"])
    }

    @Test("A sheet and the message after it carry their author's name inside one sender's run")
    func names() {
        let messages = [
            message("$a", minutesAgo: 9), message("$b", minutesAgo: 8, html: Self.report),
            message("$c", minutesAgo: 7), message("$d", minutesAgo: 6),
        ]
        func grouped(groups: Bool = true) -> [Bool] {
            TimelineLayoutCache().rows(
                messages, firstUnreadEventID: nil, me: "@me:example.org", groups: groups, now: Self.now
            ).compactMap { if case .message(_, let grouped, _) = $0.kind { grouped } else { nil } }
        }
        #expect(grouped() == [false, false, false, true])
    }

    @Test("Compact density has no sheets, and they come back as they were when it is left")
    func density() {
        let cache = TimelineLayoutCache()
        let report = message("$a", minutesAgo: 9, html: Self.report)
        #expect(sheets(cache, [report]) == ["read"])
        var edited = report
        (edited.formattedBody, edited.isEdited) = (nil, true)
        _ = cache.rows([edited], firstUnreadEventID: nil, me: "@me:example.org", groups: false, now: Self.now)
        #expect(cache.sheets.isEmpty)
        #expect(sheets(cache, [edited]) == ["read"])
    }

    @Test("A long caption that is removed and written again has its sheet again")
    func captionReturns() {
        let cache = TimelineLayoutCache()
        var file = message("$a", minutesAgo: 9, html: Self.report)
        file.attachment = MessageAttachment(name: "report.pdf", url: "mxc://example.org/report")
        #expect(sheets(cache, [file]) == ["read"])
        var bare = file
        (bare.body, bare.formattedBody) = ("report.pdf", nil)
        #expect(!bare.showsMessageBody && sheets(cache, [bare]) == ["ground"])
        #expect(sheets(cache, [file]) == ["read"])
    }

    @Test("Text with links to people is as long read as it was new")
    func sameLengthOnceRead() {
        let text = [message("$a", body: String(repeating: "[A](https://matrix.to/#/@a:example.org) ", count: 8))]
        let new = sheets(TimelineLayoutCache(), text, unread: "$a")
        #expect((new == ["ground"]) == (sheets(TimelineLayoutCache(), text) == ["ground"]))
    }
}
