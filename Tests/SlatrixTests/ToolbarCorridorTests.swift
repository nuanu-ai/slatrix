import CoreGraphics
import Testing

@testable import Slatrix

/// A pointer over a one-line row 28 pt tall whose buttons start 480 pt along it.
struct ToolbarCorridorTests {
    private let row = CGRect(x: 0, y: 100, width: 720, height: 28)
    private let buttons = CGRect(x: 480, y: 100, width: 224, height: 28)

    /// Moves in a straight line from `start` in 12 pt steps, 8 ms apart, and returns each verdict.
    private func travel(
        _ corridor: inout ToolbarCorridor, from start: CGPoint, by delta: CGVector, at time: Double = 0,
        buttons: CGRect? = nil
    ) -> [ToolbarCorridor.Verdict] {
        let steps = Int((max(abs(delta.dx), abs(delta.dy)) / 12).rounded(.up))
        return (0...steps).map { step in
            let part = CGFloat(step) / CGFloat(steps)
            return corridor.moved(
                to: CGPoint(x: start.x + delta.dx * part, y: start.y + delta.dy * part),
                at: time + Double(step) * 0.008,
                row: row, buttons: buttons ?? self.buttons, reach: 22)
        }
    }

    @Test(
        "A pointer crossing the row to its buttons keeps the row however it drifts, up to 22 pt past an edge",
        arguments: [
            // 14 ends exactly on the next row's first point.
            (drift: 10.0, end: ToolbarCorridor.Verdict.follow), (14, .keep), (16, .keep), (20, .keep), (26, .keep),
            (32, .keep),
            (-20, .keep), (-32, .keep),
            // Past the tolerance: whichever row is there takes over.
            (60, .follow),
        ])
    func drift(_ drift: Double, end: ToolbarCorridor.Verdict) {
        var corridor = ToolbarCorridor()
        let start = CGPoint(x: 30, y: row.midY)
        let verdicts = travel(&corridor, from: start, by: CGVector(dx: 670, dy: drift))
        #expect(verdicts.last == end)
        // Every step outside the row on the way was held for it, unless the drift went too far.
        let wrong = verdicts.indices.filter { step in
            let y = start.y + drift * CGFloat(step) / CGFloat(verdicts.count - 1)
            let past = max(row.minY - y, y - row.maxY)
            return (verdicts[step] != .follow) != (past >= 0 && past <= 22)
        }
        #expect(wrong.isEmpty)
    }

