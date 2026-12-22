#if DEBUG
import ImageIO
import SwiftUI

/// Every design system component in every state, for review before screens adopt it. Debug builds only:
/// Window ▸ Component Gallery, and `SLATRIX_SNAPSHOTS=1 swift test --filter Snapshots` renders it.
struct ComponentGallery: View {
    static let width: CGFloat = 1180
    @Environment(\.metrics) private var m
    @EnvironmentObject private var appearance: AppearanceStore
    @State private var matrix = MatrixService()
    @State private var people = PeopleService()

    var body: some View {
        let colors = appearance.colors
        VStack(alignment: .leading, spacing: m.sp40) {
            VStack(alignment: .leading, spacing: m.sp4) {
                Text("Slatrix design system").font(m.font(.largeTitle, .bold)).foregroundStyle(colors.textPrimary)
                Text("\(appearance.isDark ? "Dark" : "Light") · system accent · 100%")
                    .font(m.font(.body)).foregroundStyle(colors.textSecondary)
            }
            HStack(alignment: .top, spacing: m.sp40) {
                VStack(alignment: .leading, spacing: m.sp40) {
                    section("Color") { swatches }
                    section("Type") { typeScale }
                    section("Elevation") { elevation }
                }.frame(width: m(420), alignment: .leading)
                VStack(alignment: .leading, spacing: m.sp40) {
                    section("Buttons") { buttons }
                    section("Fields") { fields }
                    section("Avatars, badges and tags") { identity }
                    section("Section header") {
                        SectionHeader(title: "Channels", collapsed: false, onToggle: {}, addLabel: "Add channels") {
                            EmptyView()
                        }.frame(width: m(280))
                            .background { SidebarBackground(colors: appearance.colors, cornerRadius: m.radius) }
                            .clipShape(RoundedRectangle(cornerRadius: m.radius))
                            .environment(\.onSidebar, true)
                            .transformEnvironment(\.colorScheme) {
                                if appearance.colors.coloredSidebar { $0 = .dark }
                            }
                    }
                    section("Loading") { loading }
                    section("Tooltip") { tooltips }
                    section("Banners and toasts") { banners }
                }
            }
            section("Profile") { profile }
            section("Files") { files }
            section("Modals, tabs and people") { modals }
            section("Emoji") { emoji }
        }
        .padding(m.sp40).frame(width: m(Self.width), alignment: .leading)
        .background(colors.canvas).foregroundStyle(colors.textBody)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: m.sp16) {
            Text(title).font(m.font(.title3, .bold)).foregroundStyle(appearance.colors.textPrimary)
            content()
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(m.font(.subheadline)).foregroundStyle(appearance.colors.textSecondary)
    }

    // MARK: Tokens

