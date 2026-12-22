package ai.nuanu.slatrix.core

import ai.nuanu.slatrix.push.NotificationText
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.ClientException
import org.matrix.rustcomponents.sdk.FormattedBody
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.MessageFormat
import org.matrix.rustcomponents.sdk.MessageLikeEventContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.NotificationEvent
import org.matrix.rustcomponents.sdk.NotificationItem
import org.matrix.rustcomponents.sdk.ReceiptThread
import org.matrix.rustcomponents.sdk.ReceiptType
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.SyncNotificationListener
import org.matrix.rustcomponents.sdk.TimelineEvent
import org.matrix.rustcomponents.sdk.TimelineEventContent
import org.matrix.rustcomponents.sdk.UserReceipt

enum class ActivityKind { Mention, ThreadReply, Reaction, Message }

data class ActivityItem(
    val id: String,
    val roomId: String,
    val eventId: String,
    val roomName: String,
    val direct: Boolean,
    val senderName: String,
    val initials: String,
    val colorIndex: Int,
    val body: String,
    val timestamp: Long,
    val kind: ActivityKind,
    val threadRoot: String?,
    /** For a reaction, the text of the message it reacted to. */
    val reactedTo: String? = null,
    /** Not opened yet, so Slack tints it. */
    val unread: Boolean = true,
    val avatarUrl: String? = null,
    /** Server event ID to match in read receipts when it differs from the jumped-to [eventId] (e.g. an edit-mention). */
    val receiptEventId: String? = null,
)

/** One parsed entry from `/_matrix/client/v3/notifications`, before local event cache hydration / decryption. */
data class ServerNotificationEntry(
    val eventId: String,
    val roomId: String,
    val senderId: String,
    val eventType: String,
    val timestampMs: Long,
    val read: Boolean,
    val hasHighlight: Boolean,
    val body: String? = null,
    val formattedBody: String? = null,
    val threadRootId: String? = null,
    val inReplyToId: String? = null,
    val editedEventId: String? = null,
    val reactionTargetId: String? = null,
    val reactionKey: String? = null,
)

data class ServerNotificationsPage(
    val entries: List<ServerNotificationEntry>,
    val nextToken: String? = null,
    val hasRawItems: Boolean = false,
    /** `(roomId, eventId)` pairs marked redacted by `unsigned.redacted_because` on this page. */
    val redactedEvents: List<Pair<String, String>> = emptyList(),
)

private const val MAX_ITEMS = 300
private const val MAX_REMOVED_IDS = MAX_ITEMS * 4
private const val MAX_PAGE_ENTRIES = 100
private const val MAX_BACKFILL_PAGES = 3
private const val MAX_TIMESTAMP_MS = 4_102_444_800_000L
private const val MAX_RESPONSE_BYTES = 2 * 1024 * 1024
private const val HTTP_TIMEOUT_MS = 15_000
private const val LOOKUP_MILLIS = 10_000L
private const val ENCRYPTED_PLACEHOLDER = "Waiting for this message"
private val RECEIPT_TYPES = listOf(ReceiptType.READ, ReceiptType.READ_PRIVATE)

object ServerNotificationParser {
    fun parsePage(json: String): ServerNotificationsPage {
        val root = runCatching { JSONObject(json) }.getOrNull() ?: return ServerNotificationsPage(emptyList())
        val rawList = root.optJSONArray("notifications") ?: return ServerNotificationsPage(emptyList())
        val nextToken = root.optString("next_token", "").takeIf { it.isNotEmpty() && !root.isNull("next_token") }
        val limit = minOf(rawList.length(), MAX_PAGE_ENTRIES)
        val entries = ArrayList<ServerNotificationEntry>(limit)
        val redactedEvents = ArrayList<Pair<String, String>>()
        for (index in 0 until limit) {
            val item = rawList.optJSONObject(index) ?: continue
            val event = item.optJSONObject("event") ?: continue
            val eventId = event.optNonEmptyString("event_id")?.takeIf { isMatrixId(it, "$") } ?: continue
            val roomId = (item.optNonEmptyString("room_id") ?: event.optNonEmptyString("room_id"))
                ?.takeIf { isMatrixId(it, "!") } ?: continue
            val unsigned = event.optJSONObject("unsigned")
            if (unsigned != null && unsigned.has("redacted_because") && !unsigned.isNull("redacted_because")) {
                redactedEvents += roomId to eventId
                continue
            }
            val senderId = event.optNonEmptyString("sender") ?: continue
            val eventType = event.optNonEmptyString("type") ?: continue
            val timestampMs = validatedTimestampMs(event.opt("origin_server_ts"))
                ?: validatedTimestampMs(item.opt("ts")) ?: continue

            val content = event.optJSONObject("content")
            val relatesTo = content?.optJSONObject("m.relates_to")
            val relType = relatesTo?.optNonEmptyString("rel_type")
            val read = item.opt("read") as? Boolean ?: false
            val hasHighlight = hasHighlightAction(item.optJSONArray("actions"))

            var editedEventId: String? = null
            var body = content?.optNonEmptyString("body")
            var formattedBody = content?.takeIf { it.optNonEmptyString("format") == "org.matrix.custom.html" }
                ?.optNonEmptyString("formatted_body")
            if (relType == "m.replace") {
                val target = relatesTo.optNonEmptyString("event_id")?.takeIf { isMatrixId(it, "$") } ?: continue
                // Plaintext edits without a highlight are noise; encrypted edits are filtered after decryption.
                if (eventType != "m.room.encrypted" && !hasHighlight) continue
                editedEventId = target
                val newContent = content.optJSONObject("m.new_content")
                if (newContent != null) {
                    body = newContent.optNonEmptyString("body") ?: body
                    formattedBody = newContent.optNonEmptyString("formatted_body") ?: formattedBody
                }
            }
            val threadRootId = if (relType == "m.thread") relatesTo.optNonEmptyString("event_id")?.takeIf { isMatrixId(it, "$") } else null
            val inReplyToId = relatesTo?.optJSONObject("m.in_reply_to")?.optNonEmptyString("event_id")
            val reactionTargetId = if (eventType == "m.reaction") relatesTo?.optNonEmptyString("event_id")?.takeIf { isMatrixId(it, "$") } else null
            val reactionKey = if (eventType == "m.reaction") relatesTo?.optNonEmptyString("key") else null

            entries += ServerNotificationEntry(
                eventId = eventId, roomId = roomId, senderId = senderId, eventType = eventType,
                timestampMs = timestampMs, read = read, hasHighlight = hasHighlight,
                body = body, formattedBody = formattedBody, threadRootId = threadRootId,
                inReplyToId = inReplyToId, editedEventId = editedEventId,
                reactionTargetId = reactionTargetId, reactionKey = reactionKey,
            )
        }
        return ServerNotificationsPage(entries, nextToken, hasRawItems = rawList.length() > 0, redactedEvents = redactedEvents)
    }

