package ai.nuanu.slatrix.push

import ai.nuanu.slatrix.core.DisplayNames
import ai.nuanu.slatrix.core.memberNames
import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.service.notification.StatusBarNotification
import ai.nuanu.slatrix.MainActivity
import ai.nuanu.slatrix.R
import ai.nuanu.slatrix.core.EventContentRead
import ai.nuanu.slatrix.core.IdentityState
import ai.nuanu.slatrix.core.readEventContent
import ai.nuanu.slatrix.core.quietly
import ai.nuanu.slatrix.core.IdentityStatus
import ai.nuanu.slatrix.core.NotificationPreferences
import ai.nuanu.slatrix.core.ReadRoom
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import java.security.MessageDigest
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.MessageLikeEventContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.NotificationEvent
import org.matrix.rustcomponents.sdk.NotificationItem
import org.matrix.rustcomponents.sdk.NotificationStatus
import org.matrix.rustcomponents.sdk.TimelineEventContent

class PushNotifications(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val preferences = context.getSharedPreferences("push-delivery", Context.MODE_PRIVATE)
    val enabled: Boolean get() = manager.areNotificationsEnabled() &&
        ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    suspend fun deliver(client: Client, userId: String, roomId: String, eventId: String, status: NotificationStatus?, identity: IdentityState?): Boolean {
        if (status is NotificationStatus.EventFilteredOut || status is NotificationStatus.EventRedacted) return true
        // Anyone holding the push token can name any event; only a joined room earns an alert we can't resolve.
        if (status !is NotificationStatus.Event &&
            runCatching { client.getRoom(roomId)?.membership() }.getOrNull() != Membership.JOINED) return false
        val body = (status as? NotificationStatus.Event)?.item?.messageBody()
        show(userId, roomId, eventId, status, identity, client.memberNames(roomId, body?.let(DisplayNames::mentioned).orEmpty()))
        return true
    }

    fun delivered(userId: String, roomId: String, eventId: String): Boolean = synchronized(deliveryLock) {
        pushKey(userId, roomId, eventId) in preferences.getString("delivered", "").orEmpty().split('\n')
    }

    fun clear(roomId: String) = manager.activeNotifications.filter { it.tag == roomId }.forEach { manager.cancel(it.tag, it.id) }

    /**
     * Clears message alerts through [throughTimestamp], leaving reminders and newer alerts alone: a room's own, those of
     * its thread [threadRoot], or with no room every one. Reading a channel doesn't read its threads.
     */
    fun clearMessages(roomId: String? = null, threadRoot: String? = null, throughTimestamp: Long? = null) =
        clear(messages(roomId, threadRoot, throughTimestamp))

    fun clear(alerts: List<StatusBarNotification>) = alerts.forEach { manager.cancel(it.tag, it.id) }

    /** The message alerts showing now that [clearMessages] would clear. */
    fun messages(roomId: String? = null, threadRoot: String? = null, throughTimestamp: Long? = null): List<StatusBarNotification> =
        manager.activeNotifications.filter { active ->
            val extras = active.notification.extras
            val alertThread = extras?.getString(THREAD_ID)
            val alertTime = extras?.getLong(EVENT_TIMESTAMP, 0L) ?: 0L
            active.notification.channelId == CHANNEL &&
                (roomId == null || active.tag == roomId) &&
                (roomId == null || alertThread == threadRoot) &&
                (throughTimestamp == null || alertTime <= 0L || alertTime <= throughTimestamp)
        }

    /** Clears what [read] covers: a room you left keeps nothing, its threads' alerts included. */
    fun clearRead(read: ReadRoom) =
        if (read.left) clear(read.roomId) else clearMessages(read.roomId, throughTimestamp = read.throughTimestamp)

    /** Takes back the alerts of messages deleted since, in one room or in all. */
    suspend fun clearDeleted(client: Client, roomId: String? = null) {
        for (alert in manager.activeNotifications) {
            val eventId = alert.notification.extras?.getString(EVENT_ID)
                ?.takeIf { alert.notification.channelId == CHANNEL && (roomId == null || alert.tag == roomId) } ?: continue
            val deleted = quietly {
                client.getRoom(alert.tag)?.use { room -> room.loadOrFetchEvent(eventId).use { readEventContent(it) == EventContentRead.Redacted } }
            }
            if (deleted == true) manager.cancel(alert.tag, alert.id)
        }
    }

    fun show(userId: String, roomId: String, eventId: String, status: NotificationStatus?, identity: IdentityState? = null,
        mentioned: Map<String, String> = emptyMap()) = synchronized(deliveryLock) {
        val settings = NotificationPreferences(context, userId)
        val resolved = (status as? NotificationStatus.Event)?.item
        // An alert that couldn't be read counts as the channel's.
        val suppressed = watched == roomId to resolved?.threadId
        if (!enabled || settings.paused || status is NotificationStatus.EventFilteredOut || status is NotificationStatus.EventRedacted || suppressed) return@synchronized
        val key = pushKey(userId, roomId, eventId)
        val delivered = preferences.getString("delivered", "").orEmpty().split('\n').filter { it.isNotEmpty() }
        if (key in delivered) return@synchronized

        val item = resolved?.takeIf { identity != null && identity.status != IdentityStatus.Unknown && !identity.requiresVerification }
        val event = (item?.event as? NotificationEvent.Timeline)?.event
        val content = (event?.content() as? TimelineEventContent.MessageLike)?.content
        if (content is MessageLikeEventContent.RoomRedaction) return@synchronized
        val body = item?.messageBody()?.takeIf { settings.previews && it.isNotBlank() }?.take(512)?.let { DisplayNames.mentions(it, mentioned) }
        val room = item?.roomInfo?.displayName?.takeIf { it.isNotBlank() } ?: "Slatrix"
        val sender = event?.senderId()?.let { DisplayNames.name(it, item?.senderInfo?.displayName, ambiguous = item?.senderInfo?.isNameAmbiguous == true) }
        val (title, text) = when {
            body == null -> "Slatrix" to "New message"
            sender == null -> room to NotificationText.plain(body)
            else -> NotificationText.message(room, sender, item?.roomInfo?.isDirect == true, body)
        }
        val eventTimestamp = runCatching {
            (resolved?.event as? NotificationEvent.Timeline)?.event?.timestamp()?.coerceAtMost(Long.MAX_VALUE.toULong())?.toLong()
        }.getOrNull()
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "Messages", NotificationManager.IMPORTANCE_DEFAULT))
        post(CHANNEL, userId, roomId, eventId, resolved?.threadId, key, delivered, "New message", title, text,
            silent = resolved?.isNoisy != true, eventTimestamp = eventTimestamp)
    }

    /** A reminder about something in Later, due now; a tap opens the message, as a message's alert does. */
    fun remind(userId: String, roomId: String, eventId: String, title: String, text: String) = synchronized(deliveryLock) {
        val settings = NotificationPreferences(context, userId)
        if (!enabled || settings.paused) return@synchronized
        val key = pushKey(userId, roomId, eventId)
        val delivered = preferences.getString("delivered", "").orEmpty().split('\n').filter { it.isNotEmpty() && it != key }
        manager.createNotificationChannel(NotificationChannel(REMINDERS, "Reminders", NotificationManager.IMPORTANCE_DEFAULT))
        val (shownTitle, shownText) = if (settings.previews) title to text else "Slatrix" to "Reminder"
        post(REMINDERS, userId, roomId, eventId, null, key, delivered, "Reminder", shownTitle, shownText, silent = false)
    }

    @SuppressLint("UseKtx") // KTX edit discards the commit result.
    private fun post(channel: String, userId: String, roomId: String, eventId: String, threadId: String?, key: String,
        delivered: List<String>, publicText: String, title: String, text: String, silent: Boolean, eventTimestamp: Long? = null) {
        val intent = Intent(context, MainActivity::class.java)
            .setAction("${context.packageName}.OPEN_NOTIFICATION")
            .setData("slatrix://notification/$key".toUri())
            .putExtra(USER_ID, userId).putExtra(ROOM_ID, roomId).putExtra(EVENT_ID, eventId).putExtra(THREAD_ID, threadId)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val tap = PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        fun builder() = NotificationCompat.Builder(context, channel).setSmallIcon(R.drawable.ic_notification)
            .setContentIntent(tap).setAutoCancel(true)
        val extras = Bundle().apply {
            putString(EVENT_ID, eventId)
            threadId?.let { putString(THREAD_ID, it) }
            eventTimestamp?.let { putLong(EVENT_TIMESTAMP, it) }
        }
        val publicNotification = builder().setContentTitle("Slatrix").setContentText(publicText).build()
        val notification = builder().setContentTitle(title).setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE).setPublicVersion(publicNotification)
            .addExtras(extras)
            .setOnlyAlertOnce(true).setSilent(silent).build()
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        manager.notify(roomId, key.hashCode(), notification)
        check(preferences.edit().putString("delivered", (delivered + key).takeLast(512).joinToString("\n")).commit())
    }

    companion object {
        const val USER_ID = "push_user_id"
        const val ROOM_ID = "push_room_id"
        const val EVENT_ID = "push_event_id"
        const val THREAD_ID = "push_thread_id"
        private const val EVENT_TIMESTAMP = "push_event_timestamp"

        /** The room, and the thread in it, whose newest messages the reader is looking at; those need no alert. */
        @Volatile var watched: Pair<String, String?>? = null

        /** On a cold start the identity is still loading; waiting a moment lets a verified device show the message. */
        suspend fun knownIdentity(identity: StateFlow<IdentityState>?): IdentityState? = identity?.let {
            withTimeoutOrNull(5_000) { it.first { state -> state.status != IdentityStatus.Unknown } } ?: it.value
        }
        private const val CHANNEL = "messages"
        private const val REMINDERS = "reminders"
        private val deliveryLock = Any()
    }
}

