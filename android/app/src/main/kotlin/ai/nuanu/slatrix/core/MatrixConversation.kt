package ai.nuanu.slatrix.core

import android.net.Uri
import java.time.Instant
import java.time.ZoneId
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.AttachmentKind
import org.matrix.rustcomponents.sdk.AudioInfo
import org.matrix.rustcomponents.sdk.DateDividerMode
import org.matrix.rustcomponents.sdk.FileInfo
import org.matrix.rustcomponents.sdk.ImageInfo
import org.matrix.rustcomponents.sdk.UploadParameters
import org.matrix.rustcomponents.sdk.UploadSource
import org.matrix.rustcomponents.sdk.EditedContent
import org.matrix.rustcomponents.sdk.EmbeddedEventDetails
import org.matrix.rustcomponents.sdk.EventOrTransactionId
import org.matrix.rustcomponents.sdk.EventSendState
import org.matrix.rustcomponents.sdk.FormattedBody
import org.matrix.rustcomponents.sdk.InReplyToDetails
import org.matrix.rustcomponents.sdk.Mentions
import org.matrix.rustcomponents.sdk.MessageFormat
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.MsgLikeContent
import org.matrix.rustcomponents.sdk.MsgLikeKind
import org.matrix.rustcomponents.sdk.ProfileDetails
import org.matrix.rustcomponents.sdk.QueueWedgeError
import org.matrix.rustcomponents.sdk.ReceiptThread
import org.matrix.rustcomponents.sdk.ReceiptType
import org.matrix.rustcomponents.sdk.UserReceipt
import org.matrix.rustcomponents.sdk.RefusedChange
import org.matrix.rustcomponents.sdk.RefusedChangeKind
import org.matrix.rustcomponents.sdk.SendHandle
import org.matrix.rustcomponents.sdk.SendTarget
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.TextMessageContent
import org.matrix.rustcomponents.sdk.ThumbnailInfo
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineDiff
import org.matrix.rustcomponents.sdk.TimelineFilter
import org.matrix.rustcomponents.sdk.TimelineFocus
import org.matrix.rustcomponents.sdk.TimelineItem
import org.matrix.rustcomponents.sdk.TimelineItemContent
import org.matrix.rustcomponents.sdk.TimelineListener
import org.matrix.rustcomponents.sdk.VirtualTimelineItem
import uniffi.matrix_sdk_ui.TimelineEventFocusThreadMode
import uniffi.matrix_sdk_ui.TimelineReadReceiptTracking
import kotlin.time.Duration

/**
 * What a conversation shows: its timeline, its pinned messages, which the SDK fetches itself, or every message threads
 * included, for the files and links shared in it.
 */
enum class ConversationView { Timeline, Pins, Files }

enum class MessageKind { Text, Notice, Emote, Attachment, Encrypted, Deleted, Unsupported }
enum class MessageSendState { Sent, Sending, Failed }

sealed interface ConversationRow { val id: String }

data class DayDivider(override val id: String, val timestamp: Long) : ConversationRow

data class SystemNotice(
    override val id: String,
    val eventId: String?,
    val timestamp: Long,
    val event: RoomSystemEvent,
) : ConversationRow

data class ConversationMessage(
    override val id: String,
    val eventId: String?,
    val senderId: String,
    val senderName: String,
    val body: String,
    val formattedBody: String?,
    val timestamp: Long,
    val kind: MessageKind,
    val sendState: MessageSendState,
    val own: Boolean,
    val initials: String,
    val colorIndex: Int,
    /** Follows a message from the same sender, so it shows without avatar and name. */
    val grouped: Boolean = false,
    /** A local echo's, for retrying or deleting it. */
    val transactionId: String? = null,
    /** A failed send someone can retry; a signed-out session can only delete it. */
    val canRetry: Boolean = false,
    /** The failure paused the room's send queue, so retrying resumes the queue, as on the Mac. */
    val queuePaused: Boolean = false,
    /** Your own text message, which you can edit. */
    val editable: Boolean = false,
    val edited: Boolean = false,
    val reactions: List<MessageReaction> = emptyList(),
    /** Set on a thread's root: the summary it carries, zero included. */
    val thread: MessageThread? = null,
    /** The thread the server's list has for this root, for the channel to show while it counts more than [thread]. */
    val listedThread: MessageThread? = null,
    /** The message this one replies to, quoted above it. */
    val replyTo: ReplyPreview? = null,
    /** A thread reply also sent to the channel: [replyTo] is the reply, in its thread. */
    val repliedToThread: Boolean = false,
    val attachment: MessageAttachment? = null,
    /** How much of an attachment you're sending has gone up, from 0 to 1. */
    val uploadProgress: Float? = null,
    /** The sender's picture, drawn over the initials once it loads. */
    val avatarUrl: String? = null,
    /** Who has read up to this message, from their read receipts. */
    val readBy: List<String> = emptyList(),
    /** Your message, read by someone. */
    val seen: Boolean = false,
    /** What it was laid on when it first showed with words; it lies there while it has them. */
    val laid: MessageSurface? = null,
) : ConversationRow {
    /** Not once it is deleted or while it can't be read, nor an attachment without a caption. */
    val hasWords: Boolean get() = kind != MessageKind.Deleted && kind != MessageKind.Encrypted && (attachment == null || caption != null)
    val surface: MessageSurface get() = laid?.takeIf { hasWords } ?: MessageSurface.Bubble
    /** The thread the channel shows under it: the server's list while it counts more, else its own while it counts any. */
    val shownThread: MessageThread?
        get() = listedThread?.takeIf { it.replies > (thread?.replies ?: 0) } ?: thread?.takeIf { it.replies > 0 }
    /** Words the sender hid. No editor here can hide them again, so an edit would lose them. */
    val hasSpoiler: Boolean get() = formattedBody?.contains("data-mx-spoiler", ignoreCase = true) == true
    /** The text as styled runs; the mapping renders it off the main thread, so a row reads it at once. */
    val runs: List<MessageRun> by lazy(LazyThreadSafetyMode.PUBLICATION) { MessageBodyRenderer.render(body, formattedBody) }
}

/**
 * One emoji's reactions: how many, whether one is yours, who, as user IDs in the order they reacted, and when the newest
 * from someone else came.
 */
data class MessageReaction(val key: String, val count: Int, val mine: Boolean, val senders: List<String>, val newestAt: Long = 0)

/** The quoted parent above a reply; until it loads, or when it can't, only its event ID is known. */
data class ReplyPreview(val eventId: String, val state: State, val senderName: String = "", val body: String = "") {
    enum class State { Loading, Ready, Unavailable }
}

/** The thread a channel's copy of a reply came from: its first message, by event ID and as one line of text. */
data class ThreadOrigin(val rootId: String, val preview: String)

/** Slack's "N replies" line under a thread's root. */
data class MessageThread(
    val replies: Int,
    val lastReplier: String?,
    val lastReplyAt: Long?,
    val lastReplierAvatarUrl: String? = null,
    val lastReplySenderId: String? = null,
    val lastReplyEventId: String? = null,
    val unread: Boolean = false,
)

data class ConversationState(
    val rows: List<ConversationRow> = emptyList(),
    /** Whose reactions are "yours" and whose mentions stand out. */
    val ownUserId: String? = null,
    val loading: Boolean = true,
    val loadingHistory: Boolean = false,
    val hasMore: Boolean = true,
    val error: String? = null,
    /** It couldn't open or stopped updating, so what it shows isn't what is there now. */
    val failed: Boolean = false,
    val sending: Boolean = false,
    val sendError: String? = null,
    /** Says for a moment that an action on a message failed. */
    val notice: String? = null,
    /** Something the reader sent from here that the screen hasn't brought into view yet. */
    val sendToShow: Boolean = false,
    /** The message it opened at, to show and highlight. */
    val highlight: String? = null,
    /** Counts jumps within the open conversation, so a second one to the same message shows it again. */
    val jump: Int = 0,
    /** The message a jump is on its way to, while these rows stay: looked up or loading. */
    val finding: String? = null,
    /** Loaded around an older message rather than live, until the reader reaches the newest and it turns live. */
    val focused: Boolean = false,
    /** The first message after the read marker, which Slack's New line goes above; a thread has none, as on the Mac. */
    val firstUnread: String? = null,
    /**
     * Opened where its unread messages start, so it shows the New line at the top. The SDK's marker alone doesn't say
     * so: m.fully_read can trail a read receipt.
     */
    val startsAtUnread: Boolean = false,
    /** Whether this visit already went to its [highlight] or New line, so a screen built again leaves the reader where they are. */
    val landed: Boolean = false,
    /** Everyone in the room by name, for mentions and reactions. */
    val names: Map<String, String> = emptyMap(),
    /** The pictures of those who have one, for the faces on reactions. */
    val avatars: Map<String, String> = emptyMap(),
    /** A thread's "N replies" line under its root, as spec/thread-replies-line.json has it; null for none. */
    val replies: Int? = null,
    /** Bumped when a non-own reaction or edit lands on an existing message, so the open screen sends a fresh read receipt. */
    val ackToken: Int = 0,
    /** True while paginating a long thread backwards to locate a jumped-to older reply, holding auto-read back. */
    val seekingTarget: Boolean = false,
    /** True while showing only cached or root-preview rows before the timeline's first live batch arrives. */
    val preview: Boolean = false,
    /** Roots of threads in this open channel whose latest reply from someone else is unread. */
    val unreadThreadRoots: Set<String> = emptySet(),
)

/** Whether [message] joins [previous] under one avatar and name; the rule's cases are in spec/message-grouping.json. */
fun groupsUnder(previous: ConversationMessage, message: ConversationMessage): Boolean =
    previous.senderId == message.senderId && abs(message.timestamp - previous.timestamp) < 5 * 60_000L

private const val MAX_BLANK_PAGES = 5
private const val MAX_TARGET_PAGES = 10
private const val MAX_INITIAL_THREAD_PAGES = 5
private const val ROOT_KEY = "thread-root"
/** Process-wide prefix counter so cached snapshot rows never collide with a newly opened timeline's row keys. */
private val timelineGeneration = AtomicLong()

// Its own key, as the Mac gives the root its event ID: the channel's row key could match one of the thread's rows.
// The thread was opened from it, so it is read there.
private fun ConversationMessage.asThreadRoot() = copy(id = ROOT_KEY, grouped = false, laid = MessageSurface.Bubble)

/** It as the channel shows it, deleted, or with an edit the server refused and the channel took back. */
private fun ConversationMessage.withEdit(channel: ConversationMessage) = copy(kind = channel.kind, body = channel.body,
    formattedBody = channel.formattedBody, edited = channel.edited, attachment = channel.attachment)

/**
 * What a conversation shows before its timeline loads: a thread's [root] at once (or [cachedRows] from an earlier
 * visit), in the row it then keeps, and the line under it from the root's own count and the one its opener showed.
 */
internal fun opening(root: ConversationMessage?, error: String? = null, openedWith: Int? = null,
    cachedRows: List<ConversationRow> = emptyList(), ownUserId: String? = null, listedRoot: Boolean = false): ConversationState {
    val threadRootRow = root?.asThreadRoot()
    val rows = when {
        cachedRows.isEmpty() -> listOfNotNull(threadRootRow)
        threadRootRow == null -> cachedRows
        else -> {
            val first = cachedRows.firstOrNull() as? ConversationMessage
            if (first?.id == ROOT_KEY) {
                val head = if (!listedRoot) first.withEdit(threadRootRow) else first
                if (head == first) cachedRows else listOf(head) + cachedRows.drop(1)
            } else listOf(threadRootRow) + cachedRows
        }
    }
    return ConversationState(rows = rows, ownUserId = ownUserId, loading = threadRootRow == null, error = error, failed = error != null,
        replies = ThreadRepliesLine.count(false, emptyList(), root?.thread?.replies, openedWith), preview = rows.isNotEmpty())
}
private const val NOTICE_MILLIS = 4_000L
/** Longer than a page takes to slide away. */
private const val LEAVING_MILLIS = 1_000L
/** A message older than this as it lands was sent while the reader was away; the Mac's `justSent`. */
private const val JUST_SENT_MILLIS = 60_000L
/** Waits before a read receipt the network lost goes out again. */
private val READ_RETRY_MILLIS = listOf(1_000L, 5_000L, 25_000L)
private val RECEIPT_TYPES = listOf(ReceiptType.READ, ReceiptType.READ_PRIVATE)
/** Requests in a row for one reply's parent before its quote says it is unavailable. */
private const val QUOTE_ATTEMPTS = 2

