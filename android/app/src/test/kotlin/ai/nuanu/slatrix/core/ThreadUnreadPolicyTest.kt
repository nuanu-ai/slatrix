package ai.nuanu.slatrix.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ThreadUnreadPolicyTest {
    // capability: threads.feed
    @Test fun hasUnreadThreadsRespectsWorkspaceScopeMutedRoomsAndOpenChannel() {
        val design = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0, setOf("!ws"))
        val muted = RoomSummary("!muted:example.org", "muted", false, "", UnreadBadge.None, "M", 1, setOf("!ws"), muted = true)
        val inScope = listOf(design, muted)

        fun threadItem(roomId: String, unread: Boolean) = ThreadFeedItem(
            roomId, "design", false, "\$root",
            ThreadFeedMessage("Sam", "S", 0, "Root", 1_000L),
            ThreadFeedMessage("Mira", "M", 1, "Reply", 2_000L),
            replies = 1, unread = unread,
        )
        fun activityItem(roomId: String, kind: ActivityKind, threadRoot: String?, unread: Boolean = true) = ActivityItem(
            "$roomId \$e", roomId, "\$e", "design", false, "Mira", "M", 1, "Hi", 2_000L, kind, threadRoot, unread = unread,
        )

        assertFalse(ThreadUnreadPolicy.hasUnreadThreads(inScope, emptyList(), emptyList(), null, emptySet()))
        assertFalse("Muted room's thread feed item stays quiet",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, emptyList(), listOf(threadItem(muted.id, true)), null, emptySet()))
        assertFalse("Muted room's non-mention Activity thread reply stays quiet",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, listOf(activityItem(muted.id, ActivityKind.ThreadReply, "\$r")), emptyList(), null, emptySet()))
        assertTrue("Muted room's unread thread mention still lights up",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, listOf(activityItem(muted.id, ActivityKind.Mention, "\$r")), emptyList(), null, emptySet()))
        assertFalse("Out-of-scope room stays quiet",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, emptyList(), listOf(threadItem("!other:example.org", true)), "!other:example.org", setOf("\$r")))
        assertTrue("Open in-scope channel's unread thread lights up even before Threads feed loads",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, emptyList(), emptyList(), design.id, setOf("\$root")))
        assertFalse("Open muted channel's unread thread stays quiet",
            ThreadUnreadPolicy.hasUnreadThreads(inScope, emptyList(), emptyList(), muted.id, setOf("\$root")))
    }
}
