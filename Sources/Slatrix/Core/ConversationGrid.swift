import Foundation

/// The conversation's one column, in points at 100% zoom: the title, the messages, the composer and the jump pill all
/// start on the avatars' edge and end where the longest line of text does.
enum ConversationGrid {
    /// Rows stop at this width, centered in a wider pane. Narrower, long messages grow by lines the pane has room for;
    /// wider, they hardly get shorter and the eye loses the start of the next line.
    static let rowWidth: CGFloat = 960
    /// Collection feeds (Activity, Threads, Later, Drafts, Search) cap prose and cards here on ultrawide displays.
    static let collectionWidth: CGFloat = 920
    /// From a row's edge to the avatar, and from the end of the text to the row's other edge.
    static func inset(thread: Bool) -> CGFloat { thread ? 16 : 20 }
    /// Between the avatar and the text: a thread's pane is narrow, so its rows give the text more of it.
    static func gap(thread: Bool) -> CGFloat { thread ? 8 : 12 }

    /// The column's edges in a pane `width` wide. Where the window buttons and the sidebar's button lead the toolbar,
    /// up to `chrome`, the title starts after them instead.
    static func column(width: CGFloat, thread: Bool, chrome: CGFloat = 0) -> (leading: CGFloat, trailing: CGFloat) {
        let margin = max(0, width - rowWidth) / 2 + inset(thread: thread)
        return (max(margin, chrome), width - margin)
    }
}
