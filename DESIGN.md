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
- Each break is wider than the one before it. Baseline to baseline at 14 pt: about `21 pt` for a wrapped line, `22 pt` for a line break (`\n`), `26 pt` for a paragraph, `29 pt` for the next message (`28 pt` in compact), and more again before another sender's name in comfortable.
- A line break in prose adds `lineBreakSpacing` (`fontSize * 0.1`). List items, headings, and prose next to them have `blockSpacing` (`fontSize * 0.25`, `3.5 pt` at 14 pt). A quote's edge has a paragraph's gap.
- Non-code paragraphs enable `lineBreakStrategy = .pushOut` so macOS avoids leaving single-word orphans at the end of wrapped lines.
- Rendered messages collapse a blank line between prose paragraphs to `blankLine` (`fontSize * 0.3`, `4.2 pt` at 14 pt), and `<p>` paragraphs in formatted messages get the same gap. The composer keeps full editable blank lines for caret placement.
- Message headings carry subtle `-0.02 em` optical kerning in `textPrimary`; inline code uses `0.89x` reading size (`~12.5 pt` at `14 pt`) with a `0.5 pt` inset hairline around its pill. The spaces beside a code or mention pill widen so a word or another pill keeps `3 pt` (at 14 pt) clear of its edge. Quotes use a crisp `0.18x` (`~2.5 pt`) vertical bar with softened body/secondary ink.
- Top-level fenced code blocks render as structured `CodeBlockView` cards on `colors.rowHover` with a `1px` `colors.border` hairline. A block with a Matrix HTML `language-*` label gets a quiet header bar with that label and a `Copy → ✓` button, and subtle theme-aware syntax tinting using semantic `AppColors` roles; a number is tinted only when it stands alone, not inside a word, version, file name or path. A block without a language has no header and no tinting, and its Copy button shows over the top corner on hover or keyboard focus. Code nested inside quotes or lists, and line-limited previews, stay inline with intact blank lines.
- A table (`MessageTableView`) is a card like a code block's, with the same corners, fill and room around it, but only as wide as its content. The header row is `12 pt` semibold in the secondary color on the code header's fill, cells are `13 pt` with `12 pt` at their sides, and hairlines part the rows. Numbers stand against their column's end in tabular figures. A cell's line is at most `320 pt`; to fit the message the widest columns wrap first, and only when words and numbers can't be kept whole does the table scroll sideways in itself, with a shade at the side where more of it is. Which tables show as one is in `spec/message-tables.json`; everywhere but a message's own row they are lines of text.

File names in `FileCard`, `FileRow`, and staged composer tiles stay visually subordinate to sender names: `.body` (`13 pt`) Medium for the filename and `.caption` (`12 pt`) muted text for type and size metadata.

## Conversation grid and grouping rhythm

Conversation and thread timelines span the full width of their pane, matching Slack desktop. Horizontal insets are `20 pt` for conversations and `16 pt` for threads (`ConversationGrid.inset(thread:)`), with avatar-to-text gaps of `12 pt` and `8 pt`. Collection feeds (Activity, Threads, Later, Drafts, Search) cap content at `920 pt` (`ConversationGrid.collectionWidth`) so wide monitors stay scannable.

Every message has `5 pt` below it. The space above is `6 pt` within a group and in compact density, and `13 pt` after an attachment or when the sender changes. Keeping the bottom inset constant lets the sender header disappear without moving the text when older messages join the group.

Pinned and saved marks follow the time on a sender header. On a grouped row they sit in the avatar gutter, and the hovered time takes their place; in compact density they sit just before the time. They never move the text. Sender headers stay on one line, with the full name in the tooltip and available to VoiceOver. A time's tooltip gives the full date.

Hovered message rows paint a full-bleed opaque `colors.rowHover` band edge to edge across the pane, avoiding inset rounded boxes around nested cards and thread bars. The band starts `6 pt` above the content on every row, leaving out the extra space above a new sender, while the whole row stays the hover target.

Your own messages, edits and deletions draw at full strength from the first frame. A clock shows by one still going after 2 seconds.

## Compact cards, bars, and toolbars

Components inside message rows hug their content instead of stretching into half-empty rectangles across wide windows:

