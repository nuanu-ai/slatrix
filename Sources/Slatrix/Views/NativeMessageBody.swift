import AppKit
import SwiftUI

/// Who the mentions in a body name: the reader, whose pills are yellow, and the conversation's members, whose
/// display names replace bare IDs.
struct MentionContext: Equatable {
    var me: String?
    var members: [ChatUser] = []
}

private struct MentionContextKey: EnvironmentKey { static let defaultValue = MentionContext() }
extension EnvironmentValues {
    var mentions: MentionContext {
        get { self[MentionContextKey.self] }
        set { self[MentionContextKey.self] = newValue }
    }
}

struct NativeMessageBody: View {
    private var messageID: String?
    private var messageBody: String
    var formattedBody: String?
    /// Ends the text with Slack's inline "(edited)".
    private var edited: Bool
    private var showsSpoilerControl: Bool
    /// Off where a placeholder holds the row at text size until the body arrives, such as a Threads preview.
    private var largeEmoji: Bool
    private var role: TextRole
    private var textColor: Color?
    /// Compact mode's sender name, flowed inline before plain/inline text or stacked above block elements.
    private var senderName: String?
    private var onOpenSender: (() -> Void)?
    private var lastLine: LastLine?
    private var menuCommands: () -> [MessageMenuCommand]
    @EnvironmentObject private var appearance: AppearanceStore
    @Environment(\.metrics) private var m
    @Environment(\.openURL) private var openURL
    @Environment(\.mentions) private var mentions
    @Environment(\.lineLimit) private var lineLimit
    @State private var revealedSpoilerKey: SourceKey?

    private struct SourceKey: Hashable {
        var body: String
        var html: String?
    }
    init(
        messageID: String? = nil, body: String, formattedBody: String?, edited: Bool = false,
        showsSpoilerControl: Bool = true, largeEmoji: Bool = true, role: TextRole = .reading,
        textColor: Color? = nil, senderName: String? = nil, onOpenSender: (() -> Void)? = nil,
        lastLine: LastLine? = nil,
        menuCommands: @escaping () -> [MessageMenuCommand] = { [] }
    ) {
        self.messageID = messageID
        messageBody = body
        self.formattedBody = formattedBody
        self.edited = edited
        self.showsSpoilerControl = showsSpoilerControl
        self.largeEmoji = largeEmoji
        self.role = role
        self.textColor = textColor
        self.senderName = senderName
        self.onOpenSender = onOpenSender
        self.lastLine = lastLine
        self.menuCommands = menuCommands
    }

    static func canFlowInlineSender(_ rendered: RenderedMessageBody) -> Bool {
        guard !rendered.isJumbomoji, let first = rendered.runs.first else { return false }
        return first.block == MessageBlock() && !first.marker && !first.text.hasPrefix("\n")
    }

    /// Whether the message ends in a line of ordinary text, which reactions can stand after.
    static func endsInText(body: String, formattedBody: String?) -> Bool {
        let rendered = MessageBodyRenderer.shared.render(body: body, formattedBody: formattedBody)
        guard !rendered.isJumbomoji, !rendered.containsSpoilers, let last = rendered.runs.last?.block else {
            return false
        }
        return last.quote == 0 && !last.code && last.heading == 0 && last.cell == nil
    }

    private var source: SourceKey { SourceKey(body: messageBody, html: formattedBody) }

    var body: some View {
        let revealed = revealedSpoilerKey == source
        // Timelines render bodies as their items arrive, so this is a cache hit; anything else renders here, never as
        // literal text that is swapped for the formatted body a frame later.
        let rendered = MessageBodyRenderer.shared.render(
            body: messageBody, formattedBody: formattedBody, revealSpoilers: revealed)
        let colors = appearance.colors
        let flowSender = senderName != nil && Self.canFlowInlineSender(rendered)
        let fontSize = m.size(largeEmoji && rendered.isJumbomoji ? .largeTitle : role)
        let hasMentions = rendered.runs.contains { $0.mention != nil }
        let namedRuns =
            hasMentions
            ? MessageBodyRenderer.named(rendered.runs) { id in mentions.members.first { $0.id == id }?.name }
            : rendered.runs
        // A preview has no room for a table.
        let isRow = messageID != nil && lineLimit == nil
        let shownRuns = isRow ? namedRuns : MessageTable.asLines(namedRuns)
        let segments: [MessageBodySegment] =
            lineLimit == nil ? MessageBodySegment.split(shownRuns) : [.text(shownRuns)]
        let hasCard = segments.contains(where: \.isCard)
        let editedSuffix: NSAttributedString? =
            edited
            ? NSAttributedString(
                string: " (edited)",
                attributes: [
                    .font: m.nsFont(.subheadline), .foregroundColor: colors.nsTextSecondary,
                ]) : nil
        let palette = MentionPalette(
            me: mentions.me, text: colors.nsMentionText, fill: colors.nsMentionFill,
            ownText: colors.nsMentionYouText, ownFill: colors.nsMentionYouFill)
        let bodyNS = textColor.map(NSColor.init) ?? colors.nsTextBody
        let headingNS = textColor.map(NSColor.init) ?? colors.nsTextPrimary
        VStack(alignment: .leading, spacing: hasCard ? m(6) : m.sp2) {
            if let senderName, !flowSender {
                Button {
                    onOpenSender?()
                } label: {
                    Text(senderName).font(m.font(.reading, .semibold))
                        .foregroundStyle(colors.textPrimary).lineLimit(1).truncationMode(.tail)
                }.buttonStyle(.row).disabled(onOpenSender == nil).linkCursor().help("View profile").rowPart()
            }
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isFirst = index == 0
                let isLast = index == segments.count - 1
                switch segment {
                case .text(let runs):
                    NativeSelectableMessageText(
                        runs: runs,
                        fontSize: fontSize, textColor: bodyNS,
                        headingColor: headingNS,
                        quoteColor: colors.nsTextSecondary, linkColor: colors.nsAccent,
                        mentions: palette,
                        senderPrefix: isFirst && flowSender
                            ? senderName.map { InlineSenderPrefix(name: $0, color: colors.nsTextPrimary) }
                            : nil,
                        onOpenSender: isFirst && flowSender ? onOpenSender : nil,
                        suffix: isLast ? editedSuffix : nil, lastLine: isLast ? lastLine : nil,
                        menuCommands: menuCommands, onOpenURL: { openURL($0) })
                case .codeBlock(let code, let language):
                    CodeBlockView(code: code, language: language, messageID: messageID).rowPart()
                case .table(let runs):
                    MessageTableView(
                        runs: runs, mentions: palette, menuCommands: menuCommands, onOpenURL: { openURL($0) }
                    ).rowPart()
                }
            }
            if edited, segments.last?.isCard == true {
                Text("(edited)").font(m.font(.subheadline)).foregroundStyle(colors.textSecondary).rowPart()
            }
            if showsSpoilerControl && rendered.containsSpoilers {
                Button(revealed ? "Hide spoilers" : "Show spoilers") {
                    revealedSpoilerKey = revealed ? nil : source
                }.buttonStyle(.textLink).font(m.font(.subheadline)).accessibilityLabel(
                    revealed ? "Hide message spoilers" : "Reveal message spoilers"
                ).rowPart()
            }
        }
    }

}
