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
        "Eight lines make a sheet, or four with a heading, code or 150 characters; blank lines don't count",
        arguments: [
            ("One line", nil, false),
            ("Anna\nBoris\nClara\nDan", nil, false),
            ("1\n2\n3\n4\n5\n6\n7", nil, false),
            ("1\n2\n3\n4\n5\n6\n7\n8", nil, true),
            ("1\n\n2\n\n3\n\n4", nil, false),
            (String(repeating: "a", count: 300), nil, false),
            (String(repeating: "a", count: 301), nil, true),
            ("", report, true),
            ("", "<ul><li>Build is green</li><li>Tests passed</li><li>Docs</li><li>Done</li></ul>", false),
            ("", "<pre><code>a = 1\n\nb = 2\nc = 3</code></pre>", true),
            ("", "<h3>Two lines</h3><p>only</p>", false),
        ] as [(String, String?, Bool)])
    func longText(body: String, html: String?, long: Bool) {
        let runs = MessageBodyRenderer.shared.render(body: html == nil ? body : "report", formattedBody: html).runs
        #expect(MessageSheet.isLong(runs) == long)
    }

    private func sheets(
        _ cache: TimelineLayoutCache, _ messages: [ChatMessage], unread: String? = nil, now: Date = Self.now
    ) -> [String] {
        _ = cache.rows(messages, firstUnreadEventID: unread, me: "@me:example.org", groups: true, now: now)
        return messages.map { message in cache.sheets[message.eventID].map { "\($0)" } ?? "ground" }
    }

    // capability: conversation.sheets
    @Test("A sheet under the unread line is new, one above it is read, and yours is never new")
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
                ], unread: "$new") == ["read", "new", "read", "ground"])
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

    @Test("A sheet keeps the text where it is on the ground and adds its own margin around it")
    func geometry() {
        let m = Metrics()
        let ground = MessageRow.space(m, grouped: false, compact: false)
        let sheet = MessageRow.space(m, grouped: false, compact: false, sheet: true)
        let apart = MessageRow.space(m, grouped: false, compact: false, sheet: true, apart: true)
        // Ten points of paper over the text, four to the row's edge, and eight more after a message on the ground.
        #expect((sheet.above, sheet.top) == (4, 10))
        #expect((apart.above, apart.top) == (12, 10))
        #expect(ground.above + ground.top == 14)
        // Two sheets stand eight points apart.
        #expect(sheet.below + sheet.above == 8)
    }
}
