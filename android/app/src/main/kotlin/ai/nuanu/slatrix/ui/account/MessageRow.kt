package ai.nuanu.slatrix.ui.account

import androidx.compose.foundation.border
import ai.nuanu.slatrix.ui.designsystem.OnSurface
import ai.nuanu.slatrix.core.MessageSurface
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.caption
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.ReplyPreview
import ai.nuanu.slatrix.core.ThreadOrigin
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.isMotionReduced
import ai.nuanu.slatrix.ui.designsystem.ReadTicks
import ai.nuanu.slatrix.ui.designsystem.OnAccentFill
import ai.nuanu.slatrix.ui.designsystem.bubble
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
import ai.nuanu.slatrix.ui.designsystem.time
import ai.nuanu.slatrix.ui.designsystem.lift
import ai.nuanu.slatrix.ui.designsystem.sheetLift
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.layout.LastBaseline
import androidx.compose.ui.platform.LocalDensity
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.lerp as lerpColor
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.shape.CornerBasedShape
import androidx.compose.foundation.shape.CornerSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.PushPin
import ai.nuanu.slatrix.ui.designsystem.SlackIcons
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.lerp
import kotlin.math.roundToInt

/** How far a bubble gives under a finger held on it. */
private const val HeldScale = 0.98f

/** How long after a long press the bubble waits for what it holds to answer it first. */
private const val AnswerMillis = 32L

internal fun timeLabel(timestamp: Long): String = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(timestamp))

/**
 * A message as a bubble: others' on the left in white, [named] with their picture by the last of a run and their name,
 * in their color, atop the first; yours on the right in the accent.
 */
