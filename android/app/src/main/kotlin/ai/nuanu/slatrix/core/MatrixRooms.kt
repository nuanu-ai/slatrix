package ai.nuanu.slatrix.core

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.matrix.rustcomponents.sdk.DateDividerMode
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.TypingNotificationsListener
import org.matrix.rustcomponents.sdk.FormattedBody
import org.matrix.rustcomponents.sdk.JoinRule
import org.matrix.rustcomponents.sdk.LatestEventValue
import org.matrix.rustcomponents.sdk.MessageContent
import org.matrix.rustcomponents.sdk.MessageFormat
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.MsgLikeKind
import org.matrix.rustcomponents.sdk.NotificationProcessSetup
import org.matrix.rustcomponents.sdk.NotificationStatus
import org.matrix.rustcomponents.sdk.ReceiptType
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.RoomInfo
import org.matrix.rustcomponents.sdk.RoomInfoListener
import org.matrix.rustcomponents.sdk.RoomList
import org.matrix.rustcomponents.sdk.RoomListDynamicEntriesController
import org.matrix.rustcomponents.sdk.RoomListEntriesDynamicFilterKind
import org.matrix.rustcomponents.sdk.RoomListEntriesListener
import org.matrix.rustcomponents.sdk.RoomListEntriesUpdate
import org.matrix.rustcomponents.sdk.RoomListEntriesWithDynamicAdaptersResult
import org.matrix.rustcomponents.sdk.RoomListServiceState
import org.matrix.rustcomponents.sdk.RoomListServiceStateListener
import org.matrix.rustcomponents.sdk.RoomNotificationMode
import org.matrix.rustcomponents.sdk.SpaceService
import org.matrix.rustcomponents.sdk.SyncService
import org.matrix.rustcomponents.sdk.SyncServiceState
import org.matrix.rustcomponents.sdk.SyncServiceStateObserver
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineFilter
import org.matrix.rustcomponents.sdk.TimelineFocus
import org.matrix.rustcomponents.sdk.TimelineItemContent
import uniffi.matrix_sdk_ui.TimelineReadReceiptTracking
import uniffi.ruma_events.MessageLikeEventType
import uniffi.ruma_events.StateEventType

data class RoomSummary(
    val id: String,
    val name: String,
    val direct: Boolean,
    val topic: String,
    val unread: UnreadBadge,
    val initials: String,
    val colorIndex: Int,
    val spaceIds: Set<String> = emptySet(),
    val latest: LatestMessage? = null,
    val starred: Boolean = false,
    val isPrivate: Boolean = false,
    /** Where its unread messages start, which it opens at; null when it has none to resume. */
    val resumeAt: String? = null,
    /** False where the room's power levels keep you from posting; unknown ones leave the composer. */
    val canPost: Boolean = true,
    val memberCount: Int = 0,
    /** What the room's power levels let you change; unknown ones offer nothing, and inviting is checked when you do. */
    val canEditName: Boolean = false,
    val canEditTopic: Boolean = false,
    val canInvite: Boolean = true,
    val canPin: Boolean = false,
    /** The pinned messages' event IDs, in the order they were pinned. */
    val pinned: List<String> = emptyList(),
    val avatarUrl: String? = null,
    /** The other person in a direct message between two. */
    val partnerId: String? = null,
    /** Their dot; null when unknown or the server doesn't share presence. */
    val presence: Presence? = null,
    /** Someone else is typing in this direct message. */
    val typing: Boolean = false,
    /** Unread mentions, which Activity's badge counts. */
    val mentions: Long = 0,
    val muted: Boolean = false,
)

/** A room's newest event; [body] is null when there is nothing to preview, such as a membership change. */
data class LatestMessage(val body: String?, val timestamp: Long, val own: Boolean)

data class SpaceSummary(
    val id: String,
    val name: String,
    val isTopLevel: Boolean = true,
    val initials: String = AvatarPlaceholder.initials(name),
    val colorIndex: Int = AvatarPlaceholder.colorIndex(name),
    val avatarUrl: String? = null,
)

data class RoomListState(
    val rooms: List<RoomSummary> = emptyList(),
    val loading: Boolean = true,
    val error: String? = null,
    val spaces: List<SpaceSummary> = emptyList(),
    /** False until the first space lookup finishes; rooms show at once, with no [RoomSummary.spaceIds] yet. */
    val spacesKnown: Boolean = false,
    /** Invitations waiting for you, to conversations and workspaces alike. */
    val invitations: List<Invitation> = emptyList(),
)

/**
 * A room's unread flag, shared by everything here that sets it: the reader raising it, on Home or in the conversation,
 * calls off a read still on its way, which would lower it again.
 */
internal class UnreadFlag private constructor() {
    private val lock = Mutex()
    /** Changes each time the reader marks the room unread; a read keeps the one it began with. */
    @Volatile var raised = 0
        private set

    suspend fun raise(room: Room) = lock.withLock { raised++; room.setUnreadFlag(true) }

    /** False when the room was marked unread since [seen]. */
    suspend fun lower(room: Room, seen: Int): Boolean = lock.withLock { (raised == seen).also { if (it) room.setUnreadFlag(false) } }

    companion object {
        private val rooms = ConcurrentHashMap<String, UnreadFlag>()
        fun of(roomId: String): UnreadFlag = rooms.getOrPut(roomId) { UnreadFlag() }
    }
}

/** A room that just transitioned to read (or left) via sync, with its latest known event timestamp. */
data class ReadRoom(val roomId: String, val throughTimestamp: Long?, val left: Boolean = false)

