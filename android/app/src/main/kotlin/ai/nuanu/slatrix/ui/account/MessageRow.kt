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
import ai.nuanu.slatrix.ui.designsystem.ShimmerText
import ai.nuanu.slatrix.ui.designsystem.OnAccentFill
import ai.nuanu.slatrix.ui.designsystem.bubble
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
import ai.nuanu.slatrix.ui.designsystem.lift
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layout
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date
import androidx.compose.ui.unit.lerp
import kotlin.math.roundToInt

internal fun timeLabel(timestamp: Long): String = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(timestamp))

/**
 * A message as a bubble: others' on the left in white, [named] with their picture by the last of a run and their name,
 * in their color, atop the first; yours on the right in the accent. The time sits inside, after the last line when it fits.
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
    Row(Modifier.fillMaxWidth().graphicsLayer { translationX = drag.value }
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
        })
        .layout { measurable, constraints ->
            val gutter = if (own || !named) (constraints.maxWidth * UiMetrics.BubbleGutter).roundToInt()
            else lerp(UiMetrics.IncomingGutterNarrow, UiMetrics.IncomingGutterWide,
                ((constraints.maxWidth.toDp() - UiMetrics.NarrowPhone) / (UiMetrics.WidePhone - UiMetrics.NarrowPhone)).coerceIn(0f, 1f)).roundToPx()
            val width = (constraints.maxWidth - gutter).coerceAtLeast(0)
            val row = measurable.measure(constraints.copy(minWidth = width, maxWidth = width))
            layout(constraints.maxWidth, row.height) { row.placeRelative(if (own) gutter else 0, 0) }
        }
        // The inset sits only on the author's side; the far side is the gutter alone.
        .then(if (own) Modifier.padding(end = UiMetrics.GapSmall) else Modifier.padding(start = UiMetrics.GapSmall)),
        horizontalArrangement = if (own) Arrangement.spacedBy(UiMetrics.GapSmall, Alignment.End) else Arrangement.spacedBy(UiMetrics.GapSmall),
        verticalAlignment = Alignment.Bottom) {
        if (own && failed) Icon(Icons.Outlined.ErrorOutline, "Not sent", Modifier.padding(bottom = UiMetrics.GapSmall).size(UiMetrics.Icon),
            tint = colors.destructive)
        // Every one of a run keeps the picture's room, so their bubbles line up.
        if (!own && named) Box(Modifier.size(UiMetrics.FeedAvatar)) {
            if (lastOfRun) Box(Modifier.clip(CircleShape).clickable(role = Role.Button) { onPerson(message.senderId) }
                .semantics(mergeDescendants = true) { contentDescription = "${message.senderName}’s profile" }) {
                LiveAvatar(message.initials, message.colorIndex, UiMetrics.FeedAvatar, message.avatarUrl)
            }
        }
        val shape = remember(own, message.grouped, lastOfRun) { bubbleShape(own, message.grouped, lastOfRun) }
        val bubble = @Composable {
            val fill = SlatrixTheme.colors
            Box(Modifier.weight(1f, fill = false).then(if (lifted) Modifier.lift(shape) else Modifier).bubble(shape, fill.bubbleIn, if (own) fill.bubbleIn.copy(alpha = 0f) else fill.bubbleEdge)) {
            val attachment = message.attachment.takeUnless { deleted }
            val replyTo = message.replyTo.takeUnless { deleted }
            // A picture or video runs to the bubble's edge with its time on it, as in a messenger; the rest keeps the text's inset.
            val media = attachment?.kind == MessageAttachment.Kind.Image || attachment?.kind == MessageAttachment.Kind.Video
            val inset = if (media) Modifier.padding(horizontal = UiMetrics.BubbleInset - UiMetrics.GapTiny) else Modifier
            // An attachment's text is its caption; without one it is the file's name, which the attachment shows.
            val body: (@Composable () -> Unit)? = if (attachment == null || message.caption != null) {
                { MessageBody(message, if (message.sendState == MessageSendState.Sending) fill.textSecondary else fill.textBody, me, names, onPerson) }
            } else null
            val time = @Composable { color: Color ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (message.sendState == MessageSendState.Sending) {
                        ShimmerText(
                            text = "Sending…",
                            style = MaterialTheme.typography.labelSmall,
                            color = color,
                        )
                    } else {
                        Text(when (message.sendState) {
                            MessageSendState.Sent -> remember(message.timestamp) { timeLabel(message.timestamp) }
                            MessageSendState.Sending -> "Sending…"
                            MessageSendState.Failed -> "Not sent"
                        }, style = MaterialTheme.typography.labelSmall, maxLines = 1, color = color)
                    }
                    if (own && message.sendState == MessageSendState.Sent)
                        ReadTicks(message.seen, color, Modifier.padding(start = UiMetrics.TicksGap))
                }
            }
            val timeColor = if (failed && !own) fill.destructive else fill.textSecondary
            Column(Modifier.padding(if (media) PaddingValues(UiMetrics.GapTiny)
                else PaddingValues(horizontal = UiMetrics.BubbleInset, vertical = UiMetrics.BubbleInsetVertical))) {
                val header = !own && !message.grouped && named
                if (header) Text(message.senderName, inset.clickable(role = Role.Button) { onPerson(message.senderId) },
                    style = MaterialTheme.typography.labelLarge, color = fill.person(message.colorIndex), maxLines = 1, overflow = TextOverflow.Ellipsis)
                replyTo?.let { reply -> Box(inset) {
                    // A copy of a thread reply names its thread, and turns out an ordinary quote if its reply isn't in one.
                    var origin by remember(message.id) { mutableStateOf<ThreadOrigin?>(null) }
                    var notInThread by remember(message.id) { mutableStateOf(false) }
                    if (message.repliedToThread) LaunchedEffect(message.id, reply.eventId) {
                        origin = loadThreadOrigin(reply.eventId)
                        notInThread = origin == null
                    }
                    if (message.repliedToThread && !notInThread) ThreadCopyQuote(origin, onOpenThread)
                    else ReplyQuote(reply) { onOpenReply(reply.eventId) }
                } }
                attachment?.let { Box(when {
                    !media -> Modifier.padding(vertical = UiMetrics.GapTiny)
                    header || replyTo != null -> Modifier.padding(top = UiMetrics.GapTiny)
                    else -> Modifier
                }) {
                    Attachment(it, loadPicture, videos, opening, { onOpenFile(message) }, ::menu, onView)
                    if (media && body == null) Box(Modifier.align(Alignment.BottomEnd).padding(UiMetrics.GapSmall)
                        .background(fill.mediaShade, MaterialTheme.shapes.small).padding(horizontal = UiMetrics.GapTiny)) { time(fill.onMedia) }
                } }
                // Without a caption a file's time closes it, at its end.
                if (body != null) TimedBody(body, if (media) inset.padding(vertical = UiMetrics.GapTiny) else Modifier) { time(timeColor) }
                else if (!media) TimedBody(null, Modifier.align(Alignment.End)) { time(timeColor) }
                if (!deleted && message.reactions.isNotEmpty()) Box(inset) {
                    Reactions(message.reactions, me, names, onReact?.let { react -> { key: String -> react(message, key) } }) { onShowReactions(message) }
                }
                val root = message.eventId
                // Inside a thread the root's replies bar says it instead.
                val thread = message.shownThread?.takeIf { !deleted && it.replies > 0 }
                if (thread != null && root != null && onOpenReplies != null) {
                    Box(inset) { ThreadReplies(thread) { onOpenReplies(root, thread.replies) } }
                }
            }
            // In the bubble's bottom padding, so the bar comes and goes without moving anything.
            if (!deleted) message.uploadProgress?.let {
                Box(Modifier.matchParentSize().padding(start = UiMetrics.BubbleInset, end = UiMetrics.BubbleInset, bottom = UiMetrics.GapTiny),
                    contentAlignment = Alignment.BottomStart) {
                    LinearProgressIndicator({ it }, Modifier.fillMaxWidth().height(UiMetrics.GapTiny))
                }
            }
            }
        }
        if (own) OnAccentFill(bubble) else bubble()
    }
    }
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

/**
 * A bubble's text with its time: after the end of its last line when there's room, as a messenger sets it, or else on
 * a line of its own at the end.
 */
@Composable
private fun TimedBody(body: (@Composable () -> Unit)?, modifier: Modifier = Modifier, time: @Composable () -> Unit) {
    Layout({ Box { body?.invoke() }; Box { time() } }, modifier) { (text, stamp), constraints ->
        val gap = UiMetrics.GapSmall.roundToPx()
        val loose = constraints.copy(minWidth = 0, minHeight = 0)
        val t = text.measure(loose)
        val m = stamp.measure(loose)
        val end = t[LastLineEnd].takeIf { it != AlignmentLine.Unspecified } ?: t.width
        val beside = end + gap + m.width <= constraints.maxWidth && t.height > 0
        val width = (if (beside) maxOf(t.width, end + gap + m.width) else maxOf(t.width, m.width)).coerceIn(constraints.minWidth, constraints.maxWidth)
        val height = if (beside) t.height else t.height + m.height
        layout(width, height) {
            t.placeRelative(0, 0)
            m.placeRelative(width - m.width, height - m.height)
        }
    }
}