@Composable
internal fun LiveMessageRow(message: ConversationMessage, lastOfRun: Boolean, gap: Dp, named: Boolean, me: String?, names: Map<String, String>, onReact: ((ConversationMessage, String) -> Unit)?,
    onShowReactions: (ConversationMessage) -> Unit, onOpenThread: ((String) -> Unit)?, onOpenReplies: ((String, Int) -> Unit)?,
    onOpenReply: (quoted: String, from: String?) -> Unit,
    loadPicture: PictureLoader, videos: VideoPlayback, opening: Boolean, onOpenFile: (ConversationMessage) -> Unit, onView: (ConversationMessage, tile: Pair<Int, Int>) -> Unit,
    onPerson: (String) -> Unit, loadThreadOrigin: suspend (String) -> ThreadOrigin?, onReply: ((ConversationMessage) -> Unit)?,
    /** Brought forward over the message sheet, on a shadow. */
    lifted: Boolean,
    /** The row this is a copy of kept a width for its quote. */
    lateQuote: Boolean = false,
    pinned: Boolean = false, saved: Boolean = false,
    /** The run of photos [message] stands for, each of which answers for itself, and the one a jump lights. */
    photos: List<ConversationMessage> = emptyList(), lit: ConversationMessage? = null,
    /** Where a photo of the run shows, and its row; no tile once it is gone. */
    onTile: (ConversationMessage, row: LayoutCoordinates, tile: LayoutCoordinates?) -> Unit = { _, _, _ -> },
    /** How strongly the bubble is lit after a jump to it, from 0 to 1; read as it draws. */
    highlight: () -> Float = { 0f },
    /** Opens a message's sheet, with where the row's top is in the window and whether its quote keeps a width of its own. */
    onMenu: (ConversationMessage, y: Float, lateQuote: Boolean) -> Unit) {
    val colors = SlatrixTheme.colors
    val failed = message.sendState == MessageSendState.Failed
    val deleted = message.kind == MessageKind.Deleted
    val own = message.own
    // Where the row is matters only to a press, so nothing follows it as it scrolls.
    val place = remember { object { var row: LayoutCoordinates? = null } }
    // What isn't there on the first frame may still come, a quote that seems gone too.
    val late = remember(message.id) { lateQuote || message.repliedToThread || message.replyTo?.state.let { it != null && it != ReplyPreview.State.Ready } }
    // What a press or a swipe is about, set as the finger comes down; beside a grid's photos, the newest of them.
    val touched = remember(message.id) { object { var id: String? = null } }
    val current by rememberUpdatedState(message)
    val run by rememberUpdatedState(photos)
    fun newest() = run.lastOrNull() ?: current
    fun target() = run.ifEmpty { listOf(current) }.find { it.id == touched.id }
    fun menu(about: ConversationMessage? = newest()) = about?.let { onMenu(it, place.row?.takeIf { it.isAttached }?.positionInWindow()?.y ?: 0f, late) } ?: Unit
    val haptics = LocalHapticFeedback.current
    // A swipe right replies, as in a messenger: the bubble follows the finger, a circular reply pill pops with accent tint
    // and a haptic tick at the threshold, and release springs home; read in graphicsLayer/draw so dragging never recomposes.
    val drag = remember(message.id) { Animatable(0f) }
    val threshold = remember(message.id) { Animatable(0f) }
    var activated by remember(message.id) { mutableStateOf(false) }
    val reach = with(LocalDensity.current) { UiMetrics.Swipe.toPx() }
    val context = LocalContext.current
    val swipes = rememberCoroutineScope()
    val reply = onReply?.takeIf { (message.eventId != null || photos.any { it.eventId != null }) && !failed && !deleted }
    // A receipt or a reaction can land under the finger, and must not cut the gesture short.
    val answer by rememberUpdatedState(reply)
    Box(Modifier.fillMaxWidth().onPlaced { place.row = it }
        .pointerInput(message.id) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false, PointerEventPass.Initial); touched.id = newest().id } }
        .then(if (reply == null) Modifier else Modifier.pointerInput(message.id) {
        var past = false
        fun settle() {
            activated = false
            swipes.launch {
                if (coroutineContext.isMotionReduced(context)) drag.snapTo(0f)
                else drag.animateTo(0f, Motion.snappy(Motion.PixelThreshold))
            }
            swipes.launch {
                if (coroutineContext.isMotionReduced(context)) threshold.snapTo(0f)
                else threshold.animateTo(0f, Motion.gentle(Motion.UnitThreshold))
            }
        }
        detectHorizontalDragGestures(onDragStart = { past = false; activated = false }, onDragCancel = ::settle, onDragEnd = {
            if (past) target()?.let { answer?.invoke(it) }
            settle()
        }) { change, amount ->
            // Nothing can quote a photo that is still on its way, or gone.
            if (target()?.eventId == null) return@detectHorizontalDragGestures
            // Only rightwards, and stiffer past the threshold, so the bubble never runs off with the finger.
            val next = (drag.value + amount * if (drag.value > reach) 0.3f else 1f).coerceIn(0f, reach * 1.5f)
            if (next != drag.value) change.consume()
            swipes.launch { drag.snapTo(next) }
            val crossed = next >= reach
            if (crossed != past) {
                activated = crossed
                if (crossed) haptics.performHapticFeedback(HapticFeedbackType.GestureThresholdActivate)
                swipes.launch { threshold.animateTo(if (crossed) 1f else 0f, Motion.snappy(Motion.UnitThreshold)) }
            }
            past = crossed
        }
    })) {
    if (reply != null) ReplySwipeBadge(drag, threshold, reach, activated, Modifier.align(Alignment.CenterStart).padding(start = UiMetrics.GapLarge))
    // What a deleted message said fades first, in place; then the bubble takes its new size.
    var emptied by remember(message.id) { mutableStateOf(deleted) }
    val said = remember(message.id) { object { var message = message } }
    val fading = deleted && !emptied
    if (!fading) said.message = message
    val shown = if (fading) said.message else message
    val surface = shown.surface
    val on = colors.on(surface)
    val round = MaterialTheme.shapes.large
    val shape = if (surface.sheet) round else remember(own, message.grouped, lastOfRun) { bubbleShape(own, message.grouped, lastOfRun) }
    val fade = remember(message.id) { Animatable(1f) }
    LaunchedEffect(message.id, deleted) {
        if (fading && !coroutineContext.isMotionReduced(context)) fade.animateTo(0f, Motion.deleted())
        emptied = deleted
        fade.snapTo(1f)
    }
    // The reactions a message came with stay still; those added later spring in.
    val settled = remember(message.id) { message.reactions.mapTo(mutableSetOf()) { it.key } }
    val strength = if (fading) fade::value else null
    val give = remember(message.id) { Animatable(1f) }
    val openMenu by rememberUpdatedState { menu(target()) }
    val menuHaptics by rememberUpdatedState { haptics.performHapticFeedback(HapticFeedbackType.LongPress) }
    // A picture or a file answers a long press itself, tick and all, and then the bubble doesn't again.
    val press = remember(message.id) { object { var answered = false } }
    val grid: (@Composable () -> Unit)? = if (photos.isEmpty()) null else { {
        PhotoGrid(photos, remember(shape) { InsideBubble(shape, UiMetrics.GapTiny) }, loadPicture, PhotoActions(onView, onTouch = { touched.id = it.id },
            onPlaced = { photo, tile -> place.row?.let { onTile(photo, it, tile) } }, onMenu = { press.answered = true; menu(it) }, onShowReactions = onShowReactions, onOpenReplies = onOpenReplies),
            lit = lit, strength = highlight)
    } }
    val bubble = @Composable { Bubble(shown, grid, named, me, names, onOpenThread, onOpenReplies, onOpenReply, loadPicture, videos, opening, onOpenFile, { onView(message, it) },
        onPerson, loadThreadOrigin, { press.answered = true; menu() }, late, shape, pinned, saved, strength, Modifier.pointerInput(message.id, failed) {
            detectHold(claim = !failed, onDown = { press.answered = false }, onNear = { near ->
                swipes.launch {
                    if (near && !coroutineContext.isMotionReduced(context)) give.animateTo(HeldScale, Motion.hold())
                    else if (!near) give.animateTo(1f, Motion.snappy(Motion.UnitThreshold))
                }
            }) { if (!press.answered) { menuHaptics(); openMenu() } }
        }.graphicsLayer { scaleX = give.value; scaleY = give.value }
            .then(when {
                lifted -> Modifier.lift(shape)
                surface.sheet && surface != MessageSurface.ReadSheet -> Modifier.sheetLift(shape)
                else -> Modifier
            })
            .bubble(shape, if (own) colors.accentFill else on.bubbleIn, Color.Transparent)
            .then(if (own || on.bubbleEdge.alpha == 0f) Modifier else Modifier.border(UiMetrics.Divider, on.bubbleEdge, shape))
            .highlighted(shape, (if (own) colors.onFill else on).bubbleHighlight, colors.highlight.copy(alpha = 1f), if (grid == null) highlight else ({ 0f }))) }
    MessageParts(own, named, surface.sheet, Modifier.graphicsLayer { translationX = drag.value }
        // Only a failed message answers a tap, as in Slack; any message opens its menu on a long press, with a tick.
        .then(if (failed) Modifier.clickable(onClickLabel = "Message actions", onClick = { menu() }).semantics { onLongClick("Message actions") { menu(); true } }
        else Modifier.pointerInput(message.id) { detectTapGestures(onLongPress = { menuHaptics(); openMenu() }) }
            .semantics(mergeDescendants = true) { onLongClick("Message actions") { menu(); true } })
        .padding(top = gap),
        side = {
            if (own && failed) Icon(Icons.Outlined.ErrorOutline, "Not sent", Modifier.size(UiMetrics.Icon), tint = colors.destructive)
            if (!own && named && lastOfRun && !surface.sheet) Box(Modifier.clip(CircleShape).clickable(role = Role.Button) { onPerson(message.senderId) }
                .semantics(mergeDescendants = true) { contentDescription = "${message.senderName}’s profile" }) {
                LiveAvatar(message.initials, message.colorIndex, UiMetrics.FeedAvatar, message.avatarUrl)
            }
        },
        bubble = { if (own) OnAccentFill(bubble) else OnSurface(surface, bubble) },
        reactions = {
            if (shown.kind != MessageKind.Deleted && shown.reactions.isNotEmpty())
                Reactions(shown.reactions, settled, own, me, names, Modifier.faded(strength), onReact?.let { react -> { key: String -> react(message, key) } }) { onShowReactions(message) }
        })
    }
}

