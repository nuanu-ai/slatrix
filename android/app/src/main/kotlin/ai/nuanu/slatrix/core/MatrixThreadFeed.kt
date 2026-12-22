package ai.nuanu.slatrix.core

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.DateDividerMode
import org.matrix.rustcomponents.sdk.ProfileDetails
import org.matrix.rustcomponents.sdk.ReceiptThread
import org.matrix.rustcomponents.sdk.ReceiptType
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.ThreadListEntriesListener
import org.matrix.rustcomponents.sdk.ThreadListItemEvent
import org.matrix.rustcomponents.sdk.ThreadListService
import org.matrix.rustcomponents.sdk.ThreadListUpdate
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineFilter
import org.matrix.rustcomponents.sdk.TimelineFocus
import org.matrix.rustcomponents.sdk.TimelineItemContent
import org.matrix.rustcomponents.sdk.UserReceipt
import uniffi.matrix_sdk_ui.TimelineReadReceiptTracking

data class ThreadFeedMessage(val senderName: String, val initials: String, val colorIndex: Int, val body: String, val timestamp: Long,
    val avatarUrl: String? = null)

data class ThreadFeedItem(
    val roomId: String,
    val roomName: String,
    val direct: Boolean,
    val rootId: String,
    val root: ThreadFeedMessage,
    val latest: ThreadFeedMessage?,
    val replies: Int,
    /** Someone else replied after your last read in the thread. */
    val unread: Boolean,
    /** The root's row, for its thread to show at once; null for an event that shows none. */
    val rootRow: ConversationMessage? = null,
    /** Immutable snapshot of the latest reply's event ID, so bulk Mark all read only acknowledges displayed replies. */
    val latestEventId: String? = null,
) {
    val lastActivity: Long get() = latest?.timestamp ?: root.timestamp
}

/** One thread whose unread replies were acknowledged by [MatrixThreadFeed.markAllRead]. */
data class MarkedThread(val roomId: String, val rootId: String, val eventId: String, val timestamp: Long)

data class ThreadFeedState(val items: List<ThreadFeedItem> = emptyList(), val loading: Boolean = true)

/**
 * The threads you're in across [rooms], newest activity first, as the Mac's Threads feed lists them. You're in a thread
 * you started, wrote in, or read. The feed lives as long as [scope], which closes every room's thread list.
 */
