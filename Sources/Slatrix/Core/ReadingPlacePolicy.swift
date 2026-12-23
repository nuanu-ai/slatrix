/// How far a reader has seen a conversation, and how much others wrote below that. The cases are in
/// spec/reading-place.json.
struct ReadingPlace {
    /// A message the server has; it counts when someone else wrote it and it is still there.
    struct Message {
        var id: String
        var counts: Bool
    }

    /// The newest message seen, which everything above it counts as too.
    private(set) var seen: String?
    /// Its row: before the first with nothing seen, nil while it isn't loaded.
    private var mark: Int?
    private var newest: Int?
    private var below = 0

    /// Rows without such a message are nil.
    init<Rows: BidirectionalCollection<Message?>>(seen: String?, in rows: Rows) where Rows.Index == Int {
        self.seen = seen
        update(rows)
    }

    /// What is seen as a conversation opens: all of it, or with a New line above `line` what comes before that.
    static func opening<Rows: BidirectionalCollection<Message?>>(_ rows: Rows, line: String?) -> String?
    where Rows.Index == Int {
        let end = line.flatMap { line in rows.lastIndex { $0?.id == line } } ?? rows.endIndex
        return rows[..<end].last { $0 != nil }??.id
    }

    /// The rows changed.
    mutating func update<Rows: BidirectionalCollection<Message?>>(_ rows: Rows) where Rows.Index == Int {
        newest = rows.lastIndex { $0 != nil }
        mark = seen.map { seen in rows.lastIndex { $0?.id == seen } } ?? rows.startIndex - 1
        below = mark.map { rows[($0 + 1)...].count { $0?.counts == true } } ?? 0
    }

    /// `shown` are the rows on screen, `atEnd` when the timeline's end is. What is seen only moves forward, by what is
    /// really there: at the end that is everything.
    mutating func show<Rows: BidirectionalCollection<Message?>>(_ shown: ClosedRange<Int>, atEnd: Bool, of rows: Rows)
    where Rows.Index == Int {
        guard let row = atEnd ? newest : rows[shown].lastIndex(where: { $0 != nil }), row != mark,
            row == newest || mark.map({ $0 < row }) == true
        else { return }
        below = row == newest ? 0 : mark.map { below - rows[($0 + 1)...row].count { $0?.counts == true } } ?? 0
        mark = row
        seen = rows[row]?.id
    }

    /// Messages from others below what was seen; nil for none, and where that can't be known: `around` an older
    /// message the newest ones aren't loaded.
    func count(around: Bool) -> Int? { around || mark == nil || below == 0 ? nil : below }
}

/// The replies whose quotes a reader followed, oldest first, to lead back to. The cases are in spec/reading-place.json.
enum WayBack {
    /// How a reader opened a message.
    enum Way: Equatable {
        case quote(in: TimelineMemory.Anchor)
        case back(to: TimelineMemory.Anchor)
        case other
    }

    /// The ways back once the message opened that `way` shows.
    static func opened(_ way: Way, _ back: [TimelineMemory.Anchor]) -> [TimelineMemory.Anchor] {
        switch way {
        case .quote(let reply): back.filter { $0.eventID != reply.eventID } + [reply]
        case .back(let reply): Array(back.prefix { $0.eventID != reply.eventID })
        case .other: []
        }
    }

    /// They end at the newest message, and at a reply that is on screen again, with those followed after it.
    static func showed(_ back: [TimelineMemory.Anchor], onScreen: Set<String>, newest: Bool) -> [TimelineMemory.Anchor]
    {
        newest ? [] : Array(back.prefix { !onScreen.contains($0.eventID) })
    }
}
