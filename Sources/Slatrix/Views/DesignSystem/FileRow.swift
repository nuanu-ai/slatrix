import AppKit
import SwiftUI

/// A file in a list, as Slack's Files browser shows it: a 40 pt tile, the name, a muted line such as "Shared by Alice
/// in #design · Oct 24", and on hover or keyboard focus a download button and a ⋮ menu. A click opens it.
struct FileRow<Menu: View>: View {
    private enum Focus { case row, download, menu }
    private static var tileSide: CGFloat { 40 }
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    let tile: FileRowTile
    let name: String
    let caption: String
    var downloading = false
    /// Nil leaves out the download button, for a row without a file.
    var onDownload: (() -> Void)?
    @State var hovering = false
    let onOpen: () -> Void
    @ViewBuilder let menu: () -> Menu
    @FocusState private var focus: Focus?

    var body: some View {
        let colors = appearance.colors
        Button(action: onOpen) {
            HStack(spacing: m.sp12) {
                tileView
                VStack(alignment: .leading, spacing: m.sp2) {
                    FileNameText(name, role: .body, weight: .medium).foregroundStyle(colors.textPrimary)
                    Text(caption).font(m.font(.caption)).foregroundStyle(colors.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, m.sp12).padding(.vertical, m.sp8)
            .background(hovering ? colors.rowHover : .clear, in: RoundedRectangle(cornerRadius: m.radius))
        }
        .buttonStyle(.row).focused($focus, equals: .row).help(name)
        .accessibilityActions { if let onDownload { Button("Download", action: onDownload) } }
        .overlay(alignment: .trailing) {
            if hovering || downloading || focus != nil { actions.padding(.trailing, m.sp12) }
        }
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var tileView: some View {
        let colors = appearance.colors
        let shape = RoundedRectangle(cornerRadius: m.radius)
        switch tile {
        case .thumbnail(let image):
            shape.fill(colors.sunken)
                .overlay {
                    if let image { Image(decorative: image, scale: 1).resizable().scaledToFill().transition(.opacity) }
                }
                .frame(width: m(Self.tileSide), height: m(Self.tileSide)).clipShape(shape)
                .overlay(shape.strokeBorder(colors.border))
        case .file(let kind): FileTypeIcon(kind: kind, side: Self.tileSide)
        case .link:
            shape.fill(colors.sunken)
                .overlay {
                    Image(systemName: "link").font(m.font(.title3, .semibold)).foregroundStyle(colors.textSecondary)
                }
                .frame(width: m(Self.tileSide), height: m(Self.tileSide))
        }
    }

    private var actions: some View {
        let colors = appearance.colors
        let side = MessageToolbar.button
        let buttonCorner = m(6)
        return HStack(spacing: m(1)) {
            if downloading {
                DelayedProgress().frame(width: m(side), height: m(side))
            } else if let onDownload {
                IconButton(
                    symbol: "arrow.down.to.line", label: "Download", role: .body, side: side,
                    cornerRadius: buttonCorner, brightensOnHover: true, action: onDownload
                )
                .focused($focus, equals: .download)
            }
            SwiftUI.Menu(content: menu) {
                Image(systemName: "ellipsis").font(m.font(.body)).frame(width: m(side), height: m(side))
            }.menuStyle(.button).buttonStyle(.icon(cornerRadius: buttonCorner)).menuIndicator(.hidden)
                .help("More actions")
                .focused($focus, equals: .menu)
        }.foregroundStyle(colors.textSecondary).padding(m(3))
            .floatingToolbarSurface(cornerRadius: m(9))
    }
}

/// What leads a file row.
/// A file's name on one line, cut in the middle to fit as Finder cuts it, never with the ellipsis beside a dot.
struct FileNameText: View {
    let name: String
    let role: TextRole
    var weight: Font.Weight = .regular
    @Environment(\.metrics) private var m

    init(_ name: String, role: TextRole, weight: Font.Weight = .regular) {
        (self.name, self.role, self.weight) = (name, role, weight)
    }

    private var nsWeight: NSFont.Weight {
        switch weight {
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        default: .regular
        }
    }

    var body: some View {
        let font = NSFont.systemFont(ofSize: m.size(role), weight: nsWeight)
        // The whole name sets the line's height and how wide it may grow; the cut is drawn over it at the width it got.
        Text(name).lineLimit(1).hidden()
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Text(
                        FileName.middleTruncated(name) {
                            NSAttributedString(string: $0, attributes: [.font: font]).size().width <= proxy.size.width
                        }
                    ).lineLimit(1).fixedSize()
                }
            }
            .font(m.font(role, weight)).accessibilityLabel(name)
    }
}

enum FileRowTile {
    /// An image or video still; empty until it loads.
    case thumbnail(CGImage?)
    case file(FileKind)
    case link
}
