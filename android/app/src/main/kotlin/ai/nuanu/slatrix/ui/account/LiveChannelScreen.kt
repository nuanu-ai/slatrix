package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationRow
import ai.nuanu.slatrix.core.caption
import ai.nuanu.slatrix.core.holds
import ai.nuanu.slatrix.core.messages
import ai.nuanu.slatrix.core.withPhotoRuns
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.PhotoRun
import ai.nuanu.slatrix.core.ReadState
import ai.nuanu.slatrix.core.DayDivider
import ai.nuanu.slatrix.core.RoomSystemEvent
import ai.nuanu.slatrix.core.SystemNotice
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.ComposerTarget
import ai.nuanu.slatrix.core.ThreadOrigin
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.isMotionReduced
import ai.nuanu.slatrix.ui.designsystem.isSystemMotionReduced
import ai.nuanu.slatrix.ui.designsystem.ShimmerText
import ai.nuanu.slatrix.ui.designsystem.glassBar
import ai.nuanu.slatrix.ui.designsystem.glassSource
import ai.nuanu.slatrix.ui.designsystem.rememberGlass
import ai.nuanu.slatrix.ui.designsystem.wallpaper
import ai.nuanu.slatrix.ui.designsystem.lift
import ai.nuanu.slatrix.ui.designsystem.recede
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.semantics.clearAndSetSemantics
import dev.chrisbanes.haze.HazeState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import ai.nuanu.slatrix.ui.designsystem.SlackIcons
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import ai.nuanu.slatrix.ui.designsystem.deferred
import ai.nuanu.slatrix.ui.designsystem.rememberPredictiveBack
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.*
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.ui.platform.LocalContext
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.ArrowDownward
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.Dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.time.Instant
import kotlin.coroutines.cancellation.CancellationException
import kotlin.math.roundToInt
import kotlinx.coroutines.ensureActive
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.compositionLocalOf
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun LiveChannelScreen(room: RoomSummary, state: ConversationState, composer: ComposerState,
    onDraft: (String) -> Unit, onSend: () -> Unit, onBack: () -> Unit, onLoadOlder: () -> Unit, onRead: (String) -> Unit,
    onRetry: () -> Unit, onRetrySend: (ConversationMessage) -> Unit, onDeleteUnsent: (ConversationMessage) -> Unit,
    onOpenThread: (rootEventId: String) -> Unit = {},
    /** Shows the thread this message starts, as Slack's thread page, instead of the channel. */
    threadRoot: String? = null, actions: MessageActions = MessageActions(), composerActions: ComposerActions = ComposerActions(),
    /** Asked, with the oldest message on screen, once the reader reaches the newest of a conversation opened at an older one. */
    onLoadNewer: (anchor: String?) -> Unit = {},
    /** The reader goes to the newest message, for which a conversation opened at an older one turns live. */
    onShowNewest: () -> Unit = {},
    /** Opens a message where it is, highlighted, as a tap on a reply's quote does. */
    onOpenMessage: (eventId: String) -> Unit = {},
    loadPicture: PictureLoader = { _, _, _, _ -> null },
    onOpenFile: suspend (MessageAttachment) -> String? = { null },
    loadFile: FileLoader = { null },
    /** Opens the conversation's details, as a tap on Slack's header pill does. */
    onOpenDetails: () -> Unit = {},
    /** Who else is typing, by name. */
    typing: List<String> = emptyList(),
    /** Opens someone's profile, from a sender's name or picture or a mention. */
    onPerson: (userId: String) -> Unit = {},
    /** The thread a copy of a thread reply came from, which its row names; null when the reply isn't in a thread. */
    loadThreadOrigin: suspend (replyEventId: String) -> ThreadOrigin? = { null },
    /** Told once what the reader sent is in view. */
    onSendShown: () -> Unit = {},
    /** Opens a thread from its replies bar, with the count the bar shows. */
    onOpenReplies: (rootEventId: String, replies: Int) -> Unit = { _, _ -> },
    /** Opened to reply, so the field takes the keyboard, as Slack's thread does after Reply in thread. */
    replying: Boolean = false,
    /** Opens a thread to reply in it, from a message's menu; [onOpenThread] opens one to read. */
    onReplyInThread: (rootEventId: String) -> Unit = onOpenThread,
    /** Told once a jumped-to highlighted message is decrypted and visible in the viewport. */
    onHighlightSeen: (ConversationMessage) -> Unit = {},
    /** Told whether the reader is looking at the newest messages, where one that arrives is seen. */
    onWatching: (Boolean) -> Unit = {},
    /** Told whether the reader is at the conversation, wherever in it. */
    onPresent: (Boolean) -> Unit = {},
    /** Told once the conversation is where it opens, at a jump or the New line. */
    onLanded: () -> Unit = {},
    /** The newest message, while it isn't seen: opening a conversation reads it all the same. */
    onNewestBelow: (eventId: String) -> Unit = {}) {
    val colors = SlatrixTheme.colors
    val context = LocalContext.current
    val list = rememberLazyListState()
    val videos = rememberVideoPlayback(loadFile)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var resumed by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ -> resumed = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    // A jump waits to show until it has scrolled to its message, so the newest rows never flash or count as read.
    val day by rememberDay(resumed)
    // The New line stays where it first showed, as on the Mac, though reading moves the SDK's marker past the newest. A
    // resumed conversation opens with it at the top, decided when its first rows show, unless a jump says where.
    // Where the reader left it: the row at the bottom of the screen and how far it was scrolled, as the Mac anchors a row;
    // null at the newest. Kept while the conversation is left, and restored when its rows still hold that row.
    var place by rememberSaveable { mutableStateOf<Pair<String, Int>?>(null) }
    val isThread = threadRoot != null
    val ready = !state.loading && !state.preview && !state.seekingTarget
    val newLine = remember {
        object {
            var at: String? = null
            var start: String? = null
            var decided = false
            var back: Pair<String, Int>? = null
        }
    }
    val landed = remember(state.highlight, state.jump) { state.landed }
    val around by rememberUpdatedState(state.focused)
    val seen = rememberSaveable { mutableStateOf<String?>(null) }
    val ways = rememberSaveable { mutableStateOf(emptyList<String>()) }
    val pendingWay = rememberSaveable { mutableStateOf<PendingBack?>(null) }
    // Counts messages, not the list's rows, where a run of photos is one.
    val messages by rememberUpdatedState(state.rows)
    val position = remember(list) { ReadingPosition(seen, ways, pendingWay, { messages }, { around }) }
    // Only opening hides the list until it is where it opens; a jump from there starts from what is on screen.
    var opened by remember { mutableStateOf(false) }
    // The cached rows went as loading failed, so the conversation has yet to open.
    if (newLine.decided && !opened && state.rows.isEmpty()) {
        newLine.decided = false
        newLine.at = null
        newLine.start = null
    }
    // Decided as it opens: nothing that arrives while it's open, read as it comes, adds a line. Cached rows that hold it will do.
    if (!newLine.decided && (ready || state.startsAtUnread) && state.rows.any { it is ConversationMessage && it.eventId != null && it.eventId == state.firstUnread }) {
        newLine.at = state.firstUnread
    }
    if (!newLine.decided && (newLine.at != null || ready && state.rows.any { it is ConversationMessage })) {
        newLine.decided = true
        newLine.start = newLine.at.takeIf { !isThread && state.startsAtUnread && state.highlight == null && !landed }
        newLine.back = place?.takeIf { (id) -> newLine.start == null && (state.highlight == null || landed) && state.rows.any { it.id == id } }
        position.open(newLine.at)
    }
    val line = newLine.at
    val firstReply = remember(state.rows, threadRoot) {
        state.rows.getOrNull(state.rows.indexOfFirst { (it as? ConversationMessage)?.eventId == threadRoot } + 1)?.id.takeIf { threadRoot != null }
    }
    // A row that starts a run again: after the replies bar or the New line, so it shows its sender.
    fun restarts(row: ConversationMessage) = row.id == firstReply || line != null && row.eventId == line
    // The list's rows, where a run of photos is one; whatever is about a message finds the row that holds it.
    val shown = remember(state.rows, line, firstReply) { withPhotoRuns(state.rows, ::restarts) }
    val rows by rememberUpdatedState(shown)
    val byId by remember { derivedStateOf { rows.associateBy { it.id } } }
    val date = remember(list, isThread) { FloatingDate(list, isThread) { rows } }
    fun rowOf(message: ConversationMessage?) = message?.let { shown.lastOrNull { row -> row.holds(message.id) } }
    // Where the photos of the grids laid out show, by row and photo: a row can still be there as another takes its photos over.
    // State, since a tile gets its place after its row does, and whether it is seen has to be asked again then.
    val tiles = remember { mutableStateMapOf<Pair<String, String>, Pair<LayoutCoordinates, LayoutCoordinates>>() }
    /**
     * Whether any of what [row] shows of [message], in a grid its own tile, is between the header and the composer, so it
     * has been seen: behind them it hasn't.
     */
    fun sees(message: ConversationRow, row: ConversationRow?): Boolean {
        val info = list.layoutInfo
        val item = info.visibleItemsInfo.find { it.key == row?.id } ?: return false
        var top = 0f
        var bottom = item.size.toFloat()
        if (row is PhotoRun) {
            val (whole, tile) = tiles[row.id to message.id]?.takeIf { (whole, tile) -> whole.isAttached && tile.isAttached } ?: return false
            val place = whole.localBoundingBoxOf(tile, clipBounds = false)
            // The row ends where its item does. A channel counts from there up, a thread from the top down.
            val foot = whole.size.height - place.bottom
            top = if (isThread) bottom - foot - place.height else foot
            bottom = top + place.height
        }
        return ReadState.seen(item.offset + top, item.offset + bottom, 0f, info.clear.toFloat())
    }
    /** The event IDs of all that is seen now. */
    fun onScreen(): Set<String> = list.layoutInfo.visibleItemsInfo.mapNotNull { byId[it.key] }.flatMapTo(HashSet()) { row ->
        if (row is SystemNotice) listOfNotNull(row.eventId.takeIf { sees(row, row) }) else row.messages.filter { sees(it, row) }.mapNotNull { it.eventId }
    }
    // Threads lay out top-down (`reverseLayout = false`) with root at index 0, so only jumps or restored scroll offsets
    // need an opening scroll.
    val opensAt = state.highlight?.takeUnless { landed } ?: newLine.start ?: newLine.back?.first
    fun opens(row: ConversationRow) = opensAt != null && row.holds(opensAt)
    var jumped by remember(opensAt, state.jump, newLine.decided) { mutableStateOf(opensAt == null) }
    SideEffect { if (jumped && ready && state.rows.isNotEmpty()) opened = true }
    val still = isSystemMotionReduced(context)
    val reach = with(LocalDensity.current) { UiMetrics.JumpReach.toPx() }.takeUnless { still }
    val arrivals = remember(list, isThread) { Arrivals(list, isThread) }
    LaunchedEffect(position, state.finding, state.highlight, state.jump) { position.settle(state.finding, state.highlight, state.jump) }
    LaunchedEffect(position, jumped && ready) { if (jumped && ready) position.watch { onScreen() } }
    val offline = connectionLost()
    LaunchedEffect(date, opened, offline) { if (opened) date.run(covered = offline) }
    val latest = state.rows.lastOrNull { it is ConversationMessage && it.eventId != null } as ConversationMessage?
    val connected = LocalConnection.current == ConnectionState.Connected
    var reconnects by remember { mutableIntStateOf(0) }
    val hadConnection = remember { object { var value = connected } }
    LaunchedEffect(connected) {
        if (connected && !hadConnection.value) reconnects++
        hadConnection.value = connected
    }
    // The row and its tile's pixels, saved, so the viewer stays open on the same image when the phone turns.
    var viewing by rememberSaveable { mutableStateOf<Pair<String, Pair<Int, Int>>?>(null) }
    // Under a picture, or with nothing live to show, the reader doesn't see what comes.
    val covered = viewing?.let { (id) -> state.rows.any { it.id == id && (it as? ConversationMessage)?.viewable == true } } == true
    val reading = resumed && ready && !covered && !state.failed
    val read by rememberUpdatedState(onRead)
    val below by rememberUpdatedState(onNewestBelow)
    val latestRow = remember(shown, latest?.id) { rowOf(latest) }
    LaunchedEffect(latestRow?.id, latestRow is PhotoRun, latest?.id, latest?.eventId, latest?.kind, state.ackToken, reading, jumped, reconnects) {
        val event = latest?.eventId ?: return@LaunchedEffect
        if (!reading || !jumped) return@LaunchedEffect
        snapshotFlow { sees(latest, latestRow) }.distinctUntilChanged().collect { visible -> if (visible) read(event) else below(event) }
    }
    val highlightSeen by rememberUpdatedState(onHighlightSeen)
    val highlightedRow = state.highlight?.let { targetId ->
        state.rows.firstOrNull { it is ConversationMessage && it.eventId == targetId } as? ConversationMessage
    }
    val highlightedIn = remember(shown, highlightedRow?.id) { rowOf(highlightedRow) }
    LaunchedEffect(highlightedIn?.id, highlightedIn is PhotoRun, highlightedRow?.id, highlightedRow?.eventId, highlightedRow?.kind, state.jump, reading, jumped, reconnects) {
        val row = highlightedRow ?: return@LaunchedEffect
        if (row.eventId == null || row.kind == MessageKind.Encrypted || row.sendState != MessageSendState.Sent) return@LaunchedEffect
        if (!reading || !jumped) return@LaunchedEffect
        snapshotFlow { sees(row, highlightedIn) }.distinctUntilChanged().collect { visible -> if (visible) highlightSeen(row) }
    }
    LaunchedEffect(list, jumped, ready, isThread) {
        if (!jumped || !ready) return@LaunchedEffect
        snapshotFlow { list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset }.collect { (index, offset) ->
            if (arrivals.riding) return@collect
            place = if (isThread) {
                if (index <= 1 && offset == 0) null else rows.getOrNull(index - 1)?.let { it.id to offset }
            } else {
                if (list.atBottom(false)) null else rows.asReversed().getOrNull(index - 1)?.let { it.id to offset }
            }
        }
    }
    val newest = shown.lastOrNull { it !is DayDivider }
    // Channels follow the newest message at the bottom; threads open at their root and only follow once at the bottom.
    var following by remember(isThread) { mutableStateOf(!isThread) }
    LaunchedEffect(list, isThread, ready) {
        if (isThread && !ready) {
            following = false
            return@LaunchedEffect
        }
        if (isThread) snapshotFlow { list.layoutInfo.totalItemsCount == rows.size + 2 }.first { it }
        snapshotFlow { list.isScrollInProgress to arrivals.riding }.collect { (scrolling, riding) ->
            if (!riding) following = !scrolling && list.atBottom(isThread)
        }
    }
    val showsNewest by rememberUpdatedState(reading && jumped && !state.focused)
    val watch by rememberUpdatedState(onWatching)
    val attend by rememberUpdatedState(onPresent)
    LaunchedEffect(lifecycle) {
        // Leaving the app stops its frames, so this ends with the lifecycle rather than with a recomposition.
        launch {
            // Behind a dialog of the system the conversation still shows.
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                try { snapshotFlow { opened }.collect { attend(it) } } finally { attend(false) }
            }
        }
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            // Told again once it opens: until then there is no conversation to tell.
            try { snapshotFlow { opened to (showsNewest && following) }.collect { (_, newest) -> watch(newest) } } finally { watch(false) }
        }
    }
    LaunchedEffect(if (isThread) newest else newest?.id) {
        // Not while it opens somewhere else, which scrolls there instead; skip when already at the newest edge so
        // scrollToItem never resets LazyColumn's item animator and cancels live arrival animations.
        if (arrivals.riding) return@LaunchedEffect arrivals.run({ rows.size + 2 }, reach)
        if (!following || !jumped || !ready || state.focused) return@LaunchedEffect
        if (isThread) {
            snapshotFlow { list.layoutInfo.totalItemsCount == rows.size + 2 }.first { it }
            androidx.compose.runtime.withFrameNanos {}
            if (list.canScrollForward) list.scrollToItem(rows.size + 1)
        } else if (list.firstVisibleItemIndex != 0 || list.firstVisibleItemScrollOffset != 0) {
            list.scrollToItem(0)
        }
    }
    // As on the Mac, what you send brings the conversation to its end and keeps it there, however soon the server
    // confirms it; sent from older messages, once the newest are back.
    LaunchedEffect(state.sendToShow, state.focused, isThread) {
        if (!state.sendToShow || state.focused) return@LaunchedEffect
        if (!arrivals.riding) list.scrollToItem(if (isThread) rows.size + 1 else 0)
        following = true
        onSendShown()
    }
    // Opened at an older message, the button stays over the newest loaded one, so the list keeps room for it from its
    // first rows. Scrolled away, the newest is off screen and the room would only move what the reader is looking at.
    val jumpRoom = if (state.focused) UiMetrics.Touch + UiMetrics.GapLarge else UiMetrics.GapSmall
    val jumpRoomPixels = with(LocalDensity.current) { jumpRoom.roundToPx() }
    val previous = remember { object { var rows = emptyList<ConversationRow>(); var jump = 0; var focused = false; var swapped = false; var room = jumpRoomPixels } }
    // A jump lights its message up, bringing it a third of the way into the screen unless all of it shows already.
    var lit by remember(opensAt, state.jump) { mutableStateOf<String?>(null) }
    val highlightAlpha = remember(opensAt, state.jump) { Animatable(0f) }
    val land by rememberUpdatedState(onLanded)
    LaunchedEffect(opensAt, state.jump, newLine.decided, isThread) {
        val target = opensAt ?: return@LaunchedEffect
        val index = snapshotFlow {
            val info = list.layoutInfo
            val visible = info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
            if (info.totalItemsCount == rows.size + 2 && visible > 0) {
                rows.indexOfLast { it.holds(target) }
            } else -1
        }.first { it >= 0 }
        try {
            val listIndex = if (isThread) index + 1 else rows.size - index
            if (target != state.highlight) {
                newLine.back?.takeIf { it.first == target }?.let { (_, offset) ->
                    following = false
                    list.scrollToItem(listIndex, offset)
                    return@LaunchedEffect
                }
                if (!isThread && target == newLine.start) {
                    // Top-align only when content from target down exceeds the viewport; otherwise Arrangement.Bottom
                    // already shows everything cleanly above the composer without pulling short lists into blank space.
                    val info = list.layoutInfo
                    val visible = info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
                    val current = info.visibleItemsInfo.firstOrNull { it.index == listIndex }
                    if (current == null || current.offset + current.size > visible) {
                        following = false
                        list.scrollToItem(listIndex)
                        val after = list.layoutInfo
                        val afterVisible = after.viewportSize.height - after.beforeContentPadding - after.afterContentPadding
                        val placed = after.visibleItemsInfo.firstOrNull { it.index == listIndex }
                        if (placed != null && afterVisible > 0) {
                            val delta = placed.offset + placed.size - afterVisible
                            if (delta != 0) list.scrollBy(delta.toFloat())
                        }
                    }
                    jumped = true
                    // The conversation counts it as opened only once it has rows of its own.
                    snapshotFlow { opened }.first { it }
                    land()
                    return@LaunchedEffect
                }
            }
            lit = target
            highlightAlpha.snapTo(1f)
            if (!opened || previous.swapped || !list.shows(listIndex)) {
                previous.swapped = false
                following = false
                try {
                    list.jumpTo(listIndex, isThread, reach.takeIf { opened })
                } catch (cancelled: CancellationException) {
                    // The reader scrolled on the way in; the message still lights up.
                    coroutineContext.ensureActive()
                }
            }
            jumped = true
            position.landed(target)
            land()
            delay(UiMetrics.HighlightMillis)
            if (coroutineContext.isMotionReduced(context)) highlightAlpha.snapTo(0f)
            else highlightAlpha.animateTo(0f, Motion.gentle(Motion.UnitThreshold))
        } finally {
            jumped = true
            lit = null
        }
    }
    val tracker = remember { ArrivalTracker() }
    val liveFadeIds = remember(rows, ready, jumped, state.focused, state.loadingHistory, state.hasMore) {
        when {
            !ready || !jumped || state.focused -> emptySet()
            !tracker.initialized || tracker.wasFocused -> emptySet()
            rows === tracker.prevRows -> tracker.liveIds
            tracker.prevRows.isEmpty() -> {
                if (state.loadingHistory || tracker.wasHasMore) emptySet()
                else rows.mapTo(HashSet()) { it.id }
            }
            else -> {
                val prevIds = tracker.prevIds
                // A run an older photo joined has another ID, but nothing new in it.
                val tailAnchor = rows.indexOfLast { row -> row.id in prevIds || row.messages.any { it.id in prevIds } }
                if (tailAnchor < 0) emptySet()
                else buildSet {
                    for (i in (tailAnchor + 1) until rows.size) {
                        val id = rows[i].id
                        if (id !in prevIds) add(id)
                    }
                }
            }
        }
    }
    SideEffect {
        if (!ready) {
            tracker.initialized = false
            tracker.wasFocused = false
            tracker.wasHasMore = true
            tracker.prevRows = emptyList()
            tracker.prevIds = emptySet()
            tracker.liveIds = emptySet()
        } else if (jumped) {
            tracker.initialized = true
            tracker.wasFocused = state.focused
            tracker.wasHasMore = state.hasMore
            tracker.prevRows = rows
            tracker.prevIds = state.rows.mapTo(HashSet()) { it.id }
            // At the newest end, or sent from here, they ride in; anywhere else they wait to be scrolled to.
            if (liveFadeIds.isNotEmpty() && liveFadeIds !== tracker.liveIds && newest?.id in liveFadeIds && (following || state.sendToShow) && !still)
                arrivals.arrive(liveFadeIds)
            tracker.liveIds = liveFadeIds
        }
    }
    SideEffect {
        val before by lazy(LazyThreadSafetyMode.NONE) { previous.rows.filter { it.messages.isNotEmpty() }.associateBy { it.id } }
        // Rows to hold on to: an older photo that joins a run takes its row over.
        val kept by lazy(LazyThreadSafetyMode.NONE) { shown.filter { it == before[it.id] }.mapTo(mutableSetOf<Any>()) { it.id } }
        // Cached rows, live ones and those around a message have IDs of their own, so there its event finds a row again.
        fun now(key: Any) = if (kept.isNotEmpty()) shown.indexOfLast { it.id == key && key in kept }
            else before[key]?.messages?.firstNotNullOfOrNull { it.eventId }?.let { event -> shown.indexOfLast { it.holds(event) } } ?: -1
        fun held() = list.layoutInfo.inViewport().lastOrNull { now(it.key) >= 0 }
        if (opened && !isThread && (previous.focused != state.focused || previous.jump != state.jump && previous.rows !== shown &&
                state.rows.mapTo(HashSet()) { it.id }.let { ids -> previous.rows.none { it.id in ids } }) &&
            !(previous.jump == state.jump && jumped && !following && held() != null)) {
            // Other rows altogether: they show by their message, or at the newest, from their first frame.
            val index = shown.indexOfLast(::opens)
            previous.swapped = index >= 0
            if (index >= 0) list.requestScrollToItem(shown.size - index, ((reach ?: 0f) - list.layoutInfo.viewportSize.height / 3f).roundToInt())
            else if (following) list.requestScrollToItem(0)
            previous.rows = shown
        }
        previous.focused = state.focused
        previous.jump = state.jump
        if (previous.rows !== shown) {
            val changed = shown.any { row -> before[row.id]?.let { it != row } == true }
            if (isThread) {
                // Keep a scrolled-down thread reading row still when older replies prepend above it; stay put at root top
                // and let bottom-following keep up when the newest reply grows in place.
                val prepended = shown.size > previous.rows.size
                if ((prepended || changed) && jumped && !list.isScrollInProgress &&
                    list.firstVisibleItemIndex > 1 && !following && !list.atBottom(true)
                ) {
                    // Not the root still under the header: what loads comes in right below it.
                    val anchor = list.layoutInfo.inViewport().firstOrNull { it.index >= list.firstVisibleItemIndex && it.key in kept }
                    val index = anchor?.let { item -> shown.indexOfFirst { it.id == item.key } } ?: -1
                    if (index >= 0) list.requestScrollToItem(index + 1, -checkNotNull(anchor).offset)
                }
            } else if ((changed || shown.lastOrNull()?.id != previous.rows.lastOrNull()?.id) &&
                jumped && !arrivals.riding && !list.atBottom(false)) {
                // Reverse layout anchors the bottom row, and finds it again only within 100 rows of where it was. While
                // reading history, keep an unchanged in-viewport reading row instead, however many came.
                held()?.let {
                    val index = shown.size - now(it.key)
                    // It ends a scroll under way, worth it only where other rows would put the reader somewhere else.
                    if (!list.isScrollInProgress || kept.isEmpty() && index != it.index)
                        list.requestScrollToItem(index, jumpRoomPixels - previous.room - it.offset)
                }
            }
            previous.rows = shown
        }
        previous.room = jumpRoomPixels
    }
    val loadNewer by rememberUpdatedState(onLoadNewer)
    // Asks each time the newest message comes into view, and again after a page while it stays there.
    LaunchedEffect(list, state.focused && jumped, state.rows.lastOrNull()?.id) {
        if (!state.focused || !jumped || isThread) return@LaunchedEffect
        snapshotFlow { list.layoutInfo.inViewport().any { it.index <= 1 } }.distinctUntilChanged().collect { visible ->
            if (!visible) return@collect
            // The oldest visible event on screen; the list is reversed, so it has the highest index.
            val top = list.layoutInfo.inViewport().maxOfOrNull { it.index } ?: return@collect
            loadNewer((top downTo 1).firstNotNullOfOrNull { row ->
                when (val item = rows.asReversed().getOrNull(row - 1)) {
                    is ConversationMessage -> item.eventId
                    // A long run may start further back than the live timeline reaches.
                    is PhotoRun -> item.photos.asReversed().firstNotNullOfOrNull { it.eventId }
                    is SystemNotice -> item.eventId
                    else -> null
                }
            })
        }
    }
    val loadOlder by rememberUpdatedState(onLoadOlder)
    // Asks again after every page while the top stays near, so pages of hidden events don't stall it.
    val canPage = !state.loading && !state.preview && !state.seekingTarget && state.hasMore && !state.loadingHistory && state.error == null
    // Keyed on row count too, so a fast cached page whose loadingHistory flips between frames still rearms paging.
    LaunchedEffect(list, canPage, state.rows.firstOrNull()?.id, state.rows.size, isThread) {
        // Waits for the cached messages, so a conversation that has plenty doesn't page on open, and after a
        // failure waits for Retry.
        if (!canPage) return@LaunchedEffect
        snapshotFlow {
            val info = list.layoutInfo
            val visible = info.inViewport()
            // Wait until LazyColumn has laid out the current row list; about three screens ahead of the older end.
            info.totalItemsCount == rows.size + 2 && visible.isNotEmpty() && if (isThread) {
                visible.first().index <= 3 * visible.size
            } else {
                info.totalItemsCount - 1 - visible.last().index <= 3 * visible.size
            }
        }.first { it }
        loadOlder()
    }
    val back = rememberPredictiveBack(onBack = onBack)
    var menu by remember { mutableStateOf<Pressed?>(null) }
    // Where the message sheet's top rests, in the window, while it's up; the pressed message lifts above it and lowers smoothly on close.
    var sheetTop by remember { mutableStateOf<Float?>(null) }
    var lifted by remember { mutableStateOf<Pressed?>(null) }
    var liftedTop by remember { mutableStateOf<Float?>(null) }
    val focus = remember { Animatable(0f) }
    if (menu != null && sheetTop != null) {
        lifted = menu
        liftedTop = sheetTop
    }
    LaunchedEffect(sheetTop != null) {
        if (sheetTop != null) {
            if (coroutineContext.isMotionReduced(context)) focus.snapTo(1f)
            else focus.animateTo(1f, Motion.spatial(Motion.UnitThreshold))
        } else {
            if (coroutineContext.isMotionReduced(context)) focus.snapTo(0f)
            else focus.animateTo(0f, Motion.gentle(Motion.UnitThreshold))
            lifted = null
            liftedTop = null
        }
    }
    fun livePressed(pressed: Pressed): Pressed =
        (state.rows.find { it.id == pressed.message.id } as? ConversationMessage)?.let { pressed.copy(message = it) } ?: pressed
    // Inside a thread, Reply has nowhere further to go.
    menu?.let { pressed ->
        MessageActionsHost(livePressed(pressed).message, actions, onReplyInThread.takeIf { threadRoot == null }, onRetrySend, onDeleteUnsent,
            { sheetTop = it }) { menu = null }
    }
    var reacted by remember { mutableStateOf<ConversationMessage?>(null) }
    // The message whose actions are up over the viewer.
    var more by remember { mutableStateOf<String?>(null) }
    val viewed = remember { object { var items = emptyList<ViewerMediaItem>() } }
    viewing?.let { (opened, tile) ->
        val viewerItems = remember(state.rows) {
            state.rows.filterIsInstance<ConversationMessage>().mapNotNull { row ->
                val att = row.attachment?.takeIf { row.viewable } ?: return@mapNotNull null
                val safeCaption = row.caption?.let { fallback ->
                    row.runs.joinToString("") { it.text }.takeIf { it.isNotBlank() } ?: fallback
                }
                ViewerMediaItem(row.id, att, row.senderName, row.timestamp, safeCaption, row.actionable)
            }
        }
        // A photo deleted here gives way to the next; after the last the viewer closes.
        val index = viewerItems.indexOfFirst { it.id == opened }.takeIf { it >= 0 }
            ?: viewed.items.dropWhile { it.id != opened }.firstNotNullOfOrNull { next -> viewerItems.indexOfFirst { it.id == next.id }.takeIf { it >= 0 } } ?: -1
        SideEffect {
            if (index >= 0) {
                viewed.items = viewerItems
                if (viewerItems[index].id != opened) viewing = viewerItems[index].id to tile
            } else if (state.rows.any { it.id == opened }) viewing = null
        }
        if (index >= 0) {
            MediaViewer(
                items = viewerItems,
                initialIndex = index,
                tile = tile,
                load = loadPicture,
                loadFile = loadFile,
                onMore = { more = it },
                notice = state.notice,
                onPageChanged = { newId -> viewing = newId to tile },
            ) { viewing = null }
        }
    }
    more?.let { id -> state.rows.find { it.id == id } as? ConversationMessage }?.let { message ->
        // What goes on in the conversation or beyond it leaves the viewer.
        fun <T> leaving(action: ((T) -> Unit)?) = action?.let { { value: T -> viewing = null; it(value) } }
        MessageActionsHost(message, actions.copy(onQuote = leaving(actions.onQuote), onForward = leaving(actions.onForward),
            onMarkUnread = actions.onMarkUnread?.let { { viewing = null; it() } }), leaving(onReplyInThread).takeIf { threadRoot == null },
            onRetrySend, onDeleteUnsent, {}) { more = null }
    }
    val openMessage by rememberUpdatedState(onOpenMessage)
    val lastJump by rememberUpdatedState(state.jump)
    val openQuote = remember(position) { { quoted: String, from: String? -> position.follow(quoted, from, lastJump); openMessage(quoted) } }
    val files = rememberCoroutineScope()
    // A file opens from the screen, not its row, so scrolling the row away doesn't cancel the download.
    var opening by remember { mutableStateOf(emptySet<String>()) }
    var fileError by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(fileError) { if (fileError != null) { delay(UiMetrics.NoticeMillis); fileError = null } }
    val openFile = { message: ConversationMessage ->
        val attachment = message.attachment
        if (attachment != null && message.id !in opening) files.launch {
            opening += message.id
            try { onOpenFile(attachment)?.let { fileError = it } } finally { opening -= message.id }
        }
    }
    reacted?.let { ReactionsSheet(it.reactions, state.names, state.ownUserId) { reacted = null } }
    val glass = rememberGlass()
    // With one other person, the header already says who wrote what isn't yours.
    val named = !room.direct || room.memberCount > 2
    @Composable
    fun messageRow(row: ConversationMessage, last: Boolean, gap: Dp, lifted: Boolean = false, lateQuote: Boolean = false,
        photos: List<ConversationMessage> = emptyList(), lit: ConversationMessage? = null, highlight: () -> Float = { 0f }) {
        val all = photos.ifEmpty { listOf(row) }
        val rowNames = if (row.kind != MessageKind.Deleted && (row.reactions.isNotEmpty() || row.runs.any { it.mention != null })) state.names else emptyMap()
        LiveMessageRow(row, last, gap, named,
            state.ownUserId, rowNames, actions.onReact, { reacted = it }, onOpenThread.takeIf { threadRoot == null },
            onOpenReplies.takeIf { threadRoot == null }, openQuote, loadPicture, videos, row.id in opening, openFile, { photo, tile -> viewing = photo.id to tile }, onPerson,
            loadThreadOrigin, actions.onQuote, lifted, lateQuote,
            pinned = all.any { it.eventId in actions.pinned }, saved = all.any { it.eventId in actions.saved }, photos = photos, lit = lit,
            onTile = { photo, whole, tile -> if (!lifted) { if (tile == null) tiles -= row.id to photo.id else tiles[row.id to photo.id] = whole to tile } },
            highlight = highlight) { message, y, late -> menu = Pressed(message, last, gap, y, late) }
    }
    var origin by remember { mutableFloatStateOf(0f) }
    Box(Modifier.fillMaxSize().onGloballyPositioned { origin = it.positionInWindow().y }) {
    // The header and the composer float over the messages, which pass under both; the scaffold measures them first, so
    // the messages never move.
    Scaffold(Modifier.graphicsLayer {
        // A back swipe carries the conversation off under the finger, over the page it goes back to.
        translationX = back.value * size.width
    }.recede { focus.value }, topBar = { ChatHeader(room, threadRoot != null, typing, glass, onBack, onOpenDetails) },
        bottomBar = {
            // One glass panel, like the header's, holding the reply, the field and its toolbar.
            Column(Modifier.imePadding().glassBar(glass, atFoot = true).navigationBarsPadding()) {
                val placeholder = when {
                    threadRoot != null -> "Add a reply"
                    room.direct || room.isPrivate -> "Message ${room.name}"
                    else -> "Message #${room.name}"
                }
                val senders = remember(state.rows) { state.rows.asReversed().mapNotNull { (it as? ConversationMessage)?.senderId } }
                if (room.canPost) MessageComposer(placeholder, composer, onDraft, onSend, composerActions, senders, replying,
                    aboveField = if (threadRoot != null && composer.target !is ComposerTarget.Edit) {
                        { AlsoSendTo(room, composer.alsoToChannel, composerActions.onAlsoToChannel) }
                    } else null) else CannotPost()
            }
        },
        containerColor = colors.canvas, contentWindowInsets = WindowInsets(0)) { bars ->
    // Defer reading Scaffold's bar padding into layout so composer banner animations never recompose the timeline.
    val headerOnly = remember(bars) { bars.deferred(useBottom = false) }
    val footerOnly = remember(bars) { bars.deferred(useTop = false) }
    // The glass blurs the wallpaper with the messages, so it takes the wallpaper's tint; typing never redraws either.
    Box(Modifier.fillMaxSize().glassSource(glass).wallpaper()) {
        Box(Modifier.fillMaxSize()) {
            val rows = shown
            val displayed = remember(rows, isThread) { if (isThread) rows else rows.asReversed() }
            // Slack's way back to the newest message, once the reader scrolls up or opened an older one.
            // Away as soon as new messages would no longer follow, even within a newest message taller than the screen.
            val away by remember(isThread) { derivedStateOf { !list.atBottom(isThread) && !arrivals.riding } }
            val jumpShows = (jumped || opened) && (state.focused || away)
            val listPadding = remember(bars, jumpRoom) { bars.deferred(topExtra = UiMetrics.GapSmall, bottomExtra = jumpRoom) }
            // Attach imeNestedScroll only while the IME is open so scrolling down drags the keyboard down 1:1 without
            // initiating phantom inset control requests when the keyboard is already closed.
            val imeVisible = WindowInsets.isImeVisible
            LazyColumn(Modifier.fillMaxSize().then(if (imeVisible) Modifier.imeNestedScroll() else Modifier)
                .then(if (isThread) Modifier.staysAboveComposer(list, bars) { opened && !arrivals.riding } else Modifier)
                .graphicsLayer {
                    alpha = if (jumped || opened || rows.none(::opens)) 1f else 0f
                    translationY = arrivals.shift()
                },
                state = list, reverseLayout = !isThread,
                verticalArrangement = if (isThread) Arrangement.Top else Arrangement.Bottom,
                contentPadding = listPadding) {
                if (isThread) {
                    // Thread root opens top-down directly below the header; waits here only when root isn't loaded yet
                    // or an ultra-long thread still has older replies beyond initial pagination.
                    item(key = "top") {
                        when {
                            state.rows.isEmpty() && (state.hasMore || state.loading) -> HistoryProgress(true)
                            !state.preview && state.hasMore && state.rows.size > 1 -> HistoryProgress(state.loadingHistory)
                        }
                    }
                } else {
                    // Zero-height bottom anchor keeps index 0 pinned at the newest end when cold-opened replies arrive above it.
                    item(key = "bottom") { Box(Modifier) }
                }
                // The pressed message hides while its copy lifts over the sheet and glides back down on close.
                val forward = lifted?.let { rowOf(it.message)?.id }
                itemsIndexed(displayed, key = { _, row -> row.id }, contentType = { _, row -> row.shape }) { index, row ->
                    // Day dividers snap directly into place so backward history loads never slide date pills across bubbles.
                    // Threads disable placement animations so root and historical replies never slide or fly across the screen.
                    // What arrives at the end rides in with the list, so it only fades here.
                    val itemModifier = if (row is DayDivider || (isThread && row.id == "thread-root")) {
                        Modifier
                    } else {
                        Modifier.animateItem(
                            fadeInSpec = null,
                            placementSpec = if (isThread || still) null else Motion.list(),
                            fadeOutSpec = null,
                        )
                    }
                    val comes = remember { arrivals.brings(row.id) }
                    val fade = remember { Animatable(if (comes) 0f else 1f) }
                    if (comes) LaunchedEffect(Unit) { fade.animateTo(1f, Motion.appear()) }
                    Box(itemModifier.graphicsLayer { alpha = if (row.id == forward) 0f else if (row is DayDivider) date.leaves(row.id) else fade.value }) {
                    CompositionLocalProvider(LocalDay provides day) { when (row) {
                        is DayDivider -> DayDividerRow(row.timestamp)
                        is SystemNotice -> SystemNoticeRow(row, state.names, onPerson)
                        is ConversationMessage, is PhotoRun -> Column {
                            val message = if (row is PhotoRun) row.whole else row as ConversationMessage
                            val first = line != null && message.eventId == line
                            if (first) NewLine()
                            // The newer row, below; a run of one sender's bubbles shows their picture by its last.
                            val rowIndex = if (isThread) index else rows.lastIndex - index
                            val prev = rows.getOrNull(rowIndex - 1)?.messages?.lastOrNull()
                            val next = rows.getOrNull(rowIndex + 1)?.messages?.firstOrNull()
                            val last = next == null || !next.grouped || restarts(next)
                            val root = threadRoot != null && message.eventId == threadRoot
                            val shownRow = if (root || restarts(message)) message.copy(grouped = false) else message
                            val target = lit?.let { id -> row.messages.find { it.eventId == id } }
                            val gap = when {
                                shownRow.grouped -> if (prev?.attachment != null) UiMetrics.BubbleAfterAttachmentGap else UiMetrics.BubbleGroupedGap
                                message.laid?.sheet == true && prev?.laid?.sheet == true && !restarts(message) -> UiMetrics.GapSmall
                                else -> UiMetrics.BubbleSenderGap
                            }
                            messageRow(shownRow, root || last, gap,
                                photos = (row as? PhotoRun)?.photos.orEmpty(), lit = target, highlight = if (target != null) highlightAlpha::value else ({ 0f }))
                            if (root) state.replies?.let { RepliesBar(it) }
                        }
                    } }
                } }
                if (isThread) {
                    item(key = "bottom") {
                        if (state.rows.size == 1 && (state.loadingHistory || state.preview) && state.error == null) {
                            HistoryProgress(true)
                        } else {
                            Box(Modifier)
                        }
                    }
                } else {
                    // The top of the conversation, which also lets an empty one ask for history.
                    item(key = "top") {
                        when {
                            !state.hasMore && !state.loading -> ConversationIntro(room)
                            // With nothing cached, the first page loads with no message to sit above.
                            else -> HistoryProgress(state.loadingHistory || state.rows.isEmpty() && state.loading)
                        }
                    }
                }
            }
            val jumps = rememberCoroutineScope()
            JumpButtons(jumpShows, position.back.isNotEmpty(), { if (ready) position.below else 0 }, onNewest = {
                following = true
                onShowNewest()
                if (!state.focused) jumps.launch { list.toNewest(isThread, reach) }
            }, onBack = { position.use(state.jump)?.let(onOpenMessage) },
                Modifier.align(Alignment.BottomEnd).padding(footerOnly).padding(UiMetrics.GapLarge))
            date.gap = with(LocalDensity.current) { UiMetrics.GapSmall.roundToPx() }
            CompositionLocalProvider(LocalDay provides day) { FloatingDateRow(date, Modifier.padding(headerOnly)) }
            FindingLine(state.finding != null, Modifier.padding(headerOnly))
            Box(Modifier.padding(headerOnly)) { OfflineBanner() }
            val notices = Modifier.align(Alignment.BottomCenter).padding(footerOnly).padding(UiMetrics.GapLarge)
            state.notice?.let { Snackbar(notices) { Text(it) } }
            (composer.error ?: state.sendError ?: state.error)?.let { message ->
                Snackbar(notices, action = { TextButton(onClick = onRetry) { Text("Retry") } }) { Text(message) }
            } ?: fileError?.let { Snackbar(notices) { Text(it) } }
        }
    }
    }
    // As in Slack, the pressed message stands sharp just above the sheet and glides smoothly back down on dismiss.
    val pressed = lifted?.let(::livePressed)
    val top = liftedTop
    if (pressed != null && top != null) {
        var height by remember(pressed.message.id) { mutableIntStateOf(0) }
        val gap = with(LocalDensity.current) { UiMetrics.GapMedium.toPx() }
        Box(Modifier.fillMaxWidth().onSizeChanged { height = it.height }.graphicsLayer {
            val from = pressed.y - origin
            translationY = from + (top - gap - height - origin - from) * focus.value
        }.clearAndSetSemantics {}) {
            // A photo comes forward with its grid, outlined there.
            val grid = rowOf(pressed.message) as? PhotoRun
            messageRow(grid?.whole ?: pressed.message, pressed.last, pressed.gap, lifted = true, lateQuote = pressed.lateQuote,
                photos = grid?.photos.orEmpty(), lit = pressed.message, highlight = { if (grid == null) 0f else focus.value })
        }
    }
    }
}

