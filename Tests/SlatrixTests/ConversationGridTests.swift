import Foundation
import Testing

@testable import Slatrix

struct ConversationGridTests {
    @Test(
        "The header, the messages and the composer keep to one readable column in the middle of a wide pane",
        arguments: [
            // (pane width, thread, leading, trailing)
            (1_200.0, false, 260.0, 940.0),  // 720 in the middle, 20 in from each end
            (600, false, 20, 580),  // a narrow pane, all of it
            (1_200, true, 256, 944),  // a thread, nearer the column's edges
        ] as [(CGFloat, Bool, CGFloat, CGFloat)])
    func column(width: CGFloat, thread: Bool, leading: CGFloat, trailing: CGFloat) {
        let column = ConversationGrid.column(width: width, thread: thread)
        #expect(column.leading == leading && column.trailing == trailing)
    }

    @Test("The title clears the window buttons and the sidebar's button, and starts over the messages where they start past them")
    func titleAfterChrome() {
        #expect(ConversationGrid.column(width: 600, thread: false, chrome: 130) == (130, 580))
        #expect(ConversationGrid.column(width: 1_200, thread: false, chrome: 130) == (260, 940))
    }
}
