---
name: Slatrix for Android
description: Slack-familiar conversations on Matrix, built for Android 15 (Design B).
colors:
  light-canvas: "#ffffff"
  light-raised: "#f1f2f4"
  light-sunken: "#e6e8eb"
  light-overlay: "#ffffff"
  light-text-primary: "#0f1115"
  light-text-secondary: "#555961"
  light-text-tertiary: "#696d75"
  light-border: "#e2e4e8"
  light-border-strong: "#c4c7cd"
  light-accent: "#1a64d6"
  light-wallpaper: "#e6ebf2"
  light-wallpaper-doodle: "#1a64d6/0.07"
  light-bubble-in: "#ffffff"
  light-bubble-edge: "#000000/0"
  light-glass: "#ffffff/0.6"
  light-glass-header: "#ffffff/0.92"
  dark-canvas: "#0f1012"
  dark-raised: "#1c1d21"
  dark-sunken: "#0a0b0d"
  dark-overlay: "#26272c"
  dark-text-primary: "#f1f2f4"
  dark-text-secondary: "#aeb1b9"
  dark-text-tertiary: "#9a9da5"
  dark-border: "#2c2e33"
  dark-border-strong: "#45474d"
  dark-accent: "#7aa9ff"
  dark-wallpaper: "#101317"
  dark-wallpaper-doodle: "#ffffff/0.045"
  dark-bubble-in: "#2a2c33"
  dark-bubble-edge: "#000000/0"
  dark-glass: "#28292e/0.55"
  dark-glass-header: "#16171a/0.92"
  accent-fill: "#1a64d6"
  on-accent: "#ffffff"
  mention-you-light-text: "#8a5a00"
  mention-you-light-fill: "#f2c744/0.4"
  mention-you-dark-text: "#f2c744"
  mention-you-dark-fill: "#f2c744/0.2"
rounded:
  extraSmall: "4dp"
  small: "8dp"
  medium: "12dp"
  large: "16dp"
  bubble: "20dp"
  extraLarge: "28dp"
spacing:
  line: "2dp"
  tiny: "4dp"
  small: "8dp"
  medium: "12dp"
  large: "16dp"
  section: "24dp"
---

# Design System: Slatrix for Android

Slatrix Android follows Slack's navigation, wording, and keyboard behavior while wearing Material 3 chrome and a messenger look (Design B). Neutral surfaces hold lists and forms, one saturated blue accent marks interactive elements and outgoing bubbles, and conversations sit on a tinted wallpaper canvas under frosted glass bars.

All visual tokens, dimensions, and animation specs live in `ui/designsystem/`. `../design/tokens.json` (`"android"` section plus shared `fileColors` and `avatarColors`) owns every color and corner radius, `DesignTokens.kt` mirrors it, and `DesignTokensTest` verifies them together. Android's `DesignTokenDetector` lint rule rejects raw `Color`, literal `.dp` / `.sp` / `.em` values, and raw Compose animation specs anywhere outside `ui/designsystem/`.

## Color, Themes, and Surfaces

Appearance is split into three independent controls in `AppearancePreferences` and applied through `SlatrixTheme`:

