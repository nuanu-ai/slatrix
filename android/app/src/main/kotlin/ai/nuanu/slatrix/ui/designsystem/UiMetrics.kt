package ai.nuanu.slatrix.ui.designsystem

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp

object UiMetrics {
    val GapTiny = 4.dp
    val LineGap = 2.dp
    val GapSmall = 8.dp
    val GapMedium = 12.dp
    val GapLarge = 16.dp
    val GapSection = 24.dp
    val Avatar = 40.dp
    val ProfileAvatar = 56.dp
    /** Slack's floating + button. */
    val Fab = 56.dp
    /** A profile page's picture. */
    val ProfilePhoto = 120.dp
    val Touch = 48.dp
    /** Slack's conversation list row. */
    val ListRow = 44.dp
    val WorkspaceRow = 56.dp
    val SearchField = 40.dp
    val SmallIcon = 16.dp
    val Icon = 20.dp
    val LargeIcon = 24.dp
    val Divider = 1.dp
    val Hairline = 0.5.dp
    /** The ticks by your message's time, and the gap before them. */
    val TicksWidth = 13.dp
    val TicksHeight = 10.dp
    val TicksGap = 3.dp

    /** The pin and the bookmark by a message's time. */
    val TimeMark = 12.dp
    /** A grey bar standing in for a line of text while it loads. */
    val SkeletonLine = 12.dp
    /** Design B's two-line conversation row and its 48 dp avatar or channel tile. */
    val ConversationRow = 72.dp
    val RowAvatar = 48.dp
    /** A sender's picture beside their bubbles. */
    val FeedAvatar = 32.dp
    /** Home's search bar, a little shorter than Material's, as Telegram's is. */
    val SearchBar = 48.dp
    /** The floating tab capsule, its inset around the selected tab, and its gap above the screen's bottom. */
    val TabBar = 64.dp
    val TabInset = 4.dp
    /** A chat header's row, over the glass. */
    val HeaderRow = 64.dp
    val SectionHeader = 40.dp
    /** Home's one-line row. */
    val CompactRow = 48.dp
    val Badge = 20.dp
    val ChannelTile = 40.dp
    /** The face on a thread's replies bar. */
    val Facepile = 20.dp
    /** The ring that sets a face apart from what it sits on. */
    val FaceRing = 1.5.dp
    /** A bubble's inset around its text, a little tighter than a card's, as a messenger's is. */
    val BubbleInset = 10.dp
    val BubbleInsetVertical = 6.dp
    /** The same around the text of a long message, which lies on a sheet from side to side, up to a width that still reads well. */
    val SheetInset = 12.dp
    val SheetInsetVertical = 10.dp
    val SheetNameGap = 6.dp
    val SheetMaxWidth = 600.dp
    /** How far a new one stands off the wallpaper. */
    val SheetLift = 4.dp
    /** Vertical rhythm between bubbles: grouped text, grouped after a file/media attachment, and a new sender. */
    val BubbleGroupedGap = 3.dp
    val BubbleAfterAttachmentGap = 6.dp
    val BubbleSenderGap = 12.dp
    /** The share of the width your bubble leaves on its far side, so a long one reaches about 85%, as in Telegram. */
    const val BubbleGutter = 0.12f
    /** Theirs leave a gutter that grows with the phone, from narrow at 320 dp to wide at 412 dp, past their picture's room. */
    val IncomingGutterNarrow = 24.dp
    val IncomingGutterWide = 56.dp
    /** How far a row is swiped to act on it: a message to reply, a Later card to remove it. */
    val Swipe = 64.dp
    /** Circular pill badge behind the swipe-to-reply icon. */
    val SwipeBadge = 32.dp
    /** Vertical drag distance before releasing the full-screen media viewer dismisses it. */
    val ViewerDismiss = 120.dp
    val NarrowPhone = 320.dp
    val WidePhone = 412.dp
    val GlassBlur = 14.dp
    /** The most of the screen a message sheet's actions take before they scroll, so its reactions stay within thumb reach. */
    const val MessageSheetShare = 0.45f
    val GlassLift = 12.dp
    /** The chat wallpaper repeats every this much, large enough that its doodles show no rows on a phone. */
    val WallpaperTile = 240.dp
    /** The grab handle atop a bottom sheet. */
    val SheetHandleWidth = 32.dp
    val SheetHandleHeight = 4.dp
    /** How far down a sheet is dragged, as a share of its height, before letting go closes it. */
    const val SheetDismissShare = 0.25f
    /** How fast a flick down closes a sheet, per second. */
    val SheetDismissVelocity = 1_000.dp
    /** How much a message sheet blurs the conversation behind the message it brings forward. */
    val SheetBlur = 3.dp
    val CompactAvatar = 24.dp
    val ListAvatar = 36.dp
    val HeaderAvatar = 32.dp
    val ComposerMinHeight = 64.dp
    val FormWidth = 480.dp
    const val ProgressDelayMillis = 400L
    const val NoticeMillis = 4_000L
    /** How long the connection must be down before the offline banner shows, as on the Mac. */
    const val ConnectionNoticeMillis = 2_000L
    /** How long a message jumped to stays highlighted, as on the Mac. */
    const val HighlightMillis = 1_500L
    /** How long the floating date stays once the list rests. */
    const val DateMillis = 1_000L
    /** How far from a message far off a jump lands, to ease in the rest. */
    val JumpReach = 160.dp
    /** Slack's message sheet: its icons and its Reply tile. */
    val SheetIcon = 24.dp
    val ActionTile = 86.dp
    /** The accent rule beside a quoted message. */
    val QuoteBar = 2.5.dp
    /** The share of the widest text a quote takes while its message loads, and keeps once it has. */
    const val LateQuoteShare = 0.66f
    /** Live typing dot beside [ShimmerText]. */
    val ShimmerDot = 5.dp
    /** Structured code block card spacing and copy confirmation timing. */
    val CodeHeaderVertical = 6.dp
    val CodeCopyPadH = 8.dp
    val CodeCopyPadV = 3.dp
    val CodeBodyHorizontal = 12.dp
    val CodeBodyVertical = 10.dp
    const val CodeCopyResetMillis = 1_300L
    /** About five @ suggestions before the list scrolls. */
    val MentionListHeight = 240.dp
    /** Reaction chips, snug around the emoji and faces, as Slack Android's. */
    val ChipHeight = 24.dp
    /** The tallest an inline image gets; wider ones fill the row. */
    val MediaMaxHeight = 320.dp
    /** A grid of pictures: its widest, each row's height by the grid's width, and the line between pictures. */
    val PhotoGridMax = 440.dp
    const val PhotoRow = 0.45f
    val PhotoGap = 2.dp
    const val PictureFadeMillis = 120
    /** Compact size cap for Matrix stickers. */
    val StickerMaxSize = 180.dp
    /** Inline audio player waveform/track dimensions. */
    val AudioWaveformHeight = 24.dp
    val AudioTrackHeight = 4.dp
    val AudioBarMinHeight = 3.dp
    val AudioCardMinWidth = 220.dp
    val FileTile = 40.dp
    /** What one of an image's own pixels takes inline, so a small image keeps its size, as on the Mac. */
    val MediaPixel = 1.dp
    /** The most pixels a side of the full-screen picture asks for. */
    const val ViewerPixels = 2_048
    const val ViewerMaxZoom = 5f
    const val ViewerDoubleTapZoom = 2.5f
    /** Code reads a little smaller than the text around it, as on the Mac. */
    const val CodeTextScale = 0.89f