class MatrixThreadFeed(scope: CoroutineScope, private val client: Client, private val userId: String, rooms: List<RoomSummary>,
    /** How long the feed waits for one room before it shows without it. */
    private val roomMillis: Long = 5_000L, private val written: WrittenThreads = WrittenThreads(),
    private val work: CoroutineDispatcher = Dispatchers.Default) {
    private val mutableState = MutableStateFlow(ThreadFeedState(loading = rooms.isNotEmpty()))
    val state: StateFlow<ThreadFeedState> = mutableState.asStateFlow()
    private val roomChannels = ConcurrentHashMap<String, Channel<Unit>>()
    /** Latest reply ID read locally before sync echoes the receipt back; clears on any newer reply. */
    private val locallyRead = ConcurrentHashMap<Pair<String, String>, String>()
    private val latestEventIds = ConcurrentHashMap<Pair<String, String>, String>()
    /** Cached server origin timestamps for receipt target events (`roomId to eventId`). */
    private val receiptEventTimestamps = ConcurrentHashMap<Pair<String, String>, Long>()

    /** Re-reads receipts for [roomId], or every room when null, since thread list updates don't fire on receipts. */
    fun refresh(roomId: String? = null) {
        if (roomId != null) roomChannels[roomId]?.trySend(Unit)
        else roomChannels.values.forEach { it.trySend(Unit) }
    }

    /** Clears a thread's unread dot as soon as reading [eventId] succeeds, before the receipt echoes back. */
    fun markThreadRead(roomId: String, rootId: String, eventId: String) {
        locallyRead[roomId to rootId] = eventId
        refresh(roomId)
    }

    /** Snapshots the latest event ID per listed thread in [roomId] before an async room-read call begins. */
    fun snapshotRoomThreads(roomId: String): Map<String, String> = buildMap {
        for ((key, latestId) in latestEventIds) {
            if (key.first == roomId) put(key.second, latestId)
        }
    }

    /** Clears unread dots for every currently listed thread in [roomId] when the room is marked read. */
    fun markRoomRead(roomId: String, snapshot: Map<String, String>? = null) {
        if (snapshot != null) {
            for ((rootId, latestId) in snapshot) locallyRead[roomId to rootId] = latestId
        } else {
            for ((key, latestId) in latestEventIds) {
                if (key.first == roomId) locallyRead[key] = latestId
            }
        }
        refresh(roomId)
    }

    /** Sends threaded read receipts for every currently unread thread and clears them locally on success. */
    suspend fun markAllRead(): List<MarkedThread> {
        val targets = mutableState.value.items.mapNotNull { item ->
            if (!item.unread) return@mapNotNull null
            val eventId = item.latestEventId ?: return@mapNotNull null
            MarkedThread(item.roomId, item.rootId, eventId, item.lastActivity)
        }
        if (targets.isEmpty()) return emptyList()
        val gate = Semaphore(4)
        val succeeded = withContext(Dispatchers.Default) {
            coroutineScope {
                targets.map { target ->
                    async {
                        gate.withPermit {
                            val sent = quietly {
                                client.getRoom(target.roomId)?.use { room ->
                                    room.timelineWithConfiguration(TimelineConfiguration(
                                        focus = TimelineFocus.Thread(target.rootId),
                                        filter = TimelineFilter.All,
                                        internalIdPrefix = null,
                                        dateDividerMode = DateDividerMode.DAILY,
                                        trackReadReceipts = TimelineReadReceiptTracking.DISABLED,
                                        reportUtds = false,
                                    )).use { timeline ->
                                        timeline.sendReadReceipt(ReceiptType.READ, target.eventId)
                                    }
                                    true
                                } == true
                            } == true
                            target.takeIf { sent }
                        }
                    }
                }.awaitAll().filterNotNull()
            }
        }
        val touchedRooms = HashSet<String>()
        for (marked in succeeded) {
            locallyRead[marked.roomId to marked.rootId] = marked.eventId
            touchedRooms += marked.roomId
        }
        touchedRooms.forEach(::refresh)
        return succeeded
    }

    init {
        // Thread lists come from the server one room at a time; sixteen at once, as on the Mac.
        val requests = Semaphore(16)
        val updates = Channel<Update>(Channel.UNLIMITED)
        scope.launch(work) {
            coroutineScope {
                for (summary in rooms) launch { follow(summary, requests) { items, done -> updates.trySend(Update(summary.id, items, done)) } }
                val byRoom = mutableMapOf<String, List<ThreadFeedItem>>()
                var pending = rooms.size
                for (first in updates) {
                    // Takes every waiting update before sorting, so a busy account's first load sorts once per batch, not per room.
                    var update: Update? = first
                    while (update != null) {
                        update.items?.let { byRoom[update.roomId] = it }
                        if (update.done) pending--
                        update = updates.tryReceive().getOrNull()
                    }
                    mutableState.value = ThreadFeedState(byRoom.values.flatten()
                        .sortedWith(compareByDescending<ThreadFeedItem> { it.lastActivity }.thenBy { it.rootId }), loading = pending > 0)
                }
            }
        }
    }

    /** A room's threads, null when they didn't change, and whether this is the room's first answer. */
    private class Update(val roomId: String, val items: List<ThreadFeedItem>?, val done: Boolean)

    /** Publishes [summary]'s threads after its first page, marked done, and again on every change. */
    private suspend fun follow(summary: RoomSummary, requests: Semaphore, publish: (List<ThreadFeedItem>?, Boolean) -> Unit) {
        var room: Room? = null
        var service: ThreadListService? = null
        var handle: TaskHandle? = null
        var changes: Channel<Unit>? = null
        val waited = AtomicBoolean(true)
        fun first() = waited.getAndSet(false)
        try {
            room = client.getRoom(summary.id) ?: return
            val list = room.threadListService().also { service = it }
            val channel = Channel<Unit>(Channel.CONFLATED).also { changes = it }
            roomChannels[summary.id] = channel
            handle = list.subscribeToItemsUpdates(object : ThreadListEntriesListener {
                override fun onUpdate(diff: List<ThreadListUpdate>) { channel.trySend(Unit) }
            })
            coroutineScope {
                // However long its threads or their receipts take, the feed waits for a room only so long.
                val late = launch(start = CoroutineStart.LAZY) { delay(roomMillis); publish(null, first()) }
                // A room that takes long gives its place to the next, and joins the feed once it answers.
                suspend fun load(): Boolean {
                    val page = async(start = CoroutineStart.LAZY) { quietly { list.paginate(); true } == true }
                    return requests.withPermit { late.start(); withTimeoutOrNull(roomMillis) { page.await() } } ?: page.await()
                }
                var loaded = load()
                publish(project(summary, room, list), first())
                late.cancel()
                for (change in channel) {
                    // One that failed is asked again whenever the feed is refreshed.
                    if (!loaded) loaded = load()
                    publish(project(summary, room, list), false)
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A room whose threads can't load leaves the rest of the feed.
        } finally {
            changes?.let { roomChannels.remove(summary.id, it) }
            handle?.let { runCatching { it.cancel() }; it.close() }
            service?.close()
            room?.close()
            if (first()) publish(null, true)
        }
    }

    private suspend fun project(summary: RoomSummary, room: Room, list: ThreadListService): List<ThreadFeedItem> {
        val threads = list.items()
        try {
            val attempted = HashSet<String>()
            // Once one receipt's message doesn't come, the rest aren't waited for either.
            var answering = true
            /** A receipt's message's own server time; the receipt's is another clock's. */
            suspend fun timestampOf(eventId: String): Long? {
                receiptEventTimestamps[summary.id to eventId]?.let { return it }
                if (!answering || !attempted.add(eventId)) return null
                var found: Long? = null
                answering = withTimeoutOrNull(roomMillis) {
                    found = quietly { room.loadOrFetchEvent(eventId).use { it.timestamp() } }
                        ?.coerceAtMost(Long.MAX_VALUE.toULong())?.toLong()
                } != null
                return found?.also { receiptEventTimestamps[summary.id to eventId] = it }
            }
            suspend fun resolveReceipts(thread: ReceiptThread): Pair<List<String>, List<Long>> {
                val ids = ArrayList<String>(2)
                val times = ArrayList<Long>(2)
                for (type in RECEIPT_TYPES) {
                    val receipt = loadReceipt(room, type, thread) ?: continue
                    ids += receipt.eventId
                    timestampOf(receipt.eventId)?.let(times::add)
                }
                return ids to times
            }
            // An unthreaded room receipt (from Mark as read or another device) marks threads up to its target event's server timestamp read too.
            val (unthreadedIds, unthreadedTimes) = resolveReceipts(ReceiptThread.Unthreaded)
            return threads.mapNotNull { thread ->
                val latest = thread.latestEvent
                val (threadIds, threadTimes) = resolveReceipts(ReceiptThread.Thread(thread.rootEvent.eventId))
                if (latest?.isOwn == true) written.add(summary.id, thread.rootEvent.eventId)
                if (!thread.rootEvent.isOwn && threadIds.isEmpty() && !written.contains(summary.id, thread.rootEvent.eventId)) {
                    return@mapNotNull null
                }
                val key = summary.id to thread.rootEvent.eventId
                if (latest != null) latestEventIds[key] = latest.eventId
                val unread = if (latest == null || latest.isOwn) false else {
                    val latestTs = latest.timestamp.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
                    ThreadUnreadPolicy.isSummaryUnread(
                        lastReplySenderId = latest.sender,
                        lastReplyAt = latestTs,
                        lastReplyEventId = latest.eventId,
                        ownUserId = userId,
                        receiptEventIds = (unthreadedIds + threadIds).toSet(),
                        receiptTimestampsMs = unthreadedTimes + threadTimes,
                        locallyReadEventId = locallyRead[key],
                    )
                }
                ThreadFeedItem(summary.id, summary.name, summary.direct, thread.rootEvent.eventId, message(thread.rootEvent),
                    latest?.let(::message), thread.numReplies.toInt(),
                    unread = unread,
                    rootRow = thread.rootEvent.run {
                        (content as? TimelineItemContent.MsgLike)?.content
                            ?.let { messageRow(eventId, eventId, sender, senderProfile, isOwn, timestamp, it) }
                    },
                    latestEventId = latest?.eventId)
            }
        } finally {
            threads.forEach { it.destroy() }
        }
    }

    private suspend fun loadReceipt(room: Room, type: ReceiptType, thread: ReceiptThread): UserReceipt? = try {
        room.loadUserReceipt(type, thread, userId)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }

    private companion object {
        val RECEIPT_TYPES = listOf(ReceiptType.READ, ReceiptType.READ_PRIVATE)
    }

    private fun message(event: ThreadListItemEvent): ThreadFeedMessage {
        val profile = event.senderProfile as? ProfileDetails.Ready
        val name = event.senderProfile.nameOf(event.sender)
        return ThreadFeedMessage(name, AvatarPlaceholder.initials(name), AvatarPlaceholder.colorIndex(name),
            event.content?.let(::previewText).orEmpty(), event.timestamp.coerceAtMost(Long.MAX_VALUE.toULong()).toLong(),
            profile?.avatarUrl)
    }
}
