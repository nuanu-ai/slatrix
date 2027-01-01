# Slatrix design standards

Slatrix follows Slack for layout, wording, and keyboard flow while drawing in the host platform's native style: Apple's Human Interface Guidelines on macOS and Material 3 on Android. Shared color tokens and corner radii live in `design/tokens.json` and are checked by `DesignTokenTests` and `ThemeTests`.

## Themes and floating sidebar geometry

Every macOS theme uses the same window geometry. The sidebar floats as an inset rounded panel (`m.sidebarInset`, `m.radiusPanel`, `.elevation(.e1, cornerRadius: m.radiusPanel)`), while the conversation fills the window edge to edge on `colors.ground` and the right inspector on `colors.canvas`. Switching themes never shifts the sidebar header (`m.paneHeader - 2 * m.sidebarInset`), window buttons, search bar, or conversation frame.

Six curated themes split into two groups in Preferences:

- Neutral: Glass (default, translucent macOS sidebar vibrancy tinted by `colors.sidebar`, blending behind the window when docked and within the window in the narrow drawer), Neutral (opaque graphite sidebar), and Sand (warm paper canvas and sidebar).
- Colored: Aubergine, Jade, and Ocean. Each renders a rich colored floating sidebar with a built-in vertical gradient (`colors.sidebar` to `colors.sidebarEnd`) and light sidebar ink (`colors.onSidebar`).

Two independent toggles work on all six themes:

- Chat wallpaper (default on): draws repeating doodle tiles from `design/wallpaper.json` at `2.4%` opacity behind messages in the theme's ink in light mode and at `3%` in white in dark mode. It fills the empty places a chat of short messages leaves, and it never runs under words: around every text, avatar, reaction, quote, file, divider and sheet the ground is plain, and the pattern comes back over `36 pt`, half of it `18 pt` out at the sides and `10 pt` above and below (`WallpaperClearing`). The bar under the composer carries the pattern on.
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

Translucent fills (`colors.hover`, `colors.pressed`, `colors.selection`) are for controls inside a surface, sidebar rows on floating sidebar gradients, and secondary states on top of an already opaque background. Full-bleed list rows use opaque `colors.rowHover`. A message's band is opaque too (`colors.groundHover(thread:)`), so no doodle shows behind its buttons.

## Accent discipline and semantic color

The system accent is reserved for primary buttons, links, active selections, unread counts, and mentions of other people. Every theme keeps the user's macOS accent color instead of introducing competing brand hues.

Mentions that notify you (`@you` and `@room`) use warm amber so they separate immediately from links and ordinary mentions:

- Light mode: `#7a4d00` text on `#f2c744/0.30` fill (`#5c3900` under Increase contrast)
- Dark mode: `#ffe58f` text on `#cc8e14/0.22` fill

Every text, status, sidebar, and mention pairing meets WCAG AA (`>= 4.5:1`) across all six themes in light and dark mode, with Increase contrast both off and on, across steady-state surfaces (`canvas`, `rowHover`, `raised`, `surfaceCard`, `overlay`, `control`), floating sidebar surfaces, and all macOS system accent colors. Warm amber own mentions also meet `>= 4.5:1` over the transient jump highlight.

File-type icons use the shared `fileColors` palette as a soft tinted tile (`0.12` opacity fill in light mode, `0.16` in dark mode) with a subtle tinted hairline (`0.18` / `0.24`) and a deepened light or lifted dark vector symbol (`colors.fileGlyph(_:)`). All ten file kinds maintain at least `3.0:1` graphical contrast against their tile without turning into saturated solid blocks that compete with links.

## Avatars

Without a photo, an avatar is the person's color as a light tint under initials of the same hue, or a deep one in dark mode. A list of people stays calm, and the photos and mentions are what stands out.

People avatars are always circles (`AvatarView` with `cornerRadius: nil`), including in message rows, profile views, search results, and Preferences miniatures. Spaces and channels are rounded squares (`m.radiusSpace` or `m.radius`).

## Typography and reading rhythm

All sizes come from `TextRole` and `Metrics`, scaling uniformly with window zoom (`⌘=`, `⌘-`, `⌘0`, from `80%` to `200%`). Hard-coded point sizes outside `Views/DesignSystem` are rejected by `scripts/lint.sh`.

| Role | Size / Line height | Where it belongs |
| --- | --- | --- |
| `subheadline` | `11 / 14` | Timestamps, dividers, badges, `(edited)`, status labels |
| `caption` | `12 / 16` | Channel topics, reply previews, file metadata, inline errors |
| `body` | `13 / 16` | Sidebar, list rows, buttons, fields, author names (Semibold), file card names (Medium) |
| `reading` | `14 / 19` | Message bodies, composer text |
| `title3` | `15 / 20` | Channel and pane titles, sheet titles, space name |
| `title2` | `17 / 22` | Section titles |
| `title1` | `22 / 26` | Page headers |
| `largeTitle` | `26 / 32` | Empty states, channel welcome titles, sign-in |

