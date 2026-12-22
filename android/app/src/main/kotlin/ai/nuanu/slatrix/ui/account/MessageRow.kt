package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.caption
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.ThreadOrigin
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.isMotionReduced
import ai.nuanu.slatrix.ui.designsystem.ReadTicks
import ai.nuanu.slatrix.ui.designsystem.OnAccentFill
import ai.nuanu.slatrix.ui.designsystem.bubble
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
import ai.nuanu.slatrix.ui.designsystem.lift
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.layout.LastBaseline
import androidx.compose.ui.platform.LocalDensity
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.lerp as lerpColor
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.gestures.detectTapGestures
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
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.lerp
import kotlin.math.roundToInt

internal fun timeLabel(timestamp: Long): String = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(timestamp))

/**
 * A message as a bubble: others' on the left in white, [named] with their picture by the last of a run and their name,
 * in their color, atop the first; yours on the right in the accent.
 */
@Composable
internal fun LiveMessageRow(message: ConversationMessage, lastOfRun: Boolean, afterAttachment: Boolean, named: Boolean, me: String?, names: Map<String, String>, onReact: ((ConversationMessage, String) -> Unit)?,
    onShowReactions: (ConversationMessage) -> Unit, onOpenThread: ((String) -> Unit)?, onOpenReplies: ((String, Int) -> Unit)?,
    onOpenReply: (String) -> Unit,
    loadPicture: PictureLoader, videos: VideoPlayback, opening: Boolean, onOpenFile: (ConversationMessage) -> Unit, onView: (tile: Pair<Int, Int>) -> Unit,
    onPerson: (String) -> Unit, loadThreadOrigin: suspend (String) -> ThreadOrigin?, onReply: ((ConversationMessage) -> Unit)?,
    /** Brought forward over the message sheet, on a shadow. */
    lifted: Boolean,
    /** Opens the message sheet, with where the row's top is in the window. */
    onMenu: (y: Float) -> Unit) {
    val colors = SlatrixTheme.colors
    val failed = message.sendState == MessageSendState.Failed
    val deleted = message.kind == MessageKind.Deleted
    val own = message.own
    // Kept out of state, so moving never recomposes the row.
    val place = remember { object { var y = 0f } }
    fun menu() = onMenu(place.y)
    val haptics = LocalHapticFeedback.current
    // A swipe right replies, as in a messenger: the bubble follows the finger, a circular reply pill pops with accent tint
    // and a haptic tick at the threshold, and release springs home; read in graphicsLayer/draw so dragging never recomposes.
    val drag = remember(message.id) { Animatable(0f) }
    val threshold = remember(message.id) { Animatable(0f) }
    var activated by remember(message.id) { mutableStateOf(false) }
    val reach = with(LocalDensity.current) { UiMetrics.Swipe.toPx() }
    val context = LocalContext.current
    val swipes = rememberCoroutineScope()
    val reply = onReply?.takeIf { message.eventId != null && !failed && !deleted }
    Box(Modifier.fillMaxWidth().onGloballyPositioned { place.y = it.positionInWindow().y }
        .then(if (reply == null) Modifier else Modifier.pointerInput(message, reply) {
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
            if (past) reply(message)
            settle()
        }) { change, amount ->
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
    val shape = remember(own, message.grouped, lastOfRun) { bubbleShape(own, message.grouped, lastOfRun) }
    val bubble = @Composable { Bubble(message, named, me, names, onOpenThread, onOpenReplies, onOpenReply, loadPicture, videos, opening, onOpenFile, onView,
        onPerson, loadThreadOrigin, ::menu, (if (lifted) Modifier.lift(shape) else Modifier)
            .bubble(shape, if (own) colors.accentFill else colors.bubbleIn, if (own) Color.Transparent else colors.bubbleEdge)) }
    MessageParts(own, named, Modifier.graphicsLayer { translationX = drag.value }
        // Only a failed message answers a tap, as in Slack; any message opens its menu on a long press, with a tick.
        .then(if (failed) Modifier.combinedClickable(onClickLabel = "Message actions", onLongClickLabel = "Message actions",
            onLongClick = ::menu, onClick = ::menu)
        else Modifier.pointerInput(message) {
            detectTapGestures(onLongPress = { haptics.performHapticFeedback(HapticFeedbackType.LongPress); menu() })
        }
            .semantics(mergeDescendants = true) { onLongClick("Message actions") { menu(); true } })
        .padding(top = when {
            !message.grouped -> UiMetrics.BubbleSenderGap
            afterAttachment -> UiMetrics.BubbleAfterAttachmentGap
            else -> UiMetrics.BubbleGroupedGap
        }),
        side = {
            if (own && failed) Icon(Icons.Outlined.ErrorOutline, "Not sent", Modifier.size(UiMetrics.Icon), tint = colors.destructive)
            if (!own && named && lastOfRun) Box(Modifier.clip(CircleShape).clickable(role = Role.Button) { onPerson(message.senderId) }
                .semantics(mergeDescendants = true) { contentDescription = "${message.senderName}’s profile" }) {
                LiveAvatar(message.initials, message.colorIndex, UiMetrics.FeedAvatar, message.avatarUrl)
            }
        },
        bubble = { if (own) OnAccentFill(bubble) else bubble() },
        reactions = {
            if (!deleted && message.reactions.isNotEmpty())
                Reactions(message.reactions, own, me, names, onReact?.let { react -> { key: String -> react(message, key) } }) { onShowReactions(message) }
        })
    }
}

/**
 * Where a message's parts go across the screen, each measured once: the bubble on its author's side, up to a gutter from
 * the other; by its foot others' picture or the mark of a failed send, which takes the gutter's room and never the
 * bubble's; and the reactions outside, over the bubble's bottom edge, so they never change what is in it.
 */
@Composable
private fun MessageParts(own: Boolean, named: Boolean, modifier: Modifier, side: @Composable () -> Unit, bubble: @Composable () -> Unit,
    reactions: @Composable () -> Unit) = Layout(listOf(side, bubble, reactions), modifier.fillMaxWidth()) { (sides, bubbles, chips), constraints ->
    val width = constraints.maxWidth
    val gap = UiMetrics.GapSmall.roundToPx()
    // Every one of a run keeps the picture's room, so their bubbles line up.
    val start = gap + if (!own && named) UiMetrics.FeedAvatar.roundToPx() + gap else 0
    val gutter = if (own || !named) (width * UiMetrics.BubbleGutter).roundToInt()
    else lerp(UiMetrics.IncomingGutterNarrow, UiMetrics.IncomingGutterWide,
        ((width.toDp() - UiMetrics.NarrowPhone) / (UiMetrics.WidePhone - UiMetrics.NarrowPhone)).coerceIn(0f, 1f)).roundToPx()
    val most = (width - start - gutter).coerceAtLeast(0)
    val message = bubbles.single().measure(Constraints(maxWidth = most))
    val beside = sides.firstOrNull()?.measure(Constraints())
    val chip = chips.firstOrNull()?.measure(Constraints(maxWidth = (most - 2 * gap).coerceAtLeast(0)))
    val left = if (own) width - gap - message.width else start
    val foot = message.height - UiMetrics.GapTiny.roundToPx()
    layout(width, maxOf(message.height, foot + (chip?.height ?: 0))) {
        message.placeRelative(left, 0)
        beside?.placeRelative(if (own) left - gap - beside.width else gap, message.height - beside.height - if (own) gap else 0)
        chip?.placeRelative(if (own) left + message.width - gap - chip.width else left + gap, foot)
    }
}

/** What a message says, in its bubble, with its time in the corner. */
@Composable
private fun Bubble(message: ConversationMessage, named: Boolean, me: String?, names: Map<String, String>, onOpenThread: ((String) -> Unit)?,
    onOpenReplies: ((String, Int) -> Unit)?, onOpenReply: (String) -> Unit, loadPicture: PictureLoader, videos: VideoPlayback, opening: Boolean,
    onOpenFile: (ConversationMessage) -> Unit, onView: (tile: Pair<Int, Int>) -> Unit, onPerson: (String) -> Unit,
    loadThreadOrigin: suspend (String) -> ThreadOrigin?, onMenu: () -> Unit, modifier: Modifier) = Box(modifier) {
    val colors = SlatrixTheme.colors
    val deleted = message.kind == MessageKind.Deleted
    val attachment = message.attachment.takeUnless { deleted }
    // A picture or video runs to the bubble's edge, as in a messenger, with its time on it unless a caption follows.
    val picture = attachment?.kind == MessageAttachment.Kind.Image || attachment?.kind == MessageAttachment.Kind.Video
    // An attachment's text is its caption; without one it is the file's name, which the attachment shows.
    val body = attachment == null || message.caption != null
    val thread = message.shownThread?.takeIf { !deleted && it.replies > 0 }
    BubbleParts(picture,
        header = {
            if (!message.own && !message.grouped && named) Text(message.senderName, Modifier.clickable(role = Role.Button) { onPerson(message.senderId) },
                style = MaterialTheme.typography.labelLarge, color = colors.person(message.colorIndex), maxLines = 1, overflow = TextOverflow.Ellipsis)
            message.replyTo.takeUnless { deleted }?.let { reply ->
                // A copy of a thread reply names its thread, and turns out an ordinary quote if its reply isn't in one.
                var origin by remember(message.id) { mutableStateOf<ThreadOrigin?>(null) }
                var notInThread by remember(message.id) { mutableStateOf(false) }
                if (message.repliedToThread) LaunchedEffect(message.id, reply.eventId) {
                    origin = loadThreadOrigin(reply.eventId)
                    notInThread = origin == null
                }
                if (message.repliedToThread && !notInThread) ThreadCopyQuote(origin, onOpenThread)
                else ReplyQuote(reply) { onOpenReply(reply.eventId) }
            }
        },
        attachment = { attachment?.let { Attachment(it, loadPicture, videos, opening, { onOpenFile(message) }, onMenu, onView) } },
        body = { if (body) MessageBody(message, colors.textBody, me, names, onPerson) },
        time = {
            if (picture && !body) Box(Modifier.background(colors.mediaShade, MaterialTheme.shapes.small).padding(horizontal = UiMetrics.GapTiny)) {
                MessageTime(message, colors.onMedia)
            } else MessageTime(message, colors.textSecondary)
        },
        // Inside a thread the root's replies bar says it instead.
        replies = { if (thread != null && message.eventId != null && onOpenReplies != null) ThreadReplies(thread) { onOpenReplies(message.eventId, thread.replies) } })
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
 * for it first, and only at its widest gives it a line of its own. Over a [picture] it lies on it. Text is laid out for
 * the widest bubble alone, so nothing around it ever breaks its lines anew.
 */
@Composable
private fun BubbleParts(picture: Boolean, header: @Composable () -> Unit, attachment: @Composable () -> Unit, body: @Composable () -> Unit,
    time: @Composable () -> Unit, replies: @Composable () -> Unit) = Layout(listOf(header, attachment, body, time, replies)) {
        (headers, attachments, bodies, times, bars), constraints ->
    val most = constraints.maxWidth
    val inset = UiMetrics.BubbleInset.roundToPx()
    val rim = UiMetrics.GapTiny.roundToPx()
    val gap = UiMetrics.GapSmall.roundToPx()
    val room = Constraints(maxWidth = (most - 2 * inset).coerceAtLeast(0))
    val top = headers.map { it.measure(room) }
    val shown = attachments.firstOrNull()?.measure(if (picture) Constraints(maxWidth = (most - 2 * rim).coerceAtLeast(0)) else room)
    val text = bodies.firstOrNull()?.measure(room)
    val stamp = times.single().measure(room)
    val last = checkNotNull(text ?: shown)
    val over = picture && text == null
    val line = last[LastLineEnd].takeIf { it != AlignmentLine.Unspecified && !over }
        ?.let { end -> (if (layoutDirection == LayoutDirection.Rtl) last.width - end else end) + gap + stamp.width }?.takeIf { it <= room.maxWidth }
    // A picture too small for its time leaves it the corner of the bubble.
    val holds = over && last.width >= stamp.width + 2 * gap
    val pictureWidth = if (over) maxOf(last.width, stamp.width + 2 * gap) else if (picture) shown!!.width else 0
    val width = maxOf(maxOf(top.maxOfOrNull { it.width } ?: 0, if (picture) 0 else shown?.width ?: 0, text?.width ?: 0, line ?: if (over) 0 else stamp.width) + 2 * inset,
        pictureWidth + 2 * rim, bars.firstOrNull()?.maxIntrinsicWidth(Constraints.Infinity) ?: 0).coerceAtMost(most)

    val start = if (picture && top.isEmpty()) rim else UiMetrics.BubbleInsetVertical.roundToPx()
    val shownTop = start + top.sumOf { it.height } + if (picture && top.isNotEmpty()) UiMetrics.LineGap.roundToPx() else 0
    val lastTop = if (shown != null && text != null) shownTop + shown.height + rim else shownTop
    val lastBottom = lastTop + if (over) maxOf(last.height, stamp.height + 2 * gap) else last.height
    val stampTop = when {
        over -> lastBottom - gap - stamp.height
        line != null -> lastTop + last[LastBaseline] - stamp[FirstBaseline]
        else -> lastBottom
    }
    val bottom = maxOf(lastBottom, stampTop + stamp.height) + if (over) rim else UiMetrics.BubbleInsetVertical.roundToPx()
    val bar = bars.firstOrNull()?.measure(Constraints.fixedWidth(width))
    layout(width, bottom + (bar?.height ?: 0)) {
        top.fold(start) { y, part -> part.placeRelative(inset, y); y + part.height }
        shown?.placeRelative(if (picture) rim else inset, shownTop)
        text?.placeRelative(inset, lastTop)
        stamp.placeRelative((if (holds) rim + last.width - gap else if (over) width - rim - gap else width - inset) - stamp.width, stampTop)
        bar?.placeRelative(0, bottom)
    }
}

/** When a message was sent and, on yours, how far it got. A send that failed says so in the same room, so no state moves the bubble. */
@Composable
private fun MessageTime(message: ConversationMessage, color: Color) = Box(contentAlignment = Alignment.CenterEnd) {
    val style = MaterialTheme.typography.labelSmall
    val failed = message.sendState == MessageSendState.Failed
    Row(if (failed) Modifier.alpha(0f).clearAndSetSemantics {} else Modifier, verticalAlignment = Alignment.CenterVertically) {
        Text(remember(message.timestamp) { timeLabel(message.timestamp) }, style = style, maxLines = 1, color = color)
        if (message.own) ReadTicks(message.sendState == MessageSendState.Sending, message.seen, color)
    }
    if (failed) Text("Not sent", style = style, maxLines = 1, color = color)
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
