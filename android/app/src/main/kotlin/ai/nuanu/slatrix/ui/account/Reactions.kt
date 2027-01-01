package ai.nuanu.slatrix.ui.account

import androidx.compose.foundation.layout.size
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextOverflow
import ai.nuanu.slatrix.ui.designsystem.SlackIcons
import androidx.compose.material3.Icon
import androidx.compose.material3.HorizontalDivider
import ai.nuanu.slatrix.core.DisplayNames
import ai.nuanu.slatrix.core.MessageReaction
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.ui.designsystem.BottomSheet
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import ai.nuanu.slatrix.ui.designsystem.isMotionReduced
import ai.nuanu.slatrix.ui.designsystem.time
import android.text.format.DateFormat
import android.text.format.DateUtils
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.runtime.produceState
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import kotlinx.coroutines.delay
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight

/**
 * Slack's reaction chips on a message's bottom edge, from its author's side, each its emoji and count: a tap adds or takes
 * back yours, a long press shows who reacted. They lie half on the wallpaper, so each is opaque with an edge. Chips already on a message stay still as history scrolls; a new one springs in.
 */
@OptIn(ExperimentalLayoutApi::class, ExperimentalFoundationApi::class)
@Composable
internal fun Reactions(reactions: List<MessageReaction>, settled: MutableSet<String>, own: Boolean, me: String?, names: Map<String, String>, modifier: Modifier,
    onToggle: ((String) -> Unit)?, onShowWho: () -> Unit) {
    val colors = SlatrixTheme.colors
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny, if (own) Alignment.End else Alignment.Start),
        verticalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny)) {
        for (reaction in reactions) {
            key(reaction.key) {
                val existed = remember { reaction.key in settled }
                val scale = remember { Animatable(if (existed) 1f else 0.85f) }
                LaunchedEffect(Unit) {
                    settled += reaction.key
                    if (!existed) {
                        if (coroutineContext.isMotionReduced(context)) scale.snapTo(1f)
                        else scale.animateTo(1f, Motion.chip(Motion.UnitThreshold))
                    }
                }
                val touch = remember { MutableInteractionSource() }
                val pressed by touch.collectIsPressedAsState()
                // It gives at once and springs back.
                val press = animateFloatAsState(if (pressed) 0.95f else 1f, if (pressed) snap() else Motion.snappy(Motion.UnitThreshold))
                // Yours is tinted with the accent, as on the Mac.
                val fill = if (reaction.mine) colors.accentTint.compositeOver(colors.chip) else colors.chip
                Row(Modifier.heightIn(min = UiMetrics.ChipHeight)
                    .graphicsLayer { scaleX = scale.value * press.value; scaleY = scaleX }
                    .clip(CircleShape)
                    .background(fill)
                    .border(UiMetrics.Divider, if (reaction.mine) colors.accent else colors.bubbleRule, CircleShape)
                    .semantics { selected = reaction.mine; contentDescription = chip(reaction, names, me) }
                    .combinedClickable(touch, LocalIndication.current, onLongClickLabel = "See who reacted", onLongClick = onShowWho) {
                        if (onToggle != null) {
                            haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                            onToggle(reaction.key)
                        }
                    }
                    .padding(horizontal = UiMetrics.GapSmall, vertical = UiMetrics.LineGap),
                    horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapTiny), verticalAlignment = Alignment.CenterVertically) {
                    // Another client's reaction can be a word of any length.
                    Text(reaction.key, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    AnimatedContent(reaction.count, transitionSpec = {
                        val up = if (targetState > initialState) 1 else -1
                        (slideInVertically(Motion.roll()) { up * it } + fadeIn(Motion.roll())) togetherWith (slideOutVertically(Motion.roll()) { -up * it } + fadeOut(Motion.roll())) using null
                    }, label = "count") {
                        Text("$it", style = MaterialTheme.typography.labelLarge, maxLines = 1, color = if (reaction.mine) colors.accent else colors.textPrimary)
                    }
                }
            }
        }
    }
}