/**
 * Where a message's parts go across the screen, each measured once: the bubble on its author's side, up to a gutter from
 * the other; by its foot others' picture or the mark of a failed send, which takes the gutter's room and never the
 * bubble's; and the reactions outside, over the bubble's bottom edge, so they never change what is in it. A [sheet] is a
 * bubble from one side to the other, with its author inside.
 */
@Composable
private fun MessageParts(own: Boolean, named: Boolean, sheet: Boolean, modifier: Modifier, side: @Composable () -> Unit, bubble: @Composable () -> Unit,
    reactions: @Composable () -> Unit) = Layout(listOf(side, bubble, reactions), modifier.fillMaxWidth()) { (sides, bubbles, chips), constraints ->
    val width = constraints.maxWidth
    val gap = UiMetrics.GapSmall.roundToPx()
    // Every one of a run keeps the picture's room, so their bubbles line up.
    val start = gap + if (!own && named && !sheet) UiMetrics.FeedAvatar.roundToPx() + gap else 0
    val gutter = if (sheet) gap else if (own || !named) (width * UiMetrics.BubbleGutter).roundToInt()
    else lerp(UiMetrics.IncomingGutterNarrow, UiMetrics.IncomingGutterWide,
        ((width.toDp() - UiMetrics.NarrowPhone) / (UiMetrics.WidePhone - UiMetrics.NarrowPhone)).coerceIn(0f, 1f)).roundToPx()
    val most = (width - start - gutter).coerceIn(0, if (sheet) UiMetrics.SheetMaxWidth.roundToPx() else Int.MAX_VALUE)
    val inset = if (sheet) UiMetrics.SheetInset.roundToPx() else gap
    val message = bubbles.single().measure(Constraints(minWidth = if (sheet) most else 0, maxWidth = most))
    val beside = sides.firstOrNull()?.measure(Constraints())
    val chip = chips.firstOrNull()?.measure(Constraints(maxWidth = (most - 2 * inset).coerceAtLeast(0)))
    val left = if (own) width - gap - message.width else start
    val foot = message.height - UiMetrics.GapTiny.roundToPx()
    layout(width, maxOf(message.height, foot + (chip?.height ?: 0))) {
        message.placeRelative(left, 0)
        beside?.placeRelative(if (own) left - gap - beside.width else gap, message.height - beside.height - if (own) gap else 0)
        chip?.placeRelative(if (own) left + message.width - inset - chip.width else left + inset, foot)
    }
}

