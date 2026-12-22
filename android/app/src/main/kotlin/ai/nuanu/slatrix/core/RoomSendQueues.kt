package ai.nuanu.slatrix.core

import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapLatest
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.DateDividerMode
import org.matrix.rustcomponents.sdk.EventSendState
import org.matrix.rustcomponents.sdk.EventTimelineItem
import org.matrix.rustcomponents.sdk.QueueWedgeError
import org.matrix.rustcomponents.sdk.RefusedChange
import org.matrix.rustcomponents.sdk.RoomSendQueueUpdate
import org.matrix.rustcomponents.sdk.SendQueueRoomUpdateListener
import org.matrix.rustcomponents.sdk.SendTarget
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineDiff
import org.matrix.rustcomponents.sdk.TimelineFilter
import org.matrix.rustcomponents.sdk.TimelineFocus
import org.matrix.rustcomponents.sdk.TimelineListener
import uniffi.matrix_sdk_ui.TimelineReadReceiptTracking

/** How many messages wait in [client]'s send queues, which the SDK tells each new listener before it returns. */
internal suspend fun unsentCount(client: Client): Int = withContext(Dispatchers.Default) {
    val waiting = AtomicInteger()
    client.subscribeToSendQueueUpdates(object : SendQueueRoomUpdateListener {
        override fun onUpdate(roomId: String, update: RoomSendQueueUpdate) {
            if (update is RoomSendQueueUpdate.NewLocalEvent) waiting.incrementAndGet()
            update.destroy()
        }
    }).use { it.cancel() }
    waiting.get()
}