    private fun hasHighlightAction(actions: JSONArray?): Boolean {
        if (actions == null) return false
        for (i in 0 until actions.length()) {
            val dict = actions.optJSONObject(i) ?: continue
            if (dict.optString("set_tweak") == "highlight") {
                val value = dict.opt("value")
                if (value == null || value === JSONObject.NULL || value == true) return true
            }
        }
        return false
    }

    private fun validatedTimestampMs(value: Any?): Long? {
        if (value !is Number) return null
        val double = value.toDouble()
        if (!double.isFinite() || double < 0.0 || double > MAX_TIMESTAMP_MS.toDouble()) return null
        return value.toLong().takeIf { it in 0L..MAX_TIMESTAMP_MS }
    }
}

private fun JSONObject.optNonEmptyString(key: String): String? =
    (opt(key) as? String)?.takeIf { it.isNotEmpty() }

/** The items from [rooms] in workspace [spaceId], as the Mac scopes Activity; a room no longer listed drops out. */
fun List<ActivityItem>.inWorkspace(rooms: List<RoomSummary>, spaceId: String?): List<ActivityItem> {
    val inScope = rooms.filter { WorkspaceMembership.includes(it.direct, it.spaceIds, spaceId) }.mapTo(HashSet()) { it.id }
    return filter { it.roomId in inScope }
}

/**
 * The items as Activity's count holds them: a thread reply stays unread until you open it or a receipt covers it, a
 * mention clears once its conversation has no unread mentions, and anything else clears once its conversation reads.
 */
fun List<ActivityItem>.readWith(rooms: List<RoomSummary>): List<ActivityItem> {
    val byId = rooms.associateBy { it.id }
    return map { item ->
        val room = byId[item.roomId]
        val readByRoom = room != null && when (item.kind) {
            ActivityKind.ThreadReply -> false
            ActivityKind.Mention -> room.mentions == 0L || room.unread == UnreadBadge.None
            else -> room.unread == UnreadBadge.None
        }
        if (item.unread && readByRoom) item.copy(unread = false) else item
    }
}

/**
 * Whether a server read receipt at ([receiptEventId], [receiptTimestampMs]) covers this item. Reactions match by
 * timestamp only because [ActivityItem.eventId] is the reacted message, which may have been read before the reaction.
 * Non-reactions require an exact event ID match or a strictly newer receipt target timestamp so a same-millisecond
 * receipt on an earlier event cannot clear a distinct newer reply.
 */
internal fun ActivityItem.isCoveredByReceipt(receiptEventId: String, receiptTimestampMs: Long?): Boolean {
    if (kind == ActivityKind.Reaction) {
        return receiptTimestampMs != null && receiptTimestampMs >= timestamp
    }
    val targetId = this.receiptEventId ?: eventId
    if (receiptEventId == targetId) return true
    return receiptTimestampMs != null && receiptTimestampMs > timestamp
}

/** What a reaction reacted to: its text when readable, and its thread root when it's a thread reply. */
data class ReactedEvent(val text: String?, val threadRoot: String? = null)

/**
 * What notified you, newest first: live SDK sync notifications combined with `/_matrix/client/v3/notifications`
 * backfill for offline/pre-launch activity. Reactions show when a push rule lets them notify.
 */
