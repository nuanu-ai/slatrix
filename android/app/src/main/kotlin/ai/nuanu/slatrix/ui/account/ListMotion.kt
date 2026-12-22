package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ReadState
import ai.nuanu.slatrix.ui.designsystem.Motion
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import kotlin.coroutines.cancellation.CancellationException
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first

// A channel's list is reversed, with its newest message by index 1 and offsets counted from the composer up; a thread's
// runs from its root down. Both have an item without height at the newest end.

/** The room between the header and the composer, where all of a message shows. */
internal val LazyListLayoutInfo.clear get() = viewportEndOffset - afterContentPadding

/** Whether any of [item] shows there, so it has been seen: behind the header or the composer it hasn't. */
internal fun LazyListLayoutInfo.sees(item: LazyListItemInfo) =
    ReadState.seen(item.offset.toFloat(), (item.offset + item.size).toFloat(), 0f, clear.toFloat())

/** Whether all of the item at [index] shows between the header and the composer. */
internal fun LazyListState.shows(index: Int) =
    layoutInfo.visibleItemsInfo.any { it.index == index && it.offset >= 0 && it.offset + it.size <= layoutInfo.clear }

/**
 * Brings the item at [index] a third of the way into the screen, or as near to that as shows all of it, or its start when
 * it is taller than the screen. From [reach] away or more it lands that far short and eases in; null doesn't ease.
 */
internal suspend fun LazyListState.jumpTo(index: Int, thread: Boolean, reach: Float?) {
    val from = firstVisibleItemIndex
    fun way() = layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }?.let { item ->
        val third = minOf(layoutInfo.viewportSize.height / 3, layoutInfo.clear - item.size)
        (item.offset - if (thread) maxOf(third, 0) else third).toFloat()
    }
    val near = way()
    if (near != null && reach != null) { animateScrollBy(near, Motion.land()); return }
    scrollToItem(index)
    way()?.let { scrollBy(it) }
    if (reach != null) ease(if (index > from) -reach else reach)
}

/** Takes the reader to the newest end: scrolling there from within a screen, and landing near it from farther. */
internal suspend fun LazyListState.toNewest(thread: Boolean, reach: Float?) {
    do {
        val items = layoutInfo.totalItemsCount
        val shown = layoutInfo.visibleItemsInfo
        val end = if (thread) items - 1 else 0
        val between = if (thread) end - (shown.lastOrNull()?.index ?: end) else firstVisibleItemIndex
        when {
            reach == null -> scrollToItem(end)
            between * (shown.sumOf { it.size } / maxOf(shown.size, 1)) <= layoutInfo.viewportSize.height -> animateScrollToItem(end)
            else -> { scrollToItem(end); ease(if (thread) -reach else reach) }
        }
        // What came on the way is the newest now.
    } while (layoutInfo.totalItemsCount != items)
}

/** From [by] away, as far as the list goes, back to where it is. */
private suspend fun LazyListState.ease(by: Float) = animateScrollBy(-scrollBy(by), Motion.land())

/**
 * What arrives at the newest end rides up with the whole list from behind the composer, on one spring. All of it is one
 * number, how far the end still has to go; the list scrolls to match, and what a short channel has no room to scroll
 * it moves by as a whole.
 */
internal class Arrivals(private val list: LazyListState, private val thread: Boolean) {
    /** With [lands], more came than is laid out, so the list goes to the newest as it does from afar. */
    private class Ride(val keys: Set<Any>, var lands: Boolean) { var measured = false }
    private var ride by mutableStateOf<Ride?>(null)
    private val left = Animatable(0f)
    private var speed = 0f

    /** The list is on its way to the newest end, so it counts as there. */
    val riding get() = ride != null

    /** Whether the row with [key] comes in with the ride, and so fades. What came while the reader was elsewhere is solid. */
    fun brings(key: Any) = Snapshot.withoutReadObservation { ride?.keys?.contains(key) == true }