/** What a message says, in its bubble, with its time in the corner. */
@Composable
private fun Bubble(message: ConversationMessage, grid: (@Composable () -> Unit)?, named: Boolean, me: String?, names: Map<String, String>, onOpenThread: ((String) -> Unit)?,
    onOpenReplies: ((String, Int) -> Unit)?, onOpenReply: (quoted: String, from: String?) -> Unit, loadPicture: PictureLoader, videos: VideoPlayback, opening: Boolean,
    onOpenFile: (ConversationMessage) -> Unit, onView: (tile: Pair<Int, Int>) -> Unit, onPerson: (String) -> Unit,
    loadThreadOrigin: suspend (String) -> ThreadOrigin?, onMenu: () -> Unit, late: Boolean, shape: CornerBasedShape, pinned: Boolean, saved: Boolean,
    /** How much of what it holds still shows, while a deleted message's words leave. */
    strength: (() -> Float)?, modifier: Modifier) = Box(modifier, propagateMinConstraints = true) {
    val colors = SlatrixTheme.colors
    val deleted = message.kind == MessageKind.Deleted
    val attachment = message.attachment.takeUnless { deleted }
    // A picture or video runs to the bubble's edge, as in a messenger, with its time on it unless a caption follows.
    val picture = attachment?.kind == MessageAttachment.Kind.Image || attachment?.kind == MessageAttachment.Kind.Video
    // An attachment's text is its caption; without one it is the file's name, which the attachment shows.
    val body = attachment == null || message.caption != null
    val thread = message.shownThread?.takeIf { !deleted && it.replies > 0 }
    // Known once the parts are measured, and read as the time draws, so it is right on the first frame.
    val onPicture = remember { mutableStateOf(false) }
    val shade = MaterialTheme.shapes.small
    val sheet = message.surface.sheet
    BubbleParts(sheet, picture, attachment?.kind == MessageAttachment.Kind.Video, onPicture, Modifier.faded(strength),
        header = {
            val name = @Composable { modifier: Modifier -> Text(message.senderName, modifier, style = MaterialTheme.typography.labelLarge, color = colors.person(message.colorIndex),
                maxLines = 1, overflow = TextOverflow.Ellipsis) }
            val open = Modifier.clip(MaterialTheme.shapes.extraSmall).clickable(role = Role.Button) { onPerson(message.senderId) }
            if (!message.own && !message.grouped && named) if (!sheet) name(open)
            else Row(Modifier.padding(bottom = UiMetrics.SheetNameGap).then(open), horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall), verticalAlignment = Alignment.CenterVertically) {
                // The name beside it says who this is.
                Box(Modifier.clearAndSetSemantics {}) { LiveAvatar(message.initials, message.colorIndex, UiMetrics.CompactAvatar, message.avatarUrl) }
                name(Modifier)
            }
            message.replyTo.takeUnless { deleted }?.let { reply ->
                // A copy of a thread reply names its thread, and turns out an ordinary quote if its reply isn't in one.
                var origin by remember(message.id) { mutableStateOf<ThreadOrigin?>(null) }
                var notInThread by remember(message.id) { mutableStateOf(false) }
                if (message.repliedToThread) LaunchedEffect(message.id, reply.eventId) {
                    origin = loadThreadOrigin(reply.eventId)
                    notInThread = origin == null
                }
                if (message.repliedToThread && !notInThread) ThreadCopyQuote(origin, late, onOpenThread)
                else ReplyQuote(reply, late) { onOpenReply(reply.eventId, message.eventId) }
            }
        },
        attachment = { if (grid != null) grid() else attachment?.let { Attachment(it, loadPicture, videos, opening, { onOpenFile(message) }, onMenu, onView) } },
        body = { if (body) MessageBody(message, colors.textBody, me, names, onPerson) },
        time = {
            MessageTime(message, pinned, saved, Modifier.drawBehind {
                if (onPicture.value) {
                    val around = UiMetrics.GapTiny.toPx()
                    val pill = shade.createOutline(Size(size.width + 2 * around, size.height), layoutDirection, this)
                    translate(left = -around) { drawOutline(pill, colors.mediaShade) }
                }
            }) { if (onPicture.value) colors.onMedia else colors.textSecondary }
        },
        // Inside a thread the root's replies bar says it instead.
        replies = { if (thread != null && message.eventId != null && onOpenReplies != null) ThreadReplies(thread, shape.copy(topStart = CornerSize(0), topEnd = CornerSize(0)), if (sheet) UiMetrics.SheetInset else UiMetrics.BubbleInset) { onOpenReplies(message.eventId, thread.replies) } })
    // In the bubble's bottom padding, so the bar comes and goes without moving anything.
    if (!deleted) message.uploadProgress?.let {
        Box(Modifier.matchParentSize().padding(horizontal = UiMetrics.BubbleInset, vertical = UiMetrics.LineGap), contentAlignment = Alignment.BottomStart) {
            LinearProgressIndicator({ it }, Modifier.fillMaxWidth().height(UiMetrics.LineGap))
        }
    }
}

