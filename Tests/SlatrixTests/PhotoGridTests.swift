import Foundation
import Testing

@testable import Slatrix

struct PhotoGridTests {
    struct Case: Decodable, CustomTestStringConvertible {
        struct Message: Decodable {
            var sender: String
            var second: Double
            var kind: String?
            var state: String?
            var above: String?
            var caption: Bool?
            var reply: Bool?
            var reactions: Int?
            var readers: Int?
            var replies: Int?
        }
        var name: String
        var messages: [Message]
        var grids: [[Int]]
        var testDescription: String { name }
    }

    // capability: message.photo-grid
    @Test("A jump outlines the picture in an open grid, and the row of a hidden one")
    func highlight() {
        func entry(_ id: String, highlighted: Bool = false) -> TimelineMessageEntry {
            TimelineMessageEntry(
                message: ChatMessage(
                    id: id, roomID: "!room:example.org", senderID: "@alice:example.org", senderName: "Alice",
                    body: "photo.jpg", timestamp: Date(timeIntervalSince1970: 1_800_000_000)),
                grouped: false, followsAttachment: false, time: "12:00", saved: false, pinned: false,
                highlighted: highlighted, sendBusy: false, mediaCollapsed: false, unreadReplies: false)
        }
        var grid = entry("$a")
        grid.joined = [entry("$b", highlighted: true)]
        #expect(!grid.marksRow)
        grid.mediaCollapsed = true
        #expect(grid.marksRow)
        #expect(entry("$a", highlighted: true).marksRow)
    }

    struct Spec: Decodable { var cases: [Case] }

    // capability: message.photo-grid
    @Test(
        "Pictures form the grids every shared case says",
        arguments: try SharedSpec.decode("spec/photo-groups.json", as: Spec.self).cases)
    func shared(spec: Case) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // Noon, so nothing but a case's own divider starts a day.
        let noon = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000)).addingTimeInterval(43_200)
        var messages: [ChatMessage] = []
        var unread: String?
        var failed = Set<String>()
        var start = noon
        for (index, item) in spec.messages.enumerated() {
            let kind = item.kind ?? "picture"
            if item.above == "day" { start.addTimeInterval(86_400) }
            let time = start.addingTimeInterval(item.second)
            if item.above == "notice" {
                messages.append(
                    ChatMessage(
                        id: "notice\(index)", roomID: "!room:example.org", senderID: "@carol", senderName: "Carol",
                        body: "", timestamp: time, kind: ChatMessage.systemKind,
                        systemEvent: RoomSystemEvent(kind: .joined, actorID: "@carol")))
            }
            let media = [
                "picture": "m.image", "gif": "m.image", "video": "m.video", "file": "m.file", "sticker": "m.sticker",
            ][kind]
            var message = ChatMessage(
                id: "\(index)", roomID: "!room:example.org", senderID: item.sender, senderName: item.sender,
                body: "photo.jpg", timestamp: time, kind: media ?? "m.text", isRedacted: kind == "deleted",
                sendState: item.state ?? "sent",
                attachment: media.map { _ in
                    MessageAttachment(name: "photo.jpg", url: "mxc://example.org/\(index)", animated: kind == "gif")
                },
                mediaCaption: item.caption == true ? "Look at this" : nil)
            if item.reply == true { message.replyToID = "$parent" }
            message.reactions = (0..<(item.reactions ?? 0)).map {
                MessageReaction(key: "👍\($0)", count: 1, mine: false, senders: ["@bob"])
            }
            message.readBy = (0..<(item.readers ?? 0)).map { "@reader\($0)" }
            message.replyCount = item.replies
            messages.append(message)
            if item.above == "unread" { unread = message.eventID }
            if item.state == "failed" { failed.insert(message.id) }
        }
        let rows = TimelineLayout.rows(
            messages, unreadBoundaryEventID: unread, groups: true, now: start, calendar: calendar,
            locale: Locale(identifier: "en_US"))
        let joining = TimelineLayout.photosJoining(rows) { failed.contains($0.id) }
        var grids: [[Int]] = []
        for index in spec.messages.indices {
            if joining.contains("\(index)") { grids[grids.count - 1].append(index) } else { grids.append([index]) }
        }
        #expect(grids.filter { $0.count > 1 } == spec.grids)
    }
}