    /** How far the end is below where it rests. */
    private fun gap(): Int? {
        val shown = list.layoutInfo.visibleItemsInfo
        return if (thread) shown.lastOrNull { it.index >= list.layoutInfo.totalItemsCount - 2 }?.let { maxOf(it.offset + it.size - list.layoutInfo.clear, 0) }
        else shown.firstOrNull { it.index <= 1 }?.let { -it.offset }
    }

    /** The height of what arrived, or null when it is more than what is laid out behind the composer. */
    private fun height(keys: Set<Any>) = list.layoutInfo.visibleItemsInfo.filter { it.key in keys }.takeIf { it.size == keys.size }?.sumOf { it.size }

    /** As rows with [keys] join the end: in this same frame the list stays where it was, and they wait below. */
    fun arrive(keys: Set<Any>) {
        if (!thread) {
            val newest = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == 1 }?.takeIf { riding || list.firstVisibleItemIndex <= 1 }
            list.requestScrollToItem(keys.size + 1, -(newest?.offset ?: 0))
        }
        ride = Ride(keys, lands = ride?.lands == true)
    }

    /**
     * Brings the end up to where it rests. Started again it goes on, so an update on the way doesn't stop it; a reader who
     * takes the list does, and from then on it is where they put it.
     */
    suspend fun run(items: () -> Int, reach: Float?) {
        val ride = ride ?: return
        try {
            snapshotFlow { list.layoutInfo.totalItemsCount == items() }.first { it }
            if (!ride.measured && !ride.lands) {
                val height = height(ride.keys)
                val gap = gap()
                val tall = list.layoutInfo.visibleItemsInfo.any { it.key in ride.keys && it.size > list.layoutInfo.clear / 2 }
                when {
                    reach == null || height == null || gap == null -> ride.lands = true
                    tall -> { left.snapTo(0f); list.scrollToItem(if (thread) items() - 1 else 0) }
                    else -> left.snapTo(if (thread) gap.toFloat() else left.value + height)
                }
                ride.measured = true
            }
            if (ride.lands) { left.snapTo(0f); list.toNewest(thread, reach) }
            else left.animateTo(0f, Motion.list(Motion.PixelThreshold), speed) {
                speed = velocity
                if (list.isScrollInProgress && shift() == 0f) throw CancellationException("The reader has the list")
                val over = (gap() ?: 0) - value
                if (over > 0) list.dispatchRawDelta(if (thread) over else -over)
            }
        } catch (stopped: CancellationException) {
            coroutineContext.ensureActive()
        }
        left.snapTo(0f)
        speed = 0f
        this.ride = null
    }

    /** What the list can't scroll of the way it has left, read as it draws. */
    fun shift(): Float {
        val ride = ride?.takeUnless { thread } ?: return 0f
        val way = left.value + if (ride.measured) 0 else height(ride.keys) ?: return 0f
        return maxOf(way - (gap() ?: return 0f), 0f)
    }
}

/**
 * Keeps the row above the composer there as the composer or the keyboard grows and shrinks, in the same frame. A channel
 * does so by itself, laid out from the composer up; this does it for a thread, laid out from its root down.
 */
@Composable
internal fun Modifier.staysAboveComposer(list: LazyListState, bars: PaddingValues, held: () -> Boolean): Modifier {
    val was = remember(list) { object { var foot = -1 } }
    return layout { measurable, constraints ->
        val foot = bars.calculateBottomPadding().roundToPx()
        // Reading the list's place here must not lay this out again at every step of a scroll.
        if (was.foot >= 0 && foot != was.foot) Snapshot.withoutReadObservation {
            if (held() && !list.isScrollInProgress) list.requestScrollToItem(list.firstVisibleItemIndex, list.firstVisibleItemScrollOffset + foot - was.foot)
        }
        was.foot = foot
        val list = measurable.measure(constraints)
        layout(list.width, list.height) { list.place(0, 0) }
    }
}