- Color mode: System, Light, or Dark.
- Theme palette (`AndroidTheme`): six choices in two groups. The Neutral group has Neutral (cool grays with blue accent), Material You (dynamic colors from the phone's wallpaper via `dynamicLightColorScheme` and `dynamicDarkColorScheme`), and Sand (warm paper surfaces and sand-tinted wallpaper). The Colored group has Aubergine (plum), Jade (forest green), and Ocean (marine blue), each tinting its surfaces, outgoing bubbles, frosted glass chrome, and chat wallpaper while keeping WCAG AA contrast in both light and dark modes. Existing installs with legacy `wallpaperColors = true` migrate automatically to Material You on read.
- Two independent toggles that apply on top of every theme: Chat wallpaper (`chatWallpaper`, on by default) shows or hides the tiled doodle overlay behind messages while keeping the tinted `wallpaper` backdrop, and Increase contrast (`increaseContrast`, off by default) strengthens borders and text contrast, deepens dark canvas to `#000000`, and keeps incoming bubbles borderless with stronger separation against the wallpaper.

Workspaces can override the global palette (`workspaceThemes` keyed by Matrix space ID and isolated per signed-in account). `SlatrixApp` resolves the active workspace theme in memory so switching spaces updates the palette immediately, and Preferences offers a scope toggle (`All workspaces` or the current workspace) with a `Use default` reset when an override is set.

Static palettes live under `"android"` (`"colors"` for Neutral and `"themes"` for `sand`, `aubergine`, `jade`, and `ocean`) in `../design/tokens.json`, mirrored in `DesignTokens.kt` and checked by `DesignTokensTest` and `SlatrixThemeTest`. Read colors through `SlatrixTheme.colors` so every screen stays coherent across palettes, color modes, and contrast settings.

In conversations (both channels and threads), messages float over a tinted `wallpaper` surface (`#e6ebf2` light and `#101317` dark in Neutral) patterned with a tiled 240 dp doodle shader (`Wallpaper.kt`). When Chat wallpaper is on, doodles draw at `0.07` alpha in light mode (tinted by the theme) and `0.045` alpha in dark mode (`#ffffff/0.045`, or `onSurface/0.045` under Material You). Turning Chat wallpaper off skips the doodle tile and draws only the solid `wallpaper` color.

Incoming bubbles fill with `bubbleIn` (`#ffffff` light, `#2a2c33` dark in Neutral) and have no border stroke (`bubbleEdge` is `#000000/0` across every theme and contrast mode, and `BubbleNode` skips the edge pass whenever alpha is zero). Outgoing bubbles use `accentFill` wrapped in `OnAccentFill`, which maps text to `onAccent`, metadata to `bubbleOutMeta` (`#ffffff/0.9`), dividers to `bubbleOutRule` (`#ffffff/0.22`), and underlines links so they stay legible on the accent fill.

Mentions of other people use `mentionText` and `mentionFill` in the theme's accent hue. Mentions of you keep warm amber across every theme (`#f2c744` fill at 40% light and 20% dark, with `#8a5a00` light and `#f2c744` dark text), matching the jump highlight wash so messages addressed to you stand out immediately.

Shared file colors (`design/tokens.json`) tint attachment badges calmly. On neutral surfaces and incoming bubbles, `AppColors.fileTileFill` draws a 14% tinted square (`40dp`, `shapes.small`) behind `AppColors.fileTileIcon`, which lifts the hue in dark mode and shades it slightly in light mode so every file icon clears WCAG 3:1 contrast against the tinted tile. Inside outgoing bubbles, `fileTileFill` switches to `bubbleOutRule` and `fileTileIcon` to `onAccent` so blue document icons remain readable against the blue bubble.

## Typography

`SlatrixType.kt` bundles Roboto as a single variable font covering Normal, Medium, SemiBold, Bold, and Black weights with italics so metrics stay consistent across OEMs. The theme maps Roboto across the full Material 3 type scale with `0.sp` tracking so small captions and timestamps stay tight on narrow phones.

Every size uses `sp` and scales with the Android system font size. Message bodies use `MaterialTheme.typography.message`, which applies `LocalMessageScale` on top of the system font scale with `21.sp` base leading so multi-line bubbles read as cohesive blocks. Across every theme in normal contrast, `textBody` sits softly below `textPrimary` so headings and sender names separate optically from running prose while Increase Contrast lifts both to pure black or white. Inline code pills sit at `0.89x` (`CodeTextScale`) with a hairline inset edge (`inlineCodeEdge`), blockquotes pair a `2.5dp` bar (`QuoteBar`) with calmer `quoteText`, and top-level fenced code blocks render as structured `CodeBlockCard` cards (`shapes.medium`) with a language header, linear-time syntax tinting (`syntaxKeyword`, `syntaxType`, `syntaxString`, `syntaxNumber`, `syntaxComment` on neutral bubbles; monochrome contrast on outgoing accent bubbles), and a width-stable Copy button.

A line of a message breaks where the sense allows (`LineBreaks.kt`, cases in `../spec/line-breaks.json`): a Russian word of one or two letters stays with the next word, and a dash with the one before it.

Screen titles use `titleLarge` or `titleMedium`, section labels use `ListHeading` (`titleSmall` in `textSecondary`), primary row titles use `bodyLarge` (bold for unread rows, medium for filenames and secondary cards), supporting previews use `bodyMedium`, and timestamps use `Typography.time` (`labelSmall` in regular weight) in `textSecondary`. Tab labels use `Typography.tabFit` auto-sizing so large system fonts shrink gracefully instead of clipping.

## Shapes, Avatars, and Layout Rhythm

Corner radii come from `MaterialTheme.shapes` and `DesignTokens.radii`: `extraSmall` (4dp), `small` (8dp), `medium` (12dp), `large` (16dp), `bubble` (20dp), and `extraLarge` (28dp).

People avatars are always circles (`CircleShape`), including uploaded profile photo previews and message facepiles. Initials sit on a light tint of the person's shared avatar color, or a deep one in dark mode (`AppColors.avatarFill`), in semibold letters of the same hue (`avatarInk`) that shrink to fit, and swaps in the loaded Matrix picture inside the same fixed box so rows never shift. Workspace icons remain rounded squares so workspaces read apart from people.

Chat bubbles use `bubbleShape(own, grouped, last)`: `20dp` outer corners, `8dp` where adjacent bubbles from the same sender meet, and a `4dp` tail on the last bubble of a run. Vertical spacing between bubbles follows three explicit steps in `UiMetrics`:
- `BubbleGroupedGap` (`3dp`) between grouped text bubbles from the same sender.
- `BubbleAfterAttachmentGap` (`6dp`) when a grouped bubble follows an image, video, or file attachment so media keeps breathing room.
- `BubbleSenderGap` (`12dp`) when the sender changes.

Outgoing bubbles leave a `12%` far-side gutter (`BubbleGutter`), and incoming bubbles leave a gutter that grows smoothly from `24dp` on 320dp phones to `56dp` on 412dp phones.

One layout places what a bubble holds, `BubbleParts` in `MessageRow.kt`:
- The time stays in the bottom corner of the message, on the baseline of its last line. When it doesn't fit there the bubble grows, and only at its widest does the time take a line of its own. After a quote or a code block it always does. On a picture it lies on the picture, or beside or under one too small to hold it.
- The bubble is as wide as its widest part, and wrapped text is as wide as its longest line. A quote, a file and the replies bar never stretch it; the bar runs its full width, under the time.
- Reactions lie outside, over the bubble's bottom edge by `4dp`, so adding one moves nothing inside.
- Nothing that comes later changes a bubble's size or moves its text, except an edit and the replies bar. Your time keeps room for the ticks and for "Not sent", and audio for its longest time and an error. A quote still loading takes two thirds of the widest text and keeps that.
- A chip's touch target grows down and sideways, never into the bubble.

Consistent rhythm across screens comes from `UiMetrics`:
- Lists use `GapLarge` (`16dp`) horizontal gutters, `ConversationRow` (`72dp`) with `RowAvatar` (`48dp`) for two-line conversation rows, `CompactRow` (`48dp`) for one-line entries, and `Touch` (`48dp`) minimum hit targets on every interactive row and button.
- Search fields use capsule styling (`CircleShape`, `SearchBar = 48dp` or `SearchField = 40dp`).
- Form inputs, profile action buttons, and detail rows standardize on `shapes.medium` (`12dp`).
- Bottom sheets clip their top corners to `SlatrixTheme.topPanelShape` (`28dp` top, `0dp` bottom) over `colors.overlay`, open with a `32x4dp` grab handle, and render actions through the shared `MenuItem` row.
- Dividers (`1dp` in `colors.border`) sit only between items, never trailing after the last row.

On compact screens (below 600dp), Home, DMs, Activity, and You sit in a floating frosted glass capsule (`TabBar = 64dp`, `TabInset = 4dp`, `GlassBlur = 14dp`, `GlassLift = 12dp`) above a swipeable `HorizontalPager`. At 600dp and above, navigation moves to a vertical rail. Inside conversations, headers (`HeaderRow = 64dp`) and the composer sit on full-width `glassBar` surfaces blurring the wallpapered `glassSource` timeline scrolling behind them.

## Motion System

Slatrix Android targets Android 15 (`minSdk = 35`) and uses spring physics in `Motion.kt` so gestures carry velocity, stay 100% interruptible, and exit as smoothly as they enter. No surface snaps or teleports closed.

### Physics Vocabulary

- `Motion.spatial()` (damping `0.88`, stiffness `380`): critically damped spatial movement for page push/pop, bottom sheet entrance and snap-back, composer banner height changes, and message focus lift.
- `Motion.snappy()` (damping `0.78`, stiffness `520`): crisp tactile response for swipe-to-reply snap-back, quick-reaction stagger, and jump-to-bottom button entry.
- `Motion.gentle()` (damping `0.94`, stiffness `320`): smooth exits and fades for bottom sheet dismissal, scrims, focus blur unwind, jump highlight fade-out, media viewer dismissal, and Later swipe completion.
- `Motion.list()` (damping `1`, stiffness `900`): everything the message list does as rows arrive, grow and leave. It takes about `170ms` and never passes its resting place.

Normalized 0..1 progress animations pass `Motion.UnitThreshold` (`0.001f`) and pixel-space animations pass `Motion.PixelThreshold` (`1f`) so springs settle right as motion visually completes without a long sub-pixel tail.

### Navigation and Predictive Back

`LiveWorkspace` coordinates pushed pages with `rememberPredictiveBack` through `LocalBackProgress`:
- Pushing a page slides it in from the right on `Motion.spatial(UnitThreshold)` with a soft left-edge shadow (`pageEdgeShadow`) while the covered page parallaxes left by `18%` (`Motion.PushParallax`) under a dark scrim up to `22%` alpha (`Motion.ScrimMaxAlpha`, `pageScrim`).
- Swiping from the screen edge tracks the finger 1:1 on the top page, glides the covered page back from `-18%` toward `0%`, and fades the scrim proportionally. Releasing early springs smoothly back to `0`.
- Tapping the Back button keeps the popped page mounted in its existing composition slot (with touches and semantics cleared and its lifecycle lowered to `CREATED`) while sliding it off to the right on `Motion.spatial(UnitThreshold)` as the underlying page glides home. Re-pushing mid-exit cancels the old exit cleanly and starts fresh.

### Conversations, Sheets, Composer, and Media

- Interactive keyboard dismissal: the timeline `LazyColumn` attaches `Modifier.imeNestedScroll()` whenever `WindowInsets.isImeVisible` is true, so dragging down smoothly tracks the IME with the thumb.
- Timeline arrivals: at the newest end, a message waits behind the composer and the whole list rides up with it on `Motion.list()`, in channels and threads alike, while it fades in over `80ms`. One taller than half the screen only fades. Read anywhere else, the list stays where it is.
- Composer and keyboard: the row above the composer stays there while either grows or shrinks, in the same frame.
- Swipe to reply: dragging a bubble right reveals a `32dp` circular badge (`ReplySwipeBadge`) that scales up and fills with `colors.accentFill` plus a `GestureThresholdActivate` haptic tick at `UiMetrics.Swipe` (`64dp`), then springs back on `Motion.snappy(PixelThreshold)`.
- Message focus lift and reactions: long-pressing a message lifts the bubble above the sheet while blurring (`SheetBlur = 3dp`) and dimming the conversation behind it on `Motion.spatial(UnitThreshold)`. Quick-reaction buttons stagger in by `18ms` (`Motion.ReactionStaggerMillis`) on `Motion.snappy(UnitThreshold)`. Dismissing the sheet fires `onDismissing` right away so the bubble lowers and the blur fades out on `Motion.gentle(UnitThreshold)` in lockstep with the sheet sliding down.
- Holding a message: a long press anywhere in the bubble opens its menu, on a link, a quote or a picture too, and letting go then opens nothing. The bubble gives to `0.98` over the last `200ms` of the press.
- Reactions: a chip gives to `0.95` under the finger and answers with a `Confirm` tick. A new one springs in from `0.85`, and a count rolls to the next over `150ms`.
- Small changes in a bubble: ticks turn into each other over `120ms`, and a deleted message's words fade for `80ms` before the bubble shrinks. A pin and a bookmark stand by the time of a pinned or saved message.
- Jump-to-bottom and highlights: the scroll-to-bottom FAB scales and fades both in (`Motion.snappy()`) and out (`Motion.gentle()`), and tapping it scrolls to the newest message. A message that is all on screen lights up where it is. From more than a screen away, a jump lands `160dp` short (`UiMetrics.JumpReach`) and eases in over `200ms` (`Motion.land()`), and the list never goes blank. A jump lights its message in the bubble's own shape: a full-strength rim, and behind the text a tint weak enough to leave the text and the time at 4.5:1 (`bubbleHighlight`). It holds for `1500ms` (`UiMetrics.HighlightMillis`), then fades out smoothly on `Motion.gentle(UnitThreshold)`.
- Away from the newest message: the button counts new messages from others below, in `accentFill` on its top edge, and each new one gives the count a pulse to 1.08 and back (`Motion.pulse()`, `75ms` each way). After a followed quote, a second button above it leads back to the reply. What counts and when both go is in `spec/reading-place.json`.
- Floating date: while the list scrolls, the day of the messages at the top floats under the header. It fades in over `120ms` and out over `200ms` once the list has rested for a second (`UiMetrics.DateMillis`), and the next day's chip pushes it up under the header. It has an opaque base, since it passes over messages, and gives way to the connection banner.
- A slow jump: past `400ms`, a thin line runs along the header's lower edge until the message shows or the notice says it can't.
- Bottom sheets: `BottomSheet` springs up on `Motion.spatial(UnitThreshold)`, tracks downward drags and nested scroll handoffs 1:1 with the scrim, carries release fling velocity into `settle` and `dismiss`, consumes touches while exiting so actions never double-fire, and slides completely off-screen on `Motion.gentle(PixelThreshold)` before calling `onDismissRequest`.
- Composer: reply, edit, and also-send banners expand upward from the bottom via `AnimatedVisibility` (`Motion.spatial()` enter, `Motion.gentle()` exit) so the input field and bottom toolbar stay anchored without clipping, while `LiveChannelScreen` defers `Scaffold` bar padding into layout; the input capsule shifts its `1dp` border smoothly from `colors.border` to `colors.accent` on focus (`Motion.gentle()`), date chips carry a crisp `1dp` `colors.glassEdge` hairline, and `ComposerSendButton` morphs cleanly between disabled and filled accent states while keeping its `"Send message"` or `"Save changes"` accessibility label intact.
- Live status shimmer: `ShimmerText` draws a breathing accent dot (`5dp`) and a subtle specular sheen inside `drawWithContent` (`BlendMode.SrcAtop`) over full-contrast base text for live typing indicators, skipping infinite animation whenever reduced motion is active.
- Media viewer: when zoom is `1x`, dragging vertically tracks the image 1:1 while scaling it slightly and fading both backdrop and top bar; releasing past `UiMetrics.ViewerDismiss` (`120dp`) or flicking past `SheetDismissVelocity` dismisses smoothly on `Motion.gentle(PixelThreshold)`, and shorter drags spring back on `Motion.snappy(PixelThreshold)`. Zoomed images pan freely without triggering dismiss.
- Later cards: swiping past `UiMetrics.Swipe` animates the card off-screen on `Motion.gentle(PixelThreshold)`, and cancelled swipes spring home on `Motion.snappy(PixelThreshold)`.

### Performance and Reduced Motion

Per-frame animation reads stay inside `graphicsLayer`, `drawBehind`, or `offset` lambdas so moving surfaces never recompose Compose trees on every frame.

Every custom animation checks `CoroutineContext.isMotionReduced(context)` (reading both Compose's `MotionDurationScale` and Android's `ValueAnimator.areAnimatorsEnabled()` / `ANIMATOR_DURATION_SCALE`). When reduced motion is enabled, transitions snap directly to their target state without intermediate frames.

## Rules of Thumb

- Read every color from `SlatrixTheme.colors`, every dimension from `UiMetrics`, every radius from `MaterialTheme.shapes` or `DesignTokens.radii`, and every animation spec from `Motion`.
- Show cached content immediately and reserve fixed dimensions for avatars, images, and loading indicators (which wait `400ms` via `ProgressDelayMillis` and never carry `"Loading..."` copy).
- Keep transient chrome (errors, menus, offline pill, jump button) in overlays so message timelines never jump or reflow.
- Use `SlackIcons` for Slack's thin-stroke icons where Material's outlined set reads too heavy.
