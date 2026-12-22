package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationRow
import ai.nuanu.slatrix.core.DayDivider
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.ReadingPlace
import ai.nuanu.slatrix.core.SystemNotice
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.core.WayBack
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.outlined.ArrowDownward
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/** What the reader has seen and where a followed quote leads back to, by event IDs, kept in [seen], [back] and [pending]. */
internal class ReadingPosition(private val list: LazyListState, seen: MutableState<String?>, back: MutableState<List<String>>, pending: MutableState<PendingBack?>,
    private val rows: () -> List<ConversationRow>, /** Opened around an older message, so the newest aren't loaded. */ private val around: () -> Boolean) {
    private var seen by seen
    var back by back
        private set
    private var pending by pending
    private val messages by derivedStateOf { rows().mapNotNull { row ->
        when (row) {
            is ConversationMessage -> row.eventId?.let { ReadingPlace.Entry(it, counts = !row.own && row.kind != MessageKind.Deleted) }
            is SystemNotice -> row.eventId?.let { ReadingPlace.Entry(it, counts = false) }
            else -> null
        }
    } }
    private val ids by derivedStateOf { rows().mapNotNull { row ->
        ((row as? ConversationMessage)?.eventId ?: (row as? SystemNotice)?.eventId)?.let { row.id to it }
    }.toMap() }

    /** Messages from others below what the reader has seen. */
    val below by derivedStateOf { ReadingPlace.below(messages, this.seen, around()) }

    /** The conversation opens, with its New line above [line], or none; coming back to it, what was seen stays seen. */
    fun open(line: String?) {
        if (!around() && messages.none { it.id == seen }) seen = ReadingPlace.opened(messages, line)
    }

    /** The reader follows the quote of [quoted] in the message [from]; [jump] is the conversation's last one. */
    fun follow(quoted: String, from: String?, jump: Int) { pending = from?.let { PendingBack(quoted, WayBack.followed(back, it), jump) } }

    /** The reader takes the way back: the message it leads to. */
    fun use(jump: Int): String? = back.lastOrNull()?.also { pending = PendingBack(it, WayBack.used(back), jump) }

    /** The message [opened], by its quote, the way back or otherwise, is where the reader is; a quote followed since keeps its own way back. */
    fun landed(opened: String) {
        val mine = pending?.takeIf { it.target == opened }
        back = mine?.ways.orEmpty()
        if (mine != null) pending = null
    }

    /** As the conversation looks for [finding], or has gone to [opened] by [jump]: a quote that failed or was given up leads nowhere. */
    fun settle(finding: String?, opened: String?, jump: Int) {
        val target = pending?.target
        if (finding != target && (opened != target || pending?.jump == jump)) pending = null
    }

    /** Follows what the reader sees, from once the conversation is where it opens. */
    suspend fun watch() = snapshotFlow { Triple(onScreen(), messages, around()) }.collect { (shown) ->
        if (!around()) seen = ReadingPlace.showed(messages, seen, shown)
        back = WayBack.showed(back, shown, newest = !around() && messages.lastOrNull()?.id in shown)
    }

    private fun onScreen(): Set<String> = list.layoutInfo.run {
        visibleItemsInfo.filter { sees(it) }.mapNotNullTo(HashSet()) { ids[it.key] }
    }
}

/** The ways back there will be once [target] opens, followed after the conversation's jump number [jump]. */
internal data class PendingBack(val target: String, val ways: List<String>, val jump: Int) : java.io.Serializable

/**
 * The buttons over the composer: back to the newest message with [count] of new ones below, and above it, after a quote
 * was followed, back to where the reader was.
 */
@Composable
internal fun JumpButtons(newest: Boolean, back: Boolean, count: () -> Int, onNewest: () -> Unit, onBack: () -> Unit, modifier: Modifier = Modifier) {
    // Room for the count, which grows with the text, between the buttons, whether there is one or not.
    val label = with(LocalDensity.current) { MaterialTheme.typography.labelSmall.lineHeight.toDp() }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(maxOf(label, UiMetrics.Badge) - UiMetrics.Badge / 2 + UiMetrics.GapTiny)) {
        Appears(back) { JumpButton(Icons.AutoMirrored.Outlined.KeyboardReturn, "Back to where you were", onBack) }
        Appears(newest) {
            val below = count()
            val label = UnreadBadge.label(below.toLong())
            Box(contentAlignment = Alignment.TopCenter) {
                JumpButton(Icons.Outlined.ArrowDownward, when (below) {
                    0 -> "Jump to recent messages"
                    1 -> "1 new message, jump to recent"
                    else -> "$label new messages, jump to recent"
                }, onNewest)
                if (below > 0) Count(below, label)
            }
        }
    }
}

@Composable
private fun Appears(shown: Boolean, content: @Composable () -> Unit) = AnimatedVisibility(shown,
    enter = fadeIn(Motion.snappy()) + scaleIn(Motion.snappy(), initialScale = 0.8f),
    exit = fadeOut(Motion.gentle()) + scaleOut(Motion.gentle(), targetScale = 0.8f)) { content() }