Message bodies and the composer share reading line spacing, paragraph spacing, and line-breaking rules in `MessageBlocks`:

- `textBody` steps subtly calmer than `textPrimary` in normal contrast (`#dcdce2` vs `#f5f5f7` in dark neutral themes, `#2b2b30` vs `#1d1d1f` in light, and `#dbd5cc` / `#302b24` in Sand) so author names and headings anchor the timeline while long threads stay comfortable to read. Increase contrast returns `textBody` to full `textPrimary`.
- The font is the system's. A conversation is scanned before it is read, so what counts is how many messages show at once. An agent's report of ten lines took `396 pt` at `15 / 24` in a `720 pt` column (0.2.70) and takes `293 pt` now. Tighter lines than that run together at the column's width.
- Each break is wider than the one before it. Baseline to baseline: `19 pt` for a wrapped line, `22 pt` for a line break (`\n`), `26 pt` for a paragraph, `29 pt` for the next message (`27 pt` in compact, where each starts with its sender), and more again before another sender's name.
- What belongs together stands closer than what doesn't. A list's items are a line break apart and the list `0.5` of the font size from the text around it. A heading has `12 pt` above it and `0.2` of the font size below.
- Headings in a message are `22`, `18` and `16 pt`.
- No line ends in a short word that belongs to the next (Russian prepositions and conjunctions of one or two letters), starts with a dash, or holds one short last word. A link never tears after `https://`. `PillLayoutManager` keeps these together where they fit on a line, and prose has `lineBreakStrategy = .pushOut`.
- Rendered messages collapse a blank line between prose paragraphs to `blankLine` (`0.3` of the font size), and `<p>` paragraphs in formatted messages get the same gap. The composer keeps full editable blank lines for caret placement.
- Message headings are `textPrimary`. The system font tracks itself by size, so nothing adds its own letter spacing. Inline code uses `0.89x` reading size (`~12.5 pt` at `14 pt`) on a fill alone: a hairline around it ran into the comma after it. The spaces beside a code or mention pill widen so a word or another pill keeps `3 pt` clear of its edge, and a pill is exactly as tall as the font. Quotes use a crisp `0.18x` (`~2.5 pt`) vertical bar with softened body/secondary ink.
- Top-level fenced code blocks render as structured `CodeBlockView` cards on `colors.rowHover` with a `1px` `colors.border` hairline. A block with a Matrix HTML `language-*` label gets a quiet header bar with that label and a `Copy → ✓` button, and subtle theme-aware syntax tinting using semantic `AppColors` roles; a number is tinted only when it stands alone, not inside a word, version, file name or path. A block without a language has no header and no tinting, and its Copy button shows over the top corner on hover or keyboard focus. Code nested inside quotes or lists, and line-limited previews, stay inline with intact blank lines.
- A table (`MessageTableView`) is a card like a code block's, with the same corners, fill and room around it, but only as wide as its content. The header row is `12 pt` semibold in the secondary color on the code header's fill, cells are `13 pt` with `12 pt` at their sides, and hairlines part the rows. Numbers stand against their column's end in tabular figures. A cell's line is at most `320 pt`; to fit the message the widest columns wrap first, and only when words and numbers can't be kept whole does the table scroll sideways in itself, with a shade at the side where more of it is. Which tables show as one is in `spec/message-tables.json`; everywhere but a message's own row they are lines of text.

File names in `FileCard`, `FileRow`, and staged composer tiles stay visually subordinate to sender names: `.body` (`13 pt`) Medium for the filename and `.caption` (`12 pt`) muted text for type and size metadata.

## Conversation grid and grouping rhythm

A conversation is one column: the title, the messages, the composer and the jump pill start on the avatars' edge and end where the longest line does. It is at most `960 pt` wide (`ConversationGrid.rowWidth`), centered in a wider pane, and scales with zoom.

Slack runs messages across the whole pane, and here Slatrix parts from it on purpose: on a 32-inch display such a line runs past 250 characters, and the eye loses the start of the next one. The width is where more of it stops paying. On a 32-inch window, going from `720` to `960` makes a screen of long posts about 10% shorter; the next `320 pt` save two lines, and lists gain nothing past `860`. We have changed this back and forth, so before changing it again, measure it on the report snapshots (`AgentReports`), which are shaped like what agents post, and not on short sample chats.

Horizontal insets are `20 pt` for conversations and `16 pt` for threads (`ConversationGrid.inset(thread:)`), with avatar-to-text gaps of `12 pt` and `8 pt`. Collection feeds (Activity, Threads, Later, Drafts, Search) cap content at `920 pt` (`ConversationGrid.collectionWidth`) so wide monitors stay scannable.

