package ai.nuanu.slatrix.core

import android.content.Context
import androidx.core.content.edit

/**
 * The threads you've written in, as the Mac remembers them: your own reply sends no receipt, so once someone answers it
 * nothing the server keeps says you're in its thread. [keep] stores them for the next run, which gives them back as [kept].
 */
class WrittenThreads(kept: String? = null, private val keep: (String) -> Unit = {}) {
    private val threads = LinkedHashSet(kept?.lines().orEmpty())

    @Synchronized fun contains(roomId: String, rootId: String) = "$roomId $rootId" in threads

    @Synchronized fun add(roomId: String, rootId: String) {
        if (!threads.add("$roomId $rootId")) return
        if (threads.size > LIMIT) threads.remove(threads.first())
        keep(threads.joinToString("\n"))
    }

    @Synchronized fun of(roomId: String) = threads.filter { it.startsWith("$roomId ") }.map { it.substringAfter(' ') }

    companion object {
        const val WRITTEN = "written-threads"
        private const val LIMIT = 2_000

        /** [userId]'s, in the app's own storage under [name]. */
        fun stored(context: Context, name: String, userId: String): WrittenThreads {
            val kept = context.getSharedPreferences(name, Context.MODE_PRIVATE)
            return WrittenThreads(kept.getString(userId, null)) { kept.edit { putString(userId, it) } }
        }
    }
}