class MatrixActivity(private val userId: String, scope: CoroutineScope,
    /** The names a room knows the given members by, for the people a message mentions by ID. */
    private val memberNames: suspend (roomId: String, ids: Set<String>) -> Map<String, String> = { _, _ -> emptyMap() },
    /** The message a reaction reacted to (its text and thread root); null when it can't be read. */
    private val reactedEvent: suspend (roomId: String, eventId: String) -> ReactedEvent?) {
    /** Its lookups end with the account it belongs to. */
    private val lookups = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))
    private val mutableItems = MutableStateFlow<List<ActivityItem>>(emptyList())
    val items: StateFlow<List<ActivityItem>> = mutableItems.asStateFlow()
    private val receiptLock = Mutex()
    private val backfillLock = Mutex()
    /** True once at least one full bounded backfill pass has completed; prevents live items on page 1 from hiding page 2. */
    @Volatile private var completedInitialBackfill = false
    /** Cached server origin timestamps for receipt target events (`roomId to eventId`). */
    private val receiptEventTimestamps = ConcurrentHashMap<Pair<String, String>, Long>()
    /** Guards tombstones and serialized item mutations so an in-flight writer can never resurrect a deleted event. */
    private val stateLock = Any()
    private val removedIds = LinkedHashSet<String>()
    /** How far each conversation, and each thread by its root, was read: a notification can come after its message was. */
    private val readThrough = HashMap<Pair<String, String?>, Long>()

    val listener = object : SyncNotificationListener {
        override fun onNotification(notification: NotificationItem, roomId: String) {
            try { receive(notification, roomId) } finally { notification.destroy() }
        }
    }

    fun receive(notification: NotificationItem, roomId: String) {
        val event = (notification.event as? NotificationEvent.Timeline)?.event ?: return
        var reactedTo: String? = null
        var editTargetForRoot: String? = null
        val meta = parseRawEventMeta(notification.rawEvent)
        val item = runCatching {
            val sender = event.senderId()
            val read = readEventContent(event)
            if (read !is EventContentRead.Ready) return
            try {
                val content = (read.content as? TimelineEventContent.MessageLike)?.content ?: return
                if (content is MessageLikeEventContent.RoomRedaction) {
                    val target = content.redactedEventId?.takeIf { isMatrixId(it, "$") } ?: meta.redacts
                    target?.let { remove(roomId, setOf(it)) }
                    return
                }
                if (sender == userId) return
                val hasMention = notification.hasMention == true
                // Plain edits under All messages shouldn't clutter Activity; edits that add a mention still notify.
                if (meta.isEdit && !hasMention) return
                val thread = notification.threadId ?: event.threadRootEventId()
                val body = when (content) {
                    is MessageLikeEventContent.RoomMessage -> {
                        val rawBody = if (meta.isEdit && meta.newBody != null) {
                            if (content.inReplyToEventId != null) NotificationText.withoutReplyFallback(meta.newBody) else meta.newBody
                        } else text(content)
                        rawBody ?: "Shared a file"
                    }
                    is MessageLikeEventContent.ReactionContent -> {
                        reactedTo = content.relatedEventId
                        meta.reactionKey
                    }
                    is MessageLikeEventContent.Sticker -> "Shared a sticker"
                    is MessageLikeEventContent.Poll -> content.question
                    is MessageLikeEventContent.RoomEncrypted -> ENCRYPTED_PLACEHOLDER
                    else -> return
                }
                val eventId = event.eventId()
                val editTarget = meta.editedEventId?.takeIf { meta.isEdit && it != eventId }
                val resolvedEventId = reactedTo ?: editTarget ?: eventId
                val receiptEventId = if (editTarget != null) eventId else null
                if (editTarget != null && thread == null) editTargetForRoot = editTarget
                val senderName = DisplayNames.name(sender, notification.senderInfo.displayName, ambiguous = notification.senderInfo.isNameAmbiguous)
                ActivityItem(
                    id = "$roomId $eventId", roomId = roomId, eventId = resolvedEventId,
                    roomName = notification.roomInfo.displayName, direct = notification.roomInfo.isDirect,
                    senderName = senderName, initials = AvatarPlaceholder.initials(senderName),
                    colorIndex = AvatarPlaceholder.colorIndex(senderName), body = body.take(4096),
                    timestamp = event.timestamp().coerceAtMost(Long.MAX_VALUE.toULong()).toLong(),
                    kind = when {
                        content is MessageLikeEventContent.ReactionContent -> ActivityKind.Reaction
                        hasMention -> ActivityKind.Mention
                        thread != null -> ActivityKind.ThreadReply
                        else -> ActivityKind.Message
                    },
                    threadRoot = thread,
                    avatarUrl = notification.senderInfo.avatarUrl,
                    receiptEventId = receiptEventId,
                )
            } finally {
                runCatching { read.content.destroy() }
            }
        }.getOrNull() ?: return
        if (synchronized(stateLock) { isRemovedLocked(item) }) return
        val message = reactedTo
        val editTarget = editTargetForRoot
        val mentioned = if (message == null) DisplayNames.mentioned(item.body) else emptySet()
        if (message == null && editTarget == null && mentioned.isEmpty()) return add(item)
        // A reaction lands with the message it reacted to, an edit-mention recovers its original's thread root,
        // and a mention resolves member display names before showing so the row doesn't shift later.
        lookups.launch {
            var enriched = item
            if (message != null) {
                val target = withTimeoutOrNull(LOOKUP_MILLIS) { reactedEvent(roomId, message) }
                enriched = enriched.copy(reactedTo = target?.text, threadRoot = target?.threadRoot ?: enriched.threadRoot)
            } else {
                if (editTarget != null) {
                    val target = withTimeoutOrNull(LOOKUP_MILLIS) { reactedEvent(roomId, editTarget) }
                    if (target?.threadRoot != null) enriched = enriched.copy(threadRoot = target.threadRoot)
                }
                if (mentioned.isNotEmpty()) {
                    val names = withTimeoutOrNull(LOOKUP_MILLIS) { memberNames(roomId, mentioned) }.orEmpty()
                    enriched = enriched.copy(body = DisplayNames.mentions(enriched.body, names))
                }
            }
            add(enriched)
        }
    }

    fun close() = lookups.cancel()

    fun markRead(id: String) = synchronized(stateLock) {
        mutableItems.update { current -> current.map { if (it.id == id) it.copy(unread = false) else it } }
    }

    fun markReadIds(ids: Set<String>) {
        if (ids.isEmpty()) return
        synchronized(stateLock) {
            mutableItems.update { current -> current.map { if (it.id in ids) it.copy(unread = false) else it } }
        }
    }

    fun markEventRead(roomId: String, eventId: String) = synchronized(stateLock) {
        mutableItems.update { current ->
            current.map {
                if (it.roomId == roomId && (it.eventId == eventId || it.receiptEventId == eventId)) it.copy(unread = false) else it
            }
        }
    }

    fun markThreadRead(roomId: String, threadRoot: String, throughTimestamp: Long? = null) = synchronized(stateLock) {
        if (throughTimestamp != null) readThrough.merge(roomId to threadRoot, throughTimestamp, ::maxOf)
        mutableItems.update { current ->
            current.map {
                val withinCutoff = throughTimestamp == null || it.timestamp <= throughTimestamp
                if (it.roomId == roomId && it.threadRoot == threadRoot && withinCutoff) it.copy(unread = false) else it
            }
        }
    }

    fun markRoomRead(roomId: String) = synchronized(stateLock) {
        mutableItems.update { current ->
            current.map { if (it.roomId == roomId) it.copy(unread = false) else it }
        }
    }

    /** Drops deleted events, scrubs dependent reaction previews, and tombstones keys against in-flight backfill. */
    fun remove(roomId: String, eventIds: Set<String>) {
        if (eventIds.isEmpty()) return
        synchronized(stateLock) {
            for (eventId in eventIds) {
                removedIds.add("$roomId $eventId")
                while (removedIds.size > MAX_REMOVED_IDS) {
                    val first = removedIds.iterator().next()
                    removedIds.remove(first)
                }
            }
            mutableItems.update { current ->
                current.mapNotNull { item ->
                    if (isRemovedLocked(item)) null
                    else scrubReactionLocked(item)
                }
            }
        }
    }

    /**
     * Permanently marks non-thread items in [roomId] read (bounded by [throughTimestamp] when known) so old mentions
     * don't resurrect on a later mention while newer items and thread items stay untouched.
     */
    fun markRoomMessagesRead(roomId: String, throughTimestamp: Long? = null) = synchronized(stateLock) {
        if (throughTimestamp != null) readThrough.merge(roomId to null, throughTimestamp, ::maxOf)
        mutableItems.update { current ->
            current.map {
                val withinCutoff = throughTimestamp == null || it.timestamp <= throughTimestamp
                if (it.roomId == roomId && it.threadRoot == null && it.kind != ActivityKind.ThreadReply && withinCutoff) {
                    it.copy(unread = false)
                } else it
            }
        }
    }

    /** Permanently marks non-thread mentions in [roomId] read when the room's mentions drop to zero. */
    fun markRoomMentionsRead(roomId: String, throughTimestamp: Long? = null) = synchronized(stateLock) {
        mutableItems.update { current ->
            current.map {
                val withinCutoff = throughTimestamp == null || it.timestamp <= throughTimestamp
                if (it.roomId == roomId && it.threadRoot == null && it.kind == ActivityKind.Mention && withinCutoff) {
                    it.copy(unread = false)
                } else it
            }
        }
    }

    /**
     * Backfills offline/pre-launch notifications from `/_matrix/client/v3/notifications`, bounded to 3 pages.
     * Re-running after encryption keys unlock upgrades earlier locked placeholders in place.
     */
    suspend fun backfillFromServer(
        client: Client,
        rooms: List<RoomSummary>,
        fetchPage: (suspend (from: String?) -> String?)? = null,
    ) = backfillLock.withLock {
        if (rooms.isEmpty()) return@withLock
        val fetcher = fetchPage ?: { from -> fetchNotificationsPage(client, from) }
        val collected = ArrayList<ServerNotificationEntry>()
        val redactedByRoom = HashMap<String, MutableSet<String>>()
        val canStopEarlyOnKnown = completedInitialBackfill &&
            mutableItems.value.none { it.body == ENCRYPTED_PLACEHOLDER }
        var nextToken: String? = null
        var reachedEnd = false
        // shortcut: caps offline backfill at 3 pages (150 notifications) so launch stays bounded.
        for (pageIndex in 0 until MAX_BACKFILL_PAGES) {
            currentCoroutineContext().ensureActive()
            val body = fetcher(nextToken) ?: break
            val page = withContext(Dispatchers.Default) { ServerNotificationParser.parsePage(body) }
            for ((roomId, eventId) in page.redactedEvents) {
                redactedByRoom.getOrPut(roomId) { HashSet() } += eventId
            }
            collected.addAll(page.entries)
            val allPageKnown = canStopEarlyOnKnown && page.entries.isNotEmpty() &&
                page.entries.all { !needsHydration("${it.roomId} ${it.eventId}") }
            if (page.nextToken == null || !page.hasRawItems || allPageKnown) {
                reachedEnd = true
                break
            }
            nextToken = page.nextToken
        }
        for ((roomId, ids) in redactedByRoom) remove(roomId, ids)
        if (collected.isNotEmpty()) ingestServerNotifications(client, rooms, collected)
        if (reachedEnd || collected.isNotEmpty() || redactedByRoom.isNotEmpty()) completedInitialBackfill = true
    }

    /** Hydrates parsed server notification entries through the room event cache (decrypting E2EE) and records them. */
    suspend fun ingestServerNotifications(client: Client, rooms: List<RoomSummary>, entries: List<ServerNotificationEntry>) {
        if (entries.isEmpty() || rooms.isEmpty()) return
        val roomsById = rooms.associateBy { it.id }
        val unseen = entries.filter { entry ->
            entry.senderId != userId && entry.roomId in roomsById && needsHydration("${entry.roomId} ${entry.eventId}")
        }
        if (unseen.isEmpty()) return
        val hydrated = withContext(Dispatchers.Default) {
            val memberCache = ConcurrentHashMap<Pair<String, String>, Pair<String, String?>>()
            val gate = Semaphore(6)
            coroutineScope {
                unseen.map { entry ->
                    async {
                        gate.withPermit {
                            hydrateOneServerNotification(entry, client, roomsById.getValue(entry.roomId), memberCache)
                        }
                    }
                }.awaitAll().filterNotNull()
            }
        }
        if (hydrated.isEmpty()) return
        val reconcileRooms = recordBackfilledBatch(hydrated)
        if (reconcileRooms.isNotEmpty()) reconcileReceipts(client, reconcileRooms)
    }

    /**
     * Reconciles unread Activity items (including thread replies and reactions) against the SDK's synced read receipts
     * so messages read on another device clear automatically without manual intervention.
     */
    suspend fun reconcileReceipts(client: Client, roomIds: Set<String>? = null) = receiptLock.withLock {
        val pending = mutableItems.value.filter { it.unread && (roomIds == null || it.roomId in roomIds) }
        if (pending.isEmpty()) return@withLock
        val byRoom = pending.groupBy { it.roomId }
        val seenIds = withContext(Dispatchers.Default) {
            val covered = HashSet<String>()
            for ((roomId, items) in byRoom) {
                val room = runCatching { client.getRoom(roomId) }.getOrNull() ?: continue
                room.use { openRoom ->
                    val attempted = HashSet<String>()
                    suspend fun resolvedTimestamp(receipt: UserReceipt): Long? {
                        val cacheKey = roomId to receipt.eventId
                        receiptEventTimestamps[cacheKey]?.let { return it }
                        if (!attempted.add(receipt.eventId)) return null
                        // Never fall back to client receipt wall-clock time: a failed lookup only matches exact event IDs.
                        val ts = quietly { openRoom.loadOrFetchEvent(receipt.eventId).use { it.timestamp() } }
                            ?.coerceAtMost(Long.MAX_VALUE.toULong())?.toLong() ?: return null
                        receiptEventTimestamps[cacheKey] = ts
                        return ts
                    }
                    suspend fun loadReceipts(thread: ReceiptThread): List<Pair<String, Long?>> {
                        val result = ArrayList<Pair<String, Long?>>(2)
                        for (type in RECEIPT_TYPES) {
                            val receipt = loadReceipt(openRoom, type, thread) ?: continue
                            result += receipt.eventId to resolvedTimestamp(receipt)
                        }
                        return result
                    }
                    val unthreaded = loadReceipts(ReceiptThread.Unthreaded)
                    val main = if (items.any { it.threadRoot == null }) loadReceipts(ReceiptThread.Main) else emptyList()
                    val threads = HashMap<String, List<Pair<String, Long?>>>()
                    for (root in items.mapNotNull { it.threadRoot }.distinct()) {
                        threads[root] = loadReceipts(ReceiptThread.Thread(root))
                    }
                    for (item in items) {
                        val coveredUnthreaded = unthreaded.any { (id, ts) -> item.isCoveredByReceipt(id, ts) }
                        val specific = item.threadRoot?.let { threads[it] } ?: if (item.threadRoot == null) main else emptyList()
                        val coveredSpecific = specific.any { (id, ts) -> item.isCoveredByReceipt(id, ts) }
                        if (coveredUnthreaded || coveredSpecific) covered += item.id
                    }
                }
            }
            covered
        }
        if (seenIds.isNotEmpty()) markReadIds(seenIds)
    }

    private suspend fun hydrateOneServerNotification(
        entry: ServerNotificationEntry,
        client: Client,
        roomSummary: RoomSummary,
        memberCache: ConcurrentHashMap<Pair<String, String>, Pair<String, String?>>,
    ): ActivityItem? {
        val room = runCatching { client.getRoom(entry.roomId) }.getOrNull() ?: return null
        return room.use { openRoom ->
            if (runCatching { openRoom.membership() }.getOrNull() != Membership.JOINED) return@use null
            suspend fun memberInfo(targetUserId: String): Pair<String, String?> {
                val key = entry.roomId to targetUserId
                memberCache[key]?.let { return it }
                val resolved = quietly { openRoom.member(targetUserId) }?.let { member ->
                    member.nameOf() to member.avatarUrl
                } ?: (DisplayNames.localpart(targetUserId) to null)
                memberCache[key] = resolved
                return resolved
            }
            val (senderName, senderAvatar) = memberInfo(entry.senderId)
            val isEncrypted = entry.eventType == "m.room.encrypted"
            var editedOriginalRoot: String? = null
            if (entry.editedEventId != null) {
                // Defer edit publication until the original event can be fetched and verified non-redacted.
                val original = quietly { openRoom.loadOrFetchEvent(entry.editedEventId) } ?: return@use null
                val originalRedacted = original.use { orig ->
                    when (val read = readEventContent(orig)) {
                        EventContentRead.Redacted -> true
                        is EventContentRead.Ready -> {
                            runCatching { read.content.destroy() }
                            editedOriginalRoot = orig.threadRootEventId()
                            false
                        }
                        EventContentRead.Failed -> true
                    }
                }
                if (originalRedacted) return@use null
            }
            val event = quietly { openRoom.loadOrFetchEvent(entry.eventId) }
            if (event != null) {
                return@use event.use { fetched ->
                    if (fetched.senderId() == userId) return@use null
                    val read = readEventContent(fetched)
                    if (read !is EventContentRead.Ready) return@use null
                    try {
                        val content = (read.content as? TimelineEventContent.MessageLike)?.content ?: return@use null
                        val resolvedThreadRoot = fetched.threadRootEventId() ?: editedOriginalRoot ?: entry.threadRootId
                        // Synapse's `/notifications` `read` flag is room-level; let thread-specific receipts decide threads.
                        val initialUnread = if (resolvedThreadRoot != null) true else !entry.read
                        val editTarget = entry.editedEventId?.takeIf { it != entry.eventId }
                        var kind = when {
                            content is MessageLikeEventContent.ReactionContent -> ActivityKind.Reaction
                            entry.hasHighlight -> ActivityKind.Mention
                            resolvedThreadRoot != null -> ActivityKind.ThreadReply
                            else -> ActivityKind.Message
                        }
                        var resolvedEventId = editTarget ?: entry.eventId
                        var receiptEventId = if (editTarget != null) entry.eventId else null
                        var reactedToText: String? = null
                        var finalThreadRoot = resolvedThreadRoot
                        val body = when (content) {
                            is MessageLikeEventContent.RoomMessage -> {
                                // Encrypted edits carry no plaintext envelope, so fall back to the decrypted RoomMessage.
                                val html = (if (editTarget != null) entry.formattedBody else null) ?: htmlBody(content)
                                val rawBody = (if (editTarget != null && entry.body != null) {
                                    if (content.inReplyToEventId != null) NotificationText.withoutReplyFallback(entry.body) else entry.body
                                } else null) ?: text(content)
                                // shortcut: pinned matrix-rust-sdk's TimelineEvent does not expose m.mentions; infer encrypted
                                // backfill mentions from HTML mention pills until the SDK exposes mentions directly.
                                if (isEncrypted && html != null && MessageBodyRenderer.render("", html).any { it.mention == userId }) {
                                    kind = ActivityKind.Mention
                                }
                                val base = rawBody ?: "Shared a file"
                                val mentioned = DisplayNames.mentioned(base)
                                if (mentioned.isEmpty()) base else {
                                    val names = buildMap {
                                        for (id in mentioned) put(id, memberInfo(id).first)
                                    }
                                    DisplayNames.mentions(base, names)
                                }
                            }
                            is MessageLikeEventContent.ReactionContent -> {
                                resolvedEventId = content.relatedEventId
                                receiptEventId = null
                                val target = withTimeoutOrNull(LOOKUP_MILLIS) { reactedEvent(entry.roomId, content.relatedEventId) }
                                reactedToText = target?.text
                                finalThreadRoot = target?.threadRoot ?: finalThreadRoot
                                entry.reactionKey.orEmpty()
                            }
                            is MessageLikeEventContent.Sticker -> "Shared a sticker"
                            is MessageLikeEventContent.Poll -> content.question
                            is MessageLikeEventContent.RoomEncrypted -> ENCRYPTED_PLACEHOLDER
                            else -> return@use null
                        }
                        // Encrypted edits are kept only if decryption revealed a mention.
                        if (editTarget != null && isEncrypted && kind != ActivityKind.Mention) return@use null
                        ActivityItem(
                            id = "${entry.roomId} ${entry.eventId}", roomId = entry.roomId, eventId = resolvedEventId,
                            roomName = roomSummary.name, direct = roomSummary.direct,
                            senderName = senderName, initials = AvatarPlaceholder.initials(senderName),
                            colorIndex = AvatarPlaceholder.colorIndex(senderName), body = body.take(4096),
                            timestamp = fetched.timestamp().coerceAtMost(Long.MAX_VALUE.toULong()).toLong(),
                            kind = kind, threadRoot = finalThreadRoot, reactedTo = reactedToText,
                            unread = initialUnread, avatarUrl = senderAvatar, receiptEventId = receiptEventId,
                        )
                    } finally {
                        runCatching { read.content.destroy() }
                    }
                }
            }
            // Fall back to plaintext fields from the server notification only when the event wasn't encrypted.
            if (isEncrypted) return@use null
            val resolvedThreadRoot = editedOriginalRoot ?: entry.threadRootId
            val initialUnread = if (resolvedThreadRoot != null) true else !entry.read
            val editTarget = entry.editedEventId?.takeIf { it != entry.eventId }
            when (entry.eventType) {
                "m.room.message" -> {
                    val base = entry.body?.let {
                        if (entry.inReplyToId != null) NotificationText.withoutReplyFallback(it) else it
                    } ?: "Shared a file"
                    val mentioned = DisplayNames.mentioned(base)
                    val formatted = if (mentioned.isEmpty()) base else {
                        val names = buildMap { for (id in mentioned) put(id, memberInfo(id).first) }
                        DisplayNames.mentions(base, names)
                    }
                    ActivityItem(
                        id = "${entry.roomId} ${entry.eventId}", roomId = entry.roomId,
                        eventId = editTarget ?: entry.eventId, roomName = roomSummary.name, direct = roomSummary.direct,
                        senderName = senderName, initials = AvatarPlaceholder.initials(senderName),
                        colorIndex = AvatarPlaceholder.colorIndex(senderName), body = formatted.take(4096),
                        timestamp = entry.timestampMs,
                        kind = when {
                            entry.hasHighlight -> ActivityKind.Mention
                            resolvedThreadRoot != null -> ActivityKind.ThreadReply
                            else -> ActivityKind.Message
                        },
                        threadRoot = resolvedThreadRoot, unread = initialUnread, avatarUrl = senderAvatar,
                        receiptEventId = if (editTarget != null) entry.eventId else null,
                    )
                }
                "m.reaction" -> {
                    val targetId = entry.reactionTargetId ?: return@use null
                    val target = withTimeoutOrNull(LOOKUP_MILLIS) { reactedEvent(entry.roomId, targetId) }
                    ActivityItem(
                        id = "${entry.roomId} ${entry.eventId}", roomId = entry.roomId, eventId = targetId,
                        roomName = roomSummary.name, direct = roomSummary.direct,
                        senderName = senderName, initials = AvatarPlaceholder.initials(senderName),
                        colorIndex = AvatarPlaceholder.colorIndex(senderName), body = entry.reactionKey.orEmpty().take(4096),
                        timestamp = entry.timestampMs, kind = ActivityKind.Reaction,
                        threadRoot = target?.threadRoot ?: resolvedThreadRoot, reactedTo = target?.text,
                        unread = initialUnread, avatarUrl = senderAvatar,
                    )
                }
                "m.sticker" -> ActivityItem(
                    id = "${entry.roomId} ${entry.eventId}", roomId = entry.roomId, eventId = entry.eventId,
                    roomName = roomSummary.name, direct = roomSummary.direct,
                    senderName = senderName, initials = AvatarPlaceholder.initials(senderName),
                    colorIndex = AvatarPlaceholder.colorIndex(senderName), body = "Shared a sticker",
                    timestamp = entry.timestampMs,
                    kind = if (resolvedThreadRoot != null) ActivityKind.ThreadReply else ActivityKind.Message,
                    threadRoot = resolvedThreadRoot, unread = initialUnread, avatarUrl = senderAvatar,
                )
                else -> null
            }
        }
    }

    private fun needsHydration(id: String): Boolean = synchronized(stateLock) {
        if (id in removedIds) return@synchronized false
        val existing = mutableItems.value.firstOrNull { it.id == id } ?: return@synchronized true
        existing.body == ENCRYPTED_PLACEHOLDER
    }

    private fun isRemovedLocked(item: ActivityItem): Boolean {
        if (item.id in removedIds) return true
        if (item.kind != ActivityKind.Reaction && item.receiptEventId != null && "${item.roomId} ${item.eventId}" in removedIds) {
            return true
        }
        return false
    }

    private fun readEarlierLocked(item: ActivityItem) =
        readThrough[item.roomId to item.threadRoot]?.let { item.timestamp <= it } == true

    private fun scrubReactionLocked(item: ActivityItem): ActivityItem =
        if (item.kind == ActivityKind.Reaction && item.reactedTo != null && "${item.roomId} ${item.eventId}" in removedIds) {
            item.copy(reactedTo = null)
        } else item

    private suspend fun loadReceipt(room: Room, type: ReceiptType, thread: ReceiptThread): UserReceipt? = try {
        room.loadUserReceipt(type, thread, userId)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }

    /** Atomically merges a hydrated backfill batch in a single sort/publish pass under [stateLock]. */
    private fun recordBackfilledBatch(batch: List<ActivityItem>): Set<String> = synchronized(stateLock) {
        val reconcileRooms = HashSet<String>()
        mutableItems.update { current ->
            val byId = current.associateByTo(LinkedHashMap()) { it.id }
            var changed = false
            for (raw in batch) {
                if (isRemovedLocked(raw)) continue
                val item = scrubReactionLocked(raw)
                val previous = byId[item.id]
                if (previous != null) {
                    if (previous.body == ENCRYPTED_PLACEHOLDER && item.body != ENCRYPTED_PLACEHOLDER) {
                        val merged = item.copy(
                            unread = previous.unread,
                            reactedTo = item.reactedTo ?: previous.reactedTo,
                            threadRoot = item.threadRoot ?: previous.threadRoot,
                            receiptEventId = item.receiptEventId ?: previous.receiptEventId,
                        )
                        byId[item.id] = scrubReactionLocked(merged)
                        changed = true
                        if (merged.unread) reconcileRooms += merged.roomId
                    }
                } else {
                    val item = if (readEarlierLocked(item)) item.copy(unread = false) else item
                    byId[item.id] = item
                    changed = true
                    if (item.unread) reconcileRooms += item.roomId
                }
            }
            if (!changed) current
            else byId.values.sortedWith(compareByDescending<ActivityItem> { it.timestamp }.thenBy { it.id }).take(MAX_ITEMS)
        }
        reconcileRooms
    }

    private fun add(raw: ActivityItem) {
        synchronized(stateLock) {
            if (isRemovedLocked(raw)) return
            val item = scrubReactionLocked(raw)
            mutableItems.update { current ->
                // A later decryption of the same event replaces it in place, read if it was.
                val previous = current.firstOrNull { it.id == item.id }
                // A second delivery whose lookup failed keeps the text and thread root the first found.
                val merged = scrubReactionLocked(item.copy(
                    unread = previous?.unread ?: (item.unread && !readEarlierLocked(item)),
                    reactedTo = item.reactedTo ?: previous?.reactedTo,
                    threadRoot = item.threadRoot ?: previous?.threadRoot,
                    receiptEventId = item.receiptEventId ?: previous?.receiptEventId,
                ))
                (current.filterNot { it.id == item.id } + merged)
                    .sortedWith(compareByDescending<ActivityItem> { it.timestamp }.thenBy { it.id }).take(MAX_ITEMS)
            }
        }
    }
}

