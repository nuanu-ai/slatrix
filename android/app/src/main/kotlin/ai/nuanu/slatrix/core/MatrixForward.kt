package ai.nuanu.slatrix.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.Mentions
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.TextMessageContent
import uniffi.matrix_sdk_base.EncryptionState
import uniffi.ruma_events.MessageLikeEventType

private const val JOIN_FIRST = "Choose a conversation you’ve joined."

/** Sends a copy of a message (with an optional note first) to another conversation, with the Mac's checks. */
class MatrixForward(private val client: Client) {
    /** Queues an optional [note] and a copy of [content] from [fromRoomId] in [toRoomId]; null once queued, else why it can't go. */
    suspend fun forward(content: MessageType, fromRoomId: String, toRoomId: String, note: String = ""): String? =
        withContext(Dispatchers.Default) {
            try {
                val destination = client.getRoom(toRoomId) ?: return@withContext JOIN_FIRST
                destination.use { room ->
                    if (room.membership() != Membership.JOINED) return@withContext JOIN_FIRST
                    // An encrypted message must never reach a server in plaintext, attachment keys included.
                    val encrypted = room.latestEncryptionState() == EncryptionState.ENCRYPTED
                    if (!encrypted &&
                        client.getRoom(fromRoomId)?.use { it.latestEncryptionState() } != EncryptionState.NOT_ENCRYPTED) {
                        return@withContext "Choose an encrypted conversation for a message from an encrypted one."
                    }
                    if (!room.getPowerLevels().use { it.canOwnUserSendMessage(MessageLikeEventType.RoomMessage) }) {
                        return@withContext "You can’t post in that conversation. Choose another."
                    }
                    room.timeline().use { timeline ->
                        // Prepare both payloads up front, send the forwarded copy first, then queue the optional note
                        // once the forward is accepted so a failure never leaves an orphan note or invites duplicates.
                        val copy = checkNotNull(timeline.createMessageContent(if (encrypted) content.withoutCardPicture() else content))
                        val trimmedNote = note.trim()
                        val noteContent = if (trimmedNote.isNotEmpty()) {
                            checkNotNull(timeline.createMessageContent(MessageType.Text(TextMessageContent(trimmedNote, null))))
                        } else null
                        try {
                            copy.use { rawCopy ->
                                // An empty m.mentions, so the copy pings no one the original named, as on the Mac.
                                rawCopy.withMentions(Mentions(emptyList(), false)).use { outgoing ->
                                    timeline.send(outgoing).close()
                                }
                            }
                            if (noteContent != null) {
                                runCatching { timeline.send(noteContent).close() }
                            }
                        } finally {
                            noteContent?.close()
                        }
                    }
                }
                null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                "Couldn’t forward this message."
            }
        }
}

/** A link's card without its picture, which the server would see people of an encrypted conversation fetch. */
private fun MessageType.withoutCardPicture(): MessageType = if (this !is MessageType.Text) this else
    MessageType.Text(content.copy(urlPreviews = content.urlPreviews.map { it.copy(imageUrl = null) }))