/** The relation that puts an attachment in a thread, as the Mac sends it. */
private fun threadRelation(root: String): String {
    val id = jsonString(root)
    return """{"m.relates_to":{"rel_type":"m.thread","event_id":$id,"is_falling_back":true,"m.in_reply_to":{"event_id":$id}}}"""
}

/** The value, or null when [block] failed; cancellation still cancels. */
internal suspend fun <T> quietly(block: suspend () -> T): T? = try { block() } catch (cancelled: CancellationException) {
    throw cancelled
} catch (_: Exception) { null }

/**
 * The room's main timeline, or with [threadRoot] the thread that message starts. With [at] it opens at that message,
 * highlighted: live when the live timeline holds it, as Slack stays live, else loaded around it until the reader reaches
 * the newest message and it turns live, as on the Mac.
 */
class MatrixConversation(scope: CoroutineScope, private val room: Room, private val threadRoot: String? = null,
    at: String? = null,
    /** The thread's root as its channel shows it, on screen at once while the thread loads, as on the Mac. */
    root: ConversationMessage? = null,
    /** [at] is where the unread messages start, so it opens there without a highlight. */
    private val resume: Boolean = false,
    private val view: ConversationView = ConversationView.Timeline,
    /** The reply count whoever opened this thread was showing; it stays while the thread shows. */
    openedWith: Int? = null,
    /** [root] is Threads' row rather than the channel's, so it shows only until the thread's own loads. */
    listedRoot: Boolean = false,
    /** Cached snapshot rows from a prior visit, held while the live timeline emits its first batch. */
    cachedRows: List<ConversationRow> = emptyList(),
    /** Where the unread messages start in [cachedRows]. */
    cachedUnread: String? = null,
    /** Loaded before anyone opens it, which [revisit] then does. */
    ahead: Boolean = false,
    private val written: WrittenThreads = WrittenThreads(),
    private val outbox: Outbox? = null,
    /** What the account's session sends, which goes on when only its screen closes. */
    sends: Job? = null,
    private val work: CoroutineDispatcher = Dispatchers.Default,
    private val trip: Trip = Trip(),
    private val clock: () -> Long = System::currentTimeMillis) {
    @Volatile private var target = at
    /** The event an unread conversation opened at; it places the New line until the SDK's marker arrives, this visit only. */
    @Volatile private var anchor = at.takeIf { resume }
    @Volatile private var openedCount = openedWith
    @Volatile private var root = root?.asThreadRoot()
    /** The root's row as the channel holds it now; while the channel holds none, the thread's own row stands. */
    @Volatile private var mirror = this.root.takeUnless { listedRoot }
    /** The reply count the root carries in the channel now; null while the channel holds no root or it carries none. */
    @Volatile private var rootSummary = root?.thread?.replies
    /**
     * Whether the thread's own timeline holds its root, which the SDK adds only once it has every reply; a reset that
     * asks for older history again keeps it.
     */
    @Volatile private var holdsRoot = false
    private val lifetime = SupervisorJob(scope.coroutineContext[Job])
    private val serial = work.limitedParallelism(1)
    private val operations = CoroutineScope(serial + lifetime)
    /** Picked files and thread replies' copies to the channel still going out: they outlast the conversation, and end with the account's session. */
    private val outgoing = SupervisorJob(sends ?: scope.coroutineContext[Job])
    private val sending = CoroutineScope(serial + outgoing)
    /** Takes picked files while the conversation's own timeline is still opening, or when it can't open. */
    private var fileTimeline: Timeline? = null
    private val fileLock = Mutex()
    private val ownUserId = room.ownUserId()
    private val copies = outbox?.copies ?: ChannelCopies()
    private val mutableState = MutableStateFlow(
        opening(this.root, openedWith = openedWith, cachedRows = cachedRows, ownUserId = ownUserId, listedRoot = listedRoot)
            .copy(startsAtUnread = resume, firstUnread = cachedUnread)
    )
    val state: StateFlow<ConversationState> = mutableState.asStateFlow()
    private val ready = CompletableDeferred<Unit>()
    /** One that is never read, as the conversation ended, still answers whoever waits for it. */
    private val updates = Channel<Update>(Channel.UNLIMITED) { (it as? Update.CaughtUp)?.done?.complete(Unit) }
    private val pageLock = Mutex()
    private val sendLock = Mutex()
    private val readLock = Mutex()
    private var lastRead: Pair<String, Int>? = null
    /**
     * Opening a conversation reads all it holds by then, as in Slack, wherever it opens. What comes later is read once it
     * is seen.
     */
    private class Opening {
        /** Its newest message as the read began, so no retry reads further. */
        var end: ReadEnd? = null
        @Volatile var done = false
    }
    /**
     * How far the conversation went at one moment: its newest message, that one's time, its newest event, which can be a
     * reaction to it, the `ackToken`, and where the New line was, which reading would move.
     */
    private data class ReadEnd(val eventId: String, val through: Long, val token: Int, val latestEventId: String = eventId, val line: String? = null)
    /** This visit's; none for a thread or a jump to a message, which doesn't open the unread ones. */
    @Volatile private var opening = Opening().takeIf { threadRoot == null && (at == null || resume) }
    /**
     * What the messages of one visit lie on, by event, so that nothing the reader watches changes it: reading, an edit or
     * what comes next. Only the update loop fills it, mapping included.
     */
    private class Visit(val since: Long, shown: List<ConversationRow> = emptyList()) {
        val laid = HashMap<String, MessageSurface>()
        /** The first message that was unread when the visit first knew of one, and its time. */
        var unread: Pair<String, Long>? = null

        init {
            // A bubble among them may prove new as the conversation opens, which is when it goes to its New line.
            for (row in shown) if (row is ConversationMessage && row.eventId != null && row.laid != null && row.laid != MessageSurface.Bubble)
                laid[row.eventId] = row.laid
        }
    }
    /** Null while no one shows the conversation, when each batch lays the messages anew. */
    @Volatile private var visit: Visit? = if (ahead) null else Visit(clock(), cachedRows)
    @Volatile private var leaving: Job? = null
    /** Whether the reader is at the conversation, and at its newest messages, where one that comes is read as it comes. */
    @Volatile private var present = false
    @Volatile private var watching = false
    /** They have been at the newest message since the last one came past them, so they have seen the sheets. */
    @Volatile private var beenBack = false
    /** When the app last came back into sight: sync rests while it is hidden, so what was sent before comes past the reader. */
    @Volatile private var returnedAt = 0L
    /** Marked unread on this visit, so reading stops; guarded by [readLock]. */
    private var heldUnread = false
    private val unreadFlag by lazy { UnreadFlag.of(room.id()) }
    /** True after [clearVisit] already reset per-visit read state, so a warm [revisit] doesn't double-send a receipt. */
    @Volatile private var visitCleared = false
    /** The timeline on screen; it and [pending] change only on [operations], which runs on one thread. */
    private var shown: Source? = null
    /** A timeline that replaces [shown] once it holds [pendingAnchor], or with none at its first update. */
    @Volatile private var pending: Source? = null
    private var pendingAnchor: String? = null
    /** The message [pending] was opened for by a jump, which lights up as it takes over. */
    private var goingTo: String? = null
    @Volatile private var finding: Job? = null
    /** Whether this conversation can stay warm in cache: live, healthy, and without an in-flight target jump. */
    internal val canKeep: Boolean
        get() = !mutableState.value.focused && !mutableState.value.seekingTarget &&
            mutableState.value.error == null && pending == null
    /**
     * Pages asked for since an older message last showed. Joins, topic changes and other hidden events can fill page
     * after page, so history stops loading on its own after a few of those, as on the Mac.
     */
    @Volatile private var retryPage: () -> Unit = { loadOlder() }
    @Volatile private var stopped = false
    @Volatile private var blankPages = 0
    @Volatile private var threadHoldingInitial = false
    @Volatile private var isDirect: Boolean? = null
    private var lastSdkDirect: Boolean? = null
    /**
     * The server's count for each recent thread, by its root, for the channel to show on a root whose own summary counts
     * fewer. The SDK counts only replies it has seen, so on a phone that slept through some a root would show too few, or
     * none at all. A thread's own line never reads it.
     */
    @Volatile private var serverThreads = emptyMap<String, MessageThread>()
    private var unreadThreadRoots: Set<String> = emptySet()
    private val threadUnreadGeneration = AtomicLong()
    private var threadScanJob: Job? = null
    private var lastScannedThreads: Map<String, ThreadCandidate>? = null
    private val localReadThreads = ConcurrentHashMap<String, Pair<String?, Long>>()
    private val receiptEventTimestamps = ConcurrentHashMap<String, Long>()

    private data class ThreadCandidate(val ownRoot: Boolean, val senderId: String, val lastReplyAt: Long, val lastReplyEventId: String?)

    private sealed interface Update {
        data class Batch(val source: Source, val diff: List<TimelineDiff>) : Update
        class CaughtUp(val done: CompletableDeferred<Unit>) : Update
        /** A request for the parent of [replyId] ended, the [attempt]th in a row. */
        class Asked(val source: Source, val replyId: String, val attempt: Int) : Update
        data class ThreadUnread(val generation: Long, val roots: Set<String>) : Update
        data class LocalThreadRead(val rootId: String, val eventId: String?, val atMs: Long?) : Update
        data class LocalRoomThreadsRead(val snapshot: Map<String, Pair<String?, Long>>?) : Update
        data object RefreshThreadUnread : Update
    }

    private inner class Source(val timeline: Timeline, val focused: Boolean) {
        /** The read marker sits among the rows, since where it falls is where the New line goes. */
        val items = mutableListOf<Any?>()
        var handle: TaskHandle? = null
        /**
         * Replies whose parent this timeline is being asked for, and those the SDK stopped loading without saying so,
         * which keep saying it is unavailable until a parent arrives, also while asked again. Only the update loop
         * touches either, mapping included, so a reply built again is never missed.
         */
        val asking = mutableSetOf<String>()
        val unanswered = mutableSetOf<String>()

        fun holds(eventId: String?) = eventId != null && items.any { (it as? ConversationMessage)?.eventId == eventId }

        fun holdsAnchor(eventId: String?) = eventId != null && items.any { item ->
            when (item) {
                is ConversationMessage -> item.eventId == eventId
                is SystemNotice -> isDirect == false && item.eventId == eventId
                else -> false
            }
        }

        fun close() {
            handle?.let { runCatching { it.cancel() }; it.close() }
            timeline.close()
        }
    }

    // Atomic, so whoever waits for the timeline hears that the conversation closed even before this started.
    private val updating = operations.launch(start = CoroutineStart.ATOMIC) {
        try {
            quietly { room.isDirect() }?.let { direct ->
                lastSdkDirect = direct
                if (isDirect == null) isDirect = direct
            }
            open(when {
                view == ConversationView.Pins -> TimelineFocus.PinnedEvents
                threadRoot != null -> TimelineFocus.Thread(threadRoot)
                else -> TimelineFocus.Live(hideThreadedEvents = view != ConversationView.Files)
            }) { shown = it }
            currentCoroutineContext().ensureActive()
            ready.complete(Unit)
            operations.launch { nameEveryone() }
            if (threadRoot == null && view == ConversationView.Timeline) operations.launch { countThreads() }
            // A thread shows its reply wherever it is; a channel first checks whether its live timeline holds it.
            var deciding = at != null && threadRoot == null
            var initialThreadPaged = false
            var initialized = false
            var oldest: String? = null
            for (update in updates) {
                if (update is Update.CaughtUp) { update.done.complete(Unit); continue }
                if (update is Update.Asked) {
                    if (update.source === shown || update.source === pending) update.source.asked(update.replyId, update.attempt)
                    continue
                }
                if (update is Update.ThreadUnread) {
                    if (update.generation == threadUnreadGeneration.get() && update.roots != unreadThreadRoots) {
                        unreadThreadRoots = update.roots
                        shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                    }
                    continue
                }
                if (update is Update.LocalThreadRead) {
                    val wasScanning = threadScanJob?.isActive == true
                    val currentThread = (mutableState.value.rows.firstOrNull { (it as? ConversationMessage)?.eventId == update.rootId }
                        as? ConversationMessage)?.shownThread
                    val coversLatest = update.eventId == null || currentThread == null ||
                        update.eventId == currentThread.lastReplyEventId ||
                        (update.atMs != null && currentThread.lastReplyAt != null && update.atMs > currentThread.lastReplyAt)
                    if (coversLatest) {
                        threadUnreadGeneration.incrementAndGet()
                        threadScanJob?.cancel()
                        threadScanJob = null
                        val resolvedAt = update.atMs ?: currentThread?.lastReplyAt ?: 0L
                        localReadThreads[update.rootId] = update.eventId to resolvedAt
                        if (wasScanning) lastScannedThreads = null
                        if (update.rootId in unreadThreadRoots) {
                            unreadThreadRoots = unreadThreadRoots - update.rootId
                            shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                        } else if (wasScanning) {
                            shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                        }
                    }
                    continue
                }
                if (update is Update.LocalRoomThreadsRead) {
                    val wasScanning = threadScanJob?.isActive == true
                    val entries = update.snapshot ?: snapshotThreads()
                    val coveredRoots = HashSet<String>()
                    for ((rootId, pair) in entries) {
                        localReadThreads[rootId] = pair
                        val currentThread = (mutableState.value.rows.firstOrNull { (it as? ConversationMessage)?.eventId == rootId }
                            as? ConversationMessage)?.shownThread
                        val coversLatest = pair.first == null || currentThread == null ||
                            pair.first == currentThread.lastReplyEventId ||
                            (currentThread.lastReplyAt != null && pair.second > currentThread.lastReplyAt)
                        if (coversLatest) coveredRoots += rootId
                    }
                    if (coveredRoots.isNotEmpty() || wasScanning) {
                        threadUnreadGeneration.incrementAndGet()
                        threadScanJob?.cancel()
                        threadScanJob = null
                        if (wasScanning) lastScannedThreads = null
                        val nextUnread = unreadThreadRoots - coveredRoots
                        if (nextUnread != unreadThreadRoots || wasScanning) {
                            unreadThreadRoots = nextUnread
                            shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                        }
                    }
                    continue
                }
                if (update is Update.RefreshThreadUnread) {
                    if (threadRoot == null && view == ConversationView.Timeline) {
                        lastScannedThreads = null
                        scheduleThreadUnreadScan(extractThreadCandidates(mutableState.value.rows), force = true)
                    }
                    continue
                }
                val (source, batch) = update as Update.Batch
                if (source !== shown && source !== pending) continue
                // asEvent blocks on the SDK, so a batch is mapped off the main thread.
                val (rows, unread) = withContext(work) {
                    quietly { room.isDirect() }?.let { direct ->
                        if (direct != lastSdkDirect) {
                            lastSdkDirect = direct
                            isDirect = direct
                        }
                    }
                    batch.forEach { source.apply(it) }
                    val unread = source.unread().takeIf { threadRoot == null }
                    source.rows(unread) to unread
                }
                // A jump given up meanwhile closed its timeline.
                if (source !== shown && source !== pending) continue
                var swapped = false
                if (source === pending) {
                    if (pendingAnchor != null && !source.holdsAnchor(pendingAnchor)) continue
                    shown?.close()
                    shown = source
                    pending = null
                    // The timeline taking over may reach back less far, so it may have history to load again.
                    swapped = true
                } else if (deciding) {
                    deciding = false
                    val jumpTarget = target
                    // Around a thread reply the SDK shows only its thread, so a read marker on one opens live, as on the Mac.
                    val around = jumpTarget != null && !source.holds(jumpTarget) &&
                        !(resume && quietly { room.loadOrFetchEvent(jumpTarget).use { it.threadRootEventId() } } != null)
                    if (around) try {
                        open(TimelineFocus.Event(checkNotNull(jumpTarget), 30u, TimelineEventFocusThreadMode.Automatic(true))) {
                            pending = it
                            pendingAnchor = null
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        // Without the history around it, the conversation still opens, live.
                        pending = null
                    }
                }
                // Opening at a message, the live rows wait while the timeline around it loads, so they never flash. Unseen,
                // those in bubbles may still prove new.
                if (pending?.focused == true && goingTo == null) {
                    visit?.laid?.values?.removeAll { it == MessageSurface.Bubble }
                    continue
                }
                val arrivedAt = goingTo.takeIf { swapped }
                // A cleared or reset timeline starts over from the live end.
                val reset = batch.any { it is TimelineDiff.Clear || it is TimelineDiff.Reset }
                val first = rows.firstOrNull { it is ConversationMessage || it is SystemNotice }?.id
                if (reset || swapped || first != oldest) { oldest = first; blankPages = 0 }
                holdsRoot = source.holds(threadRoot)
                val nextRows = withRoot(rows)
                if (threadRoot != null && nextRows.any { it is ConversationMessage && it.own && it.eventId != threadRoot }) {
                    written.add(room.id(), threadRoot)
                }
                val needsAck = initialized && !swapped && hasNewReactionOrEdit(mutableState.value.rows, nextRows)
                initialized = true
                val jumpTarget = target
                val seekTarget = jumpTarget?.takeIf {
                    threadRoot != null && view == ConversationView.Timeline && !initialThreadPaged &&
                        (mutableState.value.hasMore || reset || swapped) && !resume && !source.holds(it)
                }
                val willAutoPageThread = threadRoot != null && view == ConversationView.Timeline && !initialThreadPaged &&
                    (mutableState.value.hasMore || reset || swapped) && seekTarget == null && !holdsRoot
                if (willAutoPageThread) threadHoldingInitial = true
                if (holdsRoot) threadHoldingInitial = false
                mutableState.update {
                    val foundHighlight = it.highlight ?: target?.takeIf { id -> id == jumpTarget && !resume && source.holds(id) }
                    val stillSeeking = if (foundHighlight != null || target == null) false else it.seekingTarget || seekTarget != null
                    val stillInitial = threadHoldingInitial && (it.hasMore || reset || swapped) && !holdsRoot
                    val inPreview = stillInitial || stillSeeking
                    // Hold `[root]` (or any cached head snapshot during initial load) calm while fetching back to root
                    // or seeking a jumped-to older reply so partial newest-tail replies never flash under root.
                    val publishedRows = when {
                        stillSeeking -> listOfNotNull(this@MatrixConversation.root)
                        stillInitial && this@MatrixConversation.root != null ->
                            if (it.preview && it.rows.size > 1) it.rows else listOfNotNull(this@MatrixConversation.root)
                        else -> nextRows
                    }
                    it.copy(
                        rows = publishedRows, loading = stillSeeking && this@MatrixConversation.root == null,
                        preview = inPreview,
                        hasMore = it.hasMore || reset || swapped,
                        focused = source.focused, highlight = arrivedAt ?: foundHighlight,
                        // Reading moves the SDK's marker, but this visit's New line stays, also when the phone turns.
                        firstUnread = opening?.end.let { read -> if (read == null) unread else read.line },
                        jump = if (arrivedAt == null) it.jump else it.jump + 1, finding = it.finding.takeIf { arrivedAt == null }, landed = it.landed && arrivedAt == null,
                        startsAtUnread = it.startsAtUnread && arrivedAt == null,
                        ackToken = if (needsAck) it.ackToken + 1 else it.ackToken,
                        seekingTarget = stillSeeking,
                        unreadThreadRoots = unreadThreadRoots,
                    ).counted()
                }
                if (threadRoot == null && view == ConversationView.Timeline) {
                    scheduleThreadUnreadScan(extractThreadCandidates(nextRows), force = false)
                }
                if (threadRoot != null && view == ConversationView.Timeline && !initialThreadPaged && mutableState.value.hasMore) {
                    if (seekTarget != null) {
                        initialThreadPaged = true
                        loadOlderForTarget(seekTarget)
                    } else if (willAutoPageThread) {
                        initialThreadPaged = true
                        loadInitialThread()
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            currentCoroutineContext().ensureActive()
            stopped = true
            ready.completeExceptionally(failure)
            mutableState.update {
                it.copy(rows = if (it.preview) listOfNotNull(this@MatrixConversation.root) else it.rows,
                    loading = false, preview = false, error = "Couldn’t load this conversation.", failed = true)
            }
        } finally {
            stopped = true
            ready.completeExceptionally(CancellationException())
            updates.cancel()
        }
    }

    init {
        // Files still being prepared and a reply waiting for its copy keep the timeline and room open until they go.
        lifetime.invokeOnCompletion {
            outgoing.complete()
            outgoing.invokeOnCompletion { shown?.close(); pending?.close(); fileTimeline?.close(); room.close() }
        }
    }

    private fun configuration(focus: TimelineFocus) = TimelineConfiguration(
        focus = focus, filter = TimelineFilter.All, internalIdPrefix = "${timelineGeneration.incrementAndGet()}-", dateDividerMode = DateDividerMode.DAILY,
        trackReadReceipts = TimelineReadReceiptTracking.MESSAGE_LIKE_EVENTS, reportUtds = false,
    )

    /** [role] places the timeline before it can send its first update, which the SDK may do at once. */
    private suspend fun open(focus: TimelineFocus, role: (Source) -> Unit): Source {
        val timeline = room.timelineWithConfiguration(configuration(focus))
        val source = Source(timeline, focus is TimelineFocus.Event)
        try {
            currentCoroutineContext().ensureActive()
            role(source)
            source.handle = timeline.addListener(object : TimelineListener {
                override fun onUpdate(diff: List<TimelineDiff>) { updates.trySend(Update.Batch(source, diff)) }
            })
            currentCoroutineContext().ensureActive()
        } catch (failure: Throwable) {
            source.close()
            throw failure
        }
        return source
    }

    /**
     * Names the room's members as the device knows them, then again once the server's list is in. The SDK names senders
     * the sync left out with that list too, in their rows.
     */
    private suspend fun nameEveryone() {
        readNames()
        quietly { timeline().fetchMembers() } ?: return
        readNames()
    }

    private suspend fun readNames() {
        val avatars = mutableMapOf<String, String>()
        val names = quietly {
            room.membersNoSync().use { members ->
                buildMap<String, String> {
                    while (true) for (member in members.nextChunk(500u) ?: break) {
                        put(member.userId, member.nameOf())
                        member.avatarUrl?.let { avatars[member.userId] = it }
                    }
                }
            }
        } ?: return
        mutableState.update { if (it.names == names && it.avatars == avatars) it else it.copy(names = names, avatars = avatars) }
    }

    private suspend fun timeline(): Timeline {
        ready.await()
        return checkNotNull(shown).timeline
    }

    /** Any timeline of the room queues a file, and the one on screen shows it, so a file never waits for a slow one. */
    private suspend fun timelineForFiles(): Timeline =
        if (ready.isCompleted && !ready.isCancelled) timeline()
        else fileLock.withLock {
            fileTimeline ?: room.timelineWithConfiguration(configuration(TimelineFocus.Live(hideThreadedEvents = false)))
                .also { fileTimeline = it }
        }

    fun loadOlder(): Job = operations.launch {
            if (!afterJump() || !pageLock.tryLock()) return@launch
            try {
                caughtUp()
                if (!mutableState.value.hasMore || blankPages >= MAX_BLANK_PAGES) return@launch
                retryPage = { loadOlder() }
                mutableState.update { it.copy(loadingHistory = true, error = null) }
                do {
                    val endReached = timeline().paginateBackwards(50u)
                    currentCoroutineContext().ensureActive()
                    // Counted once it went through: a failed request says nothing about what the room holds.
                    blankPages++
                    mutableState.update { it.copy(hasMore = !endReached).counted() }
                    // A page of edits and reactions shows nothing new, so it reads on until an older message resets the count.
                    caughtUp()
                } while (!endReached && blankPages in 1 until MAX_BLANK_PAGES)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                mutableState.update { it.copy(error = "Couldn’t load older messages.") }
            } finally {
                if (lifetime.isActive) mutableState.update { it.copy(loadingHistory = false, preview = false) }
                pageLock.unlock()
            }
    }

    /**
     * Paginates a newly opened thread backwards (bounded) until its root arrives or history ends, so the reader starts
     * cleanly at the root and first reply rather than seeing a partial newest tail followed by a jump to the middle.
     */
    private fun loadInitialThread(): Job = operations.launch {
        if (!pageLock.tryLock()) return@launch
        try {
            caughtUp()
            if (!mutableState.value.hasMore || holdsRoot || blankPages >= MAX_BLANK_PAGES) return@launch
            retryPage = { loadOlder() }
            mutableState.update { it.copy(loadingHistory = true, error = null) }
            var pages = 0
            while (!holdsRoot && pages < MAX_INITIAL_THREAD_PAGES && blankPages < MAX_BLANK_PAGES) {
                val endReached = timeline().paginateBackwards(50u)
                currentCoroutineContext().ensureActive()
                pages++
                blankPages++
                mutableState.update { it.copy(hasMore = !endReached).counted() }
                caughtUp()
                if (endReached) break
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            currentCoroutineContext().ensureActive()
            mutableState.update { it.copy(error = "Couldn’t load older messages.") }
        } finally {
            threadHoldingInitial = false
            if (lifetime.isActive) {
                shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                mutableState.update { it.copy(loadingHistory = false, preview = it.seekingTarget) }
            }
            pageLock.unlock()
        }
    }

    /** Paginates a long thread backwards (bounded) until a jumped-to older reply lands or history ends. */
    private fun loadOlderForTarget(targetId: String) {
        operations.launch {
            pageLock.withLock {
                    var pages = 0
                    try {
                        caughtUp()
                        if (!mutableState.value.hasMore || target != targetId || shown?.holds(targetId) == true) return@withLock
                        retryPage = { loadOlderForTarget(targetId) }
                        mutableState.update { it.copy(loadingHistory = true, error = null) }
                        while (pages < MAX_TARGET_PAGES && target == targetId && shown?.holds(targetId) != true) {
                            val endReached = timeline().paginateBackwards(50u)
                            currentCoroutineContext().ensureActive()
                            pages++
                            mutableState.update { it.copy(hasMore = !endReached).counted() }
                            caughtUp()
                            if (endReached) break
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        currentCoroutineContext().ensureActive()
                        mutableState.update { it.copy(error = "Couldn’t load older messages.") }
                    } finally {
                        if (lifetime.isActive) {
                            val found = shown?.holds(targetId) == true
                            val errored = mutableState.value.error != null
                            if (pages >= MAX_TARGET_PAGES && !found && !errored && target == targetId) target = null
                            if (!found) shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                            mutableState.update {
                                it.copy(loading = false, loadingHistory = false, seekingTarget = false, preview = false)
                            }
                        }
                    }
            }
        }
    }

    /**
     * For a conversation opened at an older message, once the reader reaches its newest: loads newer messages, and
     * with none left turns live where the reader is, as Slack's does, so new messages arrive and it can be read again.
     * [anchor] is the oldest message on screen, which the live timeline must hold for the screen to stay put.
     */
    fun loadNewer(anchor: String?) {
        operations.launch {
            if (!afterJump() || !pageLock.tryLock()) return@launch
            try {
                val focused = shown?.takeIf { it.focused } ?: return@launch
                if (pending != null) return@launch
                retryPage = { loadNewer(anchor) }
                mutableState.update { it.copy(error = null) }
                val newest = newestEvent()
                var emptyPages = 0
                do {
                    val endReached = focused.timeline.paginateForwards(50u)
                    currentCoroutineContext().ensureActive()
                    caughtUp()
                    if (endReached) {
                        goLive(anchor ?: newestEvent())
                        return@launch
                    }
                    emptyPages++
                } while (shown === focused && newestEvent() == newest && emptyPages < MAX_BLANK_PAGES)
                if (shown === focused && newestEvent() == newest) {
                    mutableState.update { it.copy(error = "Couldn’t load newer messages.") }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                mutableState.update { it.copy(error = "Couldn’t load newer messages.") }
            } finally {
                pageLock.unlock()
            }
        }
    }

    /** Takes a conversation opened at an older message to its newest, live, as Slack's jump to recent messages does. */
    fun showNewest() {
        trip.end()
        operations.launch {
            pageLock.withLock {
                try {
                    if (shown?.focused == true && pending == null) goLive(null)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // It stays where it is, and the button is still there to try again.
                }
            }
        }
    }

    /** Opens the live timeline and shows it once it holds [anchor]; at once, with none. */
    private suspend fun goLive(anchor: String?) {
        var next: Source? = null
        try {
            open(TimelineFocus.Live(hideThreadedEvents = true)) {
                next = it
                pending = it
                pendingAnchor = anchor
            }
            // The reader is at the newest message, so a page or two back reaches the screen unless they're offline.
            var end = false
            for (attempt in 0..3) {
                caughtUp()
                if (pending !== next) return
                if (end || attempt == 3) break
                end = checkNotNull(next).timeline.paginateBackwards(100u)
            }
        } finally {
            // Given up or failed, it stays where it is and the reader reaching the newest message asks again.
            next?.takeIf { pending === it }?.let { pending = null; it.close() }
        }
    }

    /** Waits until every update already sent has been applied, so [pending] says whether the live timeline took over. */
    private suspend fun caughtUp() {
        val done = CompletableDeferred<Unit>()
        if (updates.trySend(Update.CaughtUp(done)).isSuccess) done.await()
    }

    /**
     * Keeps a thread's root as its [channel] shows it, as the Mac does: the SDK's thread timeline keeps its root as first
     * sent, since an edit to the root is an event in the channel's timeline.
     */
    suspend fun followRoot(channel: Flow<ConversationState>) {
        val id = threadRoot ?: return
        channel.filter { !it.preview }
            .map { state -> state.rows.firstOrNull { (it as? ConversationMessage)?.eventId == id } as? ConversationMessage }
            .distinctUntilChanged().collect { copy ->
                operations.launch {
                    val hadMirror = mirror != null
                    mirror = copy
                    rootSummary = copy?.thread?.replies
                    if (copy != null) root = copy.asThreadRoot()
                    if (copy == null && hadMirror) {
                        shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
                    }
                    mutableState.update { state ->
                        val nextRows = if (copy == null) state.rows else {
                            val rootIndex = state.rows.indexOfFirst { it is ConversationMessage && it.id == ROOT_KEY }
                            val current = state.rows.getOrNull(rootIndex) as? ConversationMessage
                            val edited = current?.withEdit(copy)
                            if (current != null && edited != current) state.rows.toMutableList().apply { this[rootIndex] = edited!! }
                            else state.rows
                        }
                        val updated = if (nextRows === state.rows) state else state.copy(rows = nextRows)
                        updated.counted()
                    }
                }
            }
    }

    /** A thread's state with the line under its root, from what it holds now; nothing else decides that line. */
    private fun ConversationState.counted() = if (threadRoot == null) this else copy(replies = ThreadRepliesLine.count(
        holdsRoot, rows.filterIsInstance<ConversationMessage>().filter { it.eventId != threadRoot }, rootSummary, openedCount))

    /** The thread's rows topped by its root, which keeps the channel's row so it never redraws when the thread loads it. */
    private fun withRoot(rows: List<ConversationRow>): List<ConversationRow> {
        val root = root ?: return rows
        val index = rows.indexOfFirst { (it as? ConversationMessage)?.eventId == root.eventId }
        val own = (rows.getOrNull(index) as? ConversationMessage)?.copy(id = ROOT_KEY)
        val shown = own?.let { row -> mirror?.let { row.withEdit(it) } ?: row } ?: root
        // Nothing sits above the root, as in Slack, and a reply on the root's day needs no divider under it either, so
        // the root never moves when the thread loads it.
        val rest = rows.drop(index + 1)
        val sameDay = (rest.firstOrNull() as? DayDivider)?.let { sameDay(it.timestamp, shown.timestamp) } == true
        return listOf(shown) + if (sameDay) rest.drop(1) else rest
    }

    private fun sameDay(a: Long, b: Long): Boolean {
        val zone = ZoneId.systemDefault()
        return Instant.ofEpochMilli(a).atZone(zone).toLocalDate() == Instant.ofEpochMilli(b).atZone(zone).toLocalDate()
    }

    private fun newestEvent(): String? =
        mutableState.value.rows.asReversed().firstNotNullOfOrNull { row ->
            when (row) {
                is ConversationMessage -> row.eventId
                is SystemNotice -> row.eventId
                else -> null
            }
        }

    /** False once the timeline failed to open or stopped updating, so only reopening the room can help. */
    fun retry(): Boolean {
        if (stopped || !updating.isActive) return false
        retryPage()
        return true
    }

    suspend fun send(message: ComposerMessage): Boolean {
        if (!lifetime.isActive || message.body.isBlank()) return false
        val task = operations.async {
            if (!sendLock.tryLock()) return@async false
            try {
                mutableState.update { it.copy(sending = true, sendError = null) }
                val timeline = timeline()
                val formatted = message.html?.let { FormattedBody(MessageFormat.Html, it) }
                val content = checkNotNull(timeline.createMessageContent(MessageType.Text(TextMessageContent(message.body, formatted))))
                val echo = if (message.alsoToChannel && threadRoot != null && message.target !is ComposerTarget.Edit) {
                    SentEcho.watch(room)
                } else null
                var transaction: String? = null
                fun follow(handle: SendHandle) { if (echo != null) echo.follow(handle.transactionId().also { transaction = it }) }
                try {
                    content.use { raw ->
                        raw.withMentions(Mentions(message.mentions, message.mentionsRoom)).use { outgoing ->
                            when (val target = message.target) {
                                is ComposerTarget.Reply ->
                                    timeline.sendReply(outgoing, target.eventId).use(::follow)
                                is ComposerTarget.Edit ->
                                    timeline.edit(EventOrTransactionId.EventId(target.eventId), EditedContent.RoomMessage(outgoing))
                                null -> timeline.send(outgoing).use(::follow)
                            }
                        }
                    }
                } catch (failure: Throwable) {
                    echo?.cancel()
                    throw failure
                }
                transaction?.let { id ->
                    val copy = OwedCopy(room.id(), id)
                    quietly { copies.owe(ownUserId, copy) }
                    sending.launch {
                        if (!copies.send(ownUserId, copy, room, echo, message) && lifetime.isActive) operations.launch {
                            announce("Your reply is in the thread, but it couldn’t also be sent to the conversation.")
                        }
                    }
                }
                currentCoroutineContext().ensureActive()
                // Posting reads the conversation, as in Slack, even one marked unread on this visit; an edit isn't a post.
                if (message.target !is ComposerTarget.Edit) {
                    readLock.withLock { heldUnread = false }
                    showSend()
                }
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                mutableState.update { it.copy(sendError = "Couldn’t send your message. Try again.") }
                false
            } finally {
                if (lifetime.isActive) mutableState.update { it.copy(sending = false) }
                sendLock.unlock()
            }
        }
        return try { task.await() } finally { task.cancel() }
    }

    /** Brings what the reader just sent into view; a message sent from an older place goes to the present, as in Slack. */
    private fun showSend() {
        mutableState.update { it.copy(sendToShow = true) }
        if (shown?.focused == true) operations.launch {
            pageLock.withLock {
                try {
                    if (shown?.focused == true && pending == null) goLive(null)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // The message is queued either way; reaching the newest one turns live later.
                }
            }
        }
    }

    /** The screen shows the newest messages, what the reader sent among them. */
    fun sendShown() = mutableState.update { it.copy(sendToShow = false) }

    fun landed() = mutableState.update { it.copy(landed = true) }

    /** Resumes the original send rather than sending again, so a message never goes out twice. */
    fun retrySend(message: ConversationMessage) = unsent(message) { timeline, id ->
        if (message.queuePaused) room.enableSendQueue(true) else timeline.retrySend(id, SendTarget.Event)
    }

    fun deleteUnsent(message: ConversationMessage) = unsent(message) { timeline, id -> timeline.abortSend(id, SendTarget.Event) }

    /** Adds the reaction, or takes back your own, then calls [onAdded] if it added one. */
    fun react(message: ConversationMessage, key: String, onAdded: () -> Unit) {
        val id = EventOrTransactionId.EventId(message.eventId ?: return)
        operations.launch {
            when (quietly { timeline().toggleReaction(id, key) }) {
                true -> onAdded()
                false -> Unit
                null -> announce("Couldn’t update your reaction.")
            }
        }
    }

    /** Pins the message to the room, or with [pin] false unpins it. */
    fun pin(message: ConversationMessage, pin: Boolean) {
        val id = message.eventId ?: return
        operations.launch {
            val timeline = quietly { timeline() } ?: return@launch
            if (quietly { if (pin) timeline.pinEvent(id) else timeline.unpinEvent(id) } == null) {
                announce(if (pin) "Couldn’t pin this message." else "Couldn’t unpin this message.")
            }
        }
    }

    fun delete(message: ConversationMessage) {
        val id = EventOrTransactionId.EventId(message.eventId ?: return)
        operations.launch {
            // A failed redaction leaves the message, so its sheet offers Delete again.
            if (quietly { timeline().redactEvent(id, null) } == null) announce("Couldn’t delete this message.")
        }
    }

    /** Replaces your media's caption, or with null removes it, keeping the file as it is. */
    fun editCaption(message: ConversationMessage, caption: String?) {
        val id = EventOrTransactionId.EventId(message.eventId ?: return)
        operations.launch {
            if (quietly { timeline().edit(id, EditedContent.MediaCaption(caption, null, Mentions(emptyList(), false))) } == null)
                announce("Couldn’t change the caption.")
        }
    }

    /** Sends the files picked with the system's pickers; the outbox keeps them until the send queue has them. */
    fun attach(uris: List<Uri>) {
        val outbox = outbox ?: return
        trip.end()
        sending.launch {
            val picks = quietly { outbox.pick(ownUserId, room.id(), threadRoot, uris) } ?: return@launch announce("Couldn’t send this file.")
            queueInTurn(picks.map { pick -> {
                try { outbox.prepare(pick) } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    // Said here and now, so it doesn't go later.
                    pick.folder.deleteRecursively()
                    throw failure
                }
            } })
        }
    }

    /** Prepares and sends each in turn, so they arrive in the order picked, even once the conversation has closed. */
    internal fun sendAttachments(attachments: List<suspend () -> OutgoingAttachment>) {
        trip.end()
        sending.launch { queueInTurn(attachments) }
    }

    private suspend fun queueInTurn(attachments: List<suspend () -> OutgoingAttachment>) =
        if (outbox == null) queueFiles(attachments) else outbox.inTurn(room.id()) { queueFiles(attachments) }

    private suspend fun queueFiles(attachments: List<suspend () -> OutgoingAttachment>) {
        for (prepare in attachments) {
            val sent = quietly {
                val attachment = prepare()
                val queued = runCatching { timelineForFiles().queue(attachment, threadRoot) }
                // A session that ended first leaves the file for when it is back.
                if (queued.exceptionOrNull() !is CancellationException) java.io.File(attachment.path).parentFile?.deleteRecursively()
                queued.getOrThrow()
            }
            if (!lifetime.isActive) continue
            if (sent == null) announce("Couldn’t send this file.") else showSend()
        }
    }

    /**
     * What a forward copies: the message as it reads now, edits included, when it is text, a notice, an emote, an image
     * or a file, as on the Mac; null for anything else or a message that can't be read.
     */
    suspend fun forwardable(message: ConversationMessage): MessageType? {
        if (!lifetime.isActive) return null
        val id = message.eventId ?: return null
        val task = operations.async {
            val event = quietly { timeline().getEventTimelineItemByEventId(id) } ?: return@async null
            // A pending edit or delete could change what goes, so it waits for it, as on the Mac.
            if (!event.isRemote || event.editSendState?.let { it is EventSendState.Sent } == false || event.redactionSendState != null) {
                return@async null
            }
            val type = ((event.content as? TimelineItemContent.MsgLike)?.content?.kind as? MsgLikeKind.Message)?.content?.msgType
            type?.takeIf {
                it is MessageType.Text || it is MessageType.Notice || it is MessageType.Emote || it is MessageType.Image ||
                    it is MessageType.File || it is MessageType.Video || it is MessageType.Audio
            }
        }
        return try { task.await() } finally { task.cancel() }
    }

    /** By reply event ID, so a copy scrolled back into view names its thread at once. */
    private val origins = java.util.concurrent.ConcurrentHashMap<String, ThreadOrigin>()

    /**
     * The thread [replyId] is in, by its first message, which a channel's copy of that reply names; null when the reply
     * isn't in a thread or can't be read.
     */
    suspend fun threadOrigin(replyId: String): ThreadOrigin? = origins[replyId] ?: withContext(work) {
        quietly {
            val rootId = room.loadOrFetchEvent(replyId).use { it.threadRootEventId() } ?: return@quietly null
            val loaded = mutableState.value.rows.firstOrNull { (it as? ConversationMessage)?.eventId == rootId } as? ConversationMessage
            val root = loaded?.let { Shown(it.kind, it.body, it.formattedBody) } ?: room.timelineWithConfiguration(TimelineConfiguration(
                // Opened at the root alone, as the Mac's preview is, so an edit shows as it reads now.
                focus = TimelineFocus.Event(rootId, 0u, TimelineEventFocusThreadMode.Automatic(false)), filter = TimelineFilter.All,
                internalIdPrefix = null, dateDividerMode = DateDividerMode.DAILY,
                trackReadReceipts = TimelineReadReceiptTracking.DISABLED, reportUtds = false,
            )).use { timeline ->
                (timeline.getEventTimelineItemByEventId(rootId).content as? TimelineItemContent.MsgLike)?.content?.kind?.let(::shown)
            } ?: return@quietly null
            ThreadOrigin(rootId, oneLine(root))
        }?.also { origins[replyId] = it }
    }

    suspend fun link(message: ConversationMessage): String? {
        val id = message.eventId ?: return null
        return withContext(work) { quietly { room.matrixToEventPermalink(id) } }
    }

    /**
     * Says why a message came back when its deletion or edit, refused by the server, was cancelled out of the send
     * queue, if the message is shown here; a reaction goes back quietly.
     */
    fun refused(changes: List<RefusedChange>) {
        if (!lifetime.isActive) return
        val roomId = room.id()
        val shown = mutableState.value.rows.mapNotNullTo(HashSet()) { (it as? ConversationMessage)?.eventId }
        val change = changes.lastOrNull { it.kind != RefusedChangeKind.REACTION && it.roomId == roomId && it.eventId in shown } ?: return
        operations.launch {
            announce(if (change.kind == RefusedChangeKind.REDACTION) "Couldn’t delete this message." else "Couldn’t edit this message.")
        }
    }

    private suspend fun announce(notice: String) {
        mutableState.update { it.copy(notice = notice) }
        delay(NOTICE_MILLIS)
        mutableState.update { if (it.notice == notice) it.copy(notice = null) else it }
    }

    private fun unsent(message: ConversationMessage, action: suspend (Timeline, EventOrTransactionId) -> Unit) {
        val id = EventOrTransactionId.TransactionId(message.transactionId ?: return)
        operations.launch {
            // A failed attempt leaves the row failed, so its menu offers the action again.
            runCatching { action(timeline(), id) }.onFailure { if (it is CancellationException) throw it }
        }
    }

    /**
     * Reads the conversation to its newest message, [eventId], if it is [seen]; what the conversation opened with is read
     * first. [onRead] hears how far that went: to the message, or the newest reaction shown when it was read.
     */
    suspend fun markRead(eventId: String, seen: Boolean = true, onRead: (throughTimestamp: Long) -> Unit = {}): Boolean {
        val opens = opening?.takeUnless { it.done }
        if (!lifetime.isActive || !seen && opens == null) return false
        // As the reader saw it: an edit or a reaction after this, or marking the channel unread, keeps it unread.
        val token = mutableState.value.ackToken
        val raised = unreadFlag.raised
        val messages = mutableState.value.rows.filterIsInstance<ConversationMessage>()
        val message = messages.lastOrNull { it.eventId == eventId } ?: return false
        val newest = ReadEnd(eventId, maxOf(message.timestamp, messages.maxOf { row -> row.reactions.maxOfOrNull { it.newestAt } ?: 0 }), token)
        // Goes on without its caller, so leaving the conversation doesn't leave what was read unread.
        val through = operations.async {
            var opened = seen && opens != null && readOpened(opens, newest, raised) == true
            // Seen, it is read on its own, even while reading what the conversation opened with keeps failing.
            if (seen && retrying { sendRead(eventId, token, raised) }) {
                opens?.done = true
                return@async newest.through
            }
            if (opens != null && !opens.done) opened = retrying { readOpened(opens, newest, raised) }
            if (opened) opens?.end?.through else null
        }.await() ?: return false
        onRead(through)
        return true
    }

    /** [send] answers null when the network lost it. */
    private suspend fun retrying(send: suspend () -> Boolean?): Boolean {
        for (wait in READ_RETRY_MILLIS) {
            send()?.let { return it }
            delay(wait)
        }
        return send() ?: false
    }

    /** Null when the network lost it; [newest] is the newest message on screen as this read began. */
    private suspend fun readOpened(opening: Opening, newest: ReadEnd, raised: Int): Boolean? = readLock.withLock {
        if (opening.done) return@withLock true
        var live: Timeline? = null
        try {
            var timeline = timeline()
            caughtUp()
            if (!lifetime.isActive) return@withLock false
            if (!ReadState.reads(opening = true, seen = false, encrypted = false, markedUnread = heldUnread || raised != unreadFlag.raised)) {
                opening.done = true
                return@withLock false
            }
            var last = newest
            // Opened around an older message, these rows may end before the conversation does.
            if (shown?.focused == true) {
                timeline = room.timelineWithConfiguration(configuration(TimelineFocus.Live(hideThreadedEvents = true))).also { live = it }
                val item = timeline.events().lastOrNull { it.isRemote && it.content is TimelineItemContent.MsgLike } ?: return@withLock null
                val id = (item.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId ?: return@withLock null
                last = newest.copy(eventId = id, through = maxOf(newest.through, item.timestamp.toLong()))
            }
            val end = opening.end ?: last.copy(latestEventId = timeline.latestEventId() ?: last.eventId, line = mutableState.value.firstUnread)
                .also { opening.end = it }
            // As [sendRead] does, but on what was the latest event then: what came since waits to be seen.
            timeline.sendReadReceipt(ReceiptType.READ, end.latestEventId)
            currentCoroutineContext().ensureActive()
            timeline.sendReadReceipt(ReceiptType.FULLY_READ, end.eventId)
            currentCoroutineContext().ensureActive()
            val lowered = unreadFlag.lower(room, raised)
            opening.done = true
            if (lowered) lastRead = end.eventId to end.token
            lowered
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } finally {
            live?.close()
        }
    }

    /** Null when the network lost it; [token] and [raised] are the conversation's when the message was seen. */
    private suspend fun sendRead(eventId: String, token: Int, raised: Int): Boolean? = readLock.withLock {
        try {
            val timeline = timeline()
            // Drain already-queued SDK diffs so a newly arrived undecrypted message isn't marked read prematurely.
            caughtUp()
            if (heldUnread || threadRoot == null && raised != unreadFlag.raised || token != mutableState.value.ackToken || !isLatestRemote(eventId)) {
                return@withLock false
            }
            if (lastRead == eventId to token) return@withLock true
            // On the timeline's latest event, not the message: the SDK never points a receipt at your own
            // message, so after one the server would still count what others added to it, a reaction say, as
            // unread. A thread's timeline sends this for the thread; the channel's marker and unread flag stay.
            timeline.markAsRead(ReceiptType.READ)
            currentCoroutineContext().ensureActive()
            if (!isLatestRemote(eventId)) return@withLock false
            if (threadRoot != null) { lastRead = eventId to token; return@withLock true }
            timeline.sendReadReceipt(ReceiptType.FULLY_READ, eventId)
            currentCoroutineContext().ensureActive()
            if (!isLatestRemote(eventId)) return@withLock false
            if (!unreadFlag.lower(room, raised)) return@withLock false
            currentCoroutineContext().ensureActive()
            if (!isLatestRemote(eventId)) return@withLock false
            lastRead = eventId to token
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Marks the conversation unread, as Slack's Mark unread on a message does. Matrix can't move the fully-read marker
     * back, so it sets the room's unread flag; while the conversation stays open, its newest message doesn't read it again.
     */
    /** Clears per-visit jump/unread state when parking a conversation in cache so Frame 1 of reuse never flashes it. */
    internal fun clearVisit() {
        target = null
        visitCleared = true
        // Armed here and not by [revisit], which may come after the next visit has read it.
        opening = Opening().takeIf { threadRoot == null }
        forgetLine()
        mutableState.update { it.copy(highlight = null, startsAtUnread = false, landed = false, seekingTarget = false) }
        operations.launch { readLock.withLock { heldUnread = false; lastRead = null } }
        // Not while it still slides away in front of the reader.
        leaving = operations.launch { delay(LEAVING_MILLIS); layAgain(null) }
    }

    fun present(now: Boolean) { present = now }

    fun watching(now: Boolean) {
        if (now || watching) beenBack = true
        watching = now
    }

    /** The app was hidden for [away]. After more than a moment that opens the conversation anew for what its messages lie on. */
    fun returned(away: Duration) {
        returnedAt = clock()
        if (away.inWholeMilliseconds < JUST_SENT_MILLIS) return
        // A thread has no read marker, so in one all that was sent meanwhile is new.
        val next = Visit(if (threadRoot == null) returnedAt else returnedAt - away.inWholeMilliseconds)
        operations.launch { if (visit != null) layAgain(next) }
    }

    private fun layAgain(next: Visit?) {
        visit = next
        shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
    }

    /**
     * Coming back to this conversation kept open: last visit's jump, its start at the New line and any Mark unread hold
     * stay behind, so it opens where the reader left it and reads as usual.
     */
    fun revisit(root: ConversationMessage? = null, openedWith: Int? = null, listedRoot: Boolean = false) {
        target = null
        if (anchor != null) forgetLine()
        val left = leaving
        val next = Visit(clock())
        // Back before it was gone, the visit goes on. On the thread that ends the visit, so they can't cross.
        operations.launch { if (left?.isActive == true) left.cancel() else layAgain(next) }
        val needsReset = !visitCleared
        visitCleared = false
        val nextRoot = root?.asThreadRoot()
        if (threadRoot != null) {
            if (nextRoot != null) {
                this.root = nextRoot
                mirror = nextRoot.takeUnless { listedRoot }
                rootSummary = root.thread?.replies
            } else if (listedRoot) {
                mirror = null
            }
            openedCount = openedWith
        }
        mutableState.update { state ->
            val applyRoot = threadRoot != null && nextRoot != null && (!listedRoot || !holdsRoot)
            val updatedRows = if (applyRoot) {
                val rootIndex = state.rows.indexOfFirst { it is ConversationMessage && it.id == ROOT_KEY }
                val current = state.rows.getOrNull(rootIndex) as? ConversationMessage
                val merged = current?.withEdit(nextRoot)
                if (current != null && merged != null && merged != current) state.rows.toMutableList().apply { this[rootIndex] = merged }
                else state.rows
            } else state.rows
            state.copy(rows = updatedRows, highlight = null, startsAtUnread = false, landed = false, seekingTarget = false).counted()
        }
        if (needsReset) operations.launch { readLock.withLock { heldUnread = false; lastRead = null } }
        if (threadRoot == null && view == ConversationView.Timeline) updates.trySend(Update.RefreshThreadUnread)
        operations.launch {
            val direct = quietly { room.isDirect() } ?: return@launch
            if (direct != lastSdkDirect || direct != isDirect) {
                lastSdkDirect = direct
                isDirect = direct
                shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
            }
        }
    }

    /** Reconciles direct-message classification when room summary metadata changes while this timeline stays open. */
    fun setDirect(direct: Boolean) {
        if (!lifetime.isActive) return
        operations.launch {
            if (isDirect == direct) return@launch
            isDirect = direct
            shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
        }
    }

    /** Highlights [eventId] where it is when the live rows on screen hold it, so a jump within the conversation doesn't reload it. */
    fun show(eventId: String): Boolean {
        var matched = false
        mutableState.update { state ->
            if (state.loading || state.preview || state.rows.none { (it as? ConversationMessage)?.eventId == eventId }) {
                matched = false
                state
            } else {
                matched = true
                state.copy(highlight = eventId, jump = state.jump + 1, finding = null, startsAtUnread = false, landed = false)
            }
        }
        return matched
    }

    /**
     * Takes the open conversation to [eventId], highlighted: where it is when the rows hold it, else once what is around
     * it has loaded, and until then what is on screen stays. False when nothing is loaded yet to stay on.
     */
    fun goTo(eventId: String): Boolean {
        trip.end()
        if (show(eventId)) return true
        val state = mutableState.value
        if (stopped || view != ConversationView.Timeline || state.loading || state.preview || state.failed || state.seekingTarget) return false
        val load = operations.launch(start = CoroutineStart.LAZY) {
            val found = try {
                pageLock.withLock { if (threadRoot == null) goAround(eventId) else findReply(eventId) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                false
            }
            if (found) return@launch
            currentCoroutineContext().ensureActive()
            mutableState.update { it.copy(finding = null) }
            // On its own, so the next jump doesn't leave the notice up.
            operations.launch { announce("Couldn’t open this message.") }
        }
        finding = load
        trip.start(load, this, eventId)
        return true
    }

    /** Shows that the reader is on the way to [eventId] while [trip] looks it up or loads it, and with null no longer. */
    internal fun looksFor(eventId: String?) = mutableState.update { it.copy(finding = eventId) }

    /** Waits out a jump still loading. False when it went elsewhere, where a page asked for here isn't wanted. */
    private suspend fun afterJump(): Boolean {
        val here = shown
        while (true) (finding?.takeUnless { it.isCompleted } ?: return shown === here).join()
    }

    /** Swaps in the timeline around [eventId] once it holds it. */
    private suspend fun goAround(eventId: String): Boolean {
        var next: Source? = null
        try {
            open(TimelineFocus.Event(eventId, 30u, TimelineEventFocusThreadMode.Automatic(true))) {
                next = it
                pending = it
                pendingAnchor = eventId
                goingTo = eventId
            }
            caughtUp()
            return pending !== next
        } finally {
            goingTo = null
            next?.takeIf { pending === it }?.let { pending = null; it.close() }
        }
    }

    /** Loads a thread's older replies until [eventId] is among them. */
    private suspend fun findReply(eventId: String): Boolean {
        var pages = 0
        while (shown?.holds(eventId) != true && mutableState.value.hasMore && pages++ < MAX_TARGET_PAGES) {
            val endReached = timeline().paginateBackwards(50u)
            currentCoroutineContext().ensureActive()
            mutableState.update { it.copy(hasMore = !endReached).counted() }
            caughtUp()
        }
        return show(eventId)
    }

    suspend fun markUnread(): Boolean {
        if (!lifetime.isActive) return false
        val task = operations.async {
            // After any read already under way, so that read can't clear the flag.
            val marked = readLock.withLock { (quietly { unreadFlag.raise(room) } != null).also { heldUnread = it } }
            if (!marked) operations.launch { announce("Couldn’t mark this conversation unread.") }
            marked
        }
        return try { task.await() } finally { task.cancel() }
    }

    /**
     * Sends a forward-only targeted `ReceiptType.READ` for a visible, decrypted message (e.g. jumped to from Activity,
     * including focused or mid-scroll timelines). Returns true if already covered on the server or sent successfully,
     * and false if blocked by guards, undecrypted state, edit-mention, unknown existing receipt order, or network error.
     */
    suspend fun acknowledgeSeen(eventId: String, timestampMs: Long? = null, isEditMention: Boolean = false): Boolean {
        if (!lifetime.isActive || isEditMention) return false
        if (threadRoot != null && eventId == threadRoot) return false
        val task = operations.async {
            readLock.withLock {
                try {
                    val timeline = timeline()
                    caughtUp()
                    if (!lifetime.isActive || heldUnread) return@withLock false
                    val rows = mutableState.value.rows
                    val row = rows.firstOrNull { (it as? ConversationMessage)?.eventId == eventId } as? ConversationMessage
                        ?: return@withLock false
                    // Skip own messages: the SDK redirects public receipts on own events to the preceding remote event,
                    // which could be an undecrypted message or the thread root.
                    if (row.own || row.senderId == ownUserId) return@withLock false
                    if (row.sendState != MessageSendState.Sent || row.kind == MessageKind.Encrypted) return@withLock false
                    val itemMs = timestampMs ?: row.timestamp
                    when (decideTargetedReceipt(eventId, itemMs, rows)) {
                        TargetedReceiptDecision.AlreadyCovered -> true
                        TargetedReceiptDecision.UnknownOrder -> false
                        TargetedReceiptDecision.Send -> {
                            currentCoroutineContext().ensureActive()
                            if (!lifetime.isActive || heldUnread) return@withLock false
                            val refreshed = mutableState.value.rows.firstOrNull { (it as? ConversationMessage)?.eventId == eventId }
                                as? ConversationMessage ?: return@withLock false
                            if (refreshed.own || refreshed.senderId == ownUserId ||
                                refreshed.sendState != MessageSendState.Sent || refreshed.kind == MessageKind.Encrypted
                            ) {
                                return@withLock false
                            }
                            timeline.sendReadReceipt(ReceiptType.READ, eventId)
                            true
                        }
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    false
                }
            }
        }
        return task.await()
    }

    private enum class TargetedReceiptDecision { Send, AlreadyCovered, UnknownOrder }

    private suspend fun decideTargetedReceipt(eventId: String, itemMs: Long, rows: List<ConversationRow>): TargetedReceiptDecision {
        val me = ownUserId
        val indexByEventId = HashMap<String, Int>()
        var order = 0
        for (row in rows) {
            val id = (row as? ConversationMessage)?.eventId ?: continue
            indexByEventId[id] = order++
        }
        val targetIndex = indexByEventId[eventId]
        val scopes = if (threadRoot != null) {
            listOf(ReceiptThread.Unthreaded, ReceiptThread.Thread(threadRoot))
        } else {
            listOf(ReceiptThread.Unthreaded, ReceiptThread.Main)
        }
        val attempted = HashSet<String>()
        var hadUnknownOrder = false
        for (scope in scopes) {
            for (type in RECEIPT_TYPES) {
                val receipt = try {
                    room.loadUserReceipt(type, scope, me)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // Distinguish a lookup failure from an absent receipt so we fail closed instead of moving backwards.
                    hadUnknownOrder = true
                    continue
                } ?: continue
                if (receipt.eventId == eventId) return TargetedReceiptDecision.AlreadyCovered
                val receiptIndex = indexByEventId[receipt.eventId]
                if (targetIndex != null && receiptIndex != null) {
                    if (receiptIndex >= targetIndex) return TargetedReceiptDecision.AlreadyCovered
                    continue
                }
                val ts = resolvedReceiptTimestamp(receipt.eventId, attempted)
                if (ts == null) {
                    hadUnknownOrder = true
                    continue
                }
                if (ts >= itemMs) return TargetedReceiptDecision.AlreadyCovered
            }
        }
        return if (hadUnknownOrder) TargetedReceiptDecision.UnknownOrder else TargetedReceiptDecision.Send
    }

    /** A timeline opened at an older message isn't the newest, and an undecrypted message isn't readable yet. */
    private fun isLatestRemote(eventId: String): Boolean {
        if (!lifetime.isActive) return false
        val rows = mutableState.value.rows
        val newest = rows.asReversed().firstOrNull { (it as? ConversationMessage)?.eventId != null } as? ConversationMessage
        if (newest?.eventId != eventId) return false
        if (!ReadState.reads(opening = false, seen = shown?.focused != true, newest.kind == MessageKind.Encrypted, heldUnread)) return false
        val rootId = threadRoot ?: return true
        // Without a decrypted remote reply from someone else, Matrix's thread markAsRead targets the root and returns 400.
        return rows.any {
            it is ConversationMessage && it.eventId != null && it.eventId != rootId &&
                !it.own && it.senderId != ownUserId &&
                it.sendState == MessageSendState.Sent && it.kind != MessageKind.Encrypted
        }
    }

    /** True only when an existing message gained a reaction from someone else or a non-own edit. */
    private fun hasNewReactionOrEdit(previous: List<ConversationRow>, next: List<ConversationRow>): Boolean {
        val before = previous.mapNotNull { (it as? ConversationMessage)?.takeIf { m -> m.eventId != null } }
            .associateBy { it.eventId!! }
        if (before.isEmpty()) return false
        for (row in next) {
            val after = row as? ConversationMessage ?: continue
            val prev = before[after.eventId ?: continue] ?: continue
            if (hasAddedOtherReaction(prev.reactions, after.reactions)) return true
            if (!after.own && prev.kind != MessageKind.Encrypted && after.kind != MessageKind.Encrypted &&
                after.kind != MessageKind.Deleted &&
                (after.edited != prev.edited || after.body != prev.body || after.formattedBody != prev.formattedBody ||
                    after.attachment != prev.attachment)) return true
        }
        return false
    }

    private fun hasAddedOtherReaction(previous: List<MessageReaction>, next: List<MessageReaction>): Boolean {
        val beforeByKey = previous.associateBy { it.key }
        for (reaction in next) {
            val prev = beforeByKey[reaction.key]
            val prevOthers = prev?.senders?.filterTo(HashSet()) { it != ownUserId }.orEmpty()
            if (reaction.senders.any { it != ownUserId && it !in prevOthers }) return true
        }
        return false
    }

    /** Snapshots each visible thread root's latest reply metadata before an async mark-room-read starts. */
    fun snapshotThreads(): Map<String, Pair<String?, Long>> = buildMap {
        for (row in mutableState.value.rows) {
            val message = row as? ConversationMessage ?: continue
            val rootId = message.eventId ?: continue
            val thread = message.shownThread ?: continue
            val at = thread.lastReplyAt ?: continue
            put(rootId, thread.lastReplyEventId to at)
        }
    }

    /** Clears [rootId]'s unread indicator in this channel immediately after the thread is marked read. */
    fun markLocalThreadRead(rootId: String, eventId: String? = null, atMs: Long? = null) {
        if (!lifetime.isActive || threadRoot != null) return
        updates.trySend(Update.LocalThreadRead(rootId, eventId, atMs))
    }

    /** Clears unread indicators for snapshotted threads in this channel when the room is marked read. */
    fun markAllLocalThreadsRead(snapshot: Map<String, Pair<String?, Long>>? = null) {
        if (!lifetime.isActive || threadRoot != null) return
        updates.trySend(Update.LocalRoomThreadsRead(snapshot))
    }

    /** Re-checks server read receipts for this channel's thread summaries (e.g. after cross-device reads). */
    fun refreshThreadUnread() {
        if (!lifetime.isActive || threadRoot != null || view != ConversationView.Timeline) return
        updates.trySend(Update.RefreshThreadUnread)
    }

    private fun extractThreadCandidates(rows: List<ConversationRow>): Map<String, ThreadCandidate> = buildMap {
        for (row in rows) {
            val message = row as? ConversationMessage ?: continue
            val rootId = message.eventId ?: continue
            val thread = message.shownThread ?: continue
            val at = thread.lastReplyAt ?: continue
            val sender = thread.lastReplySenderId ?: continue
            put(rootId, ThreadCandidate(message.own, sender, at, thread.lastReplyEventId))
        }
    }

    private fun scheduleThreadUnreadScan(candidates: Map<String, ThreadCandidate>, force: Boolean) {
        if (!force && candidates == lastScannedThreads) return
        lastScannedThreads = candidates
        for ((rootId, candidate) in candidates) if (candidate.senderId == ownUserId) written.add(room.id(), rootId)
        val relevant = candidates.filterValues { it.senderId != ownUserId }
        if (relevant.isEmpty()) {
            threadUnreadGeneration.incrementAndGet()
            threadScanJob?.cancel()
            threadScanJob = null
            if (unreadThreadRoots.isNotEmpty()) {
                unreadThreadRoots = emptySet()
                shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
            }
            return
        }
        val gen = threadUnreadGeneration.incrementAndGet()
        threadScanJob?.cancel()
        threadScanJob = operations.launch(work) {
            val unread = computeUnreadThreadRoots(relevant)
            currentCoroutineContext().ensureActive()
            updates.trySend(Update.ThreadUnread(gen, unread))
        }
    }

    private suspend fun computeUnreadThreadRoots(candidates: Map<String, ThreadCandidate>): Set<String> {
        val me = ownUserId
        val attempted = HashSet<String>()
        suspend fun loadReceipts(thread: ReceiptThread): Pair<List<String>, List<Long>> {
            val ids = ArrayList<String>(2)
            val times = ArrayList<Long>(2)
            for (type in RECEIPT_TYPES) {
                val receipt = quietly { room.loadUserReceipt(type, thread, me) } ?: continue
                ids += receipt.eventId
                resolvedReceiptTimestamp(receipt.eventId, attempted)?.let(times::add)
            }
            return ids to times
        }
        val (unthreadedIds, unthreadedTimes) = loadReceipts(ReceiptThread.Unthreaded)
        val unread = HashSet<String>()
        for ((rootId, candidate) in candidates) {
            currentCoroutineContext().ensureActive()
            val local = localReadThreads[rootId]
            if (!ThreadUnreadPolicy.isSummaryUnread(
                    candidate.senderId, candidate.lastReplyAt, candidate.lastReplyEventId, me,
                    unthreadedIds.toSet(), unthreadedTimes, local?.first, local?.second,
                )
            ) continue
            val (threadIds, threadTimes) = loadReceipts(ReceiptThread.Thread(rootId))
            // A thread you're not in stays quiet, as the Threads list leaves it out.
            if (!candidate.ownRoot && threadIds.isEmpty() && !written.contains(room.id(), rootId)) continue
            if (ThreadUnreadPolicy.isSummaryUnread(
                    candidate.senderId, candidate.lastReplyAt, candidate.lastReplyEventId, me,
                    (unthreadedIds + threadIds).toSet(), unthreadedTimes + threadTimes, local?.first, local?.second,
                )
            ) unread += rootId
        }
        return unread
    }

    /** Resolves a receipt target event's server origin timestamp; never falls back to client receipt wall-clock time. */
    private suspend fun resolvedReceiptTimestamp(eventId: String, attempted: MutableSet<String>): Long? {
        receiptEventTimestamps[eventId]?.let { return it }
        if (!attempted.add(eventId)) return null
        val ts = quietly { room.loadOrFetchEvent(eventId).use { it.timestamp() } }
            ?.coerceAtMost(Long.MAX_VALUE.toULong())?.toLong() ?: return null
        receiptEventTimestamps[eventId] = ts
        return ts
    }

    suspend fun close() { lifetime.cancelAndJoin() }

    private fun Source.apply(diff: TimelineDiff) = items.applyDiff(diff) { row(it) }

    private suspend fun countThreads() {
        val list = quietly { room.threadListService() } ?: return
        try {
            quietly { list.paginate() } ?: return
            val items = list.items()
            serverThreads = try {
                items.associate { thread ->
                    val latest = thread.latestEvent
                    thread.rootEvent.eventId to MessageThread(
                        replies = thread.numReplies.coerceAtMost(Int.MAX_VALUE.toUInt()).toInt(),
                        lastReplier = latest?.let { it.senderProfile.nameOf(it.sender) },
                        lastReplyAt = latest?.timestamp?.coerceAtMost(Long.MAX_VALUE.toULong())?.toLong(),
                        lastReplierAvatarUrl = (latest?.senderProfile as? ProfileDetails.Ready)?.avatarUrl,
                        lastReplySenderId = latest?.sender,
                        lastReplyEventId = latest?.eventId,
                    )
                }
            } finally {
                items.forEach { it.destroy() }
            }
            // An empty batch maps the rows again, now with the server's counts.
            shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
        } finally {
            list.close()
        }
    }

    /**
     * The visible rows, each message grouped under the one before it when the same sender sent it soon after. A day
     * divider shows only above a message, as on the Mac, since the SDK also starts days that hold only hidden events.
     */
    private fun Source.rows(unread: String?): List<ConversationRow> {
        val rows = ArrayList<ConversationRow>(items.size)
        val visit = visit ?: Visit(Long.MAX_VALUE)
        if (visit.unread == null && unread != null) visit.unread = items.firstNotNullOfOrNull { item ->
            (item as? ConversationMessage)?.takeIf { it.eventId == unread }?.let { unread to it.timestamp }
        }
        val place = visit.unread
        // Once the reader has seen the newest and left, the next to come is what's new, and the sheets before it go.
        if (items.any { it is ConversationMessage && it.arrives(visit) }) {
            if (beenBack && !present) visit.laid.replaceAll { _, _ -> MessageSurface.Bubble }
            beenBack = false
        }
        val from = items.indexOfFirst { place != null && (it as? ConversationMessage)?.eventId == place.first }
        val readers = SeenPolicy.readers(items.mapNotNull { (it as? ConversationMessage)?.run { Triple(id, senderId, readBy) } },
            ownUserId.orEmpty())
        var previous: ConversationMessage? = null
        var divider: DayDivider? = null
        for (index in items.indices) {
            val row = items[index] as? ConversationRow ?: continue
            when (row) {
                is DayDivider -> {
                    divider = row
                    previous = null
                    continue
                }
                is SystemNotice -> {
                    if (isDirect != false) continue
                    divider?.let(rows::add)
                    divider = null
                    rows.add(row)
                    previous = null
                    continue
                }
                // Only the screen puts photos together.
                is PhotoRun -> continue
                is ConversationMessage -> Unit
            }
            divider?.let(rows::add)
            divider = null
            // Without the first unread message, as when the newest ones load far below it, its time tells.
            val after = place != null && if (from >= 0) index >= from else row.timestamp >= place.second
            val laid = lay(row, visit, after)
            // A sheet holds its sender's name itself, so the next bubble says it again; also once it is deleted, so nothing moves.
            val grouped = laid?.sheet != true && previous?.let { it.laid?.sheet != true && groupsUnder(it, row) } == true
            val seen = !readers[row.id].isNullOrEmpty()
            val rootId = row.eventId
            val threadUnread = rootId != null && rootId in unreadThreadRoots
            val listed = rootId?.let(serverThreads::get)?.let { if (it.unread == threadUnread) it else it.copy(unread = threadUnread) }
            val ownThread = row.thread?.let { if (it.unread == threadUnread) it else it.copy(unread = threadUnread) }
            // A quote never stays blank: one the SDK stopped loading says it is unavailable, as on the Mac.
            val quote = row.replyTo?.takeIf { it.state == ReplyPreview.State.Loading && row.eventId in unanswered }
                ?.copy(state = ReplyPreview.State.Unavailable) ?: row.replyTo
            // Stored back, so an unchanged row stays the same object in the next batch.
            val current = if (row.grouped == grouped && row.seen == seen && row.thread == ownThread &&
                row.listedThread == listed && row.replyTo == quote && row.laid == laid) row
                else row.copy(laid = laid, grouped = grouped, seen = seen, thread = ownThread, listedThread = listed, replyTo = quote).also { items[index] = it; it.runs }
            rows.add(current)
            previous = current
        }
        return rows
    }

    private fun ConversationMessage.arrives(visit: Visit) =
        !own && timestamp > visit.since && !seenAsItComes() && eventId != null && eventId !in visit.laid &&
            MessageSurface.of(this, true, ownUserId) != null

    /** One sent a while ago, as after the app was hidden or had no network, came past the reader too. */
    private fun ConversationMessage.seenAsItComes() =
        watching && timestamp >= returnedAt && clock() - timestamp < JUST_SENT_MILLIS

    private fun lay(row: ConversationMessage, visit: Visit, after: Boolean): MessageSurface? {
        val id = row.eventId ?: return null
        if (id == threadRoot) return MessageSurface.Bubble
        // Turning warm or into a sheet once shown would break its lines anew.
        val new = if (row.timestamp > visit.since) !row.seenAsItComes() else after
        return visit.laid[id] ?: MessageSurface.of(row, new, ownUserId)?.also { visit.laid[id] = it }
    }

    private fun Source.unread(): String? = UnreadLine.first(items.map {
        when (it) {
            ReadMarker -> UnreadLine.Mark(readMarker = true)
            is ConversationMessage -> UnreadLine.Mark(shown = it.eventId, own = it.own)
            else -> UnreadLine.Mark()
        }
    }, anchor)

    private fun forgetLine() {
        anchor = null
        mutableState.update { it.copy(firstUnread = null) }
        // Maps the rows again, now by the SDK's marker alone.
        shown?.let { updates.trySend(Update.Batch(it, emptyList())) }
    }

    private object ReadMarker

    /** A message's text on one line, as a quote shows it. */
    private fun oneLine(shown: Shown): String {
        val text = if (shown.kind in setOf(MessageKind.Text, MessageKind.Notice, MessageKind.Emote)) {
            MessageBodyRenderer.render(shown.body, shown.html).joinToString("") { it.text }
        } else shown.body
        return text.replace('\n', ' ')
    }

    /** [replyId] is the reply's own event: the SDK finds it in the timeline and fetches what it quotes. */
    private fun Source.replyPreview(reply: InReplyToDetails, replyId: String?): ReplyPreview {
        val id = reply.eventId()
        return when (val parent = reply.event()) {
            is EmbeddedEventDetails.Ready -> {
                val shown = (parent.content as? TimelineItemContent.MsgLike)?.content?.kind?.let(::shown)
                    ?: Shown(MessageKind.Unsupported, "Unsupported message")
                ReplyPreview(id, ReplyPreview.State.Ready, parent.senderProfile.nameOf(parent.sender), oneLine(shown))
            }
            is EmbeddedEventDetails.Error -> ReplyPreview(id, ReplyPreview.State.Unavailable)
            is EmbeddedEventDetails.Pending -> ReplyPreview(id, ReplyPreview.State.Loading)
            is EmbeddedEventDetails.Unavailable -> {
                // The SDK holds no parent each time it builds the reply again, after a reset or a late decryption, so it
                // is asked each time, in the timeline that holds this copy of the reply.
                if (replyId != null) ask(replyId)
                ReplyPreview(id, ReplyPreview.State.Loading)
            }
        }
    }

    private fun Source.ask(replyId: String, attempt: Int = 1) {
        if (!asking.add(replyId)) return
        operations.launch {
            // The SDK answers with the parent or an error in an update of the reply.
            try { quietly { timeline.fetchDetailsForEvent(replyId) } } finally { updates.trySend(Update.Asked(this@ask, replyId, attempt)) }
        }
    }

    /** What the SDK holds for the reply once its request ended, read in the update loop, between batches. */
    private suspend fun Source.asked(replyId: String, attempt: Int) {
        asking.remove(replyId)
        val details = withContext(work) {
            quietly { timeline.getEventTimelineItemByEventId(replyId) }?.let { (it.content as? TimelineItemContent.MsgLike)?.content?.inReplyTo?.event() }
        }
        when {
            // Built again during the request, so this copy was never asked for.
            details is EmbeddedEventDetails.Unavailable && attempt < QUOTE_ATTEMPTS -> ask(replyId, attempt + 1)
            // It gave up with the reply still waiting, and says nothing more: a quote never stays blank.
            details is EmbeddedEventDetails.Unavailable || details is EmbeddedEventDetails.Pending -> {
                unanswered.add(replyId)
                // An empty batch maps the rows again, now with the quote marked.
                updates.trySend(Update.Batch(this, emptyList()))
            }
        }
    }

    /** Slack's "Also send to #channel" copy quotes its sender's own thread reply word for word. */
    private fun quotesOwnWords(sender: String, kind: MsgLikeKind, reply: InReplyToDetails): Boolean {
        val quoted = reply.event() as? EmbeddedEventDetails.Ready ?: return false
        val original = (quoted.content as? TimelineItemContent.MsgLike)?.content?.kind as? MsgLikeKind.Message ?: return false
        return quoted.sender == sender && (kind as? MsgLikeKind.Message)?.content?.body == original.content.body
    }

    private fun Source.row(item: TimelineItem): Any? {
        val event = item.asEvent() ?: return when (val virtual = item.asVirtual()) {
            is VirtualTimelineItem.DateDivider -> DayDivider(item.uniqueId().id, virtual.ts.coerceAtMost(Long.MAX_VALUE.toULong()).toLong())
            VirtualTimelineItem.ReadMarker -> ReadMarker
            else -> null
        }
        val eventId = (event.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId
        val content = (event.content as? TimelineItemContent.MsgLike)?.content
        if (content == null) {
            if (threadRoot != null || view != ConversationView.Timeline) return null
            val system = RoomSystemEvent.from(event.content, event.sender, event.senderProfile) ?: return null
            return SystemNotice(item.uniqueId().id, eventId.takeIf { event.isRemote }, event.timestamp.long, system)
        }
        val message = messageRow(item.uniqueId().id, eventId.takeIf { event.isRemote }, event.sender, event.senderProfile,
            event.isOwn, event.timestamp, content)
        val failure = event.localSendState as? EventSendState.SendingFailed
        return message.copy(
            sendState = when (event.localSendState) {
                is EventSendState.NotSentYet -> MessageSendState.Sending
                is EventSendState.SendingFailed -> MessageSendState.Failed
                else -> MessageSendState.Sent
            },
            transactionId = (event.eventOrTransactionId as? EventOrTransactionId.TransactionId)?.transactionId,
            canRetry = failure != null && failure.error !is QueueWedgeError.ExpiredAccessToken &&
                failure.error !is QueueWedgeError.MissingMediaContent && failure.error !is QueueWedgeError.InvalidMimeType,
            queuePaused = failure?.isRecoverable == true,
            uploadProgress = (event.localSendState as? EventSendState.NotSentYet)?.progress?.progress
                ?.takeIf { it.total > 0u }?.let { it.current.toFloat() / it.total.toFloat() },
            // An edit goes out as text, so only a text message keeps its kind.
            editable = event.isEditable && message.kind == MessageKind.Text && !message.hasSpoiler,
            readBy = event.readReceipts.keys.toList(),
            reactions = event.reactions.map { reaction ->
                MessageReaction(reaction.key, reaction.senders.size, reaction.senders.any { it.senderId == ownUserId },
                    reaction.senders.map { it.senderId },
                    reaction.senders.filter { it.senderId != ownUserId }.maxOfOrNull { it.timestamp.toLong() } ?: 0)
            },
            replyTo = content.inReplyTo?.let { replyPreview(it, eventId) },
            repliedToThread = content.threadRoot == null && content.inReplyTo?.let { quotesOwnWords(event.sender, content.kind, it) } == true,
        ).also { it.runs; it.attachment?.blur }
    }
}

/**
 * The row a message shows as from its event alone, as a timeline maps it and as Threads maps a thread's root; a
 * timeline's row adds its send state, receipts, reactions and the message it replies to.
 */
internal fun messageRow(id: String, eventId: String?, sender: String, profile: ProfileDetails, own: Boolean, timestamp: ULong,
    content: MsgLikeContent): ConversationMessage {
    val senderName = profile.nameOf(sender)
    val shown = shown(content.kind)
    return ConversationMessage(id, eventId, sender, senderName, shown.body, shown.html, timestamp.long, shown.kind,
        MessageSendState.Sent, own, AvatarPlaceholder.initials(senderName), AvatarPlaceholder.colorIndex(senderName),
        edited = (content.kind as? MsgLikeKind.Message)?.content?.isEdited == true,
        thread = content.threadSummary?.let { summary ->
            val latest = summary.latestEvent() as? EmbeddedEventDetails.Ready
            MessageThread(
                replies = summary.numReplies().int,
                lastReplier = latest?.let { it.senderProfile.nameOf(it.sender) },
                lastReplyAt = latest?.timestamp?.long,
                lastReplierAvatarUrl = (latest?.senderProfile as? ProfileDetails.Ready)?.avatarUrl,
                lastReplySenderId = latest?.sender,
                lastReplyEventId = (latest?.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId,
            )
        },
        attachment = shown.attachment?.let { if (own) it.copy(own = true) else it },
        avatarUrl = (profile as? ProfileDetails.Ready)?.avatarUrl)
}

private data class Shown(val kind: MessageKind, val body: String, val html: String? = null,
    val attachment: MessageAttachment? = null)

private fun shown(kind: MsgLikeKind): Shown = when (kind) {
    is MsgLikeKind.Message -> {
        fun html(formatted: FormattedBody?) = formatted?.takeIf { it.format is MessageFormat.Html }?.body
        when (val type = kind.content.msgType) {
            is MessageType.Text -> Shown(MessageKind.Text, kind.content.body, html(type.content.formatted))
            is MessageType.Notice -> Shown(MessageKind.Notice, kind.content.body, html(type.content.formatted))
            is MessageType.Emote -> Shown(MessageKind.Emote, kind.content.body, html(type.content.formatted))
            // A caption is the attachment's text; without one the text is its name, which the row doesn't repeat.
            is MessageType.Image -> type.content.run { attached(caption ?: filename, html(formattedCaption), MessageAttachment(
                MessageAttachment.Kind.Image, filename, info?.mimetype, info?.size?.long, info?.width?.int, info?.height?.int,
                source, info?.thumbnailSource, info?.thumbnailInfo?.size?.long,
                animated = info?.isAnimated == true || info?.mimetype?.equals("image/gif", ignoreCase = true) == true,
                blurhash = info?.blurhash)) }
            is MessageType.Video -> type.content.run { attached(caption ?: filename, html(formattedCaption), MessageAttachment(
                MessageAttachment.Kind.Video, filename, info?.mimetype, info?.size?.long, info?.width?.int, info?.height?.int,
                source, info?.thumbnailSource, info?.thumbnailInfo?.size?.long, info?.duration?.toMillis())) }
            is MessageType.Audio -> type.content.run { attached(caption ?: filename, html(formattedCaption), MessageAttachment(
                MessageAttachment.Kind.Audio, filename, info?.mimetype, info?.size?.long, null, null, source,
                durationMillis = info?.duration?.toMillis() ?: audio?.duration?.toMillis(),
                waveform = audio?.waveform?.map { it.toInt() }.orEmpty(),
                isVoice = voice != null)) }
            is MessageType.File -> type.content.run { attached(caption ?: filename, html(formattedCaption), MessageAttachment(
                MessageAttachment.Kind.File, filename, info?.mimetype, info?.size?.long, null, null, source)) }
            is MessageType.Gallery -> Shown(MessageKind.Attachment, kind.content.body)
            else -> Shown(MessageKind.Unsupported, kind.content.body)
        }
    }
    is MsgLikeKind.UnableToDecrypt -> Shown(MessageKind.Encrypted, "Waiting for this message")
    is MsgLikeKind.Redacted -> Shown(MessageKind.Deleted, "This message was deleted")
    is MsgLikeKind.Sticker -> {
        val label = kind.body.ifBlank { "Sticker" }
        attached(label, null, MessageAttachment(
            MessageAttachment.Kind.Image, label, kind.info.mimetype, kind.info.size?.long,
            kind.info.width?.int, kind.info.height?.int, kind.source, kind.info.thumbnailSource,
            kind.info.thumbnailInfo?.size?.long,
            animated = kind.info.isAnimated == true || kind.info.mimetype?.equals("image/gif", ignoreCase = true) == true,
            isSticker = true,
        ))
    }
    is MsgLikeKind.Poll -> Shown(MessageKind.Unsupported, kind.question)
    else -> Shown(MessageKind.Unsupported, "Unsupported message")
}

private fun attached(text: String, html: String?, attachment: MessageAttachment) =
    Shown(MessageKind.Attachment, text, html, attachment)

private val ULong.long get() = coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
private val ULong.int get() = coerceAtMost(Int.MAX_VALUE.toULong()).toInt()

/** Hands [attachment] to the room's send queue, which keeps a copy of its own. */
internal suspend fun Timeline.queue(attachment: OutgoingAttachment, threadRoot: String?) {
    val params = UploadParameters(UploadSource.File(attachment.path), null, null, null, null,
        threadRoot?.let(::threadRelation))
    val size = attachment.size.toULong()
    val kind = if (attachment.mimeType.startsWith("video/")) VideoUpload.kind(attachment)
    else if (attachment.mimeType.startsWith("audio/")) {
        AttachmentKind.Audio(
            AudioInfo(attachment.durationMillis?.let(java.time.Duration::ofMillis), size, attachment.mimeType)
        )
    }
    else if (attachment.width != null && attachment.height != null) {
        val thumb = attachment.poster
        val thumbInfo = thumb?.let {
            ThumbnailInfo(it.height.toULong(), it.width.toULong(), "image/jpeg", it.size.toULong())
        }
        AttachmentKind.Image(
            ImageInfo(attachment.height.toULong(), attachment.width.toULong(), attachment.mimeType, size,
                thumbInfo, null, null, if (attachment.animated) true else null),
            thumb?.let { UploadSource.File(it.path) })
    }
    else AttachmentKind.File(FileInfo(attachment.mimeType, size, null, null))
    sendAttachment(params, kind).use { it.join() }
}
