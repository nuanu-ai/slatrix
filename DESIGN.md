# Slatrix design standards

Slatrix follows Slack for layout, wording, and keyboard flow while drawing in the host platform's native style: Apple's Human Interface Guidelines on macOS and Material 3 on Android. Shared color tokens and corner radii live in `design/tokens.json` and are checked by `DesignTokenTests` and `ThemeTests`.

## Themes and floating sidebar geometry

Every macOS theme uses the same window geometry. The sidebar floats as an inset rounded panel (`m.sidebarInset`, `m.radiusPanel`, `.elevation(.e1, cornerRadius: m.radiusPanel)`), while the conversation and right inspector fill the window edge to edge on `colors.canvas`. Switching themes never shifts the sidebar header (`m.paneHeader - 2 * m.sidebarInset`), window buttons, search bar, or conversation frame.

Six curated themes split into two groups in Preferences:

- Neutral: Glass (default, translucent macOS sidebar vibrancy tinted by `colors.sidebar`, blending behind the window when docked and within the window in the narrow drawer), Neutral (opaque graphite sidebar), and Sand (warm paper canvas and sidebar).
- Colored: Aubergine, Jade, and Ocean. Each renders a rich colored floating sidebar with a built-in vertical gradient (`colors.sidebar` to `colors.sidebarEnd`) and light sidebar ink (`colors.onSidebar`).

Two independent toggles work on all six themes:

- Chat wallpaper (default on): draws repeating doodle tiles from `design/wallpaper.json` at `2.5%` opacity (`0.025`) behind messages, using subtle theme-tinted ink in light mode and white in dark mode. Opaque `rowHover`, `surfaceCard`, and `overlay` surfaces block the texture cleanly.
- Increase contrast (default off, also combined with macOS Increase Contrast): doubles border and selection line strength (`lines = 2.0`), deepens dark canvases to pure or near black (`#000000`, `#050403` for Sand), raises text and status contrast, and adds a `1pt` border to the floating sidebar.

Workspaces can override the global theme individually. When a space is open, Preferences lets the user pick a theme for all workspaces or for the active space alone, with a "Use default" reset back to the global choice.

## Surface luminance ladder

Surfaces step cleanly in luminance so floating chrome and cards never sink into a hovered row, and wallpaper doodles never bleed through interactive surfaces. Every surface in the ladder is opaque (`alpha == 1.0`).

In dark mode, elevation rises strictly from canvas to overlay:

`canvas < rowHover < control < raised <= surfaceCard < overlay`

| Palette | `canvas` | `rowHover` | `raised` | `surfaceCard` | `overlay` |
| --- | --- | --- | --- | --- | --- |
| Neutral base (Glass, Neutral, Aubergine, Jade, Ocean) | `#141416` | `#1b1b1f` | `#222227` | `#222227` | `#27272d` |
| Sand | `#171512` | `#1f1c18` | `#27231e` | `#27231e` | `#2e2a24` |
| Neutral base (Increase contrast) | `#000000` | `#101012` | `#19191d` | `#19191d` | `#222226` |
| Sand (Increase contrast) | `#050403` | `#13110e` | `#1e1a16` | `#1e1a16` | `#27231d` |

In light mode, background bands step down from the canvas (`canvas > rowHover > raised`) while interactive cards (`surfaceCard`) and floating bars (`overlay`) lift above `rowHover` with a `1px` `colors.border` hairline:

| Palette | `canvas` | `rowHover` | `raised` | `surfaceCard` | `overlay` |
| --- | --- | --- | --- | --- | --- |
| Neutral base (Glass, Neutral, Aubergine, Jade, Ocean) | `#ffffff` | `#f6f6f8` | `#f2f2f5` | `#ffffff` | `#fbfbfd` |
| Sand | `#fdfbf7` | `#f7f3eb` | `#f2ece2` | `#fffdfa` | `#fffdfa` |
| Neutral base (Increase contrast) | `#ffffff` | `#f5f5f7` | `#f0f0f2` | `#ffffff` | `#ffffff` |
| Sand (Increase contrast) | `#fdfbf7` | `#f7f3eb` | `#f2ece2` | `#fffdfa` | `#fffdfa` |

Translucent fills (`colors.hover`, `colors.pressed`, `colors.selection`) are for controls inside a surface, sidebar rows on floating sidebar gradients, and secondary states on top of an already opaque background. Full-bleed list and timeline rows use opaque `colors.rowHover`.

## Accent discipline and semantic color

The system accent is reserved for primary buttons, links, active selections, unread counts, and mentions of other people. Every theme keeps the user's macOS accent color instead of introducing competing brand hues.