/**
 * A bubble's parts from top to bottom, each measured once, and [time] in the bottom corner of what stands above the
 * [replies] bar. On the last line of the text, or of a file's details, it shares that line's baseline; the bubble grows
 * for it first, and only at its widest gives it a line of its own. It lies on a [picture], told by [onPicture], unless
 * that is too small to hold it clear of a [video]'s play mark and length. Text is laid out for the widest bubble alone,
 * so nothing around it ever breaks its lines anew.
 */
@Composable
private fun BubbleParts(sheet: Boolean, picture: Boolean, video: Boolean, onPicture: MutableState<Boolean>, modifier: Modifier, header: @Composable () -> Unit,
    attachment: @Composable () -> Unit, body: @Composable () -> Unit, time: @Composable () -> Unit, replies: @Composable () -> Unit) =
    Layout(listOf(header, attachment, body, time, replies), modifier) {
        (headers, attachments, bodies, times, bars), constraints ->
    val most = constraints.maxWidth
    val inset = (if (sheet) UiMetrics.SheetInset else UiMetrics.BubbleInset).roundToPx()
    val foot = (if (sheet) UiMetrics.SheetInsetVertical else UiMetrics.BubbleInsetVertical).roundToPx()
    val rim = UiMetrics.GapTiny.roundToPx()
    val gap = UiMetrics.GapSmall.roundToPx()
    val room = Constraints(maxWidth = (most - 2 * inset).coerceAtLeast(0))
    val top = headers.map { it.measure(room) }
    val shown = attachments.firstOrNull()?.measure(if (picture) Constraints(maxWidth = (most - 2 * rim).coerceAtLeast(0)) else room)
    val text = bodies.firstOrNull()?.measure(room)
    val stamp = times.single().measure(room)
    val last = checkNotNull(text ?: shown)
    val alone = picture && text == null
    // The time's pill reaches a little past it on both sides.
    val over = alone && last.width >= stamp.width + 2 * (gap + rim) &&
        (last.height - if (video) UiMetrics.Touch.roundToPx() else 0) >= 2 * (stamp.height + gap)
    onPicture.value = over
    // Beside a small picture it stands as it does after text.
    val line = (if (alone) 0.takeUnless { over } else last[LastLineEnd].takeIf { it != AlignmentLine.Unspecified })
        ?.let { end -> (if (alone) last.width else if (layoutDirection == LayoutDirection.Rtl) last.width - end else end) + gap + stamp.width }?.takeIf { it <= room.maxWidth }
    val pictureWidth = if (picture) shown!!.width else 0
    val width = maxOf(maxOf(top.maxOfOrNull { it.width } ?: 0, if (picture) 0 else shown?.width ?: 0, text?.width ?: 0, line ?: if (over) 0 else stamp.width) + 2 * inset,
        pictureWidth + 2 * rim, bars.firstOrNull()?.maxIntrinsicWidth(Constraints.Infinity) ?: 0).coerceIn(constraints.minWidth, most)

    val start = if (picture && top.isEmpty()) rim else foot
    val shownTop = start + top.sumOf { it.height } + if (picture && top.isNotEmpty()) UiMetrics.LineGap.roundToPx() else 0
    val lastTop = if (shown != null && text != null) shownTop + shown.height + rim else shownTop
    val lastBottom = lastTop + if (over) maxOf(last.height, stamp.height + 2 * gap) else last.height
    val stampTop = when {
        over -> lastBottom - gap - stamp.height
        alone -> if (line != null) maxOf(lastTop, lastBottom - stamp.height) else lastBottom + rim
        line != null -> lastTop + last[LastBaseline] - stamp[FirstBaseline]
        else -> lastBottom
    }
    val bottom = maxOf(lastBottom + if (alone) rim else foot, if (over) 0 else stampTop + stamp.height + foot)
    val bar = bars.firstOrNull()?.measure(Constraints.fixedWidth(width))
    layout(width, bottom + (bar?.height ?: 0)) {
        top.fold(start) { y, part -> part.placeRelative(inset, y); y + part.height }
        shown?.placeRelative(if (picture) rim else inset, shownTop)
        text?.placeRelative(inset, lastTop)
        stamp.placeRelative((if (over) last.width - gap else width - inset) - stamp.width, stampTop)
        bar?.placeRelative(0, bottom)
    }
}