internal sealed interface EventContentRead {
    data class Ready(val content: TimelineEventContent) : EventContentRead
    data object Redacted : EventContentRead
    data object Failed : EventContentRead
}

internal fun readEventContent(event: TimelineEvent): EventContentRead = try {
    EventContentRead.Ready(event.content())
} catch (error: ClientException.Generic) {
    if (error.msg == "Failed to get original content") EventContentRead.Redacted else EventContentRead.Failed
} catch (_: Exception) {
    EventContentRead.Failed
}

private data class RawEventMeta(
    val isEdit: Boolean = false,
    val editedEventId: String? = null,
    val newBody: String? = null,
    val reactionKey: String = "",
    val redacts: String? = null,
)

private fun parseRawEventMeta(rawEvent: String): RawEventMeta {
    val json = runCatching { JSONObject(rawEvent) }.getOrNull() ?: return RawEventMeta()
    val content = json.optJSONObject("content")
    val redacts = (content?.optNonEmptyString("redacts") ?: json.optNonEmptyString("redacts"))
        ?.takeIf { isMatrixId(it, "$") }
    if (content == null) return RawEventMeta(redacts = redacts)
    val relatesTo = content.optJSONObject("m.relates_to") ?: return RawEventMeta(redacts = redacts)
    val isEdit = relatesTo.optNonEmptyString("rel_type") == "m.replace"
    val editedEventId = if (isEdit) relatesTo.optNonEmptyString("event_id")?.takeIf { isMatrixId(it, "$") } else null
    val newBody = if (isEdit) content.optJSONObject("m.new_content")?.optNonEmptyString("body") else null
    val reactionKey = relatesTo.optString("key", "")
    return RawEventMeta(isEdit, editedEventId, newBody, reactionKey, redacts)
}

