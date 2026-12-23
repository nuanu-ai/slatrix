import Testing

@testable import Slatrix

/// Every case of spec/reading-place.json: what counts as seen, the count below it, and the way back after a quote.
struct ReadingPlaceTests {
    struct Spec: Decodable {
        struct Opens: Decodable {
            let name: String
            let messages: [String]
            let line: String?
            let seen: String?
        }
        struct Shows: Decodable {
            let name: String
            let messages: [String]
            let seen: String?
            let onScreen: [String]
            let now: String?
        }
        struct Count: Decodable {
            let name: String
            let messages: [String]
            let seen: String?
            let around: Bool?
            let count: Int?
        }
        struct Back: Decodable {
            struct Step: Decodable {
                let follow: String?
                let show: [String]?
                let newest: Bool?
                let use: Bool?
                let open: Bool?
            }
            let name: String
            let steps: [Step]
            let back: String?
        }
        let opens: [Opens]
        let shows: [Shows]
        let count: [Count]
        let back: [Back]
    }

    private static let spec = try! SharedSpec.decode("spec/reading-place.json", as: Spec.self)

    /// The messages as a timeline's rows, a row without one between them.
    private func rows(_ messages: [String]) -> [ReadingPlace.Message?] {
        messages.flatMap { message in
            let parts = message.split(separator: ":")
            return [nil, ReadingPlace.Message(id: String(parts[parts.count - 1]), counts: parts.count == 1)]
        }
    }

    @Test("What a conversation opens with as seen", arguments: spec.opens)
    func opens(_ row: Spec.Opens) {
        #expect(ReadingPlace.opening(rows(row.messages), line: row.line) == row.seen, "\(row.name)")
    }

    @Test("What the screen shows moves the mark", arguments: spec.shows)
    func shows(_ row: Spec.Shows) throws {
        let rows = rows(row.messages)
        var place = ReadingPlace(seen: row.seen, in: rows)
        let last = try #require(rows.lastIndex { $0.map { row.onScreen.contains($0.id) } == true })
        place.show(last, of: rows)
        #expect(place.seen == row.now, "\(row.name)")
        // However it got there, what is left below is what counting from the mark gives.
        #expect(place.count(around: false) == ReadingPlace(seen: row.now, in: rows).count(around: false))
    }

    // capability: conversation.new-below
    @Test("A message still sending, under the newest one seen, leaves what is seen and the count as they are")
    func showsUnsent() {
        let rows = rows(["a", "b"]) + [nil]
        var place = ReadingPlace(seen: "b", in: rows)
        place.show(rows.count - 1, of: rows)
        #expect(place.seen == "b" && place.count(around: false) == nil)
    }

    // capability: conversation.new-below
    @Test("The count of new messages below", arguments: spec.count)
    func count(_ row: Spec.Count) {
        let place = ReadingPlace(seen: row.seen, in: rows(row.messages))
        #expect(place.count(around: row.around == true) == row.count, "\(row.name)")
    }

    // capability: conversation.back-from-quote
    @Test("The way back after a quote", arguments: spec.back)
    func back(_ row: Spec.Back) {
        var back: [TimelineMemory.Anchor] = []
        for step in row.steps {
            if let reply = step.follow {
                back = WayBack.opened(.quote(in: .init(eventID: reply, offset: 0)), back)
            } else if let shown = step.show {
                back = WayBack.showed(back, onScreen: Set(shown), newest: step.newest == true)
            } else {
                back = WayBack.opened(step.use == true ? back.last.map { .back(to: $0) } ?? .other : .other, back)
            }
        }
        #expect(back.last?.eventID == row.back, "\(row.name)")
    }
}