@Composable
private fun JumpButton(icon: ImageVector, description: String, onClick: () -> Unit) {
    val colors = SlatrixTheme.colors
    Surface(onClick, Modifier.size(UiMetrics.Touch).semantics { contentDescription = description }, shape = CircleShape,
        color = colors.bubbleIn, contentColor = colors.textSecondary, shadowElevation = UiMetrics.Hairline * 2) {
        Box(contentAlignment = Alignment.Center) { Icon(icon, null, Modifier.size(UiMetrics.Icon)) }
    }
}

/** Sits on the button's top edge, reaching no lower as the text grows so the arrow stays clear, and gives a small pulse as another one comes. */
@Composable
private fun Count(count: Int, label: String) {
    val colors = SlatrixTheme.colors
    val scale = remember { Animatable(1f) }
    val was = remember { object { var count = count } }
    LaunchedEffect(count) {
        val more = count > was.count
        was.count = count
        if (more) { scale.animateTo(PULSE, Motion.pulse()); scale.animateTo(1f, Motion.pulse()) } else scale.snapTo(1f)
    }
    Box(Modifier.layout { measurable, constraints ->
        val badge = measurable.measure(constraints)
        layout(badge.width, 0) { badge.place(0, (UiMetrics.Badge / 2).roundToPx() - badge.height) }
    }.graphicsLayer { scaleX = scale.value; scaleY = scale.value }
        .heightIn(min = UiMetrics.Badge).widthIn(min = UiMetrics.Badge).background(colors.accentFill, CircleShape)
        .padding(horizontal = UiMetrics.GapTiny * 1.5f).semantics { hideFromAccessibility() }, contentAlignment = Alignment.Center) {
        Text(label, style = MaterialTheme.typography.labelSmall, color = colors.onAccent, maxLines = 1)
    }
}

private const val PULSE = 1.08f

/** The day of what is at the top of the list, floating there while it scrolls until the next one pushes it out. */
internal class FloatingDate(private val list: LazyListState, private val thread: Boolean, private val rows: () -> List<ConversationRow>) {
    private val alpha = Animatable(0f)
    /** A divider row's height, and the gap above the list's first row, where the floating one's row starts. */
    var height by mutableIntStateOf(0)
    var gap = 0

    /** How far an item is below where the floating row rests. */
    private fun LazyListItemInfo.top() = (if (thread) offset else list.layoutInfo.clear - offset - size) + gap
    private fun row(item: LazyListItemInfo) = rows().run { getOrNull(if (thread) item.index - 1 else size - item.index) }

    /** The day at the top: its time, and the divider in the list the floating one stands for once it has scrolled up to it. */
    private val day by derivedStateOf {
        val top = list.layoutInfo.visibleItemsInfo.filter { it.size > 0 && it.top() <= 0 }.maxByOrNull { it.top() } ?: return@derivedStateOf null
        if (row(top) == null) return@derivedStateOf null
        val index = if (thread) top.index - 1 else rows().size - top.index
        val divider = rows().subList(0, index + 1).lastOrNull { it is DayDivider } as DayDivider?
        divider?.let { it.id to it.timestamp } ?: (row(top) as? ConversationMessage)?.let { null to it.timestamp }
    }
    val timestamp by derivedStateOf { day?.second.takeIf { alpha.value > 0f } }

    fun alpha() = alpha.value

    /** How far the next day has pushed it up. */
    fun push(): Int = list.layoutInfo.visibleItemsInfo.filter { it.top() > 0 && row(it) is DayDivider }.minOfOrNull { it.top() }
        ?.let { minOf(it - height, 0) } ?: 0

    /** How much of the row with [id] shows: a divider gives way to the floating date that stands for it. */
    fun leaves(id: String) = if (day?.first == id) 1f - alpha.value else 1f

    /** Shows it while the list scrolls; not while [covered], as under the connection's banner, which takes its place. */
    suspend fun run(covered: Boolean) = if (covered) alpha.snapTo(0f) else snapshotFlow { list.isScrollInProgress }.collectLatest { moves ->
        if (moves) alpha.animateTo(1f, Motion.dateIn())
        else { delay(UiMetrics.DateMillis); alpha.animateTo(0f, Motion.dateOut()) }
    }
}

/** [date] in its place under the header; the header's glass covers it as it is pushed out. */
@Composable
internal fun FloatingDateRow(date: FloatingDate, modifier: Modifier = Modifier) {
    date.timestamp?.let { timestamp ->
        Box(modifier.graphicsLayer { alpha = date.alpha(); translationY = date.push().toFloat() }.onSizeChanged { date.height = it.height }
            // It repeats the day in the list, which TalkBack reads there.
            .semantics { hideFromAccessibility() }) { DayDividerRow(timestamp, floating = true) }
    }
}

/** A thin line along the header's edge while a message jumped to loads for longer than a moment; TalkBack says it's busy. */
@Composable
internal fun FindingLine(finding: Boolean, modifier: Modifier = Modifier) {
    var late by remember { mutableStateOf(false) }
    LaunchedEffect(finding) { late = false; if (finding) { delay(UiMetrics.ProgressDelayMillis); late = true } }
    if (finding && late) LinearProgressIndicator(modifier.fillMaxWidth().height(UiMetrics.LineGap)
        .semantics { contentDescription = "Loading"; liveRegion = LiveRegionMode.Polite })
}