/** Whether the timeline sits at its newest end (the zero-height bottom anchor in channels, or end of scroll in threads). */
private fun LazyListState.atBottom(isThread: Boolean) =
    if (isThread) !canScrollForward
    else firstVisibleItemScrollOffset == 0 && (firstVisibleItemIndex == 0 || firstVisibleItemIndex == 1)

/** Visible items actually intersecting the viewport, excluding extra items kept off-screen by `animateItem`. */
private fun LazyListLayoutInfo.inViewport() =
    visibleItemsInfo.filter { it.offset < viewportEndOffset && (it.size == 0 || it.offset + it.size > viewportStartOffset) }

/** Tracks live arrivals so only new messages fade in while initial loads and backward history pages appear solid. */
private class ArrivalTracker {
    var initialized = false
    var wasFocused = false
    var wasHasMore = true
    var prevRows: List<ConversationRow> = emptyList()
    var prevIds: Set<String> = emptySet()
    var liveIds: Set<String> = emptySet()
}

/** A long-pressed message, as its row showed it, and where its top was in the window. */
private data class Pressed(val message: ConversationMessage, val last: Boolean, val gap: Dp, val y: Float, val lateQuote: Boolean)

/** The glass header over a conversation: back, who or what it is, and who's typing or how many are in it. */
@Composable
private fun ChatHeader(room: RoomSummary, thread: Boolean, typing: List<String>, glass: HazeState, onBack: () -> Unit,
    onOpenDetails: () -> Unit) {
    val colors = SlatrixTheme.colors
    Row(Modifier.fillMaxWidth().glassBar(glass).statusBarsPadding().heightIn(min = UiMetrics.HeaderRow)
        .padding(horizontal = UiMetrics.GapTiny), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
        val status = connectionStatus()
        val subtitle = when {
            typing.isNotEmpty() -> typingLabel(typing)
            thread -> if (room.direct) room.name else "#${room.name}"
            // Slack's member line, except for a direct message with one person; blank until the count is known.
            !room.direct || room.memberCount > 2 -> if (room.memberCount == 0) "" else membersLabel(room.memberCount.toLong())
            else -> null
        }
        val lines = @Composable {
            Column(Modifier.padding(start = UiMetrics.GapMedium)) {
                Text(if (thread) "Thread" else room.name, style = MaterialTheme.typography.titleMedium, color = colors.textPrimary,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                // The connection comes first: while it is down, who is typing and how many are here is old news.
                if (status != null) ConnectionStatus(status, MaterialTheme.typography.bodyMedium)
                else subtitle?.let {
                    if (typing.isNotEmpty()) {
                        ShimmerText(
                            text = it,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                            style = MaterialTheme.typography.bodyMedium,
                            color = colors.accent,
                            showDot = true,
                        )
                    } else {
                        Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = MaterialTheme.typography.bodyMedium,
                            color = colors.textSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
        if (thread) Box(Modifier.weight(1f)) { lines() }
        else Row(Modifier.weight(1f).heightIn(min = UiMetrics.Touch).clip(MaterialTheme.shapes.medium)
            .clickable(role = Role.Button, onClickLabel = "Conversation details", onClick = onOpenDetails),
            verticalAlignment = Alignment.CenterVertically) {
            Lead {
                if (room.direct) LiveAvatar(room.initials, room.colorIndex, leadSize(), room.avatarUrl, room.presence)
                else ChannelGlyph(room.isPrivate, colors.textPrimary)
            }
            lines()
        }
    }
}

/** Slack's checkbox over a thread's composer that sends the reply to its channel too. */
@Composable
private fun AlsoSendTo(room: RoomSummary, checked: Boolean, onChange: (Boolean) -> Unit) {
    val colors = SlatrixTheme.colors
    val style = MaterialTheme.typography.bodyLarge
    Row(Modifier.fillMaxWidth().heightIn(min = UiMetrics.Touch).toggleable(checked, role = Role.Checkbox, onValueChange = onChange)
        .padding(horizontal = UiMetrics.GapMedium), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall)) {
        Checkbox(checked, null, colors = CheckboxDefaults.colors(checkedColor = colors.accent, uncheckedColor = colors.textSecondary,
            checkmarkColor = colors.canvas))
        if (room.direct) Text("Also send as direct message", style = style, color = colors.textPrimary)
        else {
            Text("Also send to", style = style, color = colors.textPrimary)
            // The channel as its header names it: a private one by its lock.
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(if (room.isPrivate) SlackIcons.Lock else SlackIcons.Hash, if (room.isPrivate) "Private channel" else null,
                    Modifier.size(UiMetrics.SmallIcon), tint = colors.textPrimary)
                Text(room.name, style = style, fontWeight = FontWeight.Bold, color = colors.textPrimary, maxLines = 1,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

/** Slack's red rule above the first unread message, with New at its end. */
@Composable
private fun NewLine() {
    val colors = SlatrixTheme.colors
    Row(Modifier.fillMaxWidth().padding(start = UiMetrics.GapLarge, end = UiMetrics.GapLarge, top = UiMetrics.GapSmall),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall)) {
        HorizontalDivider(Modifier.weight(1f), color = colors.destructive)
        Text("New", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold, color = colors.destructive)
    }
}

/** The Mac's line in place of the composer, in a panel like the composer's. */
@Composable
private fun CannotPost() {
    val colors = SlatrixTheme.colors
    Text("You don’t have permission to post in this channel.", Modifier.fillMaxWidth().padding(UiMetrics.GapSmall)
        .clip(MaterialTheme.shapes.extraLarge).background(colors.raised)
        .heightIn(min = UiMetrics.Touch).wrapContentHeight().padding(horizontal = UiMetrics.GapLarge),
        style = MaterialTheme.typography.bodyMedium, color = colors.textSecondary, textAlign = TextAlign.Center)
}

internal fun membersLabel(count: Long) = if (count == 1L) "1 member" else "$count members"

/** Slack's bar between a thread's root and its replies. */
@Composable
private fun RepliesBar(count: Int) {
    val colors = SlatrixTheme.colors
    Row(Modifier.fillMaxWidth().heightIn(min = UiMetrics.Touch).padding(horizontal = UiMetrics.GapLarge),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapMedium)) {
        HorizontalDivider(Modifier.weight(1f), color = colors.borderStrong)
        Text(if (count == 1) "1 reply" else "$count replies", style = MaterialTheme.typography.labelMedium,
            color = colors.textSecondary)
        HorizontalDivider(Modifier.weight(1f), color = colors.borderStrong)
    }
}

/** Tops a conversation loaded back to its start, as in Slack. */
@Composable
private fun ConversationIntro(room: RoomSummary) {
    val colors = SlatrixTheme.colors
    Column(Modifier.fillMaxWidth().padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapSection),
        verticalArrangement = Arrangement.spacedBy(UiMetrics.GapMedium)) {
        Box(Modifier.size(UiMetrics.ProfileAvatar).background(colors.raised, MaterialTheme.shapes.extraLarge),
            contentAlignment = Alignment.Center) {
            // A private channel shows its lock, as the header and the Mac do, and its name without a hash.
            when {
                room.direct -> Icon(Icons.Outlined.Person, null, Modifier.size(UiMetrics.HeaderAvatar))
                room.isPrivate -> Icon(SlackIcons.Lock, "Private channel", Modifier.size(UiMetrics.HeaderAvatar))
                else -> Icon(SlackIcons.Hash, null, Modifier.size(UiMetrics.HeaderAvatar))
            }
        }
        Text(if (room.direct || room.isPrivate) room.name else "# ${room.name}", style = MaterialTheme.typography.headlineSmall,
            fontWeight = FontWeight.Bold, color = colors.textPrimary)
        Text(when {
            room.direct -> "This conversation is just between ${room.name} and you."
            room.isPrivate -> "This is the very beginning of the ${room.name} channel."
            else -> "This is the very beginning of the #${room.name} channel."
        },
            style = MaterialTheme.typography.bodyLarge, color = colors.textSecondary)
    }
}

@Composable
internal fun DayDividerRow(timestamp: Long, /** Over messages rather than wallpaper, so nothing shows through. */ floating: Boolean = false) {
    val colors = SlatrixTheme.colors
    val label = remember(timestamp, LocalDay.current) { dayLabel(timestamp) }
    Box(Modifier.fillMaxWidth().padding(vertical = UiMetrics.GapSmall), contentAlignment = Alignment.Center) {
        Text(label, Modifier.clip(CircleShape).background(if (floating) colors.dateChip.compositeOver(colors.wallpaper) else colors.dateChip)
            .border(UiMetrics.Divider, colors.glassEdge, CircleShape)
            .padding(horizontal = UiMetrics.GapMedium, vertical = UiMetrics.GapTiny),
            style = MaterialTheme.typography.labelMedium, color = colors.onDateChip)
    }
}

@Composable
private fun SystemNoticeRow(notice: SystemNotice, names: Map<String, String>, onPerson: (String) -> Unit) {
    val colors = SlatrixTheme.colors
    val segments = remember(notice.event, names) { notice.event.segments(members = names) } ?: return
    val text = remember(segments, colors.onDateChip, onPerson) {
        buildAnnotatedString {
            for (segment in segments) {
                when (segment) {
                    is RoomSystemEvent.Segment.Person -> {
                        val linkStyle = TextLinkStyles(SpanStyle(color = colors.onDateChip, fontWeight = FontWeight.SemiBold))
                        withLink(LinkAnnotation.Clickable(segment.id, linkStyle) { onPerson(segment.id) }) {
                            append(segment.name)
                        }
                    }
                    is RoomSystemEvent.Segment.Text -> append(segment.value)
                }
            }
        }
    }
    Box(Modifier.fillMaxWidth().padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapTiny),
        contentAlignment = Alignment.Center) {
        Text(text, Modifier.clip(MaterialTheme.shapes.large).background(colors.dateChip)
            .border(UiMetrics.Hairline, colors.glassEdge, MaterialTheme.shapes.large)
            .padding(horizontal = UiMetrics.GapMedium, vertical = UiMetrics.GapTiny),
            style = MaterialTheme.typography.labelMedium.copy(textAlign = TextAlign.Center), color = colors.onDateChip)
    }
}

/** Today and the time zone, which day dividers and message times are read in. */
internal val LocalDay = compositionLocalOf<Pair<LocalDate, ZoneId>?> { null }

/** Turns over at midnight and with the time zone; [resumed], it looks again, as nothing is heard while the app sleeps. */
@Composable
private fun rememberDay(resumed: Boolean): State<Pair<LocalDate, ZoneId>> {
    val context = LocalContext.current
    fun now() = LocalDate.now() to ZoneId.systemDefault()
    val day = remember { mutableStateOf(now()) }
    DisposableEffect(context, resumed) {
        day.value = now()
        val receiver = object : BroadcastReceiver() { override fun onReceive(context: Context, intent: Intent) { day.value = now() } }
        val changes = IntentFilter(Intent.ACTION_DATE_CHANGED).apply { addAction(Intent.ACTION_TIMEZONE_CHANGED); addAction(Intent.ACTION_TIME_CHANGED) }
        context.registerReceiver(receiver, changes, Context.RECEIVER_NOT_EXPORTED)
        onDispose { context.unregisterReceiver(receiver) }
    }
    return day
}

/** Slack's day labels: Today, Yesterday, then "Oct 23rd", with the year once it isn't this one. */
internal fun dayLabel(timestamp: Long): String {
    val today = LocalDate.now()
    val day = Instant.ofEpochMilli(timestamp).atZone(ZoneId.systemDefault()).toLocalDate()
    if (day == today) return "Today"
    if (day == today.minusDays(1)) return "Yesterday"
    val date = day.dayOfMonth
    val suffix = if (date in 11..13) "th" else when (date % 10) { 1 -> "st"; 2 -> "nd"; 3 -> "rd"; else -> "th" }
    val month = day.format(DateTimeFormatter.ofPattern("MMM", Locale.getDefault()))
    return "$month $date$suffix" + if (day.year == today.year) "" else ", ${day.year}"
}

@Composable
private fun HistoryProgress(loading: Boolean) {
    var visible by remember { mutableStateOf(false) }
    // Shows after the delay and hides only after as long a gap, so back-to-back pages don't blink it.
    LaunchedEffect(loading) { delay(UiMetrics.ProgressDelayMillis); visible = loading }
    Box(Modifier.fillMaxWidth().height(UiMetrics.Touch), contentAlignment = Alignment.Center) {
        if (visible) CircularProgressIndicator(Modifier.size(UiMetrics.Icon))
    }
}

/** Who is typing, in the header in place of its member line, as Telegram puts it; the header keeps its height. */
internal fun typingLabel(names: List<String>) = when (names.size) {
    1 -> "${names[0]} is typing…"
    2 -> "${names[0]} and ${names[1]} are typing…"
    else -> "Several people are typing…"
}

/** Rows of one shape take over each other's composition as they scroll. */
private val ConversationRow.shape: String get() = when (this) {
    is DayDivider -> "day"
    is SystemNotice -> "notice"
    is PhotoRun -> "photos"
    is ConversationMessage -> if (kind == MessageKind.Deleted) "text" else when (attachment?.kind) {
        null -> "text"
        MessageAttachment.Kind.Image, MessageAttachment.Kind.Video -> "media"
        else -> "file"
    }
}

/** Whether the viewer can show its picture. */
private val ConversationMessage.viewable get() = attachment?.kind == MessageAttachment.Kind.Image && kind != MessageKind.Deleted

/** Whether a picture's sheet has anything in it: not while it is still on its way. */
private val ConversationMessage.actionable get() = sendState == MessageSendState.Failed || sendState == MessageSendState.Sent && eventId != null