/** Takes the room of what may come in another's place, and shows nothing. */
internal fun Modifier.unseen() = clearAndSetSemantics {}.layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    layout(placeable.width, placeable.height) {}
}

/**
 * A press held anywhere on it, on a link or a button as well, calls [onHold], and letting go then opens nothing. [onNear]
 * tells when the press gets close, and when it is over. [claim] keeps the press from what lies behind.
 */
private suspend fun PointerInputScope.detectHold(claim: Boolean, onDown: () -> Unit, onNear: (Boolean) -> Unit, onHold: () -> Unit) = awaitEachGesture {
    // Seen before a link or a button takes it, but not when the list has, to stop its scroll.
    val down = awaitFirstDown(pass = PointerEventPass.Initial)
    onDown()
    var near = false
    /** Whether the finger stays down and in place for [millis]. */
    suspend fun AwaitPointerEventScope.stays(millis: Long) = withTimeoutOrNull(millis) {
        do {
            val change = awaitPointerEvent(PointerEventPass.Initial).changes.find { it.id == down.id }
        } while (change != null && change.pressed && (change.position - down.position).getDistance() <= viewConfiguration.touchSlop)
    } == null
    try {
        if (claim) awaitPointerEvent().changes.forEach { it.consume() }
        if (!stays(viewConfiguration.longPressTimeoutMillis - Motion.HoldMillis)) return@awaitEachGesture
        near = true
        onNear(true)
        // A moment more than what the bubble holds takes, so whatever answers a long press itself has.
        if (!stays(Motion.HoldMillis + AnswerMillis)) return@awaitEachGesture
        onHold()
        do {
            val event = awaitPointerEvent(PointerEventPass.Initial)
            event.changes.forEach { it.consume() }
        } while (event.changes.any { it.pressed })
    } finally {
        if (near) onNear(false)
    }
}

