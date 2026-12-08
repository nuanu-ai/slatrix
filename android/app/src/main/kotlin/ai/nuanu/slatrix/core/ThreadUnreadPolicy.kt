package ai.nuanu.slatrix.core

/**
 * Pure policies for thread unread indicators across channel summaries, Threads feed, and the Activity Threads filter.
 */
object ThreadUnreadPolicy {
    /**
     * Whether a thread whose latest reply is ([lastReplySenderId], [lastReplyAt], [lastReplyEventId]) has an unread
     * reply from someone else, given resolved server timestamps for the user's receipts (never client wall-clock times)
     * and any local read cutoff recorded before sync echoes back.
     */
    fun isSummaryUnread(
        lastReplySenderId: String?,
        lastReplyAt: Long?,
        lastReplyEventId: String?,
        ownUserId: String?,
        receiptEventIds: Set<String>,
        receiptTimestampsMs: List<Long>,
        locallyReadEventId: String? = null,
        locallyReadAtMs: Long? = null,
    ): Boolean {
        if (lastReplyAt == null || lastReplySenderId == null || ownUserId == null) return false
        if (lastReplySenderId == ownUserId) return false
        if (lastReplyEventId != null) {
            if (locallyReadEventId == lastReplyEventId || lastReplyEventId in receiptEventIds) return false
            if (locallyReadAtMs != null && locallyReadAtMs > lastReplyAt) return false
            if (locallyReadEventId == null && locallyReadAtMs != null && locallyReadAtMs >= lastReplyAt) return false
            // When the latest reply's event ID is known and didn't match any receipt event ID, require a strictly
            // newer receipt target timestamp so a same-millisecond newer reply isn't cleared by an earlier reply's receipt.
            return receiptTimestampsMs.none { it > lastReplyAt }
        }
        if (locallyReadAtMs != null && locallyReadAtMs >= lastReplyAt) return false
        return receiptTimestampsMs.none { it >= lastReplyAt }
    }

    /** Whether the Activity screen's Threads filter chip should show an unread indicator in the current workspace. */
    fun hasUnreadThreads(
        inScopeRooms: List<RoomSummary>,
        activityItems: List<ActivityItem>,
        threadFeedItems: List<ThreadFeedItem>,
        openRoomId: String?,
        openUnreadThreadRoots: Set<String>,
    ): Boolean {
        val byId = inScopeRooms.associateBy { it.id }
        if (activityItems.any { item ->
                item.unread && item.threadRoot != null &&
                    byId[item.roomId]?.let { !it.muted || item.kind == ActivityKind.Mention } == true
            }
        ) return true
        if (threadFeedItems.any { item -> item.unread && byId[item.roomId]?.muted == false }) return true
        if (openRoomId != null && openUnreadThreadRoots.isNotEmpty() && byId[openRoomId]?.muted == false) return true
        return false
    }
}