private suspend fun fetchNotificationsPage(client: Client, from: String?): String? = withContext(Dispatchers.IO) {
    val session = runCatching { client.session() }.getOrNull() ?: return@withContext null
    val base = runCatching { URI(session.homeserverUrl.trimEnd('/')) }.getOrNull() ?: return@withContext null
    val host = base.host ?: return@withContext null
    val safeScheme = base.scheme == "https" ||
        (base.scheme == "http" && host in setOf("localhost", "127.0.0.1", "::1", "[::1]"))
    if (!safeScheme || base.rawUserInfo != null) return@withContext null
    val query = buildString {
        append("limit=50")
        if (!from.isNullOrEmpty()) {
            append("&from=")
            append(URLEncoder.encode(from, "UTF-8"))
        }
    }
    val url = URI("${session.homeserverUrl.trimEnd('/')}/_matrix/client/v3/notifications?$query").toURL()
    val connection = (url.openConnection() as? HttpURLConnection) ?: return@withContext null
    try {
        connection.requestMethod = "GET"
        connection.useCaches = false
        connection.instanceFollowRedirects = false
        connection.connectTimeout = HTTP_TIMEOUT_MS
        connection.readTimeout = HTTP_TIMEOUT_MS
        connection.setRequestProperty("Authorization", "Bearer ${session.accessToken}")
        connection.setRequestProperty("Cache-Control", "no-cache")
        if (connection.responseCode != HttpURLConnection.HTTP_OK) return@withContext null
        connection.inputStream.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(8_192)
            var total = 0
            while (true) {
                currentCoroutineContext().ensureActive()
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > MAX_RESPONSE_BYTES) return@withContext null
                out.write(buffer, 0, read)
            }
            out.toString(Charsets.UTF_8.name())
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    } finally {
        connection.disconnect()
    }
}