    @Test("A pointer going down leaves its row at once, over the buttons too", arguments: [200.0, 600])
    func straightDown(x: Double) {
        var corridor = ToolbarCorridor()
        #expect(
            travel(&corridor, from: CGPoint(x: x, y: row.midY), by: CGVector(dx: 0, dy: 60))
                .allSatisfy { $0 == .follow })
    }

    @Test("A pointer that crossed the row, rested in it and then goes down leaves at once")
    func downAfterRest() {
        var corridor = ToolbarCorridor()
        _ = travel(&corridor, from: CGPoint(x: 30, y: row.midY), by: CGVector(dx: 300, dy: 0))
        #expect(
            corridor.moved(
                to: CGPoint(x: 330, y: row.maxY + 4), at: 5, row: row, buttons: buttons, reach: 22) == .follow)
    }

    @Test("A pointer held outside its row gives it up when released there, and holds nothing without buttons")
    func release() {
        var corridor = ToolbarCorridor()
        let start = CGPoint(x: 30, y: row.midY)
        #expect(travel(&corridor, from: start, by: CGVector(dx: 300, dy: 24)).last == .wait)
        let stopped = CGPoint(x: 330, y: row.midY + 24)
        #expect(
            corridor.moved(to: stopped, at: 0.4, row: row, buttons: buttons, reach: 22) == .wait,
            "Asked again without moving, it is still on its way")
        corridor.release()
        #expect(corridor.moved(to: stopped, at: 1, row: row, buttons: buttons, reach: 22) == .follow)

        corridor.release()
        for x in stride(from: 30.0, to: 600, by: 12) {
            #expect(
                corridor.moved(
                    to: CGPoint(x: x, y: row.maxY + 4), at: x / 1_000, row: row, buttons: nil, reach: 22) == .follow)
        }
    }

    @Test("Once held over the buttons, the pointer may move among them either way until it goes out too far")
    func amongButtons() {
        var corridor = ToolbarCorridor()
        _ = travel(&corridor, from: CGPoint(x: 30, y: row.midY), by: CGVector(dx: 600, dy: 24))
        let there = CGPoint(x: 630, y: row.midY + 24)
        #expect(travel(&corridor, from: there, by: CGVector(dx: -100, dy: 0), at: 1).allSatisfy { $0 == .keep })
        // Back over the text, moving away from the buttons.
        let back = travel(&corridor, from: CGPoint(x: 530, y: there.y), by: CGVector(dx: -200, dy: 0), at: 2)
        #expect(back.last == .follow)
    }

    @Test("Under a tall message or past the last button, no button is near enough to keep the pointer for")
    func awayFromTheButtons() {
        let tall = CGRect(x: 0, y: 100, width: 720, height: 200)
        var corridor = ToolbarCorridor()
        func crossing(to end: CGFloat, y: CGFloat, row: CGRect) -> [ToolbarCorridor.Verdict] {
            corridor.release()
            return stride(from: 30, through: end, by: 12).map {
                corridor.moved(
                    to: CGPoint(x: $0, y: y), at: $0 / 1_500, row: row, buttons: buttons, reach: 22)
            }
        }
        let under = crossing(to: 700, y: tall.maxY + 10, row: tall)
        #expect(under.last == .wait && !under.contains(.keep))
        #expect(crossing(to: 690, y: row.maxY + 10, row: row).last == .keep)
        #expect(crossing(to: 716, y: row.maxY + 10, row: row).last == .wait)
    }

    @Test("Rows that move under a pointer which has just arrived don't count as its own movement")
    func rowsMove() {
        var corridor = ToolbarCorridor()
        _ = travel(&corridor, from: CGPoint(x: 30, y: row.midY), by: CGVector(dx: 600, dy: 0))
        #expect(
            corridor.moved(
                to: CGPoint(x: 630, y: row.midY), at: 0.41, row: row.offsetBy(dx: 0, dy: -28),
                buttons: buttons.offsetBy(dx: 0, dy: -28), reach: 22) == .follow)
    }

    @Test(
        "Inside a tall row, a pointer is on its way to the buttons while it moves about towards them",
        arguments: [
            (CGVector(dx: 300, dy: -150), true), (CGVector(dx: 300, dy: -100), true), (CGVector(dx: 120, dy: 0), true),
            (CGVector(dx: 0, dy: -200), false), (CGVector(dx: -200, dy: 0), false), (CGVector(dx: 100, dy: 150), false),
        ])
    func approaching(_ delta: CGVector, _ expected: Bool) {
        var corridor = ToolbarCorridor()
        _ = travel(&corridor, from: CGPoint(x: 100, y: 300), by: delta)
        #expect(corridor.approaches(buttons) == expected)
    }

    @Test("Under the buttons, the way to either end of them is a way to them")
    func approachingAnEnd() {
        for delta in [CGVector(dx: 60, dy: -44), CGVector(dx: -60, dy: -44)] {
            var corridor = ToolbarCorridor()
            _ = travel(&corridor, from: CGPoint(x: buttons.midX, y: 260), by: delta)
            #expect(corridor.approaches(buttons))
        }
    }

    @Test("Over a card hung above its row, the tolerance is measured from the card")
    func card() {
        let card = CGRect(x: 480, y: 75, width: 230, height: 30)
        var corridor = ToolbarCorridor()
        // 15 pt above the row on the way, then over the card's columns 10 pt above the card.
        #expect(
            travel(&corridor, from: CGPoint(x: 30, y: 110), by: CGVector(dx: 440, dy: -25), buttons: card).last
                == .wait)
        #expect(
            travel(&corridor, from: CGPoint(x: 470, y: 85), by: CGVector(dx: 100, dy: -20), at: 0.3, buttons: card)
                .last == .keep)
    }
}