Mentions that notify you (`@you` and `@room`) use warm amber so they separate immediately from links and ordinary mentions:

- Light mode: `#7a4d00` text on `#f2c744/0.30` fill (`#5c3900` under Increase contrast)
- Dark mode: `#ffe58f` text on `#cc8e14/0.22` fill

Every text, status, sidebar, and mention pairing meets WCAG AA (`>= 4.5:1`) across all six themes in light and dark mode, with Increase contrast both off and on, across steady-state surfaces (`canvas`, `rowHover`, `raised`, `surfaceCard`, `overlay`, `control`), floating sidebar surfaces, and all macOS system accent colors. Warm amber own mentions also meet `>= 4.5:1` over the transient jump highlight.

File-type icons use the shared `fileColors` palette as a soft tinted tile (`0.12` opacity fill in light mode, `0.16` in dark mode) with a subtle tinted hairline (`0.18` / `0.24`) and a deepened light or lifted dark vector symbol (`colors.fileGlyph(_:)`). All ten file kinds maintain at least `3.0:1` graphical contrast against their tile without turning into saturated solid blocks that compete with links.

## Avatars

People avatars are always circles (`AvatarView` with `cornerRadius: nil`), including in message rows, profile views, search results, and Preferences miniatures. Spaces and channels are rounded squares (`m.radiusSpace` or `m.radius`).

## Typography and reading rhythm

All sizes come from `TextRole` and `Metrics`, scaling uniformly with window zoom (`⌘=`, `⌘-`, `⌘0`, from `80%` to `200%`). Hard-coded point sizes outside `Views/DesignSystem` are rejected by `scripts/lint.sh`.

| Role | Size / Line height | Where it belongs |
| --- | --- | --- |
| `subheadline` | `11 / 14` | Timestamps, dividers, badges, `(edited)`, status labels |
| `caption` | `12 / 16` | Channel topics, reply previews, file metadata, inline errors |
| `body` | `13 / 16` | Sidebar, list rows, buttons, fields, file card names (Medium) |
| `reading` | `14 / 21` | Message bodies, author names (Semibold), composer text |
| `title3` | `15 / 20` | Pane headers, sheet titles, space name, message `h3`-`h6` |
| `title2` | `17 / 22` | Message `h2` |
| `title1` | `22 / 26` | Page headers, message `h1` |
| `largeTitle` | `26 / 32` | Empty states, channel welcome titles, sign-in |

Message bodies and the composer share reading line spacing, paragraph spacing, and line-breaking rules in `MessageBlocks`:

- `textBody` steps subtly calmer than `textPrimary` in normal contrast (`#dcdce2` vs `#f5f5f7` in dark neutral themes, `#2b2b30` vs `#1d1d1f` in light, and `#dbd5cc` / `#302b24` in Sand) so author names and headings anchor the timeline while long threads stay comfortable to read. Increase contrast returns `textBody` to full `textPrimary`.
- Reading line spacing scales with `fontSize` (`fontSize * 0.27`, producing ~21 pt lines at 14 pt).
- Non-code paragraphs carry `paragraphSpacing` (`fontSize * 0.25`, `3.5 pt` at 14 pt) so explicit line breaks (`\n`) separate cleanly from soft-wrapped lines inside the same paragraph.
- Non-code paragraphs enable `lineBreakStrategy = .pushOut` so macOS avoids leaving single-word orphans at the end of wrapped lines.
- Rendered messages collapse blank lines between non-code paragraphs to `0.5 * fontSize` (`7 pt` at 14 pt) with zero extra `paragraphSpacing`, giving multi-paragraph posts clear air while the composer keeps full editable blank lines for caret placement.
- Message headings carry subtle `-0.02 em` optical kerning in `textPrimary`; inline code uses `0.89x` reading size (`~12.5 pt` at `14 pt`) with a `0.5 pt` inset hairline around its pill; quotes use a crisp `0.18x` (`~2.5 pt`) vertical bar with softened body/secondary ink.
- Top-level fenced code blocks render as structured `CodeBlockView` cards on `colors.raised` with a `1px` `colors.border` hairline, a quiet header bar showing the Matrix HTML `language-*` label and a `Copy → ✓` button, and subtle theme-aware syntax tinting using semantic `AppColors` roles. Code nested inside quotes or lists, and line-limited previews, stay inline with intact blank lines.

File names in `FileCard`, `FileRow`, and staged composer tiles stay visually subordinate to sender names: `.body` (`13 pt`) Medium for the filename and `.caption` (`12 pt`) muted text for type and size metadata.

## Conversation grid and grouping rhythm