private fun htmlBody(content: MessageLikeEventContent.RoomMessage): String? {
    fun html(formatted: FormattedBody?) = formatted?.takeIf { it.format is MessageFormat.Html }?.body
    return when (val type = content.messageType) {
        is MessageType.Text -> html(type.content.formatted)
        is MessageType.Notice -> html(type.content.formatted)
        is MessageType.Emote -> html(type.content.formatted)
        else -> null
    }
}

/** Sync notifications and fetched events come as sent, so a reply's body still opens with the message it quotes. */
private fun text(content: MessageLikeEventContent.RoomMessage): String? = when (val type = content.messageType) {
    is MessageType.Text -> type.content.body
    is MessageType.Notice -> type.content.body
    is MessageType.Emote -> type.content.body
    else -> null
}?.let { if (content.inReplyToEventId != null) NotificationText.withoutReplyFallback(it) else it }

/** The text and thread root of a reacted message, from the SDK's cache or else the server; null when it can't be read. */
internal suspend fun reactedEvent(client: Client, roomId: String, eventId: String): ReactedEvent? = withContext(Dispatchers.Default) {
    try {
        client.getRoom(roomId)?.use { room ->
            room.loadOrFetchEvent(eventId).use { event ->
                val read = readEventContent(event)
                if (read !is EventContentRead.Ready) return@use null
                try {
                    val body = ((read.content as? TimelineEventContent.MessageLike)?.content as? MessageLikeEventContent.RoomMessage)?.let(::text)
                    ReactedEvent(body, event.threadRootEventId())
                } finally {
                    runCatching { read.content.destroy() }
                }
            }
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }
}
