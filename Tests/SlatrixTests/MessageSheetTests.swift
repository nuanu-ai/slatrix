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

    struct Spec: Decodable {
        struct Case: Decodable, Sendable, CustomTestStringConvertible {
            let name: String
            let body: String
            let html: String?
            let long: Bool
            var testDescription: String { name }
        }
        let cases: [Case]
    }

    // capability: conversation.sheets
    @Test(
        "Which text is long matches the shared cases",
        arguments: try SharedSpec.decode("spec/message-sheets.json", as: Spec.self).cases)
    func longText(_ example: Spec.Case) {
        let runs = MessageBodyRenderer.shared.render(body: example.body, formattedBody: example.html).runs
        #expect(MessageSheet.isLong(runs) == example.long)
    }

    private func sheets(
        _ cache: TimelineLayoutCache, _ messages: [ChatMessage], unread: String? = nil, anchor: String? = nil,
        present: Bool = true, watching: Bool = false, now: Date = Self.now, late: TimeInterval = 1
    ) -> [String] {
        _ = cache.rows(
            messages, firstUnreadEventID: unread, unreadAnchor: anchor, present: present, watching: watching,
            clock: messages.last.map { $0.timestamp + late } ?? now, me: "@me:example.org", groups: true, now: now)
        return messages.map { message in cache.sheets[message.eventID].map { "\($0)" } ?? "ground" }
    }

    // capability: conversation.sheets
    @Test("A long message has a sheet under the unread line and none above it, and your own never has one")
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
                ], unread: "$new") == ["ground", "new", "ground", "ground"])
    }

    // capability: conversation.sheets
    @Test("A message that comes while the conversation is open is new, even if where it was read to never loads")
    func arrivesWithoutAnchor() {
        let cache = TimelineLayoutCache()
        let messages = [
            message("$a", minutesAgo: 9, html: Self.report), message("$b", minutesAgo: -1, html: Self.report),
        ]
        #expect(sheets(cache, [messages[0]], anchor: "$elsewhere") == ["ground"])
        #expect(sheets(cache, messages, anchor: "$elsewhere") == ["ground", "new"])
        let more = messages + [message("$c", minutesAgo: -2)]
        #expect(sheets(cache, more, anchor: "$elsewhere", watching: true) == ["ground", "new", "ground"])
    }

    @Test("What a message lies on is settled once for as long as the conversation stays open")
    func settled() {
        let cache = TimelineLayoutCache()
        let first = message("$a", minutesAgo: 9, html: Self.report)
        #expect(sheets(cache, [first], unread: "$a") == ["new"])
        // One arrives, one comes from history, and the first is edited down to a line.
        let arrived = message("$b", minutesAgo: -1, html: Self.report)
        let older = message("$z", minutesAgo: 60, html: Self.report)
        var edited = first
        (edited.formattedBody, edited.isEdited) = (nil, true)
        #expect(sheets(cache, [older, edited, arrived], unread: "$a") == ["ground", "new", "new"])
        let reopened = Self.now.addingTimeInterval(3_600)
        #expect(sheets(TimelineLayoutCache(), [older, first, arrived], now: reopened).allSatisfy { $0 == "ground" })
    }

    // capability: conversation.sheets
    @Test("A message that comes in front of the reader has no sheet, and gets none later")
    func readAsItComes() {
        let cache = TimelineLayoutCache()
        let mention = "<a href=\"https://matrix.to/#/@me:example.org\">Me</a>, a look?"
        let messages = [
            message("$a", minutesAgo: 9), message("$b", minutesAgo: -1, html: Self.report),
            message("$c", minutesAgo: -2, html: mention),
        ]
        #expect(sheets(cache, [messages[0]]) == ["ground"])
        #expect(sheets(cache, Array(messages.prefix(2)), watching: true) == ["ground", "ground"])
        #expect(sheets(cache, messages, watching: true) == ["ground", "ground", "ground"])
        #expect(sheets(cache, messages, present: false) == ["ground", "ground", "ground"])
    }

    // capability: conversation.sheets
    @Test("What was sent a while ago and comes only now, as after sleep, is new in front of the reader too")
    func comesLate() {
        let cache = TimelineLayoutCache()
        let messages = [
            message("$a", minutesAgo: 9, html: Self.report), message("$b", minutesAgo: -1, html: Self.report),
            message("$c", minutesAgo: -2, html: Self.report), message("$d", minutesAgo: -3, html: Self.report),
        ]
        #expect(sheets(cache, [messages[0]], unread: "$a", watching: true) == ["new"])
        #expect(sheets(cache, Array(messages.prefix(3)), watching: true, late: 3_600) == ["read", "new", "new"])
        // Seen since, though nothing else came while they watched.
        #expect(sheets(cache, messages, present: false) == ["read", "read", "read", "new"])
    }

    // capability: conversation.sheets
    @Test("What was sent before the conversation opened and comes after that is new past the server's read marker")
    func comesAfterOpening() {
        let cache = TimelineLayoutCache()
        let messages = [
            message("$a", minutesAgo: 90), message("$b", minutesAgo: 60, html: Self.report),
            message("$c", minutesAgo: 30, html: Self.report),
        ]
        #expect(sheets(cache, [messages[0]]) == ["ground"])
        #expect(sheets(cache, messages, unread: "$c", watching: true) == ["ground", "ground", "new"])
    }

    // capability: conversation.sheets
    @Test("What comes once the reader has seen the newest and left takes the paint from the sheets they saw")
    func sheetsGoOnceRead() {
        let cache = TimelineLayoutCache()
        let messages = [
            message("$a", minutesAgo: 9, html: Self.report), message("$b", minutesAgo: -1, html: Self.report),
            message("$c", minutesAgo: -2, html: Self.report), message("$own", "@me:example.org", minutesAgo: -3),
            message("$d", minutesAgo: -4, html: Self.report), message("$e", minutesAgo: -5),
            message("$f", minutesAgo: -6),
        ]
        func comes(_ count: Int, present: Bool, watching: Bool = false) -> [String] {
            sheets(cache, Array(messages.prefix(count)), unread: "$a", present: present, watching: watching)
        }
        #expect(comes(1, present: true) == ["new"])
        // They left before they reached the end.
        #expect(comes(2, present: false) == ["new", "new"])
        #expect(comes(2, present: true, watching: true) == ["new", "new"])
        #expect(comes(3, present: false) == ["read", "read", "new"])
        #expect(comes(3, present: true, watching: true) == ["read", "read", "new"])
        // Your own, from another device, is no news.
        #expect(comes(4, present: false) == ["read", "read", "new", "ground"])
        // In front of a reader who is further up, nothing already there changes, and what came is still to be seen.
        #expect(comes(5, present: true) == ["read", "read", "new", "ground", "new"])
        #expect(comes(6, present: false) == ["read", "read", "new", "ground", "new", "ground"])
        #expect(comes(6, present: true, watching: true) == ["read", "read", "new", "ground", "new", "ground"])
        #expect(comes(7, present: false) == ["read", "read", "read", "ground", "read", "ground", "ground"])
    }

    // capability: conversation.sheets
    @Test("A sheet that goes, or whose message is deleted, keeps its place and the names under it")
    func keepsPlace() {
        let cache = TimelineLayoutCache()
        var messages = [
            message("$a", minutesAgo: 3, html: Self.report), message("$b", minutesAgo: 2, html: Self.report),
            message("$c", minutesAgo: 1),
        ]
        func grouped(present: Bool, watching: Bool = false) -> [Bool] {
            cache.rows(
                messages, firstUnreadEventID: "$a", present: present, watching: watching, clock: Self.now,
                me: "@me:example.org", groups: true, now: Self.now
            ).compactMap { if case .message(_, let grouped, _) = $0.kind { grouped } else { nil } }
        }
        #expect(grouped(present: true, watching: true) == [false, false, false])
        messages.append(message("$d", minutesAgo: -0.5))
        #expect(grouped(present: false) == [false, false, false, true])
        #expect(cache.sheets == ["$a": .read, "$b": .read])
        messages[1].isRedacted = true
        #expect(grouped(present: true, watching: true) == [false, false, false, true])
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
                messages, firstUnreadEventID: "$a", me: "@me:example.org", groups: groups, now: Self.now
            ).compactMap { if case .message(_, let grouped, _) = $0.kind { grouped } else { nil } }
        }
        #expect(grouped() == [false, false, false, true])
    }

    @Test("Compact density has no sheets, and they come back as they were when it is left")
    func density() {
        let cache = TimelineLayoutCache()
        let report = message("$a", minutesAgo: 9, html: Self.report)
        #expect(sheets(cache, [report], unread: "$a") == ["new"])
        var edited = report
        (edited.formattedBody, edited.isEdited) = (nil, true)
        _ = cache.rows([edited], firstUnreadEventID: nil, me: "@me:example.org", groups: false, now: Self.now)
        #expect(cache.sheets.isEmpty)
        #expect(sheets(cache, [edited]) == ["new"])
    }

    @Test("A long caption that is removed and written again has its sheet again")
    func captionReturns() {
        let cache = TimelineLayoutCache()
        var file = message("$a", minutesAgo: 9, html: Self.report)
        file.attachment = MessageAttachment(name: "report.pdf", url: "mxc://example.org/report")
        #expect(sheets(cache, [file], unread: "$a") == ["new"])
        var bare = file
        (bare.body, bare.formattedBody) = ("report.pdf", nil)
        #expect(!bare.showsMessageBody && sheets(cache, [bare], unread: "$a") == ["ground"])
        #expect(sheets(cache, [file], unread: "$a") == ["new"])
    }
}