- `FileCard` fits its content between `240 pt` minimum and `348 pt` maximum width (clamped to narrow panes), with a `36 pt` tinted `FileTypeIcon`, middle-truncated `.body` Medium filename, `.caption` metadata, `colors.surfaceCard` fill, and a `1px` border (`colors.border` at rest, `colors.borderStrong` on hover). Hovering reveals quiet trailing Download and More controls inside reserved horizontal padding so they never collide with the filename or shift row geometry.
- `ThreadRepliesBar` fits its content up to `340 pt` maximum width without a greedy spacer, placing the trailing chevron `8 pt` after "View thread". Hovering fills the bar with opaque `colors.overlay` and a `1px` `colors.border` hairline at constant height (`minHeight: 24 pt`), crossfading the label and nudging the chevron `2.5 pt` right over `Motion.overlay`.
- `TimelineDayDivider` sets the date label inside an `18 pt` hairline capsule on `colors.canvas` flanked by muted divider lines, in a `36 pt` row. The day at the top stays under the header in the same pill, as in Slack: the divider's own pill stops there while its row scrolls on, and the next divider pushes it up.
- The buttons over the composer: the way to the newest message counts what others wrote below what was seen (`3 new messages`, on `accentFill`) and reads Jump to recent with nothing new. After a quote is followed, Back to reply stands to its left, and over it in a pane too narrow for both. They sit over the rows and move none.
- `MessageComposer` uses concentric geometry (`m.composerRadius` `14 pt` outer shell with `m.radius` `8 pt` inner send/format buttons and editing banner at a `6 pt` inset). Focus shifts the `1px` border from `colors.border` to contrast-checked `colors.focusRing` with a subtle `.e1` elevation lift over `Motion.overlay` instead of a wide blue halo.
- `MessageToolbar` sits inside the hovered row, not over its edge as in Slack, so reaching for it never leaves the message. Its bare buttons share the row's first line at the trailing edge, with no card, border or shadow. Each is a `32 pt` column as tall as the band around it, with no gap before the next and a `28 x 26 pt` hover shape (`6 pt` radius) inside. Where the first line has no room for them (long text, a long name, a quote, a code block, a wide image), they hang on the row's top edge in the same columns, as a `9 pt` radius card with `.elevation(.floating)`. The band follows the pointer at once. The buttons fade in after the pointer has stayed on the row for `80 ms` and leave at once. A pointer drifting out of the row on its way to them keeps the row for `22 pt` above or below the buttons (`ToolbarCorridor`). If it stops there over another row's text, link or other content, that row takes over after `250 ms`.
- Cards in side panes and settings (`PinnedMessagesView`, `PreferencesView`) sit on `colors.raised` with `m.radiusLarge` (`12 pt`) corners and a `1px` `colors.border` hairline.

In Accounts & Agents, separate rows and sections with a single `colors.border` divider. Add Account and Create Agent use matching small secondary buttons. Reserve the primary button for the next step inside a task. An agent’s page lists its channels first, then the ones it can be added to, in one list with one permission menu per row. The row under the pointer is filled from the channel’s name to its permission. Rows keep their places while the page is open, and a row being added shows its new permission at once.

## Motion

Motion stays quiet and respects macOS Reduce Motion. Every token in `Motion` uses a crisp exponential ease-out (`cubic-bezier(0.16, 1, 0.3, 1)`) and, except where noted, returns `nil` when `accessibilityDisplayShouldReduceMotion` is enabled:

- `Motion.overlay` (`120 ms` exponential ease-out): popovers, menus, toasts, hover toolbar entry, `ThreadRepliesBar` hover crossfade, `CodeBlockView` Copy feedback, composer focus lift, and the floating jump buttons (`6 pt` offset).
- `Motion.content` (`120 ms` exponential ease-out): late-arriving images fading over placeholders, typing indicator updates, and composer height changes when edit, formatting, or attachment strips toggle.
- `Motion.pane` (`150 ms` exponential ease-out): sidebar and side pane open/close transitions.
- `Motion.travelDuration` (`150 ms`, the same curve): rows sliding to their places after a change (below), Jump to recent and jumps to a message. The timeline is at its new place from the first frame and only the drawing eases in: all the way from within a screen, the last `160 pt` from farther. A message already in full view stays where it is and only lights up. One taller than the screen shows from its start.
- `Motion.arrival` (`150 ms`) and `Motion.markDuration` (`120 ms`), kept under Reduce Motion: new messages and reactions, and marks and edited text, fading in.
- `Motion.highlight` (`1 s` exponential ease-out): jump-to-message highlight fading out after landing.
- Live typing in `ChannelHeader` renders through `ShimmerText` (a quiet breathing accent dot with a sweeping gradient mask), falling back to static text under Reduce Motion.

In the timeline only what changed moves, and only while the reader watches. Rows are in their final places from the first frame, for clicks, scrolling and VoiceOver too, and only the drawing travels:

| Event | What the reader sees | Time |
|---|---|---|
| New messages while the list follows the newest | The list moves up by their height as one piece and they fade in | `150 ms` |
| Edit, reaction row, deletion | The row changes, its neighbors slide to their new places. Deleted words, in a quote too, are gone at once | `150 ms` |
| Reaction | A new chip grows from `85%`; a count rolls up or down. When reactions take another line over the replies, the row fades over into its new self | `150 ms` |
| Sent, read, saved, pinned, edited | The mark fades in where it stands | `120 ms` |

A change during a change adds to it from where the rows are drawn. A scroll, a resize or a zoom ends the sliding and the fades of rows at once. History, opening a conversation, messages over a minute old when they land, rows past the screen's edge, a change that comes with a jump, and changes that together would move the rows by a screen are in place at once. Reduce Motion keeps only the fades.

Borderless `.row` buttons dim to `70%` while pressed, at once, and ease back over `Motion.overlay`. Reaction chips and the replies bar (`.chip`) shrink to `95%` instead.

Row hover, selection changes, tab switches, and ordinary button clicks are instant. Never introduce bouncy springs or durations longer than `150 ms` for routine desktop chrome.
