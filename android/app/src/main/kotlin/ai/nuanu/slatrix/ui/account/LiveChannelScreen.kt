package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationRow
import ai.nuanu.slatrix.core.caption
import ai.nuanu.slatrix.core.ConversationState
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
import ai.nuanu.slatrix.ui.designsystem.ReadTicks
import ai.nuanu.slatrix.ui.designsystem.ShimmerText
import ai.nuanu.slatrix.ui.designsystem.OnAccentFill
import ai.nuanu.slatrix.ui.designsystem.bubble
import ai.nuanu.slatrix.ui.designsystem.bubbleShape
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
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.Layout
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
import android.content.ClipData
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.*
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.lerp as lerpColor
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.Send
import androidx.compose.material.icons.outlined.ArrowDownward
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withLink
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Date
import java.util.Locale
import androidx.compose.ui.unit.lerp
import kotlin.math.roundToInt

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
    /** Takes a conversation opened at an older message to its newest, live. */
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
    onHighlightSeen: (ConversationMessage) -> Unit = {}) {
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
    val rows by rememberUpdatedState(state.rows)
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
    // Decided as it opens: nothing that arrives while it's open, read as it comes, adds a line.
    if (!newLine.decided && ready && state.rows.any { it is ConversationMessage && it.eventId != null && it.eventId == state.firstUnread }) {
        newLine.at = state.firstUnread
    }
    if (!newLine.decided && ready && state.rows.any { it is ConversationMessage }) {
        newLine.decided = true
        newLine.start = newLine.at.takeIf { !isThread && state.startsAtUnread && state.highlight == null }
        newLine.back = place?.takeIf { (id) -> newLine.start == null && state.highlight == null && state.rows.any { it.id == id } }
    }
    val line = newLine.at
    // Threads lay out top-down (`reverseLayout = false`) with root at index 0, so only jumps or restored scroll offsets
    // need an opening scroll.
    val opensAt = state.highlight ?: newLine.start ?: newLine.back?.first
    fun opens(row: ConversationRow) = row.id == opensAt || (row as? ConversationMessage)?.eventId == opensAt
    var jumped by remember(opensAt, state.jump, newLine.decided) { mutableStateOf(opensAt == null) }
    val latest = (state.rows.lastOrNull { it is ConversationMessage && it.eventId != null } as ConversationMessage?)
        ?.takeIf { it.kind != MessageKind.Encrypted }
    val connected = LocalConnection.current == ConnectionState.Connected
    var reconnects by remember { mutableIntStateOf(0) }
    val hadConnection = remember { object { var value = connected } }
    LaunchedEffect(connected) {
        if (connected && !hadConnection.value) reconnects++
        hadConnection.value = connected
    }
    val read by rememberUpdatedState(onRead)
    LaunchedEffect(latest?.id, latest?.eventId, latest?.kind, state.ackToken, state.seekingTarget, ready, resumed, jumped, reconnects) {
        val event = latest?.eventId ?: return@LaunchedEffect
        if (!resumed || !jumped || !ready || state.seekingTarget) return@LaunchedEffect
        snapshotFlow {
            list.layoutInfo.visibleItemsInfo.any { item ->
                item.key == latest.id && ReadState.seen(item.offset.toFloat(), (item.offset + item.size).toFloat(),
                    list.layoutInfo.viewportStartOffset.toFloat(), list.layoutInfo.viewportEndOffset.toFloat())
            }
        }.distinctUntilChanged().collect { visible -> if (visible) read(event) }
    }
    val highlightSeen by rememberUpdatedState(onHighlightSeen)
    val highlightedRow = state.highlight?.let { targetId ->
        state.rows.firstOrNull { it is ConversationMessage && it.eventId == targetId } as? ConversationMessage
    }
    LaunchedEffect(highlightedRow?.id, highlightedRow?.eventId, highlightedRow?.kind, state.jump, ready, resumed, jumped, reconnects) {
        val row = highlightedRow ?: return@LaunchedEffect
        if (row.eventId == null || row.kind == MessageKind.Encrypted || row.sendState != MessageSendState.Sent) return@LaunchedEffect
        if (!resumed || !jumped || !ready || state.seekingTarget) return@LaunchedEffect
        snapshotFlow {
            list.layoutInfo.visibleItemsInfo.any { item ->
                item.key == row.id && ReadState.seen(item.offset.toFloat(), (item.offset + item.size).toFloat(),
                    list.layoutInfo.viewportStartOffset.toFloat(), list.layoutInfo.viewportEndOffset.toFloat())
            }
        }.distinctUntilChanged().collect { visible -> if (visible) highlightSeen(row) }
    }
    LaunchedEffect(list, jumped, ready, isThread) {
        if (!jumped || !ready) return@LaunchedEffect
        snapshotFlow { list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset }.collect { (index, offset) ->
            place = if (isThread) {
                if (index <= 1 && offset == 0) null else rows.getOrNull(index - 1)?.let { it.id to offset }
            } else {
                if (list.atBottom(false)) null else rows.asReversed().getOrNull(index - 1)?.let { it.id to offset }
            }
        }
    }
    val newest = state.rows.lastOrNull { it !is DayDivider }
    // Channels follow the newest message at the bottom; threads open at their root and only follow once at the bottom.
    var following by remember(isThread) { mutableStateOf(!isThread) }
    LaunchedEffect(list, isThread, ready) {
        if (isThread && !ready) {
            following = false
            return@LaunchedEffect
        }
        if (isThread) snapshotFlow { list.layoutInfo.totalItemsCount == rows.size + 2 }.first { it }
        snapshotFlow { list.isScrollInProgress }.collect { scrolling ->
            following = !scrolling && list.atBottom(isThread)
        }
    }
    LaunchedEffect(if (isThread) newest else newest?.id) {
        // Not while it opens somewhere else, which scrolls there instead; skip when already at the newest edge so
        // scrollToItem never resets LazyColumn's item animator and cancels live arrival animations.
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
        list.scrollToItem(if (isThread) rows.size + 1 else 0)
        following = true
        onSendShown()
    }
    // A jump shows its message a third of the way up and highlights it briefly, then fades the wash out smoothly.
    var lit by remember(opensAt, state.jump) { mutableStateOf<String?>(null) }
    val highlightAlpha = remember(opensAt, state.jump) { Animatable(0f) }
    LaunchedEffect(opensAt, state.jump, newLine.decided, isThread) {
        val target = opensAt ?: return@LaunchedEffect
        val index = snapshotFlow {
            val info = list.layoutInfo
            val visible = info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
            if (info.totalItemsCount == rows.size + 2 && visible > 0) {
                rows.indexOfLast { it.id == target || (it as? ConversationMessage)?.eventId == target }
            } else -1
        }.first { it >= 0 }
        try {
            val listIndex = if (isThread) index + 1 else rows.size - index
            if (state.highlight == null) {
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
                    return@LaunchedEffect
                }
            }
            following = false
            if (isThread) {
                val info = list.layoutInfo
                val visible = info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
                // Negative offset places the target one third down from the header and clamps automatically against top.
                list.scrollToItem(listIndex, scrollOffset = -(visible / 3))
            } else {
                list.scrollToItem(listIndex)
                // The list is reversed, so the message sits at the bottom; newer ones below lift it a third of the way up.
                list.scrollBy(-list.layoutInfo.viewportSize.height / 3f)
            }
            jumped = true
            lit = target
            highlightAlpha.snapTo(1f)
            delay(UiMetrics.HighlightMillis)
            if (coroutineContext.isMotionReduced(context)) highlightAlpha.snapTo(0f)
            else highlightAlpha.animateTo(0f, Motion.gentle(Motion.UnitThreshold))
        } finally {
            jumped = true
            lit = null
        }
    }
    val previous = remember { object { var rows = emptyList<ConversationRow>() } }
    SideEffect {
        if (previous.rows !== state.rows) {
            val before = previous.rows.filterIsInstance<ConversationMessage>().associateBy { it.id }
            val changed = state.rows.filterIsInstance<ConversationMessage>().filter { row ->
                before[row.id]?.let { it != row } == true
            }.mapTo(mutableSetOf()) { it.id }
            if (isThread) {
                // Keep a scrolled-down thread reading row still when older replies prepend above it; stay put at root top
                // and let bottom-following keep up when the newest reply grows in place.
                val prepended = state.rows.size > previous.rows.size
                if ((prepended || changed.isNotEmpty()) && jumped && !list.isScrollInProgress &&
                    list.firstVisibleItemIndex > 1 && !following && !list.atBottom(true)
                ) {
                    val anchor = list.layoutInfo.inViewport().firstOrNull {
                        it.key in before && it.key !in changed && it.key != "thread-root"
                    }
                    val index = anchor?.let { item -> state.rows.indexOfFirst { it.id == item.key } } ?: -1
                    if (index >= 0) list.requestScrollToItem(index + 1, -checkNotNull(anchor).offset)
                }
            } else if (changed.isNotEmpty() && jumped && !list.isScrollInProgress && !list.atBottom(false)) {
                // Reverse layout anchors the bottom row. While reading history, keep an unchanged in-viewport reading row instead.
                val anchor = list.layoutInfo.inViewport().lastOrNull { it.key in before && it.key !in changed }
                val index = anchor?.let { item -> state.rows.indexOfLast { it.id == item.key } } ?: -1
                if (index >= 0) list.requestScrollToItem(state.rows.size - index, -checkNotNull(anchor).offset)
            }
            previous.rows = state.rows
        }
    }
    val loadNewer by rememberUpdatedState(onLoadNewer)
    // Asks each time the newest row comes into view, and again after a page while it stays there.
    LaunchedEffect(list, state.focused && jumped, newest?.id) {
        if (!state.focused || !jumped || isThread) return@LaunchedEffect
        snapshotFlow { list.layoutInfo.inViewport().any { it.index <= 1 } }.distinctUntilChanged().collect { visible ->
            if (!visible) return@collect
            // The oldest visible event on screen; the list is reversed, so it has the highest index.
            val top = list.layoutInfo.inViewport().maxOfOrNull { it.index } ?: return@collect
            loadNewer((top downTo 1).firstNotNullOfOrNull { row ->
                when (val item = rows.asReversed().getOrNull(row - 1)) {
                    is ConversationMessage -> item.eventId
                    is SystemNotice -> item.eventId
                    else -> null
                }
            })
        }
    }
    val loadOlder by rememberUpdatedState(onLoadOlder)
    // Asks again after every page while the top stays near, so pages of hidden events don't stall it.
    val canPage = !state.loading && !state.preview && !state.seekingTarget && state.hasMore && !state.loadingHistory && state.error == null
    val expectedItems = state.rows.size + 2
    // Keyed on row count too, so a fast cached page whose loadingHistory flips between frames still rearms paging.
    LaunchedEffect(list, canPage, state.rows.firstOrNull()?.id, state.rows.size, isThread) {
        // Waits for the cached messages, so a conversation that has plenty doesn't page on open, and after a
        // failure waits for Retry.
        if (!canPage) return@LaunchedEffect
        snapshotFlow {
            val info = list.layoutInfo
            val visible = info.inViewport()
            // Wait until LazyColumn has laid out the current row list; about three screens ahead of the older end.
            info.totalItemsCount == expectedItems && visible.isNotEmpty() && if (isThread) {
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
    // The row and its tile's pixels, saved, so the viewer stays open on the same image when the phone turns.
    var viewing by rememberSaveable { mutableStateOf<Pair<String, Pair<Int, Int>>?>(null) }
    viewing?.let { (id, tile) ->
        val viewerItems = remember(state.rows) {
            state.rows.filterIsInstance<ConversationMessage>().mapNotNull { row ->
                val att = row.attachment?.takeIf { it.kind == MessageAttachment.Kind.Image && row.kind != MessageKind.Deleted }
                    ?: return@mapNotNull null
                val safeCaption = row.caption?.let { fallback ->
                    row.runs.joinToString("") { it.text }.takeIf { it.isNotBlank() } ?: fallback
                }
                ViewerMediaItem(row.id, att, row.senderName, row.timestamp, safeCaption, row)
            }
        }
        val index = viewerItems.indexOfFirst { it.id == id }
        if (index >= 0) {
            MediaViewer(
                items = viewerItems,
                initialIndex = index,
                tile = tile,
                load = loadPicture,
                loadFile = loadFile,
                onForward = actions.onForward?.let { forward ->
                    { item ->
                        viewing = null
                        item.message?.let(forward)
                    }
                },
                onPageChanged = { newId -> viewing = newId to tile },
            ) { viewing = null }
        }
    }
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
    fun messageRow(row: ConversationMessage, last: Boolean, afterAttachment: Boolean = false, lifted: Boolean = false) {
        val rowNames = if (row.kind != MessageKind.Deleted && (row.reactions.isNotEmpty() || row.runs.any { it.mention != null })) state.names else emptyMap()
        LiveMessageRow(row, last, afterAttachment, named,
            state.ownUserId, rowNames, actions.onReact, { reacted = it }, onOpenThread.takeIf { threadRoot == null },
            onOpenReplies.takeIf { threadRoot == null }, onOpenMessage, loadPicture, videos, row.id in opening, openFile, { tile -> viewing = row.id to tile }, onPerson,
            loadThreadOrigin, actions.onQuote, lifted) { y -> menu = Pressed(row, last, afterAttachment, y) }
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
            val rows = state.rows
            val displayed = remember(rows, isThread) { if (isThread) rows else rows.asReversed() }
            val firstReply = remember(rows, threadRoot) {
                rows.getOrNull(rows.indexOfFirst { (it as? ConversationMessage)?.eventId == threadRoot } + 1)?.id.takeIf { threadRoot != null }
            }
            // A row that starts a run again: after the replies bar or the New line, so it shows its sender.
            fun restarts(row: ConversationMessage) = row.id == firstReply || line != null && row.eventId == line
            // Slack's way back to the newest message, once the reader scrolls up or opened an older one.
            // Away as soon as new messages would no longer follow, even within a newest message taller than the screen.
            val away by remember(isThread) { derivedStateOf { !list.atBottom(isThread) } }
            val jumpShows = jumped && (state.focused || away)
            // Opened at an older message, the button stays over the newest loaded one, so the list keeps room for it from its
            // first rows. Scrolled away, the newest is off screen and the room would only move what the reader is looking at.
            val jumpRoom = if (state.focused) UiMetrics.Touch + UiMetrics.GapLarge else UiMetrics.GapSmall
            val listPadding = remember(bars, jumpRoom) { bars.deferred(topExtra = UiMetrics.GapSmall, bottomExtra = jumpRoom) }
            val arrivals = remember { ArrivalTracker() }
            val liveFadeIds = remember(rows, ready, jumped, state.focused, state.loadingHistory, state.hasMore) {
                when {
                    !ready || !jumped || state.focused -> emptySet()
                    !arrivals.initialized || arrivals.wasFocused -> emptySet()
                    rows === arrivals.prevRows -> arrivals.liveIds
                    arrivals.prevRows.isEmpty() -> {
                        if (state.loadingHistory || arrivals.wasHasMore) emptySet()
                        else rows.mapTo(HashSet()) { it.id }
                    }
                    else -> {
                        val prevIds = arrivals.prevIds
                        val tailAnchor = rows.indexOfLast { it.id in prevIds }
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
                    arrivals.initialized = false
                    arrivals.wasFocused = false
                    arrivals.wasHasMore = true
                    arrivals.prevRows = emptyList()
                    arrivals.prevIds = emptySet()
                    arrivals.liveIds = emptySet()
                } else if (jumped) {
                    arrivals.initialized = true
                    arrivals.wasFocused = state.focused
                    arrivals.wasHasMore = state.hasMore
                    arrivals.prevRows = rows
                    arrivals.prevIds = rows.mapTo(HashSet()) { it.id }
                    arrivals.liveIds = liveFadeIds
                }
            }
            // Attach imeNestedScroll only while the IME is open so scrolling down drags the keyboard down 1:1 without
            // initiating phantom inset control requests when the keyboard is already closed.
            val imeVisible = WindowInsets.isImeVisible
            LazyColumn(Modifier.fillMaxSize().then(if (imeVisible) Modifier.imeNestedScroll() else Modifier)
                .alpha(if (jumped || rows.none(::opens)) 1f else 0f),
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
                val forward = lifted?.message?.id
                itemsIndexed(displayed, key = { _, row -> row.id }) { index, row ->
                    // Day dividers snap directly into place so backward history loads never slide date pills across bubbles.
                    // Threads disable placement animations so root and historical replies never slide or fly across the screen.
                    val itemModifier = if (row is DayDivider || (isThread && row.id == "thread-root")) {
                        Modifier
                    } else {
                        Modifier.animateItem(
                            fadeInSpec = if (row.id in liveFadeIds) Motion.gentle() else null,
                            placementSpec = if (isThread) null else Motion.snappy(),
                            fadeOutSpec = null,
                        )
                    }
                    Box(itemModifier.alpha(if (row.id != forward) 1f else 0f)) {
                    when (row) {
                        is DayDivider -> DayDividerRow(row.timestamp)
                        is SystemNotice -> SystemNoticeRow(row, state.names, onPerson)
                        is ConversationMessage -> Column(if (lit != null && row.eventId == lit) Modifier.drawBehind {
                            val a = highlightAlpha.value
                            if (a > 0f) drawRect(colors.highlight, alpha = a)
                        } else Modifier) {
                            val first = line != null && row.eventId == line
                            if (first) NewLine()
                            // The newer row, below; a run of one sender's bubbles shows their picture by its last.
                            val rowIndex = if (isThread) index else rows.lastIndex - index
                            val prev = rows.getOrNull(rowIndex - 1) as? ConversationMessage
                            val next = rows.getOrNull(rowIndex + 1) as? ConversationMessage
                            val last = next == null || !next.grouped || restarts(next)
                            val root = threadRoot != null && row.eventId == threadRoot
                            val shownRow = if (root || restarts(row)) row.copy(grouped = false) else row
                            messageRow(shownRow, root || last, afterAttachment = shownRow.grouped && prev?.attachment != null)
                            if (root) state.replies?.let { RepliesBar(it) }
                        }
                    }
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
            AnimatedVisibility(jumpShows, Modifier.align(Alignment.BottomEnd).padding(footerOnly).padding(UiMetrics.GapLarge),
                enter = fadeIn(Motion.snappy()) + scaleIn(Motion.snappy(), initialScale = 0.8f),
                exit = fadeOut(Motion.gentle()) + scaleOut(Motion.gentle(), targetScale = 0.8f)) {
                Surface({
                    following = true
                    if (state.focused) onShowNewest()
                    else jumps.launch { list.animateScrollToItem(if (isThread) rows.size + 1 else 0) }
                }, Modifier.size(UiMetrics.Touch).semantics { contentDescription = "Jump to recent messages" }, shape = CircleShape,
                    color = colors.bubbleIn, contentColor = colors.textSecondary, shadowElevation = UiMetrics.Hairline * 2) {
                    Box(contentAlignment = Alignment.Center) { Icon(Icons.Outlined.ArrowDownward, null, Modifier.size(UiMetrics.Icon)) }
                }
            }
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
        }.clearAndSetSemantics {}) { messageRow(pressed.message, pressed.last, pressed.afterAttachment, lifted = true) }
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
private data class Pressed(val message: ConversationMessage, val last: Boolean, val afterAttachment: Boolean, val y: Float)

/** The glass header over a conversation: back, who or what it is, and who's typing or how many are in it. */
@Composable
private fun ChatHeader(room: RoomSummary, thread: Boolean, typing: List<String>, glass: HazeState, onBack: () -> Unit,
    onOpenDetails: () -> Unit) {
    val colors = SlatrixTheme.colors
    Row(Modifier.fillMaxWidth().glassBar(glass).statusBarsPadding().heightIn(min = UiMetrics.HeaderRow)
        .padding(horizontal = UiMetrics.GapTiny), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") }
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
                subtitle?.let {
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
private fun DayDividerRow(timestamp: Long) {
    val colors = SlatrixTheme.colors
    val label = remember(timestamp) { dayLabel(timestamp) }
    Box(Modifier.fillMaxWidth().padding(vertical = UiMetrics.GapSmall), contentAlignment = Alignment.Center) {
        Text(label, Modifier.clip(CircleShape).background(colors.dateChip)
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

internal fun timeLabel(timestamp: Long): String = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(timestamp))

/**
 * A message as a bubble: others' on the left in white, [named] with their picture by the last of a run and their name,
 * in their color, atop the first; yours on the right in the accent. The time sits inside, after the last line when it fits.
 */
@Composable
private fun LiveMessageRow(message: ConversationMessage, lastOfRun: Boolean, afterAttachment: Boolean, named: Boolean, me: String?, names: Map<String, String>, onReact: ((ConversationMessage, String) -> Unit)?,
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

/** Who is typing, in the header in place of its member line, as Telegram puts it; the header keeps its height. */
internal fun typingLabel(names: List<String>) = when (names.size) {
    1 -> "${names[0]} is typing…"
    2 -> "${names[0]} and ${names[1]} are typing…"
    else -> "Several people are typing…"
}
