package ai.nuanu.slatrix.core

import org.junit.Assert.assertTrue
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Test
import org.matrix.rustcomponents.sdk.*

class MatrixThreadFeedTest {
    // capability: threads.feed
    @Test fun listsTheThreadsYoureInByLatestActivityAndMarksTheOnesWithUnreadReplies() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday")),
            thread(root = event("\$read", "@sam:example.org", 2u, "Budget?"),
                latest = event("\$read-reply", "@mira:example.org", 40u, "Approved")),
            // Your reply from another device, before its receipt arrives, leaves its thread read.
            thread(root = event("\$offsite", "@sam:example.org", 5u, "Venue?"),
                latest = event("\$booked", "@alex:example.org", 30u, "Booked")),
            thread(root = event("\$elsewhere", "@sam:example.org", 3u, "Lunch plans"),
                latest = event("\$elsewhere-reply", "@mira:example.org", 60u, "Pizza")),
        ), receipts = mapOf("\$read" to UserReceipt("\$read-reply", Receipt(40u))))
        val direct = FeedRoom("!sam:example.org", listOf(
            thread(root = event("\$asked", "@sam:example.org", 4u, "Review?"),
                latest = event("\$replied", "@alex:example.org", 45u, "Done")),
        ), receipts = mapOf("\$asked" to UserReceipt("\$replied", Receipt(45u))))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = listOf(design, direct).firstOrNull { it.roomId == roomId }
        }
        val rooms = listOf(
            RoomSummary(design.roomId, "design", false, "", UnreadBadge.None, "D", 0),
            RoomSummary(direct.roomId, "Sam", true, "", UnreadBadge.None, "S", 1),
        )
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org", rooms)

        val items = feed.state.first { !it.loading }.items
        assertEquals("A thread you never joined stays out", listOf("\$started", "\$asked", "\$read", "\$offsite"), items.map { it.rootId })
        assertEquals(listOf(true, false, false, false), items.map { it.unread })
        val started = items.first()
        assertEquals("design", started.roomName)
        assertEquals("Shall we ship?", started.root.body)
        assertEquals("Yes, Friday", started.latest?.body)
        assertEquals("Each message brings its sender's picture", "mxc://example.org/sam", started.latest?.avatarUrl)
        assertEquals(3, started.replies)

        direct.change(listOf(thread(root = event("\$asked", "@sam:example.org", 4u, "Review?"),
            latest = event("\$again", "@sam:example.org", 70u, "One more thing"))))
        val live = feed.state.first { it.items.first().rootId == "\$asked" }.items.first()
        assertEquals("A new reply moves its thread up, unread", true, live.unread)
        assertEquals("One more thing", live.latest?.body)
    }

    // capability: threads.feed
    @Test fun aThreadYouWroteInStaysOnceSomeoneAnswers() = runTest {
        val lunch = event("\$lunch", "@sam:example.org", 1u, "Lunch?")
        val design = FeedRoom("!design:example.org", listOf(thread(root = lunch, latest = event("\$mine", "@alex:example.org", 50u, "Yes"))))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.Bold, "D", 0)))
        assertEquals(false, feed.state.first { !it.loading }.items.single().unread)

        design.change(listOf(thread(root = lunch, latest = event("\$answer", "@sam:example.org", 70u, "Noon"))))
        val answered = feed.state.first { it.items.firstOrNull()?.latest?.body != "Yes" }.items
        assertEquals(listOf(true), answered.map { it.unread })
    }

    // capability: threads.feed
    @Test fun anUnthreadedRoomReceiptClearsThreadUnreadWithoutListingUnjoinedThreads() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday")),
            thread(root = event("\$elsewhere", "@sam:example.org", 3u, "Lunch plans"),
                latest = event("\$elsewhere-reply", "@mira:example.org", 60u, "Pizza")),
        ), eventTimestamps = mapOf("\$room-latest" to 60u))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.Bold, "D", 0)))

        val initial = feed.state.first { !it.loading }.items
        assertEquals(listOf("\$started"), initial.map { it.rootId })
        assertEquals(listOf(true), initial.map { it.unread })

        design.unthreadedReceipt = UserReceipt("\$room-latest", Receipt(60u))
        feed.refresh(design.roomId)
        val cleared = feed.state.first { it.items.singleOrNull()?.unread == false }.items
        assertEquals("An unthreaded receipt must not pull in unjoined threads", listOf("\$started"), cleared.map { it.rootId })
        assertEquals(listOf(false), cleared.map { it.unread })
    }

    // capability: threads.feed
    @Test fun markingAThreadOrRoomReadClearsUnreadImmediatelyAndReArmsOnNewReplies() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday")),
        ))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.Bold, "D", 0)))
        assertEquals(true, feed.state.first { !it.loading }.items.single().unread)

        feed.markThreadRead(design.roomId, "\$started", "\$answer")
        assertEquals(false, feed.state.first { !it.items.single().unread }.items.single().unread)

        design.change(listOf(thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
            latest = event("\$followup", "@sam:example.org", 70u, "Follow up"))))
        val next = feed.state.first { it.items.single().latest?.body == "Follow up" }.items.single()
        assertEquals(true, next.unread)

        feed.markRoomRead(design.roomId)
        assertEquals(false, feed.state.first { !it.items.single().unread }.items.single().unread)
    }

    // capability: threads.feed
    @Test fun anUnthreadedReceiptSentLaterOnAnEarlierEventDoesNotClearANewerThreadReply() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday")),
        ), eventTimestamps = mapOf("\$earlier" to 10u, "\$room-latest" to 60u))
        // Receipt was sent at t=80 (after reply at t=50), but points to an older room event from t=10.
        design.unthreadedReceipt = UserReceipt("\$earlier", Receipt(80u))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.Bold, "D", 0)))

        assertEquals(true, feed.state.first { !it.loading }.items.single().unread)

        design.unthreadedReceipt = UserReceipt("\$room-latest", Receipt(80u))
        feed.refresh(design.roomId)
        assertEquals(false, feed.state.first { !it.items.single().unread }.items.single().unread)
    }

    // capability: threads.feed
    @Test fun privateReceiptsSameMillisecondRepliesAndUnresolvableReceiptsRespectExactServerOrder() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            // Joined only through a private thread receipt on `$priv-r1`.
            thread(root = event("\$priv", "@sam:example.org", 1u, "Private receipt thread"),
                latest = event("\$priv-r1", "@mira:example.org", 50u, "Read privately")),
            // Thread receipt points to `$same-1` at t=50, while a newer reply `$same-2` arrived in the same millisecond.
            thread(root = event("\$same", "@alex:example.org", 2u, "Same ms thread"),
                latest = event("\$same-2", "@sam:example.org", 50u, "Second reply same ms")),
            // Thread with an unresolvable unthreaded receipt target whose client send timestamp is huge.
            thread(root = event("\$uncached", "@alex:example.org", 3u, "Uncached receipt test"),
                latest = event("\$u1", "@sam:example.org", 50u, "Still unread")),
        ),
            receipts = mapOf("\$same" to UserReceipt("\$same-1", Receipt(50u))),
            privateReceipts = mapOf("\$priv" to UserReceipt("\$priv-r1", Receipt(50u))),
            eventTimestamps = mapOf("\$same-1" to 50u, "\$priv-r1" to 50u),
        )
        design.unthreadedReceipt = UserReceipt("\$missing-event", Receipt(9_999u))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.Bold, "D", 0)))

        val items = feed.state.first { !it.loading }.items.associateBy { it.rootId }
        assertEquals("Private thread receipt counts as participation", setOf("\$priv", "\$same", "\$uncached"), items.keys)
        assertEquals("Private thread receipt clears matching reply", false, items.getValue("\$priv").unread)
        assertEquals("Same-ms newer reply with different eventId stays unread", true, items.getValue("\$same").unread)
        assertEquals("Unresolvable receipt target never falls back to client receipt wall-clock time",
            true, items.getValue("\$uncached").unread)

        // Pre-await room snapshot clears listed replies without wiping a reply that arrives before markRoomRead applies.
        val snapshot = feed.snapshotRoomThreads(design.roomId)
        design.change(listOf(
            thread(root = event("\$priv", "@sam:example.org", 1u, "Private receipt thread"),
                latest = event("\$priv-r1", "@mira:example.org", 50u, "Read privately")),
            thread(root = event("\$same", "@alex:example.org", 2u, "Same ms thread"),
                latest = event("\$same-2", "@sam:example.org", 50u, "Second reply same ms")),
            thread(root = event("\$uncached", "@alex:example.org", 3u, "Uncached receipt test"),
                latest = event("\$u2", "@sam:example.org", 60u, "Arrived mid-flight")),
        ))
        feed.state.first { it.items.firstOrNull { item -> item.rootId == "\$uncached" }?.latest?.body == "Arrived mid-flight" }
        feed.markRoomRead(design.roomId, snapshot)
        val after = feed.state.first { it.items.firstOrNull { item -> item.rootId == "\$same" }?.unread == false }
            .items.associateBy { it.rootId }
        assertEquals("Snapshotted thread clears", false, after.getValue("\$same").unread)
        assertEquals("Reply arriving after snapshot stays unread", true, after.getValue("\$uncached").unread)
    }

    // capability: threads.feed
    @Test fun markAllReadSendsThreadedReadReceiptsAndClearsUnreadThreads() = runTest {
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$t1", "@alex:example.org", 1u, "Thread 1"),
                latest = event("\$r1", "@sam:example.org", 50u, "Reply 1")),
            thread(root = event("\$t2", "@alex:example.org", 2u, "Thread 2"),
                latest = event("\$r2", "@alex:example.org", 60u, "Own reply")),
        ))
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = design.takeIf { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.None, "D", 0)))
        assertEquals(listOf(true, false), feed.state.first { !it.loading }.items.sortedBy { it.rootId }.map { it.unread })

        val marked = feed.markAllRead()
        assertEquals(listOf(MarkedThread("!design:example.org", "\$t1", "\$r1", 50L)), marked)
        assertEquals(listOf(Triple("\$t1", ReceiptType.READ, "\$r1")), design.sentThreadReceipts)
        assertEquals(true, feed.state.first { it.items.none { item -> item.unread } }.items.none { it.unread })
    }

    // capability: threads.feed
    @Test fun roomsThatDontAnswerLeaveTheRestOfTheFeedAndJoinItOnceTheyDo() = runTest {
        val answer = CompletableDeferred<Unit>()
        val stalled = (1..40).map { n ->
            slowRoom("!stalled$n:example.org", listOf(thread(root = event("\$late$n", "@alex:example.org", 1u, "Late"),
                latest = event("\$late-reply$n", "@sam:example.org", n.toULong(), "Here")))) { answer.await() }
        }
        val design = FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday"))))
        val rooms = stalled + design
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = rooms.firstOrNull { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            rooms.map { RoomSummary(it.roomId, "room", false, "", UnreadBadge.None, "R", 0) }, roomMillis = 20)

        assertEquals(listOf("\$started"), feed.within { !it.loading }.items.map { it.rootId })
        answer.complete(Unit)
        assertEquals("\$started", feed.within { it.items.size == 41 }.items.first().rootId)
    }

    // capability: threads.feed
    @Test fun aRoomThatFailedToLoadIsAskedAgainWhenTheFeedIsRefreshed() = runTest {
        var offline = true
        val design = slowRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday")))) { check(!offline) { "Offline" } }
        val client = object : Client(NoHandle) { override fun getRoom(roomId: String): Room = design }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.None, "D", 0)))
        assertEquals(emptyList<ThreadFeedItem>(), feed.within { !it.loading }.items)

        offline = false
        feed.refresh()
        assertEquals(listOf("\$started"), feed.within { it.items.isNotEmpty() }.items.map { it.rootId })
    }

    // capability: threads.feed
    @Test fun roomsThatFailedAreAskedAgainAFewAtATime() = runTest {
        var offline = true
        var asked = 0
        val answer = CompletableDeferred<Unit>()
        val rooms = (1..40).map { n ->
            slowRoom("!room$n:example.org", listOf(thread(root = event("\$root$n", "@alex:example.org", 1u, "Ship it?"),
                latest = event("\$reply$n", "@sam:example.org", n.toULong(), "Yes")))) {
                check(!offline) { "Offline" }
                asked++
                answer.await()
            }
        }
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = rooms.firstOrNull { it.roomId == roomId }
        }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            rooms.map { RoomSummary(it.roomId, "room", false, "", UnreadBadge.None, "R", 0) }, work = StandardTestDispatcher(testScheduler))
        feed.state.first { !it.loading }

        offline = false
        feed.refresh()
        runCurrent()
        assertTrue("$asked of 40 at once", asked in 1..<40)
        answer.complete(Unit)
        assertEquals(40, feed.state.first { it.items.size == 40 }.items.size)
    }

    // capability: threads.feed
    @Test fun aReceiptWhoseMessageNeverComesHoldsBackNeitherTheFeedNorItsRoom() = runTest {
        val design = object : FeedRoom("!design:example.org", listOf(
            thread(root = event("\$started", "@alex:example.org", 1u, "Shall we ship?"),
                latest = event("\$answer", "@sam:example.org", 50u, "Yes, Friday"))),
            receipts = mapOf("\$started" to UserReceipt("\$gone", Receipt(40u)))) {
            override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = awaitCancellation()
        }
        val client = object : Client(NoHandle) { override fun getRoom(roomId: String): Room = design }
        val feed = MatrixThreadFeed(backgroundScope, client, "@alex:example.org",
            listOf(RoomSummary(design.roomId, "design", false, "", UnreadBadge.None, "D", 0)),
            work = StandardTestDispatcher(testScheduler))

        withTimeout(60_000) {
            feed.state.first { !it.loading }
            assertEquals(listOf("\$started"), feed.state.first { it.items.isNotEmpty() }.items.map { it.rootId })
        }
    }

    private suspend fun MatrixThreadFeed.within(ready: (ThreadFeedState) -> Boolean) =
        withContext(Dispatchers.Default) { withTimeout(10_000) { state.first(ready) } }
}