Conversation and thread timelines span the full width of their pane, matching Slack desktop. Horizontal insets are `20 pt` for conversations and `16 pt` for threads (`ConversationGrid.inset(thread:)`), with avatar-to-text gaps of `12 pt` and `8 pt`. Collection feeds (Activity, Threads, Later, Drafts, Search) cap content at `920 pt` (`ConversationGrid.collectionWidth`) so wide monitors stay scannable.

In comfortable density, every message has `2 pt` below it. The space above is `5 pt` within a group and `12 pt` after an attachment or when the sender changes. Keeping the bottom inset constant lets the sender header disappear without moving the text when older messages join the group.

The pin sits in the gap before the text. Sender headers stay on one line, with the full name in the tooltip and available to VoiceOver.

Hovered message rows paint a full-bleed opaque `colors.rowHover` band edge to edge across the pane, avoiding inset rounded boxes around nested cards and thread bars.

## Compact cards, bars, and toolbars

Components inside message rows hug their content instead of stretching into half-empty rectangles across wide windows:

- `FileCard` fits its content between `240 pt` minimum and `348 pt` maximum width (clamped to narrow panes), with a `36 pt` tinted `FileTypeIcon`, middle-truncated `.body` Medium filename, `.caption` metadata, `colors.surfaceCard` fill, and a `1px` border (`colors.border` at rest, `colors.borderStrong` on hover). Hovering reveals quiet trailing Download and More controls inside reserved horizontal padding so they never collide with the filename or shift row geometry.
- `ThreadRepliesBar` fits its content up to `340 pt` maximum width without a greedy spacer, placing the trailing chevron `8 pt` after "View thread". Hovering fills the bar with opaque `colors.overlay` and a `1px` `colors.border` hairline at constant height (`minHeight: 24 pt`), crossfading the label and nudging the chevron `2.5 pt` right over `Motion.overlay`.
- `TimelineDayDivider` sets the date label inside an `18 pt` hairline capsule on `colors.canvas` flanked by muted divider lines, preserving the `36 pt` comfortable (`38 pt` compact) divider rhythm.
- `MessageComposer` uses concentric geometry (`m.composerRadius` `14 pt` outer shell with `m.radius` `8 pt` inner send/format buttons and editing banner at a `6 pt` inset). Focus shifts the `1px` border from `colors.border` to contrast-checked `colors.focusRing` with a subtle `.e1` elevation lift over `Motion.overlay` instead of a wide blue halo.
- `MessageToolbar` sits inside the hovered row, not over its edge as in Slack, so reaching for it never leaves the message. Its bare buttons share the row's first line at the trailing edge, with no card, border or shadow. Each is a `32 pt` column as tall as the band around it, with no gap before the next and a `28 x 26 pt` hover shape (`6 pt` radius) inside. Where the first line has no room for them (long text, a long name, a quote, a code block, a wide image), they hang on the row's top edge as a `9 pt` radius card with `.elevation(.floating)`. The band follows the pointer at once. The buttons fade in after the pointer has stayed on the row for `80 ms` and leave at once. A pointer drifting out of the row on its way to them keeps the row for `22 pt` above or below (`ToolbarCorridor`).
- Cards in side panes and settings (`PinnedMessagesView`, `PreferencesView`) sit on `colors.raised` with `m.radiusLarge` (`12 pt`) corners and a `1px` `colors.border` hairline.

In Accounts & Agents, separate rows and sections with a single `colors.border` divider. Add Account and Create Agent use matching small secondary buttons. Reserve the primary button for the next step inside a task.

## Motion

Motion stays quiet and respects macOS Reduce Motion. Every token in `Motion` uses a crisp exponential ease-out (`cubic-bezier(0.16, 1, 0.3, 1)`) and returns `nil` when `accessibilityDisplayShouldReduceMotion` is enabled:

- `Motion.overlay` (`120 ms` exponential ease-out): popovers, menus, toasts, hover toolbar entry, `ThreadRepliesBar` hover crossfade, `CodeBlockView` Copy feedback, composer focus lift, and floating jump pill (`6 pt` offset).
- `Motion.content` (`120 ms` exponential ease-out): late-arriving images fading over placeholders, typing indicator updates, and composer height changes when edit, formatting, or attachment strips toggle.
- `Motion.pane` (`150 ms` exponential ease-out): sidebar and side pane open/close transitions.
- `Motion.highlight` (`1 s` exponential ease-out): jump-to-message highlight fading out after landing.
- Live typing in `ChannelHeader` renders through `ShimmerText` (a quiet breathing accent dot with a sweeping gradient mask), falling back to static text under Reduce Motion.

Row hover, selection changes, tab switches, and ordinary button clicks are instant. Never introduce bouncy springs or durations longer than `150 ms` for routine desktop chrome.