/** What is leaving at [strength], which no longer answers a tap. */
private fun Modifier.faded(strength: (() -> Float)?) = if (strength == null) this else graphicsLayer { alpha = strength() }.pointerInput(Unit) {
    awaitPointerEventScope { while (true) awaitPointerEvent(PointerEventPass.Initial).changes.forEach { it.consume() } }
}

/** Lights the bubble in its own [shape]: a [tint] behind its text, and a [rim] over what it holds, which a picture can't hide. */
private fun Modifier.highlighted(shape: Shape, tint: Color, rim: Color, strength: () -> Float) = drawWithContent {
    val light = strength()
    if (light == 0f) return@drawWithContent drawContent()
    val outline = shape.createOutline(size, layoutDirection, this)
    drawOutline(outline, tint, alpha = light)
    drawContent()
    drawOutline(outline, rim, alpha = light, style = Stroke(UiMetrics.LineGap.toPx()))
}

/** When a message was sent and, on yours, how far it got or that it didn't; yours keeps room for either, so no state moves the bubble. [modifier] is for the one that shows. */
@Composable
private fun MessageTime(message: ConversationMessage, pinned: Boolean, saved: Boolean, modifier: Modifier, ink: () -> Color) = Box(contentAlignment = Alignment.CenterEnd) {
    val style = MaterialTheme.typography.time
    val failed = message.sendState == MessageSendState.Failed
    val mark = Modifier.padding(end = UiMetrics.TicksGap).size(UiMetrics.TimeMark * LocalDensity.current.fontScale)
    Row(if (failed) Modifier.unseen() else modifier, verticalAlignment = Alignment.CenterVertically) {
        if (pinned) Icon(rememberVectorPainter(Icons.Outlined.PushPin), ink, "Pinned", mark)
        if (saved) Icon(rememberVectorPainter(SlackIcons.BookmarkFilled), ink, "Saved for later", mark)
        BasicText(remember(message.timestamp, LocalDay.current?.second) { timeLabel(message.timestamp) }, style = style, maxLines = 1, color = ink)
        if (message.own) ReadTicks(message.sendState == MessageSendState.Sending, message.seen, ink)
    }
    if (message.own) BasicText("Not sent", if (failed) modifier else Modifier.unseen(), style = style, maxLines = 1, color = ink)
}

/** Circular pill badge behind the swipe-to-reply icon; scales and fills with the accent at the threshold. */
@Composable
private fun ReplySwipeBadge(drag: Animatable<Float, *>, threshold: Animatable<Float, *>, reach: Float, activated: Boolean, modifier: Modifier) {
    val colors = SlatrixTheme.colors
    Box(modifier.size(UiMetrics.SwipeBadge)
        .graphicsLayer {
            val shown = (drag.value / reach).coerceIn(0f, 1f)
            val pop = 0.6f + 0.4f * shown + 0.12f * threshold.value
            alpha = shown
            scaleX = pop
            scaleY = pop
        }
        .drawBehind {
            drawCircle(lerpColor(colors.bubbleIn, colors.accentFill, threshold.value.coerceIn(0f, 1f)))
        }, contentAlignment = Alignment.Center) {
        Icon(Icons.AutoMirrored.Outlined.Reply, null, Modifier.size(UiMetrics.Icon),
            tint = if (activated) colors.onAccent else colors.textSecondary)
    }
}