/** A room whose thread list doesn't answer until [page] says how it ends. */
private fun slowRoom(id: String, threads: List<ThreadListItem>, page: suspend () -> Unit) =
    object : FeedRoom(id, threads) {
        override suspend fun answer() = page()
    }

private open class FeedRoom(val roomId: String, private val threads: List<ThreadListItem>,
    private val receipts: Map<String, UserReceipt> = emptyMap(),
    private val privateReceipts: Map<String, UserReceipt> = emptyMap(),
    private val eventTimestamps: Map<String, ULong> = emptyMap()) : Room(NoHandle) {
    @Volatile var unthreadedReceipt: UserReceipt? = null
    @Volatile var unthreadedPrivateReceipt: UserReceipt? = null
    val sentThreadReceipts = java.util.concurrent.CopyOnWriteArrayList<Triple<String, ReceiptType, String>>()
    override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
        val root = (configuration.focus as? TimelineFocus.Thread)?.rootEventId ?: error("expected thread focus")
        return object : Timeline(NoHandle) {
            override suspend fun sendReadReceipt(receiptType: ReceiptType, eventId: String) {
                sentThreadReceipts += Triple(root, receiptType, eventId)
            }
        }
    }
    protected open suspend fun answer() = Unit
    private var loaded = emptyList<ThreadListItem>()
    private var listener: ThreadListEntriesListener? = null
    fun change(threads: List<ThreadListItem>) {
        loaded = threads
        listener?.onUpdate(emptyList())
    }
    override fun id(): String = roomId
    override fun threadListService(): ThreadListService = object : ThreadListService(NoHandle) {
        override fun items(): List<ThreadListItem> = loaded
        override suspend fun paginate() { answer(); loaded = threads }
        override fun subscribeToItemsUpdates(listener: ThreadListEntriesListener): TaskHandle {
            this@FeedRoom.listener = listener
            return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
        }
    }
    override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
        val ts = eventTimestamps[eventId] ?: throw IllegalStateException("Unknown event $eventId")
        return object : TimelineEvent(NoHandle) {
            override fun timestamp(): ULong = ts
        }
    }
    override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? =
        when (receiptType) {
            ReceiptType.READ -> when (thread) {
                is ReceiptThread.Thread -> receipts[thread.threadRootEventId]
                ReceiptThread.Unthreaded -> unthreadedReceipt
                else -> null
            }
            ReceiptType.READ_PRIVATE -> when (thread) {
                is ReceiptThread.Thread -> privateReceipts[thread.threadRootEventId]
                ReceiptThread.Unthreaded -> unthreadedPrivateReceipt
                else -> null
            }
            else -> null
        }
}

private fun thread(root: ThreadListItemEvent, latest: ThreadListItemEvent) = ThreadListItem(root, latest, 3u)

private fun event(id: String, sender: String, at: ULong, body: String) = ThreadListItemEvent(
    eventId = id, timestamp = at, sender = sender,
    senderProfile = ProfileDetails.Ready(sender.drop(1).substringBefore(':').replaceFirstChar { it.uppercase() }, false,
        "mxc://example.org/" + sender.drop(1).substringBefore(':'), null, null),
    isOwn = sender == "@alex:example.org",
    content = TimelineItemContent.MsgLike(MsgLikeContent(
        MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null)), null, null, null)),
)
