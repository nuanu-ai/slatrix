import SwiftUI

/// Pictures one person sent one after another, each a message of its own. Their tiles are all one size, so one that
/// joins takes the next place and moves none of the others.
struct PhotoGrid: View {
    let photos: [TimelineMessageEntry]
    let matrix: MatrixService
    let context: TimelineRowContext
    @Environment(\.metrics) private var m

    var body: some View {
        let collapsed = photos.contains(where: \.mediaCollapsed)
        VStack(alignment: .leading, spacing: m.sp4) {
            MediaDisclosure(name: "\(photos.count) images", collapsed: collapsed) {
                let ids = photos.map(\.message.eventID)
                if collapsed {
                    matrix.collapsedMedia.subtract(ids)
                } else {
                    matrix.collapsedMedia.formUnion(ids)
                }
            }
            if !collapsed {
                PhotoGridLayout(m) {
                    ForEach(Array(photos.enumerated()), id: \.element.message.id) { index, photo in
                        PhotoTile(
                            photo: photo, place: "Image \(index + 1) of \(photos.count)", matrix: matrix,
                            context: context
                        )
                        // As an attachment on its own: an edit that replaces the picture starts over.
                        .id(photo.message.attachment)
                    }
                }
            }
        }
    }
}

/// Square tiles in rows of three, or of two where three would be too small to tell what they show.
struct PhotoGridLayout: Layout {
    private let largest: CGFloat
    private let smallest: CGFloat
    private let gap: CGFloat

    init(_ m: Metrics) {
        largest = m(180).rounded(.down)
        smallest = m(120)
        gap = m.sp4
    }

    private func tiles(across width: CGFloat) -> (columns: Int, side: CGFloat) {
        let columns = width < 3 * smallest + 2 * gap ? 2 : 3
        let side = (width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        return (columns, max(1, min(largest, side.rounded(.down))))
    }

    func size(of count: Int, across width: CGFloat) -> CGSize {
        let (columns, side) = tiles(across: width)
        func length(_ tiles: Int) -> CGFloat { CGFloat(tiles) * (side + gap) - gap }
        return CGSize(width: length(min(count, columns)), height: length((count + columns - 1) / columns))
    }

    /// Where the row of tiles that holds the one at `index` is, from the grid's top.
    func line(of index: Int, across width: CGFloat) -> (top: CGFloat, height: CGFloat) {
        let (columns, side) = tiles(across: width)
        return (CGFloat(index / columns) * (side + gap), side)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        size(of: subviews.count, across: proposal.width ?? .infinity)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (columns, side) = tiles(across: proposal.width ?? bounds.width)
        for (index, view) in subviews.enumerated() {
            view.place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(index % columns) * (side + gap),
                    y: bounds.minY + CGFloat(index / columns) * (side + gap)),
                proposal: ProposedViewSize(width: side, height: side))
        }
    }
}

/// The picture of a grid that its row's buttons act on, while the pointer is on them.
@Observable @MainActor final class PhotoAim {
    private(set) var id: String?
    func aim(at id: String?) { if self.id != id { self.id = id } }
}

private struct PhotoTile: View {
    @Environment(\.metrics) private var m
    @Environment(\.mentions) private var mentions
    @EnvironmentObject private var appearance: AppearanceStore
    let photo: TimelineMessageEntry
    let place: String
    let matrix: MatrixService
    let context: TimelineRowContext
    @State private var still: CGImage?
    @State private var loadFailed = false
    @State private var hovering = false
    @State private var downloading = false
    private var message: ChatMessage { photo.message }

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m.radius)
        let shown = still ?? matrix.cachedMediaImage(message)
        let actions = context.rowAttachmentActions(for: message)
        let marked = photo.highlighted || context.photoAim.id == message.id
        Button(action: actions.open) {
            shape.fill(colors.sunken)
                .overlay { if shown == nil, !loadFailed { PictureBlur(hash: message.attachment?.blurhash) } }
                .overlay {
                    if let shown {
                        Image(decorative: shown, scale: 1).resizable().interpolation(.high).scaledToFill()
                            .transition(.opacity)
                    } else if loadFailed {
                        Image(systemName: "photo").font(m.font(.title2)).foregroundStyle(colors.textTertiary)
                    }
                }
                .overlay(alignment: .bottom) {
                    if message.sendState != "sent" {
                        PendingUploadProgressOverlay(
                            store: matrix.uploadProgress, roomID: message.roomID, messageID: message.eventID)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(colors.border))
                .overlay {
                    shape.strokeBorder(colors.accent, lineWidth: m.sp2).opacity(marked ? 1 : 0)
                        .animation(marked ? nil : Motion.highlight, value: photo.highlighted)
                }
                .contentShape(shape)
        }
        .buttonStyle(.row).help(message.attachment?.name ?? "")
        .accessibilityLabel("Open \(place), \(message.attachment?.name ?? "")")
        .accessibilityActions {
            ForEach(context.accessibilityCommands(for: photo, actions: context.rowActions(for: photo))) { command in
                Button(command.title, action: command.perform).disabled(!command.isEnabled)
            }
        }
        .overlay(alignment: .bottomLeading) { answers.padding(m.sp4) }
        .overlay(alignment: .topTrailing) {
            if hovering || downloading {
                MediaActionsToolbar(matrix: matrix, message: message, actions: actions, downloading: $downloading)
                    .padding(m.sp4).transition(.opacity)
            }
        }
        .animation(Motion.hover(hovering), value: hovering)
        .onHover { hovering = $0 }
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(TimelineRow.space))
        } action: { [context, id = message.id] in
            context.photoFrames[id] = $0
        }
        // A sent file gets its server copy when its remote echo lands, and the still loads from that.
        .task(id: matrix.mediaImageKey(message)) { await load() }
    }

    /// What people answered this picture with.
    @ViewBuilder private var answers: some View {
        let actions = context.rowActions(for: photo)
        let replies = context.isThread ? 0 : message.replyCount ?? 0
        if !message.reactions.isEmpty || replies > 0 {
            WrappingRow(spacing: m.sp4) {
                ForEach(message.reactions, id: \.key) { reaction in
                    let people = reaction.tooltip(me: mentions.me) { id in
                        mentions.members.first { $0.id == id }?.name
                    }
                    Button {
                        actions.react?(reaction.key)
                    } label: {
                        MediaChip(
                            Text("\(EmojiCatalog.presented(reaction.key)) \(reaction.count)"), marked: reaction.mine)
                    }.buttonStyle(.row).disabled(actions.react == nil).help(people).accessibilityLabel(people)
                }
                if replies > 0 {
                    Button(action: actions.openReplies) {
                        MediaChip(
                            Text("\(Image(systemName: "bubble.left.fill")) \(replies)"), marked: photo.unreadReplies)
                    }.buttonStyle(.row).help("View thread")
                        .accessibilityLabel(replies == 1 ? "1 reply" : "\(replies) replies")
                }
            }
        }
    }

    private func load() async {
        guard still == nil, matrix.cachedMediaImage(message) == nil else { return }
        let started = ContinuousClock.now
        let image = await matrix.loadMediaImage(message)
        guard !Task.isCancelled else { return }
        loadFailed = image == nil
        if let image { withAnimation(Motion.arrival(since: started)) { still = image } }
    }
}
