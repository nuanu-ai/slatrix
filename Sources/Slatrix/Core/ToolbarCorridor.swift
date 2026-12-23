import CoreGraphics
import Foundation

/// Decides which row a moving pointer means while the hovered row shows its buttons. A hand crossing a wide row to
/// them drifts out of it on the way, so a pointer heading for the buttons keeps its row a little past its edges.
/// Points and frames share one flipped or unflipped coordinate space.
struct ToolbarCorridor {
    /// How far past the row's edges it reaches, in points at 100% zoom.
    static let reach: CGFloat = 22
    /// How long the pointer stays on a row before its buttons appear.
    static let settle: TimeInterval = 0.08
    /// How long a pointer may stop outside its row, short of the buttons, before the row under it takes over.
    static let patience: TimeInterval = 0.25
    /// A pointer still for this long starts a new movement: where it was heading before says nothing.
    private static let pause: TimeInterval = 0.1

    enum Verdict: Equatable {
        /// The row under the pointer has it, the hovered one or another.
        case follow
        /// The hovered row keeps it on its way to the buttons, unless it stops for `patience`.
        case wait
        /// The hovered row keeps it for the button above or below it, having come here for one.
        case keep
    }

    private var last: (point: CGPoint, time: TimeInterval)?
    private var velocity = CGVector.zero
    private var held = false

    /// Where a pointer that came for the buttons means the one level with it.
    static func zone(_ buttons: CGRect, reach: CGFloat) -> CGRect { buttons.insetBy(dx: 0, dy: -reach) }

    /// `buttons` spans their columns, and is nil while none are showing.
    mutating func moved(
        to point: CGPoint, at time: TimeInterval, row: CGRect?, buttons: CGRect?, reach: CGFloat
    ) -> Verdict {
        // Rows shifting under a pointer held still don't move it.
        let moved = point != last?.point
        if moved {
            let from = last ?? (point, time)
            let memory = time - from.time < Self.pause ? 0.6 : 0
            velocity.dx = velocity.dx * memory + (point.x - from.point.x) * 0.4
            velocity.dy = velocity.dy * memory + (point.y - from.point.y) * 0.4
            last = (point, time)
        }

        var verdict = Verdict.follow
        if let row, let buttons, !buttons.contains(point) {
            let near = Self.zone(buttons, reach: reach).contains(point)
            let past = max(row.minY - point.y, point.y - row.maxY)
            let heading = (moved || held) && velocity.dx > 0 && velocity.dx >= abs(velocity.dy) * 0.8
            // On the line between two rows the pointer is already over the next one.
            if !(row.minY..<row.maxY).contains(point.y), near || past <= reach,
                heading || held && point.x >= buttons.minX
            {
                verdict = near ? .keep : .wait
            }
        }
        held = verdict != .follow
        return verdict
    }

    /// Whether the pointer is on its way to `buttons` from inside its row, give or take how a hand curves.
    func approaches(_ buttons: CGRect) -> Bool {
        guard let point = last?.point else { return false }
        let nearest = CGPoint(
            x: min(max(point.x, buttons.minX), buttons.maxX), y: min(max(point.y, buttons.minY), buttons.maxY))
        let corners = [buttons.minX, buttons.maxX].flatMap { x in
            [buttons.minY, buttons.maxY].map { CGPoint(x: x, y: $0) }
        }
        return ([nearest] + corners).contains { end in
            let way = CGVector(dx: end.x - point.x, dy: end.y - point.y)
            let along = velocity.dx * way.dx + velocity.dy * way.dy
            return along > 0 && along >= 0.8 * hypot(velocity.dx, velocity.dy) * hypot(way.dx, way.dy)
        }
    }

    /// Forgets the movement so far, so the row under the pointer has it.
    mutating func release() { self = ToolbarCorridor() }
}