    // Inside a message's text, in multiples of its size, so the rhythm grows with it.
    /** A list's indent, and what each digit past the first adds to it, up to [ListDigits]. */
    const val ListIndentScale = 1.25f
    const val ListDigitScale = 0.56f
    const val ListDigits = 3
    const val Heading1Scale = 1.25f
    const val Heading2Scale = 1.12f
    /** The room between paragraphs, above and below a heading, around a quote, list, code block or table, and between items. */
    const val ParagraphGap = 0.5f
    const val HeadingGapAbove = 0.75f
    const val HeadingGapBelow = 0.2f
    const val BlockGap = 0.4f
    const val ItemGap = 0.15f
    /** What any phone's bubble has for a line of text, and a letter's width to its size: words that must share a line fit in it. */
    val NarrowLine = 192.dp
    const val LetterWidth = 0.6f
    /** Emoji alone in a message: 32 sp against its text's 16. */
    const val LargeEmojiScale = 2f
    const val TableTextScale = 0.875f
    const val TableHeaderScale = 0.75f
    val TableCellHorizontal = 8.dp
    val TableCellVertical = 6.dp
    /** The widest a table's column gets before its text wraps. */
    val TableColumnMax = 240.dp
    /** A table's column gives way to fit the message down to its longest word, or to this if that word is longer and has to break. */
    val TableWordMax = 120.dp
    /** The longest a line of code runs before it wraps, short of what a text layout can measure. */
    val CodeLineMax = 2_000.dp
    /** How far content that scrolls sideways fades at the edge that hides more of it. */
    val EdgeFade = 24.dp
    /** How strongly that edge is shaded, for a cut that falls where there is nothing to fade. */
    const val EdgeShade = 0.06f
}

/** Defers reading [PaddingValues] until layout so animated bars never recompose the content behind them. */
fun PaddingValues.deferred(topExtra: Dp = 0.dp, bottomExtra: Dp = 0.dp, useTop: Boolean = true, useBottom: Boolean = true): PaddingValues =
    object : PaddingValues {
        override fun calculateLeftPadding(layoutDirection: LayoutDirection) = 0.dp
        override fun calculateRightPadding(layoutDirection: LayoutDirection) = 0.dp
        override fun calculateTopPadding() = if (useTop) this@deferred.calculateTopPadding() + topExtra else topExtra
        override fun calculateBottomPadding() = if (useBottom) this@deferred.calculateBottomPadding() + bottomExtra else bottomExtra
    }