internal class RoomSendQueues(private val client: Client, private val connection: StateFlow<ConnectionState>,
    private val foreground: StateFlow<Boolean>, private val quietMillis: Long,
    private val refusedBefore: Set<String>, private val saveRefused: (Set<String>) -> Unit) {
    private data class Message(val room: String, val transaction: String) {
        val key get() = "$room $transaction"
    }
    /** [Refusing] until it's known not to be a change that is taken back; [Refused] waits for the person. */
    private enum class Standing { Going, Refusing, Refused }
    private sealed interface Change {
        data object Connected : Change
        data object RetryListener : Change
        data class Sending(val message: Message, val recoverable: Boolean) : Change
        data class Refused(val message: Message) : Change
        data class Cancelled(val message: Message) : Change
    }

    private val changes = Channel<Change>(Channel.UNLIMITED)
    private val mutableUndone = MutableSharedFlow<List<RefusedChange>>(extraBufferCapacity = 16)
    /** What each abort took back out of the queues: refused deletions, edits and reactions. */
    val undone: SharedFlow<List<RefusedChange>> = mutableUndone
    private val aborting = Mutex()
    /** What the queues hold, in the order it goes out. */
    private val waiting = MutableStateFlow(emptyMap<Message, Standing>())
    val unsent: Flow<Boolean> = waiting.map { it.canSend() }.distinctUntilChanged()
    private val updates = MutableStateFlow(0L)
    private val listening = CompletableDeferred<Unit>()
    private val finishing = MutableStateFlow(0)
    private val listener = object : SendQueueRoomUpdateListener {
        override fun onUpdate(roomId: String, update: RoomSendQueueUpdate) {
            try {
                when (update) {
                    is RoomSendQueueUpdate.NewLocalEvent -> Message(roomId, update.transactionId).let { message ->
                        // The SDK gives back what waited before the app closed without saying which of it was refused.
                        waiting.update { it + (message to if (message.key in refusedBefore) Standing.Refused else Standing.Going) }
                    }
                    is RoomSendQueueUpdate.SendError -> waiting.update {
                        it + (Message(roomId, update.transactionId) to if (update.isRecoverable) Standing.Going else Standing.Refusing)
                    }
                    is RoomSendQueueUpdate.RetryEvent -> waiting.update { it + (Message(roomId, update.transactionId) to Standing.Going) }
                    is RoomSendQueueUpdate.SentEvent -> waiting.update { it - Message(roomId, update.transactionId) }
                    is RoomSendQueueUpdate.CancelledLocalEvent -> waiting.update { it - Message(roomId, update.transactionId) }
                    else -> Unit
                }
                updates.update { it + 1 }
                when (update) {
                    is RoomSendQueueUpdate.SendError -> changes.trySend(Message(roomId, update.transactionId).let {
                        if (update.isRecoverable) Change.Sending(it, true) else Change.Refused(it)
                    })
                    is RoomSendQueueUpdate.SentEvent -> changes.trySend(Change.Sending(Message(roomId, update.transactionId), false))
                    is RoomSendQueueUpdate.CancelledLocalEvent -> changes.trySend(Change.Cancelled(Message(roomId, update.transactionId)))
                    else -> Unit
                }
            } finally {
                update.destroy()
            }
        }
    }

    /** Whether anything can go out: a refused message waits for the person, and so does all its room sent after it. */
    private fun Map<Message, Standing>.canSend(): Boolean {
        val held = HashSet<String>()
        return any { (message, standing) -> if (standing == Standing.Refused) held += message.room; message.room !in held }
    }

    private val online get() = finishing.value > 0 || foreground.value && connection.value == ConnectionState.Connected
    fun connected() { changes.trySend(Change.Connected) }

    /**
     * Sends what's still queued while the app is hidden, when no sync says the server answers. Ends once nothing that can
     * go is left, or false when the queues go quiet before that.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    suspend fun finish(): Boolean = withContext(Dispatchers.Default) {
        finishing.update { it + 1 }
        try {
            listening.await()
            client.enableAllSendQueues(true)
            combine(waiting, updates) { left, _ -> left }.mapLatest { if (it.canSend()) delay(quietMillis) }.first()
            !waiting.value.canSend()
        } finally {
            finishing.update { it - 1 }
        }
    }

    private suspend fun resumeRoom(room: String) = withContext(Dispatchers.Default) {
        if (online) runCatching { client.getRoom(room)?.use { if (!it.isSendQueueEnabled()) it.enableSendQueue(true) } }
    }

    /**
     * Sends again what the server turned down only because the session had expired. The SDK does so when it refreshes a
     * token, but someone who signed in again has a new one, and until then such a message holds up its whole room. False
     * when a room couldn't be read.
     */
    private suspend fun retryRejected(): Boolean = withContext(Dispatchers.Default) {
        waiting.value.keys.mapTo(LinkedHashSet()) { it.room }.map { roomId -> quietly {
            checkNotNull(client.getRoom(roomId)).use { room ->
                room.timelineWithConfiguration(TimelineConfiguration(TimelineFocus.Live(hideThreadedEvents = false), TimelineFilter.All, null,
                    DateDividerMode.DAILY, TimelineReadReceiptTracking.DISABLED, false)).use { timeline ->
                    val loaded = CompletableDeferred<List<EventTimelineItem>>()
                    val handle = timeline.addListener(object : TimelineListener {
                        override fun onUpdate(diff: List<TimelineDiff>) {
                            if (loaded.isActive) loaded.complete(buildList<EventTimelineItem?> {
                                diff.forEach { change -> applyDiff(change) { it.asEvent() } }
                            }.filterNotNull())
                        }
                    })
                    try {
                        for (event in loaded.await()) for (target in event.rejected()) timeline.retrySend(event.eventOrTransactionId, target)
                    } finally {
                        runCatching { handle.cancel() }
                        handle.close()
                    }
                }
            }
        } != null }.all { it }
    }

    private fun EventTimelineItem.rejected(): List<SendTarget> {
        fun EventSendState?.expired() = (this as? EventSendState.SendingFailed)?.error is QueueWedgeError.ExpiredAccessToken
        return listOfNotNull(SendTarget.Event.takeIf { localSendState.expired() }, SendTarget.Edit.takeIf { editSendState.expired() },
            SendTarget.Redaction.takeIf { redactionSendState.expired() }) +
            reactions.filter { reaction -> reaction.senders.any { it.sendState.expired() } }.map { SendTarget.Reaction(it.key) }
    }

    suspend fun run() = coroutineScope {
        var retried = false
        var retrying: Job? = null
        data class Retry(val failures: Int, val job: Job)
        val pending = mutableMapOf<Message, Retry>()
        var handle: TaskHandle? = null
        var retryListener: Job? = null
        /**
         * A deletion, edit or reaction the server refused stays at the head of its room's send queue, and everything sent
         * there after it waits. As Slack keeps a message it couldn't delete or edit, it's cancelled whichever conversation
         * is open, and goes back to how the server has it. A [refused] message stays, for the person to send again.
         */
        fun abortRefused(refused: Message? = null) = launch(Dispatchers.Default) {
            aborting.withLock {
                val before = waiting.value.keys
                val undone = runCatching { client.abortRefusedChanges() }.getOrNull() ?: return@launch
                if (undone.isNotEmpty()) mutableUndone.tryEmit(undone)
                val rooms = undone.mapTo(HashSet()) { it.roomId }
                waiting.update { now ->
                    val left = now - rooms.mapNotNull { room -> before.firstOrNull { it.room == room } }.toSet()
                    // Sent again meanwhile, it's no longer refused.
                    if (refused != null && left[refused] == Standing.Refusing && refused.room !in rooms) left + (refused to Standing.Refused) else left
                }
            }
        }
        // One refused before the app last closed.
        abortRefused()
        // Heard from the start, offline too, so what waits when the app is hidden is known.
        changes.trySend(Change.RetryListener)
        runCatching { client.enableSendQueueUploadProgress(true) }
        try {
            for (change in changes) {
                when (change) {
                    Change.Connected, Change.RetryListener -> {
                        if (change == Change.RetryListener && handle != null) continue
                        if (handle == null) {
                            try {
                                // Attach before waking restored queues, so an immediate failure reaches the listener.
                                withContext(Dispatchers.Default) { handle = client.subscribeToSendQueueUpdates(listener) }
                                listening.complete(Unit)
                                launch {
                                    waiting.map { now -> now.filterValues { it == Standing.Refused }.keys.mapTo(HashSet()) { it.key } }
                                        .distinctUntilChanged().collect(saveRefused)
                                }
                                retryListener?.cancel()
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                retryListener?.cancel()
                                retryListener = launch { delay(5_000); changes.send(Change.RetryListener) }
                            }
                        }
                        if (online && (change == Change.Connected || handle != null)) {
                            withContext(Dispatchers.Default) { runCatching { client.enableAllSendQueues(true) } }
                            // One refused while the queues were held is heard only now.
                            abortRefused()
                            if (!retried && listening.isCompleted) {
                                val before = retrying
                                retrying = launch {
                                    // Stopped halfway and begun again, it would send the same edit twice.
                                    before?.join()
                                    if (!retried) retried = retryRejected()
                                }
                            }
                        }
                    }
                    is Change.Refused -> {
                        pending.remove(change.message)?.job?.cancel()
                        abortRefused(change.message)
                    }
                    is Change.Cancelled -> {
                        val previous = pending.remove(change.message) ?: continue
                        previous.job.cancel()
                        // SDK abort removes the head but leaves a recoverably paused room disabled.
                        resumeRoom(change.message.room)
                    }
                    is Change.Sending -> {
                        val previous = pending.remove(change.message)
                        previous?.job?.cancel()
                        if (!change.recoverable) continue
                        val failures = previous?.failures ?: 0
                        val job = launch {
                            delay(minOf(300_000L, 5_000L shl failures))
                            resumeRoom(change.message.room)
                        }
                        pending[change.message] = Retry(minOf(failures + 1, 6), job)
                    }
                }
            }
        } finally {
            changes.close()
            withContext(NonCancellable + Dispatchers.Default) { handle?.use { runCatching { it.cancel() } } }
        }
    }
}
