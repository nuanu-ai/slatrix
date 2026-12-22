package ai.nuanu.slatrix.core

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.net.toUri
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.DateDividerMode
import org.matrix.rustcomponents.sdk.MessageLikeEventContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineEventContent
import org.matrix.rustcomponents.sdk.TimelineFilter
import org.matrix.rustcomponents.sdk.TimelineFocus
import uniffi.matrix_sdk_ui.TimelineReadReceiptTracking

/** A file picked for a conversation, in its own [folder] until the SDK's send queue has it. */
class PickedFile(val roomId: String, val threadRoot: String?, val uri: Uri, val folder: File, val copied: CopiedFile? = null)

/** A thread reply that still owes the channel its copy, by its [transaction] and, once it is sent, its [eventId]. */
data class OwedCopy(val roomId: String, val transaction: String, val eventId: String? = null)

/**
 * What you sent that the SDK's send queue doesn't hold, kept in [directory] so it survives the process: files being
 * picked up, and thread replies' copies to the channel. Each account has its own; signing out deletes them all.
 */
class Outbox(context: Context, private val directory: File = directory(context), private val work: CoroutineDispatcher = Dispatchers.Default) {
    private val resolver = context.applicationContext.contentResolver
    private val import = AttachmentImport(context)
    private val turns = ConcurrentHashMap<String, Mutex>()
    private val going = MutableStateFlow(0)
    /** Whether files wait to reach the send queue. */
    val waits: Flow<Boolean> = going.map { it > 0 }.distinctUntilChanged()
    private val serial by lazy {
        AtomicLong(directory.listFiles().orEmpty().flatMap { it.list().orEmpty().toList() }.maxOfOrNull { it.toLongOrNull() ?: 0 } ?: 0)
    }

    private var session: Pair<Client, Job>? = null

    /** What [client]'s session sends, ended by the next one; it goes on while no screen is open. */
    @Synchronized fun session(client: Client?): Job? {
        session?.let { (current, job) -> if (current === client) return job else job.cancel() }
        session = client?.let { it to SupervisorJob() }
        return session?.second
    }

    private fun account(userId: String) = File(directory, Uri.encode(userId))

    /** Runs [send] once all that was picked for [roomId] before is in its send queue, so files arrive as they were picked. */
    suspend fun inTurn(roomId: String, send: suspend () -> Unit) = counted { turns.getOrPut(roomId) { Mutex() }.withLock { send() } }

    private suspend fun <T> counted(send: suspend () -> T): T {
        going.update { it + 1 }
        try { return send() } finally { going.update { it - 1 } }
    }