/** What a message notification says, as the cases in `spec/notification-text.json` say. */
internal object NotificationText {
    /** [reply] marks a body that still opens with its reply fallback; the SDK already drops it from a push's body. */
    fun message(room: String, sender: String, direct: Boolean, body: String, reply: Boolean = false): Pair<String, String> =
        plain(body, reply).let { if (direct) sender to it else room to "$sender: $it" }

    private val markers = listOf(
        "\\*\\*(.+?)\\*\\*", "__(.+?)__", "~~(.+?)~~", "`([^`]+)`",
        "(?<![\\w*])\\*(?!\\s)(.+?)(?<!\\s)\\*(?![\\w*])", "(?<![\\w_])_(?!\\s)(.+?)(?<!\\s)_(?![\\w_])",
    ).map(::Regex)

    fun plain(body: String, reply: Boolean = false): String {
        val joined = (if (reply) withoutReplyFallback(body) else body).split("\n").filterNot { it.trim().startsWith("```") }
            .joinToString(" ") { if (it.startsWith(">")) it.drop(1) else it }
        return markers.fold(joined) { text, marker -> marker.replace(text, "$1") }.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
    }

    /** A reply's body opens with the quoted message, "> <@sender> …", and a blank line. */
    fun withoutReplyFallback(body: String): String {
        val lines = body.split("\n")
        val blank = lines.indexOfFirst { !it.startsWith(">") }
        return if (lines.first().startsWith("> <") && blank >= 0 && lines[blank].isEmpty()) lines.drop(blank + 1).joinToString("\n") else body
    }
}

internal fun pushKey(userId: String, roomId: String, eventId: String): String = MessageDigest.getInstance("SHA-256")
    .digest("$userId\u0000$roomId\u0000$eventId".toByteArray()).joinToString("") { "%02x".format(it) }

/** The text of the message a notification is about, when it is one with text. */
private fun NotificationItem.messageBody(): String? {
    val content = ((event as? NotificationEvent.Timeline)?.event?.content() as? TimelineEventContent.MessageLike)?.content
    return when (val message = (content as? MessageLikeEventContent.RoomMessage)?.messageType) {
        is MessageType.Text -> message.content.body
        is MessageType.Notice -> message.content.body
        is MessageType.Emote -> message.content.body
        else -> null
    }
}
