package ai.nuanu.slatrix.core

import android.app.NotificationManager
import android.content.Context
import androidx.core.content.edit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.NotificationSettings
import org.matrix.rustcomponents.sdk.RoomNotificationMode.ALL_MESSAGES
import org.matrix.rustcomponents.sdk.RoomNotificationMode.MENTIONS_AND_KEYWORDS_ONLY

enum class NotifyAbout(val label: String) {
    All("All new messages"),
    DirectAndMentions("Direct messages, mentions & keywords"),
    None("Nothing"),
}

/**
 * What notifies on this phone. All and DirectAndMentions are the account's default push rules, shared with the Mac;
 * None silences only this phone, since the SDK can't mute an account's defaults.
 */
class NotificationPreferences(private val context: Context, userId: String) {
    private val values = context.getSharedPreferences("notifications", Context.MODE_PRIVATE)
    private val pausedKey = "paused:$userId"
    private val previewsKey = "previews:$userId"

    val paused: Boolean get() = values.getBoolean(pausedKey, false)

    var previews: Boolean
        get() = values.getBoolean(previewsKey, true)
        set(value) {
            values.edit(commit = true) { putBoolean(previewsKey, value) }
            // Alerts already up still show the text.
            if (!value) context.getSystemService(NotificationManager::class.java).cancelAll()
        }

    /** Null when the account's rules, set elsewhere, match none of the choices. */
    suspend fun notifyAbout(settings: NotificationSettings): NotifyAbout? {
        if (paused) return NotifyAbout.None
        return withContext(Dispatchers.Default) {
            val direct = listOf(true, false).map { settings.getDefaultRoomNotificationMode(it, true) }
            val groups = listOf(true, false).map { settings.getDefaultRoomNotificationMode(it, false) }
            when {
                direct.any { it != ALL_MESSAGES } -> null
                groups.all { it == ALL_MESSAGES } -> NotifyAbout.All
                groups.all { it == MENTIONS_AND_KEYWORDS_ONLY } -> NotifyAbout.DirectAndMentions
                else -> null
            }
        }
    }

    suspend fun setNotifyAbout(settings: NotificationSettings, choice: NotifyAbout) {
        if (choice != NotifyAbout.None) {
            val groups = if (choice == NotifyAbout.All) ALL_MESSAGES else MENTIONS_AND_KEYWORDS_ONLY
            withContext(Dispatchers.Default) {
                for (encrypted in listOf(true, false)) {
                    settings.setDefaultRoomNotificationMode(encrypted, true, ALL_MESSAGES)
                    settings.setDefaultRoomNotificationMode(encrypted, false, groups)
                }
            }
        }
        values.edit(commit = true) { putBoolean(pausedKey, choice == NotifyAbout.None) }
    }
}