    private var swatches: some View {
        let c = appearance.colors
        let groups: [(String, [(String, Color)])] = [
            (
                "Text",
                [
                    ("primary", c.textPrimary), ("body", c.textBody), ("secondary", c.textSecondary),
                    ("tertiary", c.textTertiary),
                ]
            ),
            (
                "Surface",
                [
                    ("canvas", c.canvas), ("row hover", c.rowHover), ("raised", c.raised),
                    ("surface card", c.surfaceCard), ("sunken", c.sunken), ("overlay", c.overlay),
                    ("sidebar", c.sidebar), ("control", c.control), ("scrim", c.scrim),
                ]
            ),
            (
                "Line and state",
                [
                    ("border", c.border), ("border strong", c.borderStrong), ("hover", c.hover),
                    ("pressed", c.pressed), ("selection", c.selection),
                    ("focus ring", c.focusRing),
                ]
            ),
            (
                "Accent and status",
                [
                    ("accent", c.accent), ("accent fill", c.accentFill), ("accent tint", c.accentTint),
                    ("mention", c.mentionFill), ("mention you", c.mentionYouFill),
                    ("destructive", c.destructive), ("warning", c.warning), ("success", c.success),
                    ("active", c.presenceActive),
                    ("away", c.presenceAway),
                ]
            ),
        ]
        return VStack(alignment: .leading, spacing: m.sp16) {
            ForEach(groups, id: \.0) { group in
                VStack(alignment: .leading, spacing: m.sp8) {
                    caption(group.0)
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.fixed(m(96)), spacing: m.sp8, alignment: .leading), count: 4),
                        alignment: .leading, spacing: m.sp8
                    ) {
                        ForEach(group.1, id: \.0) { swatch in
                            VStack(alignment: .leading, spacing: m.sp4) {
                                RoundedRectangle(cornerRadius: m.radius).fill(swatch.1).frame(height: m.sp32)
                                    .overlay(RoundedRectangle(cornerRadius: m.radius).strokeBorder(c.border))
                                caption(swatch.0)
                            }
                        }
                    }
                }
            }
        }
    }

    private var typeScale: some View {
        let roles: [(String, TextRole)] = [
            ("Hero 40", .hero), ("Large Title 26", .largeTitle), ("Title 1 22", .title1), ("Title 3 15", .title3),
            ("Reading 14", .reading), ("Body 13", .body), ("Caption 12", .caption), ("Subheadline 11", .subheadline),
        ]
        return VStack(alignment: .leading, spacing: m.sp8) {
            ForEach(roles, id: \.0) { role in
                HStack(alignment: .firstTextBaseline, spacing: m.sp12) {
                    caption(role.0).frame(width: m(96), alignment: .leading)
                    Text("Harbor").font(
                        m.font(role.1, role.1.points >= 22 ? .bold : role.1 == .title3 ? .semibold : .regular)
                    )
                    .foregroundStyle(appearance.colors.textPrimary)
                }
            }
        }
    }

    private var elevation: some View {
        HStack(spacing: m.sp24) {
            ForEach(
                [(Elevation.e1, "e1 toolbar"), (.floating, "floating bar"), (.e2, "e2 popover"), (.e3, "e3 modal")],
                id: \.1
            ) { level in
                caption(level.1).frame(width: m(104), height: m(64))
                    .background(appearance.colors.overlay, in: RoundedRectangle(cornerRadius: m.radiusLarge))
                    .elevation(level.0, cornerRadius: m.radiusLarge)
            }
        }.padding(.vertical, m.sp8)
    }

    // MARK: Components

    private var buttons: some View {
        let states = InteractionState.allCases
        return VStack(alignment: .leading, spacing: m.sp12) {
            HStack(spacing: m.sp12) {
                Color.clear.frame(width: m(84), height: 1)
                ForEach(states, id: \.self) { state in
                    caption("\(state)").frame(width: m(104), alignment: .leading)
                }
            }
            ForEach(ButtonKind.allCases, id: \.self) { kind in
                HStack(spacing: m.sp12) {
                    caption("\(kind)").frame(width: m(84), alignment: .leading)
                    ForEach(states, id: \.self) { state in
                        ButtonChrome(kind: kind, state: state) {
                            Text(kind == .destructive ? "Delete" : kind == .link ? "View all" : "Message")
                        }.font(m.font(.body)).frame(width: m(104), alignment: .leading)
                    }
                }
            }
            HStack(spacing: m.sp12) {
                caption("icon").frame(width: m(84), alignment: .leading)
                ForEach(states, id: \.self) { state in
                    IconChrome(state: state) {
                        Image(systemName: "bookmark").font(m.font(.title3))
                            .frame(width: m.iconButton, height: m.iconButton)
                    }.frame(width: m(104), alignment: .leading)
                }
            }
            HStack(spacing: m.sp12) {
                caption("round").frame(width: m(84), alignment: .leading)
                ForEach(states, id: \.self) { state in
                    IconChrome(state: state, round: true) {
                        Image(systemName: "moon").font(m.font(.title3))
                            .frame(width: m.iconButton, height: m.iconButton)
                    }.frame(width: m(104), alignment: .leading)
                }
            }
            HStack(spacing: m.sp12) {
                caption("toolbar").frame(width: m(84), alignment: .leading)
                ToolbarCapsule {
                    IconButton(symbol: "chevron.left", label: "Back", role: .body) {}
                    IconButton(symbol: "chevron.right", label: "Forward", role: .body) {}
                }
                ToolbarCapsule {
                    IconButton(symbol: "pin", label: "Pinned", role: .body) {}
                    IconButton(symbol: "ellipsis", label: "More", role: .body) {}
                }
            }
            HStack(spacing: m.sp12) {
                caption("sizes").frame(width: m(84), alignment: .leading)
                ForEach([ControlSize.small, .regular, .large], id: \.self) { size in
                    ButtonChrome(kind: .primary, state: .rest) { Text("Sign in") }.controlSize(size)
                }
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: m.sp12) {
            HStack(spacing: m.sp12) {
                FieldChrome(focused: false) { TextField("Channel name", text: .constant("")) }
                FieldChrome(focused: true) { TextField("Channel name", text: .constant("design-team")) }
            }
            HStack(spacing: m.sp12) {
                FieldChrome(focused: false, error: true) { TextField("Channel name", text: .constant("#?!")) }
                FieldChrome(focused: false) { TextField("Channel name", text: .constant("read only")) }
                    .disabled(true)
            }
            HStack(spacing: m.sp12) {
                SearchField(prompt: "Search Harbor", text: .constant(""), hint: "⌘ K")
                SearchField(prompt: "Find a member", text: .constant("julia"))
            }
        }.frame(width: m(560))
    }

    private var identity: some View {
        let c = appearance.colors
        return HStack(alignment: .center, spacing: m.sp20) {
            AvatarView(name: "Julia Park", size: m.avatarSmall)
            AvatarView(name: "Sam Ortiz", size: m.avatarMedium, presence: .active)
            AvatarView(name: "Alex Rivera", size: m.avatar, presence: .active)
            AvatarView(name: "Mina Cho", size: m.avatar, presence: .away)
            AvatarView(name: "Harbor", size: m.avatarLarge, presence: .active)
            CountBadge(text: "3")
            CountBadge(text: "99+")
            ReadTicks(read: false)
            ReadTicks(read: true)
            TagLabel(text: "You")
            TagLabel(text: "Invited")
            AvatarView(name: "Harbor", size: m.avatar, cornerRadius: m.radiusSpace)
            Circle().fill(c.accentFill).frame(width: m(6), height: m(6))
        }
    }

    /// Type tiles for every kind, and a card as a row shows it. Inline images and the viewer are in the snapshots.
    private var files: some View {
        let attachment = MessageAttachment(
            name: "Brand guidelines.pdf", url: "mxc://harbor.example/guidelines", mimeType: "application/pdf",
            size: 2_400_000)
        let message = ChatMessage(
            id: "$guidelines", roomID: "!design:harbor.example", senderID: "@julia:harbor.example",
            senderName: "Julia Park", body: attachment.name, timestamp: .now, kind: "m.file", attachment: attachment)
        return VStack(alignment: .leading, spacing: m.sp24) {
            HStack(alignment: .top, spacing: m.sp40) {
                HStack(alignment: .top, spacing: m.sp16) {
                    ForEach(FileKind.allCases, id: \.self) { kind in
                        VStack(spacing: m.sp4) {
                            FileTypeIcon(kind: kind)
                            caption(kind.label)
                        }
                    }
                }
                AttachmentView(matrix: matrix, message: message, attachment: attachment).frame(
                    width: m(FileCard.maxWidth), alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 0) {
                caption("Rows in Files: resting, hovered, an image and a link")
                fileRow(.file(.pdf), "Brand guidelines.pdf", "Shared by Julia Park in #design · Oct 24")
                fileRow(
                    .file(.spreadsheet), "Q4 budget.xlsx", "Shared by Sam Ortiz in #planning · Oct 22", hovering: true)
                fileRow(.thumbnail(sampleImage), "launch-hero.png", "Shared by Alex Rivera in #design · Oct 21")
                fileRow(.link, "https://harbor.example/roadmap", "Shared by Mina Cho in #design · Oct 20", file: false)
            }.frame(width: m(480))
        }
    }

    private func fileRow(
        _ tile: FileRowTile, _ name: String, _ caption: String, hovering: Bool = false, file: Bool = true
    ) -> some View {
        FileRow(
            tile: tile, name: name, caption: caption, onDownload: file ? {} : nil, hovering: hovering, onOpen: {},
            menu: { Button("Open in default app") {} })
    }

    private var sampleImage: CGImage? {
        PreviewMedia.thumbnail(MessageAttachment(name: "launch-hero.png", url: "preview://launch-hero.png"))
            .flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// Skeletons only: the spinner never stops moving, so a snapshot of it never settles.
    private var loading: some View {
        VStack(alignment: .leading, spacing: m.sp12) {
            SkeletonRows(count: 2).frame(width: m(420), height: m(132))
                .background(appearance.colors.canvas, in: RoundedRectangle(cornerRadius: m.radiusLarge))
                .overlay(RoundedRectangle(cornerRadius: m.radiusLarge).strokeBorder(appearance.colors.border))
            caption("Lines, for a quote still loading")
            SkeletonLines()
        }
    }

    private var tooltips: some View {
        HStack(alignment: .bottom, spacing: m.sp24) {
            Tooltip("Copy link")
            Tooltip(text: "Alice, Bob and you reacted with :+1:") { Text("👍").font(m.font(.largeTitle)) }
        }.padding(.vertical, m.sp8)
    }

    private var banners: some View {
        VStack(alignment: .leading, spacing: m.sp12) {
            Banner(text: "You’re offline. Check your connection.", symbol: "wifi.slash") {
                Button("Retry") {}
            }
            Banner(text: "Couldn’t save your drafts.", symbol: "exclamationmark.circle.fill", tone: .destructive) {
                Button("Retry") {}
            }
            Banner(
                text: "That message is no longer available.", symbol: "exclamationmark.triangle.fill",
                onDismiss: {})
            Toast(text: "Link copied")
        }.frame(width: m(560))
    }

    private var emoji: some View {
        HStack(alignment: .top, spacing: m.sp40) {
            VStack(alignment: .leading, spacing: m.sp8) {
                caption("Picker, for reactions and the composer")
                PopoverSurface { EmojiPicker(recent: ["👍", "🎉", "✅", "👀"]) { _ in } }
            }
            VStack(alignment: .leading, spacing: m.sp8) {
                caption("A hovered message's buttons, in its row and hung on its edge")
                ForEach([true, false], id: \.self) { inRow in
                    MessageToolbar(
                        quick: EmojiRecents.quick([]), isThread: false, isSaved: false, pending: false,
                        actions: MessageRowActions(react: { _ in }, openReactions: {}, forward: {}),
                        band: inRow ? .init(height: m.row, line: m.row / 2) : nil)
                }
            }
        }
    }

    private var modals: some View {
        HStack(alignment: .top, spacing: m.sp40) {
            ConfirmModal(
                title: "Delete message?", message: "This can’t be undone.", action: "Delete", onConfirm: {},
                onCancel: {}
            )
            .padding(-m.sp40)
            VStack(alignment: .leading, spacing: m.sp24) {
                TabBar(
                    tabs: [
                        .init(value: 0, title: "About"), .init(value: 1, title: "Members", count: 12),
                        .init(value: 2, title: "Settings"),
                    ], selection: .constant(1))
                HStack(spacing: m.sp8) {
                    FilterChip(title: "From", active: false)
                    FilterChip(title: "In: design", active: true)
                    FilterChip(title: "Exact phrase", active: false, menu: false)
                }
                VStack(spacing: 0) {
                    MenuRow(title: "Search for “launch”", selected: true) {
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                    MenuRow(title: "design", detail: "Harbor", selected: false) {
                    } icon: {
                        Image(systemName: "number")
                    }
                }.frame(width: m(400))
                VStack(spacing: 0) {
                    PersonRow(name: "Julia Park", userID: "@julia:harbor.example", presence: .active) {}
                    PersonRow(name: "Sam Ortiz", userID: "@sam:harbor.example", isYou: true, presence: .away) {}
                }.frame(width: m(400))
            }
        }
    }

    private var profile: some View {
        let person = ChatUser(id: "@julia:harbor.example", name: "Julia Park")
        return VStack(alignment: .leading, spacing: m.sp8) {
            caption("Side pane, from a click on a name or photo")
            ProfilePane(
                matrix: matrix, people: people, userID: person.id, fallback: person,
                onOpenConversation: { _ in }, onEditProfile: {}, onClose: {}
            )
            .frame(width: m(380), height: m(640))
            .overlay(RoundedRectangle(cornerRadius: m.radiusLarge).strokeBorder(appearance.colors.border))
            .clipShape(RoundedRectangle(cornerRadius: m.radiusLarge))
        }
    }
}
/// Keeps the debug Component Gallery window synced to global appearance and its own system color scheme, isolated
/// from whichever per-workspace theme override the main window happens to display.
struct ComponentGalleryHost: View {
    @ObservedObject var source: AppearanceStore
    @StateObject private var galleryAppearance = AppearanceStore(
        defaults: UserDefaults(suiteName: "SlatrixComponentGallery") ?? .standard)
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        ScrollView([.vertical, .horizontal]) { ComponentGallery() }
            .environmentObject(galleryAppearance)
            .environment(\.metrics, Metrics())
            .preferredColorScheme(galleryAppearance.preferredColorScheme)
            .onChange(of: systemScheme, initial: true) { _, scheme in galleryAppearance.systemIsDark = scheme == .dark }
            .onChange(of: source.mode, initial: true) { _, mode in galleryAppearance.mode = mode }
            .onChange(of: source.theme, initial: true) { _, theme in galleryAppearance.theme = theme }
            .onChange(of: source.increaseContrast, initial: true) { _, value in
                galleryAppearance.increaseContrast = value
            }
            .onChange(of: source.chatWallpaper, initial: true) { _, value in galleryAppearance.chatWallpaper = value }
    }
}
#endif
