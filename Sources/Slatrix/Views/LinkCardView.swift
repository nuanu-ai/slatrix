import SwiftUI

/// A link's card: where it leads, the page's title and words, and its picture. Every part has its place from the
/// start, so nothing moves when the picture loads.
struct LinkCardView: View {
    private static let minWidth: CGFloat = 240
    private static let maxWidth: CGFloat = 440
    private static let picture: CGFloat = 76
    @Environment(\.metrics) private var m
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var appearance: AppearanceStore
    let matrix: MatrixService?
    let card: LinkCard
    @State private var hovering = false

    var body: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m.radiusLarge)
        FitWidthLayout(min: m(Self.minWidth), max: m(Self.maxWidth)) {
            Button {
                openURL(card.link)
            } label: {
                HStack(alignment: .top, spacing: m.sp12) {
                    VStack(alignment: .leading, spacing: m.sp2) {
                        Text(card.site).font(m.font(.caption)).foregroundStyle(colors.textSecondary).lineLimit(1)
                        Text(card.title).font(m.font(.body, .semibold)).foregroundStyle(colors.accent).lineLimit(2)
                        if let detail = card.detail {
                            Text(detail).font(m.font(.subheadline)).foregroundStyle(colors.textBody).lineLimit(2)
                        }
                    }
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let picture = card.image {
                        LinkCardPicture(matrix: matrix, source: picture).id(picture)
                            .frame(width: m(Self.picture), height: m(Self.picture))
                            .background(colors.hover).clipShape(RoundedRectangle(cornerRadius: m.radius))
                    }
                }
                .padding(.horizontal, m.sp12).padding(.vertical, m(10))
                .background(colors.surfaceCard, in: shape)
                .surfaceSheen(cornerRadius: m.radiusLarge)
                .overlay(shape.strokeBorder(hovering ? colors.borderStrong : colors.border))
                .animation(Motion.overlay, value: hovering)
            }
            .buttonStyle(.row).linkCursor().help(card.link.absoluteString).onHover { hovering = $0 }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isLink)
    }
}

private struct LinkCardPicture: View {
    let matrix: MatrixService?
    let source: String
    @State private var loaded: CGImage?

    var body: some View {
        // Its own key: the cache may hold the same address at another size.
        let key = source + "#card"
        Color.clear
            .overlay {
                if let image = loaded ?? matrix?.avatarImages.cachedImage(for: key) {
                    Image(decorative: image, scale: 1).resizable().scaledToFill().transition(.opacity)
                }
            }
            .task(id: key) {
                guard let matrix, matrix.avatarImages.cachedImage(for: key) == nil else { return }
                let started = ContinuousClock.now
                let image = await matrix.avatarImages.image(for: key, pixels: 256) {
                    try await matrix.avatarThumbnail(source, side: 256)
                }
                guard !Task.isCancelled else { return }
                withAnimation(Motion.arrival(since: started)) { loaded = image }
            }
    }
}