/** The bar at the foot of a thread's root bubble, as wide as the bubble: who replied last, how many replies and when; a tap opens the thread. */
@Composable
internal fun ThreadReplies(thread: MessageThread, shape: Shape, inset: Dp, onOpen: () -> Unit) {
    val colors = SlatrixTheme.colors
    Column {
        HorizontalDivider(color = colors.bubbleRule)
        Row(Modifier.semantics { if (thread.unread) stateDescription = "Unread replies" }
            .clip(shape).clickable(onClickLabel = "View thread", onClick = onOpen)
            .padding(horizontal = inset, vertical = UiMetrics.GapSmall),
            horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall), verticalAlignment = Alignment.CenterVertically) {
            thread.lastReplier?.let {
                LiveAvatar(it, UiMetrics.Facepile, thread.lastReplierAvatarUrl)
            }
            if (thread.unread) Box(Modifier.size(UiMetrics.GapSmall).background(colors.accent, CircleShape))
            // Takes what the picture and the chevron leave, which keeps the chevron at the bar's end.
            Row(Modifier.weight(1f), horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall), verticalAlignment = Alignment.CenterVertically) {
                Text("${thread.replies} ${if (thread.replies == 1) "reply" else "replies"}", style = MaterialTheme.typography.labelLarge,
                    fontWeight = if (thread.unread) FontWeight.SemiBold else FontWeight.Normal,
                    color = colors.accent, maxLines = 1, overflow = TextOverflow.Ellipsis)
                thread.lastReplyAt?.let { at ->
                    // Counts the minutes while they are what it shows.
                    val now by produceState(System.currentTimeMillis(), at) {
                        value = System.currentTimeMillis()
                        while (value - at < DateUtils.HOUR_IN_MILLIS) {
                            delay(DateUtils.MINUTE_IN_MILLIS - Math.floorMod(value - at, DateUtils.MINUTE_IN_MILLIS))
                            value = System.currentTimeMillis()
                        }
                    }
                    val spoken = remember(at, now) { lastReplySpoken(at, now) }
                    Text(remember(at, now) { lastReplyLabel(at, now) }, Modifier.weight(1f, fill = false).semantics { contentDescription = spoken },
                        style = MaterialTheme.typography.time, color = colors.textSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            Icon(SlackIcons.ChevronRight, null, Modifier.size(UiMetrics.Icon), tint = colors.textSecondary)
        }
    }
}

/** Concise relative time ("Just now", "5m ago", "2h ago", "3d ago", or a short date) so the thread bar never truncates. */
internal fun lastReplyLabel(at: Long, now: Long, locale: Locale = Locale.getDefault(), zone: ZoneId = ZoneId.systemDefault()): String {
    val diff = (now - at).coerceAtLeast(0L)
    return when {
        diff < DateUtils.MINUTE_IN_MILLIS -> "Just now"
        diff < DateUtils.HOUR_IN_MILLIS -> "${diff / DateUtils.MINUTE_IN_MILLIS}m ago"
        diff < DateUtils.DAY_IN_MILLIS -> "${diff / DateUtils.HOUR_IN_MILLIS}h ago"
        diff < 7 * DateUtils.DAY_IN_MILLIS -> "${diff / DateUtils.DAY_IN_MILLIS}d ago"
        else -> {
            val date = Instant.ofEpochMilli(at).atZone(zone).toLocalDate()
            val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
            val skeleton = if (date.year == today.year) "MMMd" else "yMMMd"
            val pattern = DateFormat.getBestDateTimePattern(locale, skeleton)
            date.format(DateTimeFormatter.ofPattern(pattern, locale))
        }
    }
}

private fun lastReplySpoken(at: Long, now: Long): String =
    if (now - at < DateUtils.MINUTE_IN_MILLIS) "Last reply just now"
    else "Last reply " + DateUtils.getRelativeTimeSpanString(at, now, DateUtils.MINUTE_IN_MILLIS)

/** Who reacted with each emoji, by the [names] the room knows them by, with you as "You". */
@Composable
internal fun ReactionsSheet(reactions: List<MessageReaction>, names: Map<String, String>, me: String?, onDismiss: () -> Unit) {
    val colors = SlatrixTheme.colors
    BottomSheet(onDismissRequest = onDismiss, containerColor = colors.overlay) {
        Column(Modifier.fillMaxWidth().padding(bottom = UiMetrics.GapLarge)) {
            for (reaction in reactions) {
                Row(Modifier.fillMaxWidth().heightIn(min = UiMetrics.Touch).padding(horizontal = UiMetrics.GapLarge),
                    horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapLarge), verticalAlignment = Alignment.CenterVertically) {
                    Text(reaction.key, style = MaterialTheme.typography.headlineSmall)
                    Text(who(reaction.senders, names, me), style = MaterialTheme.typography.bodyLarge, color = colors.textPrimary)
                }
            }
        }
    }
}

/** "🎉 100, You, Mira and 98 others": read for every chip, so it names at most three; the long press lists them all. */
private fun chip(reaction: MessageReaction, names: Map<String, String>, me: String?): String {
    val named = reaction.senders.sortedBy { it != me }.take(3).map { name(it, names, me) }
    val rest = reaction.count - named.size
    val who = if (named.isEmpty()) named else named + listOfNotNull(if (rest > 1) "$rest others" else if (rest == 1) "1 other" else null)
    return "${reaction.key} ${reaction.count}" + if (who.isEmpty()) "" else ", " + listed(who)
}

/** "Mira, You and sam": [ids] by the names the room knows them by, with you as "You". */
private fun who(ids: List<String>, names: Map<String, String>, me: String?): String = listed(ids.map { name(it, names, me) })

private fun name(id: String, names: Map<String, String>, me: String?) = if (id == me) "You" else names[id] ?: DisplayNames.localpart(id)

private fun listed(items: List<String>) =
    if (items.size > 1) items.dropLast(1).joinToString(", ") + " and " + items.last() else items.joinToString()