class MatrixRooms(scope: CoroutineScope, internal val client: Client, private val foreground: StateFlow<Boolean> = MutableStateFlow(true),
    private val network: Flow<NetworkStatus> = emptyFlow(),
    private val presenceOf: suspend (String) -> String? = { serverPresence(client, it) },
    private val stalledSyncTimeoutMillis: Long = 20_000L, sendQuietMillis: Long = 120_000L,
    private val silentSyncWait: suspend () -> Unit = { delay(90_000L) },
    private val longWait: suspend () -> Unit = { delay(20_000L) },
    /** The messages the server had refused when the app last ran, and where to keep them for the next time. */
    refused: Set<String> = emptySet(), saveRefused: (Set<String>) -> Unit = {},
    /** Whether something waits to reach the send queues. */
    private val outgoing: Flow<Boolean> = flowOf(false)) {
    private val syncLock = Mutex()
    private val activeSync = MutableStateFlow<SyncService?>(null)
    private val mutableState = MutableStateFlow(RoomListState())
    val state: StateFlow<RoomListState> = mutableState.asStateFlow()
    private val mutableConnection = MutableStateFlow(ConnectionState.Connecting)
    val connection: StateFlow<ConnectionState> = mutableConnection.asStateFlow()
    private val mutableReadRooms = MutableSharedFlow<ReadRoom>(extraBufferCapacity = 64)
    /** Rooms that just transitioned from unread to read (or were left) via sync, e.g. read on another device. */
    val readRooms: SharedFlow<ReadRoom> = mutableReadRooms.asSharedFlow()
    private val events = Channel<Event>(Channel.UNLIMITED)
    private val retries = Channel<Unit>(Channel.CONFLATED)
    private val summaries = mutableMapOf<String, RoomSummary>()
    private val spaces = mutableMapOf<String, SpaceSummary>()
    private val invitations = mutableMapOf<String, Invitation>()
    private var parents: Map<String, List<String>>? = null
    private var presence = emptyMap<String, Presence>()
    private val typing = mutableSetOf<String>()
    private val spaceRequests = Channel<SpaceRequest>(Channel.UNLIMITED)
    private val followed = mutableMapOf<String, Followed>()
    private val syncGeneration = AtomicLong()
    private val responseGeneration = AtomicLong()
    private var error: String? = null
    private var isOffline = false
    private var syncRunning = false
    private var syncResponded = false
    private var stalled = false
    /** The wait under way before the notice says it can’t connect; 0 while there is none. */
    private val longWaitNumber = MutableStateFlow(1L)
    private var longWaits = 1L
    private var hasConnected = false
    private var networkAvailable: Boolean? = null
    private val sendQueues = RoomSendQueues(client, connection, foreground, sendQuietMillis, refused, saveRefused)
    /** Whether anything you sent, in any conversation, still waits to go out. */
    val unsent: Flow<Boolean> = combine(sendQueues.unsent, outgoing) { queued, waits -> queued || waits }.distinctUntilChanged()
    /** Deletions, edits and reactions the server refused, as they're cancelled out of the send queues. */
    val refusedChanges get() = sendQueues.undone

    // Room calls block on the SDK, so the list never builds on the main thread.
    private val worker = scope.launch {
        launch { sendQueues.run() }
        withContext(Dispatchers.Default) { followRooms() }
    }

    private suspend fun followRooms() {
        try {
            coroutineScope {
                launch { sync() }
                launch { followLongWait() }
                launch { refreshSpaces() }
                launch { followPresence() }
                add(client.rooms())
                // After add's lookup, so the first space result covers the cached rooms, and before publish, so an empty account gets one.
                spaceRequests.trySend(SpaceRequest.Rebuild)
                publish()
                for (first in events) {
                    var event: Event? = first
                    while (event != null) {
                        handle(event)
                        event = events.tryReceive().getOrNull()
                    }
                    publish()
                }
            }
        } finally {
            followed.values.forEach { it.release() }
            followed.clear()
            events.close()
            retries.close()
            spaceRequests.close()
        }
    }

    /** Sends what still waits though the app is hidden; false when some of it needs another try. */
    suspend fun finishSending(): Boolean {
        do {
            outgoing.first { !it }
            if (!sendQueues.finish()) return false
            // A reply that just went may owe the channel its copy.
        } while (outgoing.first())
        return true
    }

    /** Starts sync over at once, as Try now does, and has the notice say it is reconnecting again. */
    fun retry() {
        events.trySend(Event.TryNow)
        retries.trySend(Unit)
        spaceRequests.trySend(SpaceRequest.Rebuild)
    }

    suspend fun close() { worker.cancelAndJoin() }

    /** Stars or unstars a conversation with Matrix's favourite tag, which the account's other clients show as starred too. */
    suspend fun setStarred(roomId: String, starred: Boolean): Boolean = withContext(Dispatchers.Default) {
        try {
            client.getRoom(roomId)?.use { it.setIsFavourite(starred, null) } != null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Marks a conversation read, with receipts and the fully-read marker at its newest message, or unread, with Matrix's
     * flag, which the account's other clients show too, as on the Mac.
     */
    suspend fun setUnread(roomId: String, unread: Boolean): Boolean {
        val flag = UnreadFlag.of(roomId)
        val seen = flag.raised
        return withContext(Dispatchers.Default) { try {
            client.getRoom(roomId)?.use { room ->
                if (!unread) {
                    // The room's newest event may be a reply in a thread. The SDK leaves those out of the channel's unread
                    // count, and a receipt on one too, so the channel's own newest event gets its receipt first. The room's
                    // is looked up before that goes out, so what comes meanwhile stays unread.
                    room.timeline().use { whole ->
                        val newest = whole.latestEventId()
                        room.timelineWithConfiguration(TimelineConfiguration(TimelineFocus.Live(hideThreadedEvents = true), TimelineFilter.All, null,
                            DateDividerMode.DAILY, TimelineReadReceiptTracking.DISABLED, false)).use { it.markAsRead(ReceiptType.READ) }
                        if (newest != null) {
                            whole.sendReadReceipt(ReceiptType.READ, newest)
                            whole.sendReadReceipt(ReceiptType.FULLY_READ, newest)
                        }
                    }
                }
                if (unread) flag.raise(room) else flag.lower(room, seen)
            } != null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        } }
    }

    /** Marks these conversations read at once, and returns the ones that failed. */
    suspend fun markAllRead(roomIds: List<String>): List<String> = coroutineScope {
        roomIds.map { id -> async { id.takeUnless { setUnread(id, false) } } }.awaitAll().filterNotNull()
    }

    suspend fun notification(roomId: String, eventId: String): NotificationStatus? = withContext(Dispatchers.Default) {
        withTimeoutOrNull(15_000) {
            val service = activeSync.filterNotNull().first()
            syncLock.withLock {
                if (activeSync.value !== service) return@withLock null
                client.notificationClient(NotificationProcessSetup.SingleProcess(service)).use {
                    it.getNotification(roomId, eventId)
                }
            }
        }
    }

    private suspend fun handle(event: Event) {
        when (event) {
            // A room you leave is released; if it comes back, the list adds it again. An invitation stays followed.
            is Event.Info -> if (followed[event.info.id] === event.room) {
                val wasSpace = event.info.id in spaces
                accept(event.info)
                // Space ancestry changes only with a space.
                if (event.info.isSpace || wasSpace) spaceRequests.trySend(SpaceRequest.Rebuild)
            }
            is Event.Typing -> if (followed[event.id] === event.room) {
                if (event.typing) typing += event.id else typing -= event.id
                summaries[event.id]?.let { if (it.typing != event.typing) summaries[event.id] = it.copy(typing = event.typing) }
            }
            is Event.Presence -> {
                presence = event.dots
                summaries.replaceAll { _, room -> room.partnerId?.let(presence::get).let { if (it == room.presence) room else room.copy(presence = it) } }
            }
            is Event.Spaces -> {
                if (event.parents != null) {
                    parents = event.parents
                    summaries.replaceAll { _, room ->
                        val ancestors = ancestors(room.id)
                        if (ancestors == room.spaceIds) room else room.copy(spaceIds = ancestors)
                    }
                    spaces.replaceAll { id, space -> topLevel(id).let { if (it == space.isTopLevel) space else space.copy(isTopLevel = it) } }
                } else if (parents == null) {
                    parents = emptyMap()
                }
                if (event.error != null) error = event.error
            }
            // A listed room's own info updates report its changes, leaving included, so only new rooms need reading.
            is Event.Entries -> if (event.generation == syncGeneration.get()) {
                val listed = event.updates.flatMap {
                    when (it) {
                        is RoomListEntriesUpdate.Append -> it.values
                        is RoomListEntriesUpdate.Reset -> it.values
                        is RoomListEntriesUpdate.PushFront -> listOf(it.value)
                        is RoomListEntriesUpdate.PushBack -> listOf(it.value)
                        is RoomListEntriesUpdate.Insert -> listOf(it.value)
                        is RoomListEntriesUpdate.Set -> listOf(it.value)
                        else -> emptyList()
                    }
                }
                add(listed)
            }
            is Event.Connection -> if (event.generation == syncGeneration.get()) {
                error = event.error
                isOffline = event.offline
                syncRunning = event.running
                if (!event.running) syncResponded = false
                updateConnection()
            }
            is Event.SyncResponse -> if (event.generation == syncGeneration.get() && event.observer == responseGeneration.get()) {
                syncResponded = event.state.hasResponse
                updateConnection()
            }
            is Event.Network -> if (event.generation == syncGeneration.get()) {
                networkAvailable = event.available
                if (!event.available || event.routeChanged) { syncResponded = false; forgetLongWait() }
                updateConnection()
            }
            is Event.Visibility -> if (event.generation == syncGeneration.get()) {
                // Said here and not left to Paused: the app can be back in front before this is handled.
                if (!event.visible) { syncResponded = false; forgetLongWait() }
                updateConnection()
            }
            is Event.Unanswered -> if (event.generation == syncGeneration.get()) {
                syncResponded = false
                updateConnection()
            }
            Event.TryNow -> {
                forgetLongWait()
                updateConnection()
            }
            // A wait that ran out behind whatever started it over no longer counts.
            is Event.WaitedLong -> if (event.wait == longWaitNumber.value) {
                stalled = true
                updateConnection()
            }
        }
    }

    private fun forgetLongWait() {
        stalled = false
        longWaitNumber.value = 0L
    }

    private fun updateConnection() {
        val next = ConnectionState.resolve(networkAvailable, foreground.value, syncRunning, syncResponded,
            isOffline || error != null, hasConnected, stalled)
        val wasConnected = mutableConnection.value == ConnectionState.Connected
        if (mutableConnection.value != next) connectionLog.info(
            "event=connection state=$next network=$networkAvailable foreground=${foreground.value} running=$syncRunning responded=$syncResponded")
        mutableConnection.value = next
        // Can’t connect is about how long the server has been silent, whatever was tried in between: only an answer,
        // a lost or new network, the background or Try now starts that wait over.
        when (next) {
            ConnectionState.Connecting, ConnectionState.Reconnecting ->
                if (longWaitNumber.value == 0L) longWaitNumber.value = ++longWaits
            ConnectionState.Stalled -> Unit
            else -> forgetLongWait()
        }
        if (next == ConnectionState.Connected) {
            hasConnected = true
            // A network error pauses send queues; resume only after the server answers again.
            if (!wasConnected) sendQueues.connected()
        }
    }

    /** Reads and starts following the rooms in [listed] that aren't followed yet. */
    private suspend fun add(listed: List<Room>) {
        val ids = mutableListOf<String>()
        for (room in listed) {
            var entry: Followed? = null
            try {
                val id = room.id()
                if (id in followed) {
                    room.close()
                    continue
                }
                entry = Followed(room)
                followed[id] = entry
                entry.handle = room.subscribeToRoomInfoUpdates(object : RoomInfoListener {
                    override fun call(roomInfo: RoomInfo) { events.trySend(Event.Info(roomInfo, entry)) }
                })
                val info = room.roomInfo()
                currentCoroutineContext().ensureActive()
                // A direct message's row says when the other person types, in place of its latest message.
                if (info.isDirect) {
                    val me = room.ownUserId()
                    entry.typingHandle = room.subscribeToTypingNotifications(object : TypingNotificationsListener {
                        override fun call(typingUserIds: List<String>) { events.trySend(Event.Typing(id, typingUserIds.any { it != me }, entry)) }
                    })
                }
                accept(info)
                ids += id
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Unfollowed, so the list's next reset reads it again.
                entry?.let { followed.values.remove(it); it.release() } ?: room.close()
                error = "Couldn’t load some conversations."
            }
        }
        if (ids.isEmpty()) return
        if (ids.any { it in spaces }) spaceRequests.trySend(SpaceRequest.Rebuild)
        spaceRequests.trySend(SpaceRequest.Lookup(ids))
    }

    private suspend fun accept(info: RoomInfo) {
        val placement = RoomPlacement.of(info.isSpace, info.membership)
        if (placement == RoomPlacement.Ignored) {
            if (summaries.remove(info.id) != null) mutableReadRooms.tryEmit(ReadRoom(info.id, null, left = true))
            spaces.remove(info.id)
            invitations.remove(info.id)
            followed.remove(info.id)?.release()
            return
        }
        // A direct message without a name of its own is named for the other person, as everyone is named everywhere.
        val counterpart = info.heroes.singleOrNull()?.takeIf { info.isDirect && info.rawName.isNullOrBlank() }
        val name = counterpart?.let { DisplayNames.name(it.userId, it.displayName) } ?: info.displayName?.takeIf { it.isNotBlank() } ?: info.id
        // Still followed, so accepting it, here or on another device, turns it into the conversation or workspace it is.
        if (info.membership == Membership.INVITED) {
            summaries.remove(info.id)
            spaces.remove(info.id)
            val invitation = Invitation(info.id, name, direct = info.isDirect, space = info.isSpace,
                inviter = info.inviter?.nameOf())
            if (invitations[info.id] != invitation) invitations[info.id] = invitation
            return
        }
        // A joined invitation's workspaces may have changed since it was looked up.
        if (invitations.remove(info.id) != null) spaceRequests.trySend(SpaceRequest.Lookup(listOf(info.id)))
        if (placement == RoomPlacement.Workspace) {
            summaries.remove(info.id)
            val space = SpaceSummary(id = info.id, name = name, isTopLevel = topLevel(info.id), avatarUrl = info.avatarUrl)
            if (spaces[info.id] != space) spaces[info.id] = space
            return
        }
        spaces.remove(info.id)
        val messages = info.numUnreadMessages.clampedLong()
        val unread = RoomUnread(
            direct = info.isDirect, muted = info.cachedUserDefinedNotificationMode == RoomNotificationMode.MUTE,
            markedUnread = info.isMarkedUnread, messages = messages,
            // Non-message notifications (such as thread edits) must not bold a read channel or inflate DM counts.
            notifications = minOf(info.numUnreadNotifications.clampedLong(), messages),
            mentions = info.numUnreadMentions.clampedLong(),
        )
        val partner = info.heroes.singleOrNull()?.userId?.takeIf { info.isDirect }
        val summary = RoomSummary(
            id = info.id, name = name, direct = info.isDirect, topic = info.topic.orEmpty(),
            unread = UnreadBadge.forRoom(unread), mentions = unread.mentions, muted = unread.muted,
            initials = AvatarPlaceholder.initials(name), colorIndex = AvatarPlaceholder.colorIndex(name),
            spaceIds = ancestors(info.id),
            latest = followed[info.id]?.let { latest(it.room) },
            starred = info.isFavourite,
            // A direct message without a picture of its own shows the other person's.
            avatarUrl = info.avatarUrl ?: info.heroes.singleOrNull()?.avatarUrl?.takeIf { info.isDirect },
            partnerId = partner,
            presence = partner?.let(presence::get),
            typing = info.id in typing,
            // Slack's private channel: only an invitation lets someone in. A restricted room is open to its space, a public channel.
            isPrivate = info.joinRule.let { it is JoinRule.Invite || it is JoinRule.Knock || it is JoinRule.Private },
            resumeAt = UnreadLine.resumeAt(unread, info.fullyReadEventId),
            canPost = info.powerLevels?.canOwnUserSendMessage(MessageLikeEventType.RoomMessage) ?: true,
            memberCount = info.joinedMembersCount.coerceAtMost(Int.MAX_VALUE.toULong()).toInt(),
            canEditName = info.powerLevels?.canOwnUserSendState(StateEventType.RoomName) ?: false,
            canEditTopic = info.powerLevels?.canOwnUserSendState(StateEventType.RoomTopic) ?: false,
            canInvite = info.powerLevels?.canOwnUserInvite() ?: true,
            canPin = info.powerLevels?.canOwnUserPinUnpin() ?: false,
            pinned = info.pinnedEventIds,
        )
        // An unchanged room keeps its instance, so its row skips recomposition.
        val previous = summaries[info.id]
        if (previous != null && previous.unread != UnreadBadge.None && summary.unread == UnreadBadge.None) {
            mutableReadRooms.tryEmit(ReadRoom(info.id, summary.latest?.timestamp))
        }
        if (previous != summary) summaries[info.id] = summary
    }

    private suspend fun latest(room: Room): LatestMessage? = try {
        val value = room.latestEvent()
        try {
            when (value) {
                is LatestEventValue.Remote -> LatestMessage(previewText(value.content), value.timestamp.clampedLong(), value.isOwn)
                is LatestEventValue.Local -> LatestMessage(previewText(value.content), value.timestamp.clampedLong(), own = true)
                else -> null
            }
        } finally {
            value.destroy()
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }

    private fun publish() {
        mutableState.value = RoomListState(
            // Direct messages newest first, the key the SDK's recency order uses; channels keep Slack's order by name.
            rooms = summaries.values.sortedWith(compareByDescending<RoomSummary> { room -> room.latest?.timestamp?.takeIf { room.direct } }
                .thenComparator { a, b -> String.CASE_INSENSITIVE_ORDER.compare(a.name, b.name) }.thenBy { it.id }),
            spaces = spaces.values.sortedWith(compareBy<SpaceSummary, String>(String.CASE_INSENSITIVE_ORDER) { it.name }.thenBy { it.id }),
            loading = false,
            error = error,
            spacesKnown = parents != null,
            invitations = invitations.values.sortedWith(compareBy<Invitation, String>(String.CASE_INSENSITIVE_ORDER) { it.name }.thenBy { it.id }),
        )
    }

    /** Each minute while connected, the dots of the people you message, recent ones first. */
    private suspend fun followPresence() {
        val me = runCatching { client.userId() }.getOrNull() ?: return
        while (true) {
            mutableConnection.first { it == ConnectionState.Connected }
            val people = mutableState.value.rooms.mapNotNull { it.partnerId }.take(50)
            events.send(Event.Presence(PresencePolicy.dots(me, people, presenceOf)))
            delay(60_000)
        }
    }

    private fun topLevel(id: String): Boolean = parents?.get(id).isNullOrEmpty()

    private fun ancestors(id: String): Set<String> {
        val known = parents ?: return emptySet()
        val result = mutableSetOf<String>()
        val pending = ArrayDeque(known[id].orEmpty())
        while (pending.isNotEmpty()) {
            val parent = pending.removeLast()
            if (result.add(parent)) pending.addAll(known[parent].orEmpty())
        }
        return result
    }

    /** Looks up the spaces new rooms sit in. Only a space or membership change rebuilds the graph and rereads every room. */
    private suspend fun refreshSpaces() {
        var service: SpaceService? = null
        var built = false
        val known = mutableMapOf<String, List<String>>()
        try {
            for (first in spaceRequests) {
                var rebuild = !built
                val ids = mutableSetOf<String>()
                var request: SpaceRequest? = first
                while (request != null) {
                    when (request) {
                        SpaceRequest.Rebuild -> rebuild = true
                        is SpaceRequest.Lookup -> ids += request.ids
                    }
                    request = spaceRequests.tryReceive().getOrNull()
                }
                // A failed lookup stays known, so the rebuild that follows a failure rereads it.
                ids.forEach { known.putIfAbsent(it, emptyList()) }
                try {
                    val current = service ?: client.spaceService().also { service = it }
                    currentCoroutineContext().ensureActive()
                    if (rebuild) {
                        // Parent lookups read the graph; only this call rebuilds it from cached state.
                        current.topLevelJoinedSpaces()
                        ids += known.keys
                    }
                    for (id in ids) known[id] = current.joinedParentIdsOfChild(id)
                    built = true
                    currentCoroutineContext().ensureActive()
                    events.trySend(Event.Spaces(known.toMap()))
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    built = false
                    events.trySend(Event.Spaces(null, "Couldn’t load workspaces."))
                }
            }
        } finally {
            service?.close()
        }
    }

    private suspend fun followLongWait() = longWaitNumber.collectLatest { wait ->
        if (wait == 0L) return@collectLatest
        longWait()
        events.trySend(Event.WaitedLong(wait))
    }

    private suspend fun sync() {
        var failures = 0
        while (currentCoroutineContext().isActive) {
            val generation = syncGeneration.incrementAndGet()
            val ended = Channel<Unit>(Channel.CONFLATED)
            val heard = MutableStateFlow(0L)
            val syncSettledAfterStart = AtomicBoolean(true)
            val failureStreak = AtomicInteger()
            var service: SyncService? = null
            var list: RoomList? = null
            var entries: RoomListEntriesWithDynamicAdaptersResult? = null
            var controller: RoomListDynamicEntriesController? = null
            var stream: TaskHandle? = null
            var stateHandle: TaskHandle? = null
            var responseHandle: TaskHandle? = null
            try {
                val current = client.syncService().withOfflineMode().finish()
                service = current
                currentCoroutineContext().ensureActive()
                stateHandle = current.state(object : SyncServiceStateObserver {
                    override fun onUpdate(state: SyncServiceState) {
                        connectionLog.info("event=sync_state state=$state")
                        if (state != SyncServiceState.IDLE) syncSettledAfterStart.set(true)
                        val error = when (state) {
                            SyncServiceState.ERROR, SyncServiceState.TERMINATED -> "Couldn’t sync conversations.".also { ended.trySend(Unit) }
                            else -> null
                        }
                        events.trySend(Event.Connection(error, generation, state == SyncServiceState.RUNNING,
                            offline = state == SyncServiceState.OFFLINE))
                    }
                })
                val roomListService = current.roomListService()
                fun observeResponses(observer: Long, afterStop: Boolean): TaskHandle {
                    return roomListService.state(object : RoomListServiceStateListener {
                        // The first callback is a snapshot of the old sync, even when its socket has closed.
                        private var skipSnapshot = afterStop
                        override fun onUpdate(state: RoomListServiceState) {
                            if (skipSnapshot) { skipSnapshot = false; return }
                            if (observer != responseGeneration.get()) return
                            if (state.hasResponse) { failureStreak.set(0); heard.value++ }
                            events.trySend(Event.SyncResponse(state, generation, observer))
                        }
                    })
                }
                var stoppedThrough = responseGeneration.get()
                responseHandle = observeResponses(stoppedThrough, afterStop = false)
                list = roomListService.allRooms()
                // The limit truncates actual room vectors; it does not reserve that capacity.
                entries = list.entriesWithDynamicAdapters(UInt.MAX_VALUE, object : RoomListEntriesListener {
                    override fun onUpdate(roomEntriesUpdate: List<RoomListEntriesUpdate>) {
                        events.trySend(Event.Entries(roomEntriesUpdate, generation))
                    }
                })
                stream = entries.entriesStream()
                controller = entries.controller()
                check(controller.setFilter(RoomListEntriesDynamicFilterKind.All(emptyList())))
                syncLock.withLock { activeSync.value = current }
                failures = 0
                coroutineScope {
                    val networkAvailableNow = AtomicReference<Boolean?>(null)
                    val attemptEpoch = MutableStateFlow(0L)
                    // Called under syncLock. A route change and a background transition can overlap.
                    suspend fun stop(epoch: Long) {
                        if (epoch <= stoppedThrough) return
                        // Give a freshly-spawned SDK sync task a brief beat to subscribe to the stop channel so stop() cannot wedge.
                        if (!syncSettledAfterStart.get()) delay(150L)
                        withContext(NonCancellable) { current.stop() }
                        syncSettledAfterStart.set(true)
                        responseHandle?.release()
                        responseHandle = null
                        stoppedThrough = epoch
                    }
                    suspend fun startIfReady() {
                        if (!foreground.value || networkAvailableNow.get() == false) return
                        val target = responseGeneration.get()
                        if (stoppedThrough < target) stop(target)
                        if (responseHandle == null) responseHandle = observeResponses(stoppedThrough, afterStop = true)
                        syncSettledAfterStart.set(false)
                        current.start()
                        attemptEpoch.value++
                    }
                    // A silent proxy/VPN drop can blackhole a socket without any OS callback; recycle sync if Connecting/Reconnecting
                    // stalls, backing off past the SDK's 60s request timeout so legitimately slow initial syncs still complete.
                    // Connected means the server keeps answering: a sync that waits for news is answered every half minute even
                    // when there is none, so one that goes quiet for longer has stopped hearing the server and starts over too.
                    val watchdog = launch {
                        var stalls = 0
                        suspend fun restart(silent: Boolean) = syncLock.withLock {
                            if (!foreground.value || networkAvailableNow.get() == false ||
                                silent != (mutableConnection.value == ConnectionState.Connected)) return@withLock
                            if (!silent) stalls++
                            connectionLog.info(if (silent) "event=sync_silent_restart" else "event=sync_stalled_restart attempt=$stalls")
                            // What it says changes the connection, which would otherwise end this between the stop and the start.
                            withContext(NonCancellable) {
                                val retired = responseGeneration.incrementAndGet()
                                events.trySend(Event.Unanswered(generation))
                                stop(retired)
                                startIfReady()
                            }
                        }
                        // Connecting, reconnecting and saying it can't are one wait here, so the notice changing doesn't start it over.
                        val settled = mutableConnection.map { state ->
                            state.takeIf { it == ConnectionState.Connected || it == ConnectionState.Offline || it == ConnectionState.Paused }
                        }.distinctUntilChanged()
                        combine(settled, attemptEpoch, heard) { state, _, _ -> state }.collectLatest { state ->
                            when (state) {
                                ConnectionState.Offline, ConnectionState.Paused -> stalls = 0
                                ConnectionState.Connected -> {
                                    stalls = 0
                                    silentSyncWait()
                                    restart(silent = true)
                                }
                                else -> {
                                    delay(minOf(stalledSyncTimeoutMillis shl minOf(stalls, 2), 65_000L))
                                    restart(silent = false)
                                }
                            }
                        }
                    }
                    // While the app is hidden, a push lookup runs its own short encryption sync through this service.
                    // Offline mode covers a lost network; a sync that ended otherwise starts again while the app is open,
                    // as the Mac's ConnectionRecovery does. A stop is never cut short, or a start could land before it ends.
                    val visibility = launch {
                        foreground.collectLatest { visible ->
                            val retired = if (!visible) responseGeneration.incrementAndGet() else null
                            events.trySend(Event.Visibility(visible, generation))
                            if (retired != null) return@collectLatest withContext(NonCancellable) { syncLock.withLock { stop(retired) } }
                            syncLock.withLock { startIfReady() }
                            for (end in ended) {
                                val priorFailures = failureStreak.getAndIncrement()
                                if (priorFailures > 0) delay(1_000L shl minOf(priorFailures - 1, 5))
                                syncLock.withLock { startIfReady() }
                            }
                        }
                    }
                    // Offline, the SDK polls the server with pauses that grow to minutes; a start skips them, as the Mac does on wake.
                    val networkJob = launch { network.collect { status ->
                        val available = status.available
                        networkAvailableNow.set(available)
                        if (available) failureStreak.set(0)
                        val retired = if (!available || status.routeChanged) responseGeneration.incrementAndGet() else null
                        events.trySend(Event.Network(available, generation, status.routeChanged))
                        // start/stop and a push's short sync share the same encryption sync.
                        syncLock.withLock {
                            if (retired != null) stop(retired)
                            startIfReady()
                        }
                    } }
                    retries.receive()
                    watchdog.cancel()
                    networkJob.cancel()
                    visibility.cancel()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                connectionLog.warning("event=sync_prepare_failed")
                events.trySend(Event.Connection("Couldn’t sync conversations.", generation))
                foreground.first { it }
                val retryDelay = 1_000L shl minOf(failures++, 5)
                withTimeoutOrNull(retryDelay) { retries.receive() }
            } finally {
                stateHandle?.release()
                responseHandle?.release()
                stream?.release()
                controller?.close()
                entries?.close()
                list?.close()
                withContext(NonCancellable) {
                    syncLock.withLock {
                        if (activeSync.value === service) activeSync.value = null
                        runCatching { service?.stop() }
                        service?.close()
                    }
                }
            }
        }
    }

    private fun TaskHandle.release() {
        runCatching { cancel() }
        close()
    }

    private fun ULong.clampedLong(): Long = coerceAtMost(Long.MAX_VALUE.toULong()).toLong()

    /** A room whose info updates the list follows; it is also the token that tells its callbacks from a released one's. */
    private inner class Followed(val room: Room) {
        var handle: TaskHandle? = null
        var typingHandle: TaskHandle? = null

        fun release() {
            handle?.release()
            typingHandle?.release()
            // Typing that stopped while unfollowed never says so.
            runCatching { typing -= room.id() }
            room.close()
        }
    }

    private sealed interface SpaceRequest {
        data object Rebuild : SpaceRequest
        data class Lookup(val ids: List<String>) : SpaceRequest
    }

    private sealed interface Event {
        data class Spaces(val parents: Map<String, List<String>>?, val error: String? = null) : Event
        data class Info(val info: RoomInfo, val room: Followed) : Event
        data class Entries(val updates: List<RoomListEntriesUpdate>, val generation: Long) : Event
        data class Connection(val error: String?, val generation: Long, val running: Boolean = false, val offline: Boolean = false) : Event
        data class SyncResponse(val state: RoomListServiceState, val generation: Long, val observer: Long) : Event
        data class Network(val available: Boolean, val generation: Long, val routeChanged: Boolean) : Event
        data class Visibility(val visible: Boolean, val generation: Long) : Event
        /** The server has yet to answer this connection; [stalled] once a full wait has passed without it. */
        data class Unanswered(val generation: Long) : Event
        data object TryNow : Event
        data class WaitedLong(val wait: Long) : Event
        data class Presence(val dots: Map<String, ai.nuanu.slatrix.core.Presence>) : Event
        data class Typing(val id: String, val typing: Boolean, val room: Followed) : Event
    }
}

private val RoomListServiceState.hasResponse: Boolean
    get() = this == RoomListServiceState.SETTING_UP || this == RoomListServiceState.RECOVERING || this == RoomListServiceState.RUNNING

/** A message's text for a preview; null when there is nothing to show, such as a membership change. */
internal fun previewText(content: TimelineItemContent, singleLine: Boolean = true): String? =
    when (val kind = (content as? TimelineItemContent.MsgLike)?.content?.kind) {
        is MsgLikeKind.Message -> messagePreviewText(kind.content, singleLine)
        is MsgLikeKind.Sticker -> kind.body
        is MsgLikeKind.Poll -> kind.question
        is MsgLikeKind.Redacted -> "This message was deleted"
        is MsgLikeKind.UnableToDecrypt -> "Waiting for this message"
        else -> null
    }

private fun messagePreviewText(content: MessageContent, singleLine: Boolean): String {
    fun html(formatted: FormattedBody?) = formatted?.takeIf { it.format is MessageFormat.Html }?.body
    return when (val type = content.msgType) {
        is MessageType.Text -> sanitizePreviewText(content.body, html(type.content.formatted), singleLine)
        is MessageType.Notice -> sanitizePreviewText(content.body, html(type.content.formatted), singleLine)
        is MessageType.Emote -> sanitizePreviewText(content.body, html(type.content.formatted), singleLine)
        is MessageType.Image -> type.content.caption?.let { sanitizePreviewText(it, html(type.content.formattedCaption), singleLine) } ?: type.content.filename
        is MessageType.Video -> type.content.caption?.let { sanitizePreviewText(it, html(type.content.formattedCaption), singleLine) } ?: type.content.filename
        is MessageType.Audio -> type.content.caption?.let { sanitizePreviewText(it, html(type.content.formattedCaption), singleLine) } ?: type.content.filename
        is MessageType.File -> type.content.caption?.let { sanitizePreviewText(it, html(type.content.formattedCaption), singleLine) } ?: type.content.filename
        else -> sanitizePreviewText(content.body, null, singleLine)
    }
}

private const val MAX_PREVIEW_INPUT = 4_096
private val QUOTE_PREFIX = Regex("""^(\s*>\s?)+""")
private val HEADING_PREFIX = Regex("""^#{1,6}\s+""")
private val MARKDOWN_LINK = Regex("""!?\[((?:[^\[\]]|\[[^\[\]]*\])*)]\(<?((?:https?|matrix|mailto):[^\s<>()]*(?:\([^\s<>()]*\)[^\s<>()]*)*)>?(?:\s+"[^"]*")?\)""")
private val URL_OR_USER = Regex(
    """(?:https?://|mailto:|matrix:)[^\s<>()]+|(?<![A-Za-z0-9_])(?:@[A-Za-z0-9._=/+\-]+:(?:\[[0-9A-Fa-f:]+\]|[A-Za-z0-9](?:[A-Za-z0-9.\-]*[A-Za-z0-9])?)(?::[0-9]{1,5})?|@room(?![A-Za-z0-9_:]))""",
    RegexOption.IGNORE_CASE,
)
private val SPLIT_MATRIX_PREFIX = Regex("""(?:https://matrix\.to/#/|matrix:u/)$""", RegexOption.IGNORE_CASE)
private val INLINE_MARKERS = listOf(
    Regex("""\*\*([^\n]+?)\*\*"""),
    Regex("""(?<![\p{L}\p{N}_])__(?!\s)([^\n]+?)(?<!\s)__(?![\p{L}\p{N}_])"""),
    Regex("""~~([^\n]+?)~~"""),
    Regex("""(?<![\p{L}\p{N}*])\*(?!\s)([^\n]+?)(?<!\s)\*(?![\p{L}\p{N}*])"""),
    Regex("""(?<![\p{L}\p{N}_])_(?!\s)([^\n]+?)(?<!\s)_(?![\p{L}\p{N}_])"""),
)
private val WHITESPACE_RUN = Regex("""\s+""")
private val HORIZONTAL_SPACE = Regex("""[ \t]+""")

/** Turns a message's HTML or Markdown body into clean human-readable preview text without raw markup or matrix.to URLs. */
internal fun sanitizePreviewText(body: String, html: String?, singleLine: Boolean = true): String {
    val boundedBody = boundPreviewInput(dropReplyFallback(body))
    val raw = if (!html.isNullOrBlank()) {
        // Pre-sanitize the bounded plain fallback so unsupported HTML tags still yield clean Markdown-free preview text.
        val fallback = stripMarkdown(boundedBody)
        val runs = MessageBodyRenderer.render(fallback, html)
        val out = StringBuilder()
        runs.forEachIndexed { index, run ->
            val next = runs.getOrNull(index + 1)
            when {
                run.mention != null || MessageTextStyle.Code in run.styles -> out.append(run.text)
                else -> {
                    var piece = run.text
                    // MessageBodyRenderer splits bare "https://matrix.to/#/@user:server" into URL prefix + mention run.
                    if (next?.mention != null) piece = piece.replace(SPLIT_MATRIX_PREFIX, "")
                    out.append(scrubMarkdownLinks(piece))
                }
            }
        }
        out.toString()
    } else {
        stripMarkdown(boundedBody)
    }
    return normalizePreviewWhitespace(raw, singleLine).ifEmpty {
        normalizePreviewWhitespace(scrubMarkdownLinks(boundedBody), singleLine)
    }
}

private fun boundPreviewInput(text: String): String {
    if (text.length <= MAX_PREVIEW_INPUT) return text
    val cut = text.substring(0, MAX_PREVIEW_INPUT)
    return if (cut.last().isHighSurrogate()) cut.dropLast(1) else cut
}

private fun stripMarkdown(body: String): String {
    val result = StringBuilder(body.length)
    var inFence = false
    var fenceChar = '`'
    var fenceLen = 0
    val plainBlock = StringBuilder()

    fun flushPlainBlock() {
        if (plainBlock.isEmpty()) return
        result.append(unwrapInlineCode(plainBlock.toString()))
        plainBlock.setLength(0)
    }

    var start = 0
    while (start <= body.length) {
        val end = body.indexOf('\n', start).let { if (it < 0) body.length else it }
        val line = body.substring(start, end)
        val trimmed = line.trimStart()
        val markerChar = trimmed.firstOrNull()?.takeIf { it == '`' || it == '~' }
        val markerLen = if (markerChar != null) trimmed.takeWhile { it == markerChar }.length else 0
        when {
            !inFence && markerLen >= 3 -> {
                flushPlainBlock()
                inFence = true
                fenceChar = markerChar!!
                fenceLen = markerLen
            }
            inFence && markerChar == fenceChar && markerLen >= fenceLen && trimmed.substring(markerLen).isBlank() -> {
                inFence = false
            }
            inFence -> {
                // Keep code inside fenced blocks verbatim instead of stripping > or ** from code.
                if (result.isNotEmpty() && result.last() != '\n') result.append('\n')
                result.append(line)
                if (end < body.length) result.append('\n')
            }
            else -> {
                plainBlock.append(line.replace(QUOTE_PREFIX, "").replace(HEADING_PREFIX, ""))
                if (end < body.length) plainBlock.append('\n')
            }
        }
        if (end == body.length) break
        start = end + 1
    }
    flushPlainBlock()
    return result.toString()
}

private fun dropReplyFallback(body: String): String {
    if (!body.startsWith("> <")) return body
    var cursor = 0
    while (cursor < body.length) {
        val next = body.indexOf('\n', cursor)
        if (next < 0) return body
        val lineEnd = next
        if (lineEnd == cursor) {
            return if (next + 1 < body.length) body.substring(next + 1) else body
        }
        if (body[cursor] != '>') return body
        cursor = next + 1
    }
    return body
}

/** Strips matched backtick code delimiters in O(n) time while applying Markdown formatting cleanup only outside code spans. */
private fun unwrapInlineCode(text: String): String {
    val out = StringBuilder(text.length)
    val unmatchedLengths = HashSet<Int>()
    var plainStart = 0
    var i = 0
    while (i < text.length) {
        if (text[i] != '`') {
            i++
            continue
        }
        var ticks = 0
        while (i + ticks < text.length && text[i + ticks] == '`') ticks++
        val close = if (ticks in unmatchedLengths) -1 else findClosingBackticks(text, i + ticks, ticks)
        if (close >= 0) {
            if (i > plainStart) out.append(scrubPlainMarkdown(text.substring(plainStart, i)))
            val inner = text.substring(i + ticks, close)
            val stripped = if (ticks > 1 && inner.length >= 2 && inner.startsWith(' ') && inner.endsWith(' ') && inner.isNotBlank()) {
                inner.substring(1, inner.length - 1)
            } else inner
            out.append(stripped)
            i = close + ticks
            plainStart = i
        } else {
            unmatchedLengths += ticks
            i += ticks
        }
    }
    if (plainStart < text.length) out.append(scrubPlainMarkdown(text.substring(plainStart)))
    return out.toString()
}

private fun findClosingBackticks(text: String, from: Int, count: Int): Int {
    var i = from
    while (i < text.length) {
        if (text[i] != '`') {
            i++
            continue
        }
        var run = 0
        while (i + run < text.length && text[i + run] == '`') run++
        if (run == count) return i
        i += run
    }
    return -1
}

private fun scrubPlainMarkdown(text: String): String {
    val linksCleaned = scrubMarkdownLinks(text)
    return INLINE_MARKERS.fold(linksCleaned) { current, marker ->
        marker.replace(current) { it.groupValues[1] }
    }
}

private fun scrubMarkdownLinks(text: String): String {
    val withoutLinks = MARKDOWN_LINK.replace(text) { match ->
        val label = match.groupValues[1].trim()
        val url = match.groupValues[2]
        val userId = ComposerFormat.mentionedUser(url)
        when {
            userId != null -> {
                val shown = if (label.isEmpty() || label == userId) DisplayNames.localpart(userId) else label.trimStart('@')
                "@$shown"
            }
            label.isNotEmpty() -> label
            else -> ""
        }
    }
    // Match complete URLs alongside bare user IDs so ordinary URLs never have their fragments rewritten as mentions.
    return URL_OR_USER.replace(withoutLinks) { match ->
        val full = match.value
        if (full.startsWith("@")) {
            if (full == "@room") full else DisplayNames.mention(DisplayNames.localpart(full))
        } else {
            val candidate = full.trimEnd('.', ',', ';', ':', '!', '?', ']')
            val suffix = full.substring(candidate.length)
            val userId = ComposerFormat.mentionedUser(candidate)
            if (userId != null) "@${DisplayNames.localpart(userId)}$suffix" else full
        }
    }
}

private fun normalizePreviewWhitespace(text: String, singleLine: Boolean): String = if (singleLine) {
    text.replace(WHITESPACE_RUN, " ").trim()
} else {
    text.lines().map { it.replace(HORIZONTAL_SPACE, " ").trim() }.filter { it.isNotEmpty() }.joinToString("\n")
}
