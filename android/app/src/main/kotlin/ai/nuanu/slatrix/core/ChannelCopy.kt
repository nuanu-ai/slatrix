package ai.nuanu.slatrix.core

import android.net.Uri
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.dropWhile
import kotlinx.coroutines.flow.first
import org.matrix.rustcomponents.sdk.ClientException
import org.matrix.rustcomponents.sdk.ErrorKind
import org.matrix.rustcomponents.sdk.EventTimelineItem
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.MessageLikeEventContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.RoomSendQueueUpdate
import org.matrix.rustcomponents.sdk.SendQueueListener
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.TimelineDiff
import org.matrix.rustcomponents.sdk.TimelineEventContent
import org.matrix.rustcomponents.sdk.TimelineItem
import org.matrix.rustcomponents.sdk.TimelineListener

/**
 * Slack's "Also send to #channel" for a thread reply: the channel gets a rich reply to it without rel_type m.thread,
 * which MSC3440 lets clients show in the main timeline to advertise a thread message. The rule's cases are in
 * spec/send-to-channel.json.
 */
object ChannelCopy {
    /** The copy's event content as JSON. Its m.mentions is empty, so whoever the reply mentions hears once, from the thread. */
    fun content(message: ComposerMessage, replyTo: String): String = buildString {
        append("""{"msgtype":"m.text","body":""").append(jsonString(message.body))
        message.html?.let { append(""","format":"org.matrix.custom.html","formatted_body":""").append(jsonString(it)) }
        append(""","m.mentions":{},"m.relates_to":{"m.in_reply_to":{"event_id":""").append(jsonString(replyTo)).append("}}}")
    }
}

/** A thread reply that still owes the channel its copy, by its [transaction] and, once it is sent, its [eventId]. */
data class OwedCopy(val roomId: String, val transaction: String, val eventId: String? = null)

/**
 * Sends thread replies' copies to the channel. The send queue only takes replies that stay in the replied-to event's
 * thread, so a copy goes out directly, and [directory] keeps what is owed past the process, without its text.
 * [going] counts the copies on their way to the server.
 */
class ChannelCopies(private val directory: File? = null, private val going: MutableStateFlow<Int> = MutableStateFlow(0)) {
    /** The session's, for a copy the server didn't answer. */
    @Volatile var connection: Flow<ConnectionState> = MutableStateFlow(ConnectionState.Connected)

    private fun file(userId: String) = directory?.let { File(it, "${Uri.encode(userId)}/copies") }

    @Synchronized fun owed(userId: String): List<OwedCopy> = runCatching { file(userId)?.readLines() }.getOrNull().orEmpty()
        .map { it.split(' ') }.filter { it.size in 2..3 }.map { OwedCopy(it[0], it[1], it.getOrNull(2)) }

    /** Remembers [copy], in place of what was known of it before. */
    @Synchronized fun owe(userId: String, copy: OwedCopy) = save(userId, owed(userId).filter { it.transaction != copy.transaction } + copy)

    @Synchronized fun settle(userId: String, transaction: String) = save(userId, owed(userId).filter { it.transaction != transaction })

    private fun save(userId: String, copies: List<OwedCopy>) {
        val file = file(userId) ?: return
        file.parentFile?.mkdirs()
        file.replace(copies.joinToString("\n") { listOfNotNull(it.roomId, it.transaction, it.eventId).joinToString(" ") })
    }

    /**
     * Sends [copy] once its reply has an ID, and says whether it went. The server refusing it ends it; without an answer
     * it stays owed, and goes when the connection is back or at the next start. A reply sent just now comes with the
     * [echo] that follows it and its [message]; one from before is looked up.
     */
    internal suspend fun send(userId: String, copy: OwedCopy, room: Room, echo: SentEcho? = null, message: ComposerMessage? = null): Boolean {
        var went = true
        // shortcut: a reply that left the queue without its event ID on record, as when the app closed in that very
        // moment, goes without its copy.
        val reply = copy.eventId ?: (echo ?: SentEcho.watch(room)).let { following ->
            try { if (echo != null || following.follow(copy.transaction)) following.sent.await() else null } finally { following.cancel() }
        }
        if (reply != null) {
            quietly { owe(userId, copy.copy(eventId = reply)) }
            // Tried at once, for a run in the background, which has no connection to wait for and stays while this is counted.
            var answer = going.counted { post(room, reply, message) }
            while (answer == null) {
                connection.dropWhile { it == ConnectionState.Connected }.first { it == ConnectionState.Connected }
                answer = going.counted { post(room, reply, message) }
            }
            went = answer
        }
        quietly { settle(userId, copy.transaction) }
        return went
    }

