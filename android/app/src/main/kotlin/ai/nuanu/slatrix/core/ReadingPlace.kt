package ai.nuanu.slatrix.core

/** What a reader away from the newest message has seen, and how much came below; the cases are in spec/reading-place.json. */
object ReadingPlace {
    /** A message the server has, oldest first in a list; it [counts] when someone else wrote it and it is still there. */
    data class Entry(val id: String, val counts: Boolean)

    /** The newest message seen as a conversation opens with its New line above [line], or with none. */
    fun opened(messages: List<Entry>, line: String?): String? =
        if (line == null) messages.lastOrNull()?.id else messages.getOrNull(messages.indexOfFirst { it.id == line } - 1)?.id

    /** The newest message seen once [onScreen] shows, where [seen] was; it only moves forward. */
    fun showed(messages: List<Entry>, seen: String?, onScreen: Set<String>): String? {
        val shown = messages.indexOfLast { it.id in onScreen }
        val mark = messages.indexOfLast { it.id == seen }
        val moves = shown >= 0 && (shown == messages.lastIndex || seen == null || mark in 0 until shown)
        return if (moves) messages[shown].id else seen
    }

    /** How many came below [seen]; 0 when that can't be known, as [around] an older message, where the newest aren't loaded. */
    fun below(messages: List<Entry>, seen: String?, around: Boolean): Int {
        val mark = messages.indexOfLast { it.id == seen }
        return if (around || seen != null && mark < 0) 0 else messages.subList(mark + 1, messages.size).count { it.counts }
    }
}

/** The replies whose quotes a reader followed, oldest first, to lead back to; the cases are in spec/reading-place.json. */
object WayBack {
    fun followed(back: List<String>, from: String) = back - from + from

    fun used(back: List<String>) = back.dropLast(1)

    /** Ends at the newest message, and at a reply that is on screen again, with those followed after it. */
    fun showed(back: List<String>, onScreen: Set<String>, newest: Boolean): List<String> =
        if (newest) emptyList() else back.takeWhile { it !in onScreen }
}