Every message has `6 pt` below it. The space above is `6 pt` within a group, and `14 pt` after an attachment or when the sender changes. In compact density it is `5 pt` on both sides. Keeping the bottom inset constant lets the sender header disappear without moving the text when older messages join the group.

Pinned and saved marks follow the time on a sender header. On a grouped row they sit in the avatar gutter, and the hovered time takes their place; in compact density they sit just before the time. They never move the text. Sender headers stay on one line, with the full name in the tooltip and available to VoiceOver. A time's tooltip gives the full date.

A hovered message lies on one rounded band as wide as the column with `12 pt` past the avatars and the text. The band is even above and below the content on every row, leaving out the extra space above a new sender, while the whole row stays the hover target.

## Sheets

A conversation stands on `colors.ground`, a step under the canvas. A long message from someone else lies on a sheet over it while it is new. A sheet means one thing, "you have yet to read this": a report you have read stands on the ground like any other message, and your own never has a sheet. In a channel of reports a sheet under every one would mark nothing. What is long `MessageSheet` decides by the text alone, at any width or zoom: eight lines of about 100 characters, or four under a title, which is a heading or a first line that is bold throughout. A shorter new message stays on the ground, and the New line over it says that it is new.

- New (`sheetNew`): brighter than the ground, with an edge and a soft shadow. New means unread when it reached the screen: after the New line as the conversation opened, or come while the reader was away or further up. What comes in front of the reader is read as it comes and has no sheet, unless it was sent over a minute before, as after sleep or a lost connection.
- New and names the reader (`sheetMention`): warm, at any length, so a one-line mention gets a sheet too.

What a message lies on is settled when it first shows, so nothing changes color or height under the reader. Its sheet goes when the conversation is opened again, or when more comes after the reader has been at the newest message and left. Then only the drawing goes: the message keeps its place and its sender until the conversation is opened again, so no row moves. A sheet is `12 pt` wider than the text column on each side and as wide as the composer, with `m.radiusLarge` corners and `8 pt` between two in a row. It always shows its sender. Threads and compact density have no sheets.

On Android talk stays in bubbles, and only a new long message from someone else takes a sheet, in threads too: your own and what you have read stay in bubbles. A sheet there is a bubble as wide as the screen, `8 dp` from each side and `600 dp` at most, with its sender inside. `AppColors.on` makes its colors from the theme's own roles, so every theme and Material You get them by one rule. A new message that names you turns warm and stays the bubble or sheet it is. Nothing syncs while the app is hidden, so what was sent meanwhile is new however soon it comes after. Back after more than a minute, the conversation is laid as if it were opened again; after less, what it showed stays as it was.

The conversation fades into the ground over the `16 pt` under the header, with no line there: a line would cut the sheet that passes under it.

Your own messages, edits and deletions draw at full strength from the first frame. A clock shows by one still going after 2 seconds.

## Compact cards, bars, and toolbars

Components inside message rows hug their content instead of stretching into half-empty rectangles across wide windows:

- `FileCard` fits its content between `240 pt` minimum and `348 pt` maximum width (clamped to narrow panes), with a `36 pt` tinted `FileTypeIcon`, middle-truncated `.body` Medium filename, `.caption` metadata, `colors.surfaceCard` fill, and a `1px` border (`colors.border` at rest, `colors.borderStrong` on hover). Hovering reveals quiet trailing Download and More controls inside reserved horizontal padding so they never collide with the filename or shift row geometry.
- `ThreadRepliesBar` fits its content up to `340 pt` maximum width without a greedy spacer, placing the trailing chevron `8 pt` after "View thread". Hovering fills the bar with opaque `colors.overlay` and a `1px` `colors.border` hairline at constant height (`minHeight: 24 pt`), crossfading the label and nudging the chevron `2.5 pt` right over `Motion.overlay`.
- `TimelineDayDivider` is the date as a quiet word in the middle of the column, in a `30 pt` row, with no lines beside it. When the unread messages begin with that day, the New line runs through its row, so the two take one line. While the reader scrolls, the day at the top floats under the header until the next one pushes it up: a capsule on `colors.surfaceCard` with `.elevation(.floating)`, so it reads as lying on the text and not as a hole in it. It shows once they have gone 120 pt in one go, crossed into another day or jumped to a message, and fades a second after they stop; what the app moves by itself doesn't show it. Slack keeps its date there at rest because it is a button for going to a date. Ours is a label, and at rest it would only cover text.
- Reactions stand `8 pt` after a message's last word when all of them fit on that line, as tall as the line, so the first one moves nothing. Otherwise, and after a file, card, code, quote, heading, table or large emoji, they take a `22 pt` line of their own under the text. In compact density they always have their own line.
- The header's buttons sit in three `32 pt` capsules (`ToolbarCapsule`): what is in the conversation, back and forward, and search. They are glass from macOS 26 and `colors.control` before it.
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