    /** Records [uris], or none of them when one can't be. */
    fun pick(userId: String, roomId: String, threadRoot: String?, uris: List<Uri>): List<PickedFile> {
        val folders = uris.map { File(account(userId), serial.incrementAndGet().toString()) }
        try {
            return uris.zip(folders) { uri, folder ->
                // The pickers that offer it let a file be read after a restart too.
                runCatching { resolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
                check(folder.mkdirs())
                PickedFile(roomId, threadRoot, uri, folder).also(::write)
            }
        } catch (failure: Exception) {
            folders.forEach { it.deleteRecursively() }
            throw failure
        }
    }

    suspend fun prepare(pick: PickedFile): OutgoingAttachment = import.describe(pick.copied ?: import.copy(pick.uri, pick.folder).also {
        write(PickedFile(pick.roomId, pick.threadRoot, pick.uri, pick.folder, it))
        runCatching { resolver.releasePersistableUriPermission(pick.uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
    })

    private fun write(pick: PickedFile) = File(pick.folder, AttachmentImport.RECORD).replace(JSONObject().put("room", pick.roomId)
        .put("thread", pick.threadRoot).put("uri", pick.uri.toString()).put("name", pick.copied?.name).put("type", pick.copied?.mimeType).toString())

    /** [userId]'s picked files, in the order they were picked. */
    fun picks(userId: String): List<PickedFile> = account(userId).listFiles { it.isDirectory }.orEmpty().sortedBy { it.name.toLongOrNull() ?: 0 }.mapNotNull { folder ->
        runCatching {
            val saved = JSONObject(File(folder, AttachmentImport.RECORD).readText())
            fun text(name: String) = saved.optString(name).ifEmpty { null }
            val copied = text("type")?.let { type -> text("name")?.let { CopiedFile(AttachmentImport.target(folder, it), it, type) } }
            PickedFile(saved.getString("room"), text("thread"), saved.getString("uri").toUri(), folder, copied)
        }.onFailure { folder.deleteRecursively() }.getOrNull()
    }

    @Synchronized fun copies(userId: String): List<OwedCopy> = runCatching { File(account(userId), COPIES).readLines() }.getOrDefault(emptyList())
        .map { it.split(' ') }.filter { it.size in 2..3 }.map { OwedCopy(it[0], it[1], it.getOrNull(2)) }

    /** Remembers [copy], in place of what was known of it before. */
    @Synchronized fun owe(userId: String, copy: OwedCopy) = save(userId, copies(userId).filter { it.transaction != copy.transaction } + copy)

    @Synchronized fun settle(userId: String, transaction: String) = save(userId, copies(userId).filter { it.transaction != transaction })

    private fun save(userId: String, copies: List<OwedCopy>) {
        account(userId).mkdirs()
        File(account(userId), COPIES).replace(copies.joinToString("\n") { listOfNotNull(it.roomId, it.transaction, it.eventId).joinToString(" ") })
    }

    /** Sends what waited when the app last closed, each room's once the session knows the room. */
    fun resume(scope: CoroutineScope, client: Client, userId: String, rooms: Flow<RoomListState>, connection: Flow<ConnectionState>): Job {
        // Counted from the start, so a delivery the system wakes the app for doesn't end before it has looked.
        going.update { it + 1 }
        val looked = AtomicBoolean()
        fun looked() { if (looked.compareAndSet(false, true)) going.update { it - 1 } }
        // Read before anything new can be picked, which would then go twice.
        val picked = picks(userId).groupBy { it.roomId }
        val copies = copies(userId)
        // A copy that failed and a sign-out leave theirs, and the system allows an app only so many.
        val needed = picked.values.flatten().filter { it.copied == null }.mapTo(HashSet()) { it.uri }
        for (grant in resolver.persistedUriPermissions) if (grant.uri !in needed) runCatching {
            resolver.releasePersistableUriPermission(grant.uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return scope.launch(work) {
            for ((roomId, picks) in picked) launch(start = CoroutineStart.UNDISPATCHED) {
                val room = client.getRoom(roomId) ?: rooms.first { list -> list.rooms.any { it.id == roomId } }.let { client.getRoom(roomId) } ?: return@launch
                room.use {
                    inTurn(roomId) {
                        quietly {
                            room.timelineWithConfiguration(TimelineConfiguration(TimelineFocus.Live(hideThreadedEvents = false), TimelineFilter.All,
                                null, DateDividerMode.DAILY, TimelineReadReceiptTracking.DISABLED, false)).use { timeline ->
                                for (pick in picks) quietly {
                                    timeline.queue(prepare(pick), pick.threadRoot)
                                    // One the queue turned down stays for the next start.
                                    pick.folder.deleteRecursively()
                                }
                            }
                        }
                    }
                }
            }
            for (copy in copies) launch(start = CoroutineStart.UNDISPATCHED) { quietly { client.getRoom(copy.roomId)?.use { settle(it, userId, copy, connection) } } }
            looked()
        }.also { it.invokeOnCompletion { looked() } }
    }

    private suspend fun settle(room: Room, userId: String, copy: OwedCopy, connection: Flow<ConnectionState>) {
        val reply = copy.eventId ?: SentEcho.watch(room).let { echo ->
            // shortcut: a reply that left the queue without its event ID on record, as when the app closed in that very
            // moment, goes without its copy.
            try { if (echo.follow(copy.transaction)) echo.sent.await() else null } finally { echo.cancel() }
        } ?: return settle(userId, copy.transaction)
        owe(userId, copy.copy(eventId = reply))
        // Once at once, for a run in the background, which has no connection to wait for and stays until this is done.
        if (counted { quietly { post(room, reply) } } == null) {
            connection.first { it == ConnectionState.Connected }
            post(room, reply)
        }
        settle(userId, copy.transaction)
    }

    private suspend fun post(room: Room, reply: String) {
        val text = room.loadOrFetchEvent(reply).use { event ->
            (((event.content() as? TimelineEventContent.MessageLike)?.content as? MessageLikeEventContent.RoomMessage)?.messageType as? MessageType.Text)?.content
        }
        if (text != null) room.sendRaw("m.room.message", ChannelCopy.content(ComposerMessage(text.body, text.formatted?.body, emptyList(), false), reply))
    }

    /** Written aside and moved into place, so a process that dies meanwhile leaves the old one. */
    private fun File.replace(text: String) {
        val next = File(parentFile, "$name.new")
        next.writeText(text)
        check(next.renameTo(this))
    }

    companion object {
        private const val COPIES = "copies"
        fun directory(context: Context) = File(context.noBackupFilesDir, "outbox")
    }
}