    /** Whether the server took the copy or refused it; null when it didn't answer. */
    private suspend fun post(room: Room, reply: String, message: ComposerMessage?): Boolean? = try {
        if (room.membership() != Membership.JOINED) false else {
            (message ?: text(room, reply))?.let { room.sendRaw("m.room.message", ChannelCopy.content(it, reply)) }
            true
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (answer: ClientException.MatrixApi) {
        // An expired session or too many requests say nothing about the copy.
        if (answer.kind is ErrorKind.UnknownToken || answer.kind is ErrorKind.LimitExceeded) null else false
    } catch (_: Exception) {
        null
    }

    private suspend fun text(room: Room, reply: String): ComposerMessage? = room.loadOrFetchEvent(reply).use { event ->
        (((event.content() as? TimelineEventContent.MessageLike)?.content as? MessageLikeEventContent.RoomMessage)?.messageType as? MessageType.Text)?.content
    }?.let { ComposerMessage(it.body, it.formatted?.body, emptyList(), false) }
}

/**
 * Follows the reader's message through its room's send queue to the server, for its event ID: the copy needs it, and
 * the send hands out only its transaction. It listens from before the send, so one confirmed at once is heard too, until
 * it [cancel]s.
 */
internal class SentEcho private constructor() : SendQueueListener {
    /** The message's event ID once sent, or null if it never will be. */
    val sent = CompletableDeferred<String?>()
    private var transaction: String? = null
    /** What the queue said, by transaction, before the send handed out its own. */
    private val heard = mutableMapOf<String, String?>()
    /** What the queue holds, by transaction, from its first answer on. */
    private val queued = mutableSetOf<String>()
    private var handle: TaskHandle? = null

    @Synchronized override fun onUpdate(update: RoomSendQueueUpdate) {
        try {
            val (id, eventId) = when (update) {
                is RoomSendQueueUpdate.SentEvent -> update.transactionId to update.eventId
                is RoomSendQueueUpdate.CancelledLocalEvent -> update.transactionId to null
                is RoomSendQueueUpdate.NewLocalEvent -> { queued += update.transactionId; return }
                else -> return
            }
            if (transaction == null) heard[id] = eventId else if (id == transaction) finish(eventId)
        } finally {
            update.destroy()
        }
    }

    /** The send's [transaction], as its handle names it; false when the queue has shown nothing of it. */
    @Synchronized fun follow(transaction: String): Boolean {
        this.transaction = transaction
        val known = transaction in heard || transaction in queued
        if (transaction in heard) finish(heard[transaction])
        heard.clear()
        return known
    }

    /** For a message that never made it into the send queue, or a session that ended. */
    fun cancel() = finish(null)

    @Synchronized private fun finish(eventId: String?) {
        if (sent.complete(eventId)) handle?.let(::stop)
    }

    @Synchronized private fun listening(handle: TaskHandle) {
        this.handle = handle
        if (sent.isCompleted) stop(handle)
    }

    private fun stop(handle: TaskHandle) {
        runCatching { handle.cancel() }
        handle.close()
    }

    companion object {
        /** Starts listening before the message is sent. */
        suspend fun watch(room: Room): SentEcho {
            val echo = SentEcho()
            echo.listening(room.subscribeToSendQueueUpdates(echo))
            return echo
        }
    }
}

/** Applies [diff] to a timeline's [items], each made by [map]. */
internal fun <T> MutableList<T>.applyDiff(diff: TimelineDiff, map: (TimelineItem) -> T) {
    when (diff) {
        is TimelineDiff.Append -> addAll(diff.values.map(map))
        is TimelineDiff.Clear -> clear()
        is TimelineDiff.PushFront -> add(0, map(diff.value))
        is TimelineDiff.PushBack -> add(map(diff.value))
        is TimelineDiff.PopFront -> removeAt(0)
        is TimelineDiff.PopBack -> removeAt(lastIndex)
        is TimelineDiff.Insert -> add(diff.index.toInt(), map(diff.value))
        is TimelineDiff.Set -> set(diff.index.toInt(), map(diff.value))
        is TimelineDiff.Remove -> removeAt(diff.index.toInt())
        is TimelineDiff.Truncate -> subList(diff.length.toInt(), size).clear()
        is TimelineDiff.Reset -> { clear(); addAll(diff.values.map(map)) }
    }
}

/** [text] as a JSON string literal. */
internal fun jsonString(text: String): String = buildString {
    append('"')
    for (char in text) when {
        char == '"' || char == '\\' -> append('\\').append(char)
        char < ' ' -> append("\\u%04x".format(char.code))
        else -> append(char)
    }
    append('"')
}

/** The events a timeline holds as it opens, oldest first. */
internal suspend fun Timeline.events(): List<EventTimelineItem> {
    val loaded = CompletableDeferred<List<EventTimelineItem>>()
    val handle = addListener(object : TimelineListener {
        override fun onUpdate(diff: List<TimelineDiff>) {
            if (loaded.isActive) loaded.complete(buildList<EventTimelineItem?> {
                diff.forEach { change -> applyDiff(change) { it.asEvent() } }
            }.filterNotNull())
        }
    })
    return try { loaded.await() } finally {
        runCatching { handle.cancel() }
        handle.close()
    }
}
