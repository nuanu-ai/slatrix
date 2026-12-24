import SwiftUI

/// A side pane's title bar, for a thread, pinned messages, files or a profile: one inset, type and close button,
/// so moving from one pane to another changes only the words. It keeps to a thread's column, over the avatars and the
/// end of the text.
struct PaneHeader: View {
    let title: String
    var subtitle: String? = nil
    let closeLabel: String
    let onClose: () -> Void
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore

    var body: some View {
        let colors = appearance.colors
        HStack(spacing: m.sp8) {
            // Set as the channel's name and topic are beside it.
            HStack(alignment: .firstTextBaseline, spacing: m.sp12) {
                Text(title).font(m.font(.title3, .semibold)).foregroundStyle(colors.textPrimary).layoutPriority(1)
                if let subtitle {
                    Text(subtitle).font(m.font(.caption)).foregroundStyle(colors.textTertiary)
                }
            }.lineLimit(1)
            Spacer()
            CloseButton(label: closeLabel, action: onClose)
        }.padding(.horizontal, m.conversationInset(thread: true)).frame(height: m.paneHeader)
            .background(WindowDragArea())
    }
}

/// The round close button of panes, modals and dismissible errors.
struct CloseButton: View {
    var label = "Close"
    let action: () -> Void
    @EnvironmentObject private var appearance: AppearanceStore

    var body: some View {
        IconButton(symbol: "xmark", label: label, role: .body, round: true, action: action)
            .fontWeight(.semibold).foregroundStyle(appearance.colors.textSecondary)
    }
}
