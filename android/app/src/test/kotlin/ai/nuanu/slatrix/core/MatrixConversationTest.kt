package ai.nuanu.slatrix.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.CoroutineContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import ai.nuanu.slatrix.TestMediaSource
import org.matrix.rustcomponents.sdk.*
import uniffi.matrix_sdk_ui.TimelineEventFocusThreadMode
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds

class MatrixConversationTest {
    /** The test's own clock, so no wait depends on how busy the machine is. */
    private val TestScope.work get() = StandardTestDispatcher(testScheduler)

    // capability: conversation.history
    // capability: people.names
    @Test fun everyoneInTheRoomIsNamedAsTheDeviceKnowsThemThenAsTheServersMemberListHasThem() = runTest {
        val timeline = ConversationTimeline(emptyList()).apply { memberFetch = CompletableDeferred() }
        val room = ConversationRoom(timeline).apply { members = listOf(member("@sam:example.org", "Sam Okafor")) }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.names == mapOf("@sam:example.org" to "Sam Okafor") }

        room.members = room.members + member("@mira.chen:example.org", null) + member("@lena:example.org", "Lena")
        timeline.memberFetch.complete(Unit)
        conversation.state.first {
            it.names == mapOf("@sam:example.org" to "Sam Okafor", "@mira.chen:example.org" to "mira.chen", "@lena:example.org" to "Lena")
        }
        conversation.close()
    }

    // capability: message.reactions.show
    @Test fun everyonesPictureIsKnownForTheFacesOnReactions() = runTest {
        val room = ConversationRoom(ConversationTimeline(emptyList())).apply {
            members = listOf(member("@sam:example.org", "Sam").copy(avatarUrl = "mxc://example.org/sam"), member("@lena:example.org", "Lena"))
        }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.avatars == mapOf("@sam:example.org" to "mxc://example.org/sam") }
        conversation.close()
    }

    @Test fun cachedMessagesAppearWhileOlderHistoryIsStillLoading() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { !it.loading }.rows.messages.single()
        assertEquals("stable-1", message.id)
        assertEquals("\$one", message.eventId)
        assertEquals("Hello", message.body)
        assertEquals("Mira Chen", message.senderName)
        assertEquals("MC", message.initials)
        assertEquals("The sender's picture comes with the message", "mxc://example.org/mira", message.avatarUrl)
        conversation.close()
    }

    @Test fun aResetOrClearedTimelineLoadsOlderHistoryAgain() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        conversation.loadOlder()
        timeline.page.complete(true)
        conversation.state.first { !it.hasMore }

        timeline.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("stable-2", "\$two", "Again")))))
        assertTrue(conversation.state.first { it.rows.messages.firstOrNull()?.id == "stable-2" }.hasMore)
        conversation.loadOlder()
        conversation.state.first { !it.hasMore }
        timeline.emit(listOf(TimelineDiff.Clear))
        assertTrue(conversation.state.first { it.rows.messages.isEmpty() }.hasMore)
        conversation.close()
    }

    @Test fun aReadReceiptTheNetworkLostGoesOutLaterByItself() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.messages.isNotEmpty() }
        timeline.receiptFailure = IllegalStateException("Offline")

        val read = async { conversation.markRead("\$one") }
        runCurrent()
        assertNull("It stays quiet", conversation.state.value.error)
        timeline.receiptFailure = null
        assertTrue(read.await())
        assertFalse(room.markedUnread)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun leavingTheConversationDoesNotCallBackItsReadReceipt() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.messages.isNotEmpty() }
        val sending = CompletableDeferred<Unit>().also { timeline.receiptSending = it }

        val screen = launch { conversation.markRead("\$one") }
        runCurrent()
        screen.cancel()
        sending.complete(Unit)
        advanceUntilIdle()
        assertFalse(room.markedUnread)
        conversation.close()
    }

    // capability: conversation.mark-unread
    @Test fun markingUnreadDropsAReadThatStillWaitsForTheNetwork() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.messages.isNotEmpty() }
        timeline.receiptFailure = IllegalStateException("Offline")
        launch { conversation.markRead("\$one") }
        runCurrent()

        assertTrue(conversation.markUnread())
        // Marking unread leaves the conversation, which ends the visit's hold.
        conversation.clearVisit()
        timeline.receiptFailure = null
        advanceUntilIdle()
        assertTrue(room.markedUnread)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun aReadThatWaitsForTheNetworkLeavesWhatCameAfterItUnread() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.messages.isNotEmpty() }
        assertTrue(conversation.markRead("\$one"))
        repeat(2) { timeline.receipts.receive() }
        room.markedUnread = true
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("stable-2", "\$two", "Lunch?"))))
        conversation.state.first { it.rows.messages.size == 2 }
        timeline.receiptFailure = IllegalStateException("Offline")
        val read = async { conversation.markRead("\$two") }
        runCurrent()

        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("stable-2", "\$two", "Lunch at noon?", content = edited("Lunch at noon?")))))
        timeline.receiptFailure = null
        assertFalse(read.await())
        assertTrue(room.markedUnread)
        assertTrue(timeline.receipts.tryReceive().isFailure)
        conversation.close()
    }

    private fun edited(body: String) = TimelineItemContent.MsgLike(MsgLikeContent(
        MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, true, null)), null, null, null))

    // capability: conversation.read
    @Test fun anOpeningThatWaitsForTheNetworkReadsNoFurtherThanItOpenedWith() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello", timestamp = 1_000u)))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        timeline.receiptFailure = IllegalStateException("Offline")
        val through = mutableListOf<Long>()
        val read = async { conversation.markRead("\$a", seen = false) { through += it } }
        runCurrent()

        timeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("a", "\$a", "Hello, all", content = edited("Hello, all"), timestamp = 1_000u))))
        timeline.unshownLatest = "\$edit"
        conversation.state.first { it.rows.messages.single().body == "Hello, all" }
        timeline.receiptFailure = null
        assertTrue(read.await())
        assertEquals(ReceiptType.READ to "\$a", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())
        assertEquals(listOf(1_000L), through)
        assertFalse(room.markedUnread)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun aMessageAfterAnOpeningTheNetworkLostIsReadOnlyOnceSeen() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello", timestamp = 1_000u)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        timeline.receiptFailure = IllegalStateException("Offline")
        assertFalse(conversation.markRead("\$a", seen = false))
        timeline.receiptFailure = null
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", "Later", timestamp = 2_000u))))
        conversation.state.first { it.rows.messages.size == 2 }

        val through = mutableListOf<Long>()
        assertTrue(conversation.markRead("\$b", seen = false) { through += it })
        assertEquals(ReceiptType.READ to "\$a", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())
        assertTrue(conversation.markRead("\$b") { through += it })
        assertEquals(ReceiptType.READ to "\$b", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())
        assertEquals(listOf(1_000L, 2_000L), through)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun aNewestMessageOnScreenIsReadThoughTheServerRefusesWhatTheConversationOpenedWith() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello", timestamp = 1_000u)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        timeline.refused = "\$a"
        assertFalse(conversation.markRead("\$a", seen = false))
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", "Later", timestamp = 2_000u))))
        conversation.state.first { it.rows.messages.size == 2 }

        assertTrue(conversation.markRead("\$b"))
        assertEquals(ReceiptType.READ to "\$b", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())
        // The opening ends with it, so nothing below the screen is read for it later.
        timeline.refused = null
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("c", "\$c", "Below", timestamp = 3_000u))))
        conversation.state.first { it.rows.messages.size == 3 }
        assertFalse(conversation.markRead("\$c", seen = false))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun markingTheChannelUnreadLeavesItsThreadsReadsAlone() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "Plan?"), conversationItem("reply", "\$reply", "Friday")))
        val thread = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        val channel = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(emptyList())),
            work = work)
        thread.state.first { state -> state.rows.messages.any { it.eventId == "\$reply" } }
        timeline.receiptFailure = IllegalStateException("Offline")
        val read = async { thread.markRead("\$reply") }
        runCurrent()

        assertTrue(channel.markUnread())
        timeline.receiptFailure = null
        assertTrue(read.await())
        thread.close()
        channel.close()
    }

    // capability: conversation.read
    @Test fun readingYourOwnNewestMessageReadsWhatOthersAddedAfterIt() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("theirs", "\$theirs", "Ready?"),
            conversationItem("mine", "\$mine", "Shipped", sender = "@me:example.org")))
        // Someone reacted to it: an event after it that the conversation shows inside its row, so the server counts it unread.
        timeline.unshownLatest = "\$reaction"
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 2 }

        assertTrue(conversation.markRead("\$mine"))
        assertEquals(ReceiptType.READ to "\$reaction", timeline.receipts.receive())
        conversation.close()
    }

    // capability: conversation.read
    @Test fun incomingOtherReactionOrEditBumpsAckTokenAndSendsFreshReadReceipt() = runTest {
        fun sent(id: String) = ReactionSenderData(id, 1_700_000_000_000u, null)
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$a", "First"),
            conversationItem("b", "\$b", "Second", sender = "@me:example.org", editable = true),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 2 }
        assertTrue(conversation.markRead("\$b"))
        assertEquals(ReceiptType.READ to "\$b", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())
        val initialAck = conversation.state.value.ackToken
        assertTrue(conversation.markRead("\$b"))
        assertTrue("Already read at this ackToken sends no duplicate receipt", timeline.receipts.tryReceive().isFailure)

        // Older history paging, own reaction, and read-receipt echoes must not bump ackToken.
        timeline.emit(listOf(TimelineDiff.PushFront(
            conversationItem("old", "\$old", "Earlier", reactions = listOf(Reaction("🔥", listOf(sent("@sam:example.org"))))))))
        conversation.state.first { it.rows.messages.first().eventId == "\$old" }
        assertEquals(initialAck, conversation.state.value.ackToken)

        timeline.emit(listOf(TimelineDiff.Set(2u,
            conversationItem("b", "\$b", "Second", sender = "@me:example.org", editable = true,
                reactions = listOf(Reaction("👍", listOf(sent("@me:example.org")))),
                readBy = listOf("@sam:example.org")))))
        conversation.state.first { it.rows.messages.last().seen }
        assertEquals(initialAck, conversation.state.value.ackToken)

        // Someone else reacting to an earlier message bumps ackToken and allows markRead to send a fresh receipt.
        timeline.unshownLatest = "\$react1"
        timeline.emit(listOf(TimelineDiff.Set(1u,
            conversationItem("a", "\$a", "First", reactions = listOf(Reaction("👍", listOf(sent("@sam:example.org"))))))))
        val afterReaction = conversation.state.first { it.ackToken > initialAck }.ackToken
        assertTrue(conversation.markRead("\$b"))
        assertEquals(ReceiptType.READ to "\$react1", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())

        // Removing that reaction must not trigger another ack.
        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("a", "\$a", "First"))))
        conversation.state.first { it.rows.messages[1].reactions.isEmpty() }
        assertEquals(afterReaction, conversation.state.value.ackToken)

        // Someone else editing an existing message bumps ackToken and sends a fresh receipt.
        timeline.unshownLatest = "\$edit1"
        val edited = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("First edited", null)), "First edited", true, null)),
            null, null, null))
        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("a", "\$a", "First edited", content = edited))))
        conversation.state.first { it.ackToken > afterReaction }
        assertTrue(conversation.markRead("\$b"))
        assertEquals(ReceiptType.READ to "\$edit1", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())
        conversation.close()
    }

    // capability: conversation.read
    @Test fun revisitingAWarmConversationClearsLastReadSoMarkReadSendsAgain() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "First")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        assertTrue(conversation.markRead("\$a"))
        assertEquals(ReceiptType.READ to "\$a", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())

        conversation.clearVisit()
        conversation.revisit()
        timeline.unshownLatest = "\$reactWhileAway"
        assertTrue(conversation.markRead("\$a"))
        assertEquals(ReceiptType.READ to "\$reactWhileAway", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())
        conversation.close()
    }

    // capability: conversation.read
    @Test fun warmReuseReadingBeforeRevisitDoesNotSendADuplicateReceipt() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "First")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        assertTrue(conversation.markRead("\$a"))
        assertEquals(ReceiptType.READ to "\$a", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())

        // Parked in cache: clearVisit resets lastRead once.
        conversation.clearVisit()
        // Reopened warm: UI marks read immediately before the workspace worker runs revisit().
        assertTrue(conversation.markRead("\$a"))
        assertEquals(ReceiptType.READ to "\$a", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$a", timeline.receipts.receive())

        conversation.revisit()
        assertTrue(conversation.markRead("\$a"))
        assertTrue("Revisit after clearVisit must not trigger a duplicate receipt", timeline.receipts.tryReceive().isFailure)
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", "Below the screen"))))
        conversation.state.first { it.rows.messages.size == 2 }
        assertFalse("Nor open it a second time", conversation.markRead("\$b", seen = false))
        conversation.close()
    }

    // capability: conversation.read
    @Test fun markReadDrainsQueuedDiffsBeforeMarkingAnEarlierMessageRead() = runTest {
        val undecrypted = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null))
        val timeline = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.size == 1 }
        assertTrue("Opening the conversation reads it", conversation.markRead("\$old"))
        repeat(2) { timeline.receipts.receive() }

        // A newly arrived undecrypted message is queued in the SDK listener before Compose observes it.
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("enc", "\$enc", "Waiting", content = undecrypted))))
        assertFalse("Must drain queued diffs and refuse to mark earlier message read past an undecrypted tail",
            conversation.markRead("\$old"))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun openingReadsAConversationWhoseNewestMessageIsBelowTheScreenAndWhatComesAfterWaitsToBeSeen() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello"), conversationItem("b", "\$b", "World")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), at = "\$a", resume = true, work = work)
        conversation.state.first { it.rows.messages.size == 2 }

        assertTrue(conversation.markRead("\$b", seen = false))
        assertEquals(ReceiptType.READ to "\$b", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$b", timeline.receipts.receive())
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("c", "\$c", "Later"))))
        conversation.state.first { it.rows.messages.size == 3 }
        assertFalse(conversation.markRead("\$c", seen = false))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        assertTrue(conversation.markRead("\$c"))

        conversation.clearVisit()
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("d", "\$d", "Later still"))))
        conversation.revisit()
        conversation.state.first { it.rows.messages.size == 4 }
        assertTrue("Coming back opens it again", conversation.markRead("\$d", seen = false))
        conversation.close()
    }

    // capability: conversation.read
    @Test fun openingFarFromTheNewestMessageReadsTheConversationToIt() = runTest {
        val live = ConversationTimeline(emptyList())
        val around = ConversationTimeline(listOf(conversationItem("read", "\$read", "Earlier", timestamp = 1_000u),
            conversationItem("next", "\$next", "Unread", timestamp = 2_000u)))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$read", resume = true, work = work)
        assertTrue(conversation.state.first { !it.loading }.focused)
        val through = mutableListOf<Long>()
        val read = async { conversation.markRead("\$next") { through += it } }
        runCurrent()

        // The newest messages come late, and the network loses the receipt for them once.
        live.emit(listOf(TimelineDiff.PushBack(conversationItem("new", "\$new", "Latest", timestamp = 9_000u))))
        live.receiptFailure = IllegalStateException("Offline")
        advanceTimeBy(2_000)
        live.unshownLatest = "\$reaction"
        live.receiptFailure = null
        assertTrue(read.await())
        assertEquals(ReceiptType.READ to "\$new", live.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$new", live.receipts.receive())
        assertEquals(listOf(9_000L), through)
        assertTrue(around.receipts.tryReceive().isFailure)
        conversation.close()
    }

    // capability: conversation.read
    @Test fun anUndecryptedLatestMessageIsNotMarkedReadUntilItDecrypts() = runTest {
        val undecrypted = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null))
        val timeline = ConversationTimeline(listOf(conversationItem("first", "\$first", "Waiting", content = undecrypted)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.singleOrNull()?.kind == MessageKind.Encrypted }
        assertTrue("Opening the conversation reads it", conversation.markRead("\$first"))
        repeat(2) { timeline.receipts.receive() }

        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("enc", "\$enc", "Waiting", content = undecrypted))))
        conversation.state.first { it.rows.messages.size == 2 }
        assertFalse(conversation.markRead("\$enc"))
        assertTrue(timeline.receipts.tryReceive().isFailure)

        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("enc", "\$enc", "Secret"))))
        conversation.state.first { it.rows.messages.last().kind == MessageKind.Text }
        assertTrue(conversation.markRead("\$enc"))
        assertEquals(ReceiptType.READ to "\$enc", timeline.receipts.receive())
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun jumpingToAnOlderReplyInALongThreadPaginatesBackwardsUntilItLands() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("r5", "\$r5", "Reply 5"), conversationItem("r6", "\$r6", "Reply 6")))
        timeline.page.complete(false)
        timeline.onPage = { page ->
            val item = when (page) {
                1 -> conversationItem("r4", "\$r4", "Reply 4")
                2 -> conversationItem("r3", "\$r3", "Reply 3")
                3 -> conversationItem("old", "\$oldReply", "Found me")
                else -> conversationItem("x$page", "\$x$page", "Extra $page")
            }
            timeline.emit(listOf(TimelineDiff.PushFront(item)))
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", at = "\$oldReply", work = work)
        val found = conversation.state.first { it.highlight == "\$oldReply" && !it.loadingHistory && !it.seekingTarget }
        assertEquals("\$oldReply", found.highlight)
        assertFalse(found.seekingTarget)
        assertEquals("Stops immediately once the target reply lands", 3, timeline.pages)
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun seekingTargetStaysTrueWhileThreadJumpPaginatesAndClearsOnceFound() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("r5", "\$r5", "Reply 5")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", at = "\$oldReply", work = work)
        timeline.pageStarted.await()
        assertTrue("Auto-read must be held back while seeking an older thread reply", conversation.state.value.seekingTarget)

        timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("old", "\$oldReply", "Found me"))))
        timeline.page.complete(false)
        val found = conversation.state.first { it.highlight == "\$oldReply" && !it.seekingTarget }
        assertEquals("\$oldReply", found.highlight)
        assertFalse(found.seekingTarget)
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun jumpingToAMissingReplyInALongThreadStopsAfterBoundedPages() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("r10", "\$r10", "Reply 10")))
        timeline.page.complete(false)
        timeline.onPage = { page ->
            timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("p$page", "\$p$page", "Page $page"))))
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", at = "\$missing", work = work)
        val settled = conversation.state.first { it.rows.messages.size >= 11 && !it.loadingHistory && !it.seekingTarget }
        assertNull(settled.highlight)
        assertFalse(settled.seekingTarget)
        assertEquals("As far back as the Mac looks", 10, timeline.pages)
        conversation.close()
    }

    @Test fun retryLoadsFailedHistoryAgainWithoutLosingMessages() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        timeline.pageFailure = IllegalStateException("Offline")
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        repeat(20) { conversation.loadOlder(); runCurrent() }
        assertNotNull(conversation.state.first { !it.loadingHistory && it.error != null }.error)
        assertTrue(conversation.markRead("\$one"))
        assertNotNull("Reading must not hide the history error", conversation.state.value.error)

        timeline.pageFailure = null
        timeline.page.complete(true)
        assertTrue(conversation.retry())
        val loaded = conversation.state.first { !it.hasMore }
        assertNull(loaded.error)
        assertEquals(listOf("Hello"), loaded.rows.messages.map { it.body })
        conversation.close()
    }

    @Test fun retryLeavesATimelineThatNeverOpenedToBeReopened() = runTest {
        val room = ConversationRoom(ConversationTimeline(emptyList()))
        room.openFailure = IllegalStateException("Store unavailable")
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.error != null }
        assertFalse(conversation.retry())
        conversation.close()
    }

    @Test fun retryLeavesATimelineThatStoppedUpdatingToBeReopened() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        timeline.emit(listOf(TimelineDiff.Remove(9u)))
        conversation.state.first { it.error != null }
        assertFalse(conversation.retry())
        conversation.close()
    }

    @Test fun timelineUpdatesAreMappedOffTheCallersThread() = runTest {
        val caller = Thread.currentThread()
        var mappedOn: Thread? = null
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello") { mappedOn = Thread.currentThread() }))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline))
        conversation.state.first { it.rows.messages.isNotEmpty() }
        assertNotSame(caller, mappedOn)
        conversation.close()
    }

    @Test fun dayDividersSplitTheTimelineAndASendersRunGroupsWithinFiveMinutes() = runTest {
        val start = 1_700_000_000_000uL
        val minute = 60_000uL
        val timeline = ConversationTimeline(listOf(
            dateDivider("day-1", start),
            conversationItem("a", "\$a", "First", timestamp = start),
            conversationItem("b", "\$b", "Second", timestamp = start + minute),
            conversationItem("c", "\$c", "Third", sender = "@sam:example.org", timestamp = start + 2u * minute),
            conversationItem("d", "\$d", "Fourth", sender = "@sam:example.org", timestamp = start + 7u * minute),
            dateDivider("day-2", start + 8u * minute),
            conversationItem("e", "\$e", "Fifth", sender = "@sam:example.org", timestamp = start + 8u * minute),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val rows = conversation.state.first { it.rows.isNotEmpty() }.rows
        assertEquals(listOf("day", "First", "+Second", "Third", "Fourth", "day", "Fifth"), rows.map {
            when (it) {
                is DayDivider -> "day"
                is SystemNotice -> "system"
                is PhotoRun -> "photos"
                is ConversationMessage -> if (it.grouped) "+${it.body}" else it.body
            }
        })
        assertEquals(1_700_000_000_000L, (rows.first() as DayDivider).timestamp)

        timeline.emit(listOf(TimelineDiff.Remove(1u)))
        assertEquals("Removing the run's first message ungroups the next", listOf("day", "Second", "Third"),
            conversation.state.first { it.rows.size == 6 }.rows.take(3).map { (it as? ConversationMessage)?.body ?: "day" })
        conversation.close()
    }

    // capability: message.seen
    @Test fun yourMessagesShowSeenOnceSomeoneHasReadUpToThem() = runTest {
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$a", "First", sender = "@me:example.org", editable = true),
            conversationItem("b", "\$b", "Reply", readBy = listOf("@mira:example.org")),
            conversationItem("c", "\$c", "Second", sender = "@me:example.org", editable = true, readBy = listOf("@me:example.org")),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val rows = conversation.state.first { it.rows.isNotEmpty() }.rows.messages
        assertEquals(listOf("First" to true, "Reply" to false, "Second" to false), rows.map { it.body to it.seen })
        conversation.close()
    }

    // capability: message.thread-summary
    @Test fun aThreadWhoseRepliesCameWhileTheAppWasAwayShowsTheServersCount() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417"), conversationItem("other", "\$other", "Hello")))
        val room = ConversationRoom(timeline)
        val reply = ThreadListItemEvent("\$reply", 1_700_000_100_000u, "@sam:example.org",
            ProfileDetails.Ready("Sam Okafor", false, "mxc://example.org/sam", null, null), false, null)
        room.threads = listOf(ThreadListItem(ThreadListItemEvent("\$root", 1_700_000_000_000u, "@mira:example.org",
            ProfileDetails.Unavailable, false, null), reply, 2u))
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val rows = conversation.state.first { state -> state.rows.messages.any { it.shownThread != null } }.rows.messages
        assertEquals(
            MessageThread(2, "Sam Okafor", 1_700_000_100_000L, "mxc://example.org/sam", "@sam:example.org", "\$reply"),
            rows.single { it.body == "PR 417" }.shownThread?.copy(unread = false),
        )
        assertNull(rows.single { it.body == "Hello" }.shownThread)
        conversation.close()
    }

    @Test fun aDayWithOnlyEventsTheAppHidesShowsNoDivider() = runTest {
        val start = 1_700_000_000_000uL
        val day = 86_400_000uL
        // The SDK starts a day at its first event of any kind, so days of joins or topic changes still get a divider.
        val timeline = ConversationTimeline(listOf(
            dateDivider("joins-only", start),
            dateDivider("with-message", start + day),
            conversationItem("a", "\$a", "First", timestamp = start + day),
            dateDivider("topic-only", start + 2u * day),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals(listOf("with-message", "a"), conversation.state.first { it.rows.isNotEmpty() }.rows.map { it.id })
        conversation.close()
    }

    // capability: conversation.history
    @Test fun oneRequestReadsPastPagesOfHiddenEventsToAnOlderMessage() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        timeline.page.complete(false)
        timeline.onPage = { if (it == 3) timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("stable-0", "\$zero", "Earlier")))) }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        conversation.loadOlder()
        val loaded = conversation.state.first { it.rows.messages.size == 2 && !it.loadingHistory }
        assertEquals("Earlier", loaded.rows.messages.first().body)
        assertEquals("It stops at the message", 3, timeline.pages)
        conversation.close()
    }

    @Test fun historyStopsAfterPagesOfHiddenEventsUntilAnOlderMessageShows() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        timeline.page.complete(false)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        repeat(20) { conversation.loadOlder(); runCurrent() }
        val stopped = timeline.pages
        assertTrue("Pages of hidden events stop on their own", stopped < 20)

        timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("stable-0", "\$zero", "Earlier"))))
        conversation.state.first { it.rows.first().id == "stable-0" }
        conversation.loadOlder()
        runCurrent()
        assertTrue("An older message lets history page again", timeline.pages > stopped)
        conversation.close()
    }

    // capability: message.retry-failed
    @Test fun failedMessagesResumeTheQueueResendOrDelete() = runTest {
        val offline = EventSendState.SendingFailed(QueueWedgeError.GenericApiError("Offline"), true)
        val rejected = EventSendState.SendingFailed(QueueWedgeError.GenericApiError("Rejected"), false)
        val expired = EventSendState.SendingFailed(QueueWedgeError.ExpiredAccessToken, false)
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "txn-a", "Offline", local = true, sendState = offline),
            conversationItem("b", "txn-b", "Rejected", local = true, sendState = rejected),
            conversationItem("c", "txn-c", "Expired", local = true, sendState = expired),
        ))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val (a, b, c) = conversation.state.first { it.rows.size == 3 }.rows.messages
        assertEquals(listOf(MessageSendState.Failed, MessageSendState.Failed, MessageSendState.Failed), listOf(a, b, c).map { it.sendState })
        assertEquals(listOf(true, true, false), listOf(a, b, c).map { it.canRetry })

        conversation.retrySend(a)
        assertTrue(room.sendQueueEnabled.await())
        conversation.retrySend(b)
        assertEquals(EventOrTransactionId.TransactionId("txn-b"), timeline.retried.receive())
        conversation.deleteUnsent(c)
        assertEquals(EventOrTransactionId.TransactionId("txn-c"), timeline.aborted.receive())
        conversation.close()
    }

    // capability: composer.send
    @Test fun sendPreservesComposerFieldsAndAcceptsOnlyTheSdkQueueResult() = runTest {
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        runCurrent()
        val message = ComposerMessage(
            body = "Hello Mira", html = "Hello <strong>Mira</strong>",
            mentions = listOf("@mira:example.org"), mentionsRoom = true,
        )
        val sending = async { conversation.send(message) }
        runCurrent()
        assertTrue(conversation.state.value.sending)
        val content = timeline.submissions.receive()
        val text = (content.type as MessageType.Text).content
        assertEquals("Hello Mira", text.body)
        assertEquals("Hello <strong>Mira</strong>", text.formatted?.body)
        assertEquals(listOf("@mira:example.org"), content.mentions?.userIds)
        assertEquals(true, content.mentions?.room)
        assertEquals(emptyList<ConversationMessage>(), conversation.state.value.rows.messages)
        timeline.sendResults.send(Result.success(object : SendHandle(NoHandle) {}))
        assertTrue(sending.await())
        assertEquals(emptyList<ConversationMessage>(), conversation.state.value.rows.messages)

        val rejected = async { conversation.send(message) }
        timeline.submissions.receive()
        timeline.sendResults.send(Result.failure(IllegalStateException("Store unavailable")))
        assertFalse(rejected.await())
        assertNotNull(conversation.state.value.sendError)
        conversation.close()
    }

    // capability: message.reactions.show
    @Test fun reactionsCountTheirSendersAndMarkYours() = runTest {
        fun sent(id: String) = ReactionSenderData(id, 1_700_000_000_000u, null)
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Ship it", reactions = listOf(
            Reaction("👍", listOf(sent("@mira:example.org"), sent("@me:example.org"))),
            Reaction("🎉", listOf(sent("@sam:example.org"))),
        ))))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val state = conversation.state.first { it.rows.isNotEmpty() }
        assertEquals(listOf(
            MessageReaction("👍", 2, true, listOf("@mira:example.org", "@me:example.org"), 1_700_000_000_000L),
            MessageReaction("🎉", 1, false, listOf("@sam:example.org"), 1_700_000_000_000L),
        ), state.rows.messages.single().reactions)
        assertEquals("@me:example.org", state.ownUserId)
        conversation.close()
    }

    // capability: message.thread-summary
    @Test fun aThreadRootCountsItsRepliesAndKnowsTheLastOne() = runTest {
        val reply = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Done", null)), "Done", false, null)), null, null, null))
        val summary = object : ThreadSummary(NoHandle) {
            override fun numReplies(): ULong = 3u
            override fun latestEvent(): EmbeddedEventDetails = EmbeddedEventDetails.Ready(reply, "@sam:example.org",
                ProfileDetails.Ready("Sam Okafor", false, "mxc://example.org/sam", null, null), 1_700_000_600_000u, EventOrTransactionId.EventId("\$r"))
        }
        fun root(body: String, edited: Boolean) = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, edited, null)), null, null, summary))
        // A bot posts a review and then edits it; the edit keeps its thread.
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Plan?", content = root("Plan?", false)),
            conversationItem("b", "\$b", "Solo"), conversationItem("c", "\$c", "Review", content = root("Review", true))))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val messages = conversation.state.first { it.rows.isNotEmpty() }.rows.messages
        val thread = MessageThread(3, "Sam Okafor", 1_700_000_600_000L, "mxc://example.org/sam", "@sam:example.org", "\$r")
        assertEquals(listOf(thread, null, thread), messages.map { it.thread?.copy(unread = false) })
        assertTrue(messages.last().edited)
        conversation.close()
    }

    // capability: message.reply-preview
    @Test fun aReplyQuotesItsParentAndAsksForOneTheTimelineHasNotLoaded() = runTest {
        fun text(body: String) = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null)), null, null, null))
        fun reply(parent: String, details: EmbeddedEventDetails) = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Yes", null)), "Yes", false, null)),
            object : InReplyToDetails(NoHandle) {
                override fun eventId(): String = parent
                override fun event(): EmbeddedEventDetails = details
            }, null, null))
        val ready = EmbeddedEventDetails.Ready(text("Ship it?"), "@sam:example.org",
            ProfileDetails.Ready("Sam Okafor", false, null, null, null), 1_700_000_000_000u, EventOrTransactionId.EventId("\$p"))
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$a", "Yes", content = reply("\$p", ready)),
            conversationItem("b", "\$b", "Yes", content = reply("\$old", EmbeddedEventDetails.Unavailable)),
            conversationItem("c", "\$c", "Yes", content = reply("\$old", EmbeddedEventDetails.Unavailable)),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val messages = conversation.state.first { it.rows.isNotEmpty() }.rows.messages
        assertEquals(listOf(
            ReplyPreview("\$p", ReplyPreview.State.Ready, "Sam Okafor", "Ship it?"),
            ReplyPreview("\$old", ReplyPreview.State.Loading),
            ReplyPreview("\$old", ReplyPreview.State.Loading),
        ), messages.map { it.replyTo })
        // The SDK finds the reply in the timeline and fetches what it quotes, so it is asked by each reply's own ID.
        assertEquals(setOf("\$b", "\$c"), setOf(timeline.fetched.receive(), timeline.fetched.receive()))
        // This SDK never answers, so asking stops and both quotes say so.
        val settled = listOf(ReplyPreview.State.Ready, ReplyPreview.State.Unavailable, ReplyPreview.State.Unavailable)
        suspend fun settles(seenBy: List<String>) = conversation.state.first { state ->
            state.rows.messages.map { it.replyTo?.state } == settled && state.rows.messages[1].readBy == seenBy
        }
        settles(emptyList())
        // The reply changes, here by being read, with its parent still missing: the quote keeps saying so, never blank again.
        val asked = CompletableDeferred<Unit>()
        timeline.onFetch = { asked.complete(Unit); kotlinx.coroutines.awaitCancellation() }
        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("b", "\$b", "Yes", content = reply("\$old", EmbeddedEventDetails.Unavailable),
            readBy = listOf("@sam:example.org")))))
        asked.await()
        settles(listOf("@sam:example.org"))
        conversation.close()
    }

    // capability: message.reply-preview
    @Test fun aReplyTheTimelineBuildsAgainAsksForItsQuoteAgain() = runTest {
        val waiting = quoting(EmbeddedEventDetails.Unavailable)
        val timeline = ConversationTimeline(listOf(waiting))
        var asks = 0
        timeline.onFetch = {
            val answer = if (++asks == 1) EmbeddedEventDetails.Error("offline") else quotedParent
            timeline.emit(listOf(TimelineDiff.Set(0u, quoting(answer))))
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        suspend fun quote(state: ReplyPreview.State) =
            conversation.state.first { it.rows.messages.singleOrNull()?.replyTo?.state == state }.rows.messages.single().replyTo
        quote(ReplyPreview.State.Unavailable)
        // A reset or a late decryption builds the reply again, and the SDK then holds no parent for it.
        timeline.emit(listOf(TimelineDiff.Reset(listOf(waiting))))
        assertEquals(ReplyPreview("\$p", ReplyPreview.State.Ready, "Sam Okafor", "Ship it?"), quote(ReplyPreview.State.Ready))
        conversation.close()
    }

    // capability: message.reply-preview
    @Test fun aReplyBuiltAgainWhileItsQuoteLoadsIsAskedForItAgain() = runTest {
        val waiting = quoting(EmbeddedEventDetails.Unavailable)
        val timeline = ConversationTimeline(listOf(waiting))
        var asks = 0
        // The first request ends with the reply built again, so the copy the timeline now holds was never asked for.
        timeline.onFetch = {
            timeline.emit(listOf(if (++asks == 1) TimelineDiff.Reset(listOf(waiting)) else TimelineDiff.Set(0u, quoting(quotedParent))))
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.messages.singleOrNull()?.replyTo?.state == ReplyPreview.State.Ready }
        conversation.close()
    }

    // capability: message.reply-preview
    @Test fun aQuoteTheSdkStopsLoadingSaysItIsUnavailable() = runTest {
        val timeline = ConversationTimeline(listOf(quoting(EmbeddedEventDetails.Unavailable)))
        val givesUp = CompletableDeferred<Unit>()
        // The SDK marks the parent as loading, then gives up on one it can't show without saying so in the reply.
        timeline.onFetch = {
            timeline.emit(listOf(TimelineDiff.Set(0u, quoting(EmbeddedEventDetails.Pending))))
            givesUp.await()
            throw IllegalStateException("unsupported event")
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        suspend fun quote(state: ReplyPreview.State) = conversation.state.first { it.rows.messages.singleOrNull()?.replyTo?.state == state }
        assertEquals("\$b", timeline.fetched.receive())
        quote(ReplyPreview.State.Loading)
        givesUp.complete(Unit)
        quote(ReplyPreview.State.Unavailable)
        conversation.close()
    }

    // capability: message.reply-preview
    @Test fun aConversationOpenedAtAMessageLoadsTheQuotesItShows() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"), quoting(EmbeddedEventDetails.Unavailable)))
        around.onFetch = { around.emit(listOf(TimelineDiff.Set(1u, quoting(quotedParent)))) }
        // Only the timeline around the message holds this copy of the reply; a request anywhere else answers nothing.
        live.onFetch = { kotlinx.coroutines.awaitCancellation() }
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
        val shown = conversation.state.first { it.focused && it.rows.messages.lastOrNull()?.replyTo?.state == ReplyPreview.State.Ready }
        assertEquals(listOf("Earlier", "Yes"), shown.rows.messages.map { it.body })
        conversation.close()
    }

    // capability: thread.send-to-channel
    @Test fun aChannelMessageQuotingItsSendersOwnWordsIsACopyOfAThreadReplyAsTheSharedCasesSay() = runTest {
        fun text(body: String) = MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null))
        val spec = com.google.gson.JsonParser.parseString(java.io.File(System.getProperty("slatrix.root"), "spec/send-to-channel.json").readText())
        for (item in spec.asJsonObject["shown"].asJsonArray) {
            val case = item.asJsonObject
            val quoted = case["quoted"].takeUnless { it.isJsonNull }?.asJsonObject?.let { quoted ->
                object : InReplyToDetails(NoHandle) {
                    override fun eventId(): String = "\$reply"
                    override fun event(): EmbeddedEventDetails = EmbeddedEventDetails.Ready(
                        TimelineItemContent.MsgLike(MsgLikeContent(text(quoted["body"].asString), null, null, null)), quoted["sender"].asString,
                        ProfileDetails.Unavailable, 1_700_000_000_000u, EventOrTransactionId.EventId("\$reply"))
                }
            }
            val body = case["body"].asString
            val copy = TimelineItemContent.MsgLike(MsgLikeContent(text(body), quoted,
                "\$root".takeIf { case["inThread"].asBoolean }, null))
            val timeline = ConversationTimeline(listOf(conversationItem("copy", "\$copy", body, content = copy, sender = case["sender"].asString)))
            val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
            val message = conversation.state.first { !it.loading }.rows.messages.single()
            assertEquals(case["name"].asString, case["repliedToThread"].asBoolean, message.repliedToThread)
            conversation.close()
        }
    }

    /** The reply the channel's copy quotes, from the copy sent straight to the room. */
    private suspend fun ConversationRoom.copyQuotes(): String {
        val (type, json) = raw.receive()
        assertEquals("m.room.message", type)
        val content = com.google.gson.JsonParser.parseString(json).asJsonObject
        assertEquals("On it", content["body"].asString)
        return content["m.relates_to"].asJsonObject["m.in_reply_to"].asJsonObject["event_id"].asString
    }

    // capability: thread.send-to-channel
    @Test fun aReplyAlsoSentToTheChannelGoesToItsThreadThenToTheChannelOnceSentEvenWithTheThreadClosed() = runTest {
        for (sentAtOnce in listOf(false, true)) {
            val timeline = ConversationTimeline(emptyList())
            val room = ConversationRoom(timeline)
            val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", work = work)
            runCurrent()
            val sending = async { conversation.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = true)) }
            assertEquals("On it", (timeline.submissions.receive().type as MessageType.Text).content.body)
            // The server can confirm the reply before its send hands out the transaction.
            if (sentAtOnce) room.queue(RoomSendQueueUpdate.SentEvent("txn-reply", "\$reply"))
            timeline.sendResults.send(Result.success(SentHandle("txn-reply")))
            assertTrue(sending.await())
            // Leaving the thread closes it; the copy still goes.
            conversation.close()

            // Another message's confirmation isn't this one's.
            room.queue(RoomSendQueueUpdate.SentEvent("txn-earlier", "\$earlier"))
            if (!sentAtOnce) room.queue(RoomSendQueueUpdate.SentEvent("txn-reply", "\$reply"))
            assertEquals("\$reply", room.copyQuotes())
        }
    }

    // capability: thread.send-to-channel
    @Test fun theCopyQuotesTheReplyItsOwnSendQueuedNotTheSameWordsSentJustBefore() = runTest {
        val timeline = ConversationTimeline(emptyList())
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", work = work)
        runCurrent()
        for ((transaction, toChannel) in listOf("txn-first" to false, "txn-second" to true)) {
            val sending = async { conversation.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = toChannel)) }
            timeline.submissions.receive()
            timeline.sendResults.send(Result.success(SentHandle(transaction)))
            assertTrue(sending.await())
        }
        room.queue(RoomSendQueueUpdate.SentEvent("txn-first", "\$first"))
        room.queue(RoomSendQueueUpdate.SentEvent("txn-second", "\$second"))

        assertEquals("\$second", room.copyQuotes())
        conversation.close()
    }

    @Test fun aReplyWhoseSendIsCancelledIsNotCopiedAndItsClosedThreadLetsGoOfTheRoom() = runTest {
        val timeline = ConversationTimeline(emptyList())
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", work = work)
        runCurrent()
        val sending = async { conversation.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = true)) }
        timeline.submissions.receive()
        timeline.sendResults.send(Result.success(SentHandle("txn-reply")))
        assertTrue(sending.await())
        conversation.close()

        // Deleting the reply while it's still sending cancels it in the queue.
        room.queue(RoomSendQueueUpdate.CancelledLocalEvent("txn-reply"))
        runCurrent()
        assertTrue(room.uniffiIsDestroyed)
        assertTrue(room.raw.isEmpty)
    }

    // capability: message.delete
    @Test fun aDeletionSaysItFailedOnlyOnceTheQueueCancelsItNotForAnExpiredTokenTheQueueStillSends() = runTest {
        fun failed(error: QueueWedgeError) = EventSendState.SendingFailed(error, false)
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Plan", editable = true)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        // The SDK shows the message deleted while its deletion waits for the refreshed token.
        timeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("a", "\$a", "", editable = true,
            content = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Redacted, null, null, null)),
            deletion = failed(QueueWedgeError.ExpiredAccessToken)))))
        conversation.state.first { it.rows.messages.single().kind == MessageKind.Deleted }
        runCurrent()
        assertNull(conversation.state.value.notice)

        conversation.refused(listOf(RefusedChange("!design:example.org", "\$a", RefusedChangeKind.REDACTION)))
        assertEquals("Couldn’t delete this message.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: thread.send-to-channel
    @Test fun aChannelsCopyOfAThreadReplyNamesItsThreadByTheThreadsFirstMessage() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("root", "\$root", "Can we ship Friday?")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("older", "\$older", "Plan\nfirst"))),
            threadRoots = mapOf("\$reply" to "\$root", "\$late" to "\$older"))
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { !it.loading }

        assertEquals(ThreadOrigin("\$root", "Can we ship Friday?"), conversation.threadOrigin("\$reply"))
        // A root the channel hasn't loaded is read on its own, on one line.
        assertEquals(ThreadOrigin("\$older", "Plan first"), conversation.threadOrigin("\$late"))
        // The quoted message isn't in a thread, so the row is an ordinary quote after all.
        assertNull(conversation.threadOrigin("\$plain"))
        conversation.close()
    }

    // capability: message.image
    // capability: message.file
    @Test fun attachmentsCarryWhatTheirRowNeedsAndACaptionIsTheirText() = runTest {
        val source = object : MediaSource(NoHandle) { override fun url(): String = "mxc://example.org/photo" }
        val thumbnail = object : MediaSource(NoHandle) { override fun url(): String = "mxc://example.org/thumb" }
        fun item(id: String, body: String, type: MessageType) = conversationItem(id, "\$$id", body, content = TimelineItemContent.MsgLike(
            MsgLikeContent(MsgLikeKind.Message(MessageContent(type, body, false, null)), null, null, null)))
        val timeline = ConversationTimeline(listOf(
            item("a", "Our new office", MessageType.Image(ImageMessageContent("office.jpg", "Our new office", null, source,
                ImageInfo(900u, 1600u, "image/jpeg", 2_000_000u, null, thumbnail, null, false)))),
            item("b", "Q3 report.pdf", MessageType.File(FileMessageContent("Q3 report.pdf", null, null, source,
                FileInfo("application/pdf", 250_000u, null, null)))),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val (image, file) = conversation.state.first { it.rows.isNotEmpty() }.rows.messages
        assertEquals(MessageAttachment(MessageAttachment.Kind.Image, "office.jpg", "image/jpeg", 2_000_000, 1600, 900, source, thumbnail),
            image.attachment)
        assertEquals("Our new office", image.body)
        assertEquals(MessageAttachment(MessageAttachment.Kind.File, "Q3 report.pdf", "application/pdf", 250_000, null, null, source),
            file.attachment)
        conversation.close()
    }

    @Test fun yourOwnAttachmentSaysSoForItsPictureToComeFromTheUpload() = runTest {
        val source = object : MediaSource(NoHandle) { override fun url(): String = "mxc://example.org/photo" }
        fun item(id: String, own: Boolean) = conversationItem(id, "\$$id", "office.jpg", editable = own, content = TimelineItemContent.MsgLike(
            MsgLikeContent(MsgLikeKind.Message(MessageContent(MessageType.Image(ImageMessageContent("office.jpg", null, null, source,
                ImageInfo(900u, 1600u, "image/jpeg", 2_000_000u, null, null, null, false))), "office.jpg", false, null)), null, null, null)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(listOf(item("a", true), item("b", false)))), work = work)
        assertEquals(listOf(true, false), conversation.state.first { it.rows.isNotEmpty() }.rows.messages.map { it.attachment?.own })
        conversation.close()
    }

    // capability: message.edited
    @Test fun anEditedMessageSaysSo() = runTest {
        val edited = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Fixed", null)), "Fixed", true, null)),
            null, null, null,
        ))
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Fixed", content = edited), conversationItem("b", "\$b", "Plain")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals(listOf(true, false), conversation.state.first { it.rows.isNotEmpty() }.rows.messages.map { it.edited })
        conversation.close()
    }

    // capability: message.react.quick
    @Test fun reactingTogglesTheReactionOnTheMessageAndSaysWhenItAddedOne() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        val added = CompletableDeferred<Unit>()
        conversation.react(message, "👍") { added.complete(Unit) }
        assertEquals(EventOrTransactionId.EventId("\$one") to "👍", timeline.reactions.receive())
        added.await()
        conversation.close()
    }

    // capability: message.delete
    @Test fun deletingASentMessageRedactsIt() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        conversation.delete(message)
        assertEquals(EventOrTransactionId.EventId("\$one"), timeline.redacted.receive())
        conversation.close()
    }

    // capability: message.reply
    @Test fun aReplyQuotesItsMessageAndAnEditReplacesYourOwn() = runTest {
        val emote = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Message(MessageContent(
            MessageType.Emote(EmoteMessageContent("waves", null)), "waves", false, null)), null, null, null))
        val spoiler = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(
            "who did it", FormattedBody(MessageFormat.Html, "<span data-mx-spoiler>who did it</span>"))), "who did it", false, null)), null, null, null))
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello", editable = true),
            conversationItem("stable-2", "\$two", "", editable = true, content = emote),
            conversationItem("stable-3", "\$three", "", editable = true, content = spoiler)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val (text, waving, hidden) = conversation.state.first { it.rows.isNotEmpty() }.rows.messages
        assertTrue(text.editable)
        assertFalse("An edit would lose what a spoiler hides", hidden.editable)
        assertFalse("An edit goes out as text, so a /me stays as it is", waving.editable)

        val reply = async { conversation.send(ComposerMessage("Agreed", null, emptyList(), false, ComposerTarget.Reply("\$one", "Mira Chen", "Hello"))) }
        assertEquals("\$one", timeline.replies.receive())
        assertEquals("Agreed", ((timeline.submissions.receive().type) as MessageType.Text).content.body)
        timeline.sendResults.send(Result.success(object : SendHandle(NoHandle) {}))
        assertTrue(reply.await())

        assertTrue(conversation.send(ComposerMessage("Hello again", null, emptyList(), false, ComposerTarget.Edit("\$one", "Hello"))))
        val (id, edited) = timeline.edits.receive()
        assertEquals(EventOrTransactionId.EventId("\$one"), id)
        assertEquals("Hello again", (((edited as EditedContent.RoomMessage).content as ConversationContent).type as MessageType.Text).content.body)
        conversation.close()
    }

    // capability: composer.attachments
    @Test fun attachmentsGoOutInOrderAsImagesAndVideosWithTheirSizeOrAsFilesAndShowTheirUpload() = runTest {
        val uploading = EventSendState.NotSentYet(MediaUploadProgress(0u, AbstractProgress(25u, 100u)))
        val timeline = ConversationTimeline(listOf(conversationItem("a", "txn-a", "photo.png", local = true, sendState = uploading)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals(0.25f, conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single().uploadProgress)

        conversation.sendAttachments(listOf(
            { OutgoingAttachment("/cache/photo.png", "photo.png", "image/png", 2_048, 1200, 800) },
            { OutgoingAttachment("/cache/notes.pdf", "notes.pdf", "application/pdf", 4_096, null, null) },
            { OutgoingAttachment("/cache/clip.mp4", "clip.mp4", "video/mp4", 8_192, 640, 360, durationMillis = 3_000,
                poster = VideoPoster("/cache/poster.jpg", 640, 360, 1_024)) },
        ))
        val (photo, image) = timeline.attachments.receive()
        assertEquals(UploadSource.File("/cache/photo.png"), photo.source)
        assertEquals(ImageInfo(800u, 1200u, "image/png", 2_048u, null, null, null, null), (image as AttachmentKind.Image).imageInfo)
        val (notes, file) = timeline.attachments.receive()
        assertEquals(UploadSource.File("/cache/notes.pdf"), notes.source)
        assertEquals(FileInfo("application/pdf", 4_096u, null, null), (file as AttachmentKind.File).fileInfo)
        val (_, video) = timeline.attachments.receive()
        // capability: composer.video
        assertEquals(VideoInfo(java.time.Duration.ofMillis(3_000), 360u, 640u, "video/mp4", 8_192u,
            ThumbnailInfo(360u, 640u, "image/jpeg", 1_024u), null, null), (video as AttachmentKind.Video).videoInfo)
        assertEquals("The poster goes up with the video", UploadSource.File("/cache/poster.jpg"), video.thumbnailSource)
        conversation.close()
    }

    // capability: composer.send
    @Test fun aMessageOrFileSentFromAnOlderMessageGoesToTheNewestToShowIt() = runTest {
        val sends = listOf<suspend (MatrixConversation, ConversationTimeline) -> Unit>(
            { conversation, around ->
                around.sendResults.send(Result.success(SentHandle("txn")))
                assertTrue(conversation.send(ComposerMessage("On my way", null, emptyList(), false)))
            },
            { conversation, _ ->
                conversation.sendAttachments(listOf({ OutgoingAttachment("/cache/a.txt", "a.txt", "text/plain", 1, null, null) }))
            },
        )
        for (send in sends) {
            val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
            val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
            val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
            assertTrue(conversation.state.first { !it.loading }.focused)
            send(conversation, around)
            val shown = conversation.state.first { !it.focused && it.sendToShow }
            assertEquals(listOf("Latest"), shown.rows.messages.map { it.body })
            conversation.close()
        }
    }

    @Test fun anAttachmentInAThreadGoesToTheThread() = runTest {
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        conversation.sendAttachments(listOf({ OutgoingAttachment("/cache/a.txt", "a.txt", "text/plain", 1, null, null) }))
        val relation = com.google.gson.JsonParser.parseString(timeline.attachments.receive().first.extraContentJson).asJsonObject["m.relates_to"].asJsonObject
        assertEquals("m.thread", relation["rel_type"].asString)
        assertEquals("\$root", relation["event_id"].asString)
        conversation.close()
    }

    @Test fun anAttachmentThatCantBeReadSaysSo() = runTest {
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(emptyList())), work = work)
        conversation.sendAttachments(listOf({ throw java.io.FileNotFoundException("gone") }))
        assertEquals("Couldn’t send this file.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: message.pin
    @Test fun pinningPinsOrUnpinsTheMessageAndAFailureSaysSo() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        conversation.pin(message, true)
        assertEquals("\$one" to true, timeline.pins.receive())
        conversation.pin(message, false)
        assertEquals("\$one" to false, timeline.pins.receive())

        timeline.pinFailure = IllegalStateException("Forbidden")
        conversation.pin(message, true)
        assertEquals("Couldn’t pin this message.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: conversation.pins
    @Test fun pinnedMessagesComeFromTheRoomsPinnedTimeline() = runTest {
        val room = ConversationRoom(ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Ship it"))))
        val pinned = MatrixConversation(backgroundScope, room, view = ConversationView.Pins, work = work)
        assertEquals(listOf("Ship it"), pinned.state.first { it.rows.isNotEmpty() }.rows.messages.map { it.body })
        assertTrue(room.configuration?.focus is TimelineFocus.PinnedEvents)
        pinned.close()
    }

    // capability: conversation.files
    @Test fun sharedFilesReadTheWholeConversationThreadsIncluded() = runTest {
        val room = ConversationRoom(ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "spec.pdf"))))
        val files = MatrixConversation(backgroundScope, room, view = ConversationView.Files, work = work)
        files.state.first { it.rows.isNotEmpty() }
        assertEquals(TimelineFocus.Live(hideThreadedEvents = false), room.configuration?.focus)
        files.close()
    }

    // capability: message.edit-caption
    @Test fun aCaptionChangesOrGoesByEditingTheMediaEvent() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Our new office")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        conversation.editCaption(message, "Our new office, 3rd floor")
        assertEquals(EventOrTransactionId.EventId("\$one") to EditedContent.MediaCaption("Our new office, 3rd floor", null,
            Mentions(emptyList(), false)), timeline.edits.receive())
        conversation.editCaption(message, null)
        assertEquals(EditedContent.MediaCaption(null, null, Mentions(emptyList(), false)), timeline.edits.receive().second)

        timeline.editFailure = IllegalStateException("Offline")
        conversation.editCaption(message, "Again")
        assertEquals("Couldn’t change the caption.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: message.video
    @Test fun aVideoCarriesItsLengthAndSizeForItsPoster() = runTest {
        val source = object : MediaSource(NoHandle) { override fun url(): String = "mxc://example.org/clip" }
        val poster = object : MediaSource(NoHandle) { override fun url(): String = "mxc://example.org/poster" }
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "clip.mp4", content = TimelineItemContent.MsgLike(
            MsgLikeContent(MsgLikeKind.Message(MessageContent(MessageType.Video(VideoMessageContent("clip.mp4", null, null, source,
                VideoInfo(java.time.Duration.ofSeconds(83), 720u, 1280u, "video/mp4", 5_000_000u, ThumbnailInfo(720u, 1280u, "image/jpeg", 40_000u),
                    poster, null))), "clip.mp4", false, null)), null, null, null)))))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val video = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        assertEquals(MessageAttachment(MessageAttachment.Kind.Video, "clip.mp4", "video/mp4", 5_000_000, 1280, 720, source, poster, 40_000,
            durationMillis = 83_000), video.attachment)
        conversation.close()
    }

    @Test fun aFailedDeleteSaysSoForAMoment() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        timeline.redactFailure = IllegalStateException("Offline")
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        conversation.delete(message)
        assertEquals("Couldn’t delete this message.", conversation.state.first { it.notice != null }.notice)
        conversation.state.first { it.notice == null }
        assertEquals(listOf("Hello"), conversation.state.value.rows.messages.map { it.body })
        conversation.close()
    }

    // capability: message.edit
    @Test fun aRefusedChangeSaysSoOnlyForAMessageShownHereAndNotForAReaction() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Edited")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        conversation.refused(listOf(RefusedChange("!other:example.org", "\$a", RefusedChangeKind.EDIT),
            RefusedChange("!design:example.org", "\$elsewhere", RefusedChangeKind.EDIT),
            RefusedChange("!design:example.org", "\$a", RefusedChangeKind.REACTION)))
        runCurrent()
        assertNull(conversation.state.value.notice)
        conversation.refused(listOf(RefusedChange("!design:example.org", "\$a", RefusedChangeKind.EDIT)))
        assertEquals("Couldn’t edit this message.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: message.forward
    @Test fun aMessageForwardsAsItsTextOrItsMediaButNotWhileAnEditOrDeleteIsPending() = runTest {
        fun media(type: MessageType) = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(type, "clip", false, null)), null, null, null))
        val source = object : MediaSource(NoHandle) {}
        val file = MessageType.File(FileMessageContent("plan.pdf", null, null, source, null))
        val video = MessageType.Video(VideoMessageContent("clip.mp4", null, null, source, null))
        val audio = MessageType.Audio(AudioMessageContent("memo.m4a", null, null, source, null, null, null))
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$text", "Ship it"),
            conversationItem("b", "\$file", "plan.pdf", content = media(file)),
            conversationItem("c", "\$video", "clip.mp4", content = media(video)),
            conversationItem("d", "\$editing", "Being edited", editState = EventSendState.NotSentYet(null)),
            conversationItem("e", "\$deleting", "Being deleted", deleting = true),
            conversationItem("f", "\$audio", "memo.m4a", content = media(audio)),
        ))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val rows = conversation.state.first { it.rows.messages.size == 6 }.rows.messages

        assertEquals(MessageType.Text(TextMessageContent("Ship it", null)), conversation.forwardable(rows[0]))
        assertEquals(file, conversation.forwardable(rows[1]))
        assertEquals(video, conversation.forwardable(rows[2]))
        assertNull("A pending edit could change what goes", conversation.forwardable(rows[3]))
        assertNull(conversation.forwardable(rows[4]))
        assertEquals(audio, conversation.forwardable(rows[5]))
        conversation.close()
    }

    // capability: message.copy-link
    @Test fun audioMessagePreservesDurationWaveformAndVoiceFlag() = runTest {
        val source = TestMediaSource("mxc://example.org/voice")
        val content = TimelineItemContent.MsgLike(
            MsgLikeContent(
                MsgLikeKind.Message(
                    MessageContent(
                        MessageType.Audio(
                            AudioMessageContent(
                                filename = "voice.ogg",
                                caption = "Quick note",
                                formattedCaption = null,
                                source = source,
                                info = AudioInfo(java.time.Duration.ofMillis(14_000), 32_000u, "audio/ogg"),
                                audio = UnstableAudioDetailsContent(java.time.Duration.ofMillis(14_000), listOf(100u, 700u, 300u)),
                                voice = UnstableVoiceContent(),
                            )
                        ),
                        body = "Quick note",
                        isEdited = false,
                        mentions = null,
                    )
                ),
                null, null, null,
            )
        )
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Quick note", content = content)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val msg = conversation.state.first { it.rows.messages.isNotEmpty() }.rows.messages.single()
        val att = checkNotNull(msg.attachment)
        assertEquals(MessageAttachment.Kind.Audio, att.kind)
        assertEquals(14_000L, att.durationMillis)
        assertEquals(listOf(100, 700, 300), att.waveform)
        assertTrue(att.isVoice)
        assertEquals("Quick note", msg.caption)
        conversation.close()
    }

    // capability: message.image
    @Test fun anImageKeepsTheBlurredColorsItsEventGives() = runTest {
        fun image(blurhash: String?) = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Message(MessageContent(
            MessageType.Image(ImageMessageContent("photo.jpg", null, null, TestMediaSource("mxc://example.org/photo"),
                ImageInfo(600u, 800u, "image/jpeg", 8_192u, null, null, blurhash, false))), "photo.jpg", false, null)), null, null, null))
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "photo.jpg", content = image("00TI:j")),
            conversationItem("b", "\$b", "photo.jpg", content = image("<script>"))))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline))
        val messages = conversation.state.first { it.rows.messages.size == 2 }.rows.messages
        assertEquals(listOf(BlurHash.decode("00TI:j"), null), messages.map { it.attachment?.blur })
        assertNotNull(messages.first().attachment?.blur)
        conversation.close()
    }

    @Test fun stickerMessageMapsToInlineImageAttachment() = runTest {
        val source = TestMediaSource("mxc://example.org/sticker")
        val info = ImageInfo(128u, 128u, "image/webp", 8_192u, null, null, null, false)
        val content = TimelineItemContent.MsgLike(
            MsgLikeContent(MsgLikeKind.Sticker("Party parrot", info, source), null, null, null)
        )
        val timeline = ConversationTimeline(listOf(conversationItem("s", "\$s", "Party parrot", content = content)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val msg = conversation.state.first { it.rows.messages.isNotEmpty() }.rows.messages.single()
        val att = checkNotNull(msg.attachment)
        assertEquals(MessageAttachment.Kind.Image, att.kind)
        assertTrue(att.isSticker)
        assertEquals("Party parrot", att.name)
        assertEquals(128 to 128, att.width to att.height)
        assertNull("Sticker body is alt text, not a caption", msg.caption)
        conversation.close()
    }

    @Test fun aMessageLinksToItsEventInTheRoom() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val message = conversation.state.first { it.rows.isNotEmpty() }.rows.messages.single()
        assertEquals("https://matrix.to/#/!design:example.org/\$one", conversation.link(message))
        conversation.close()
    }

    // capability: conversation.mark-unread
    @Test fun aConversationMarkedUnreadFromAMessageStaysUnreadWhileItIsOpen() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline).apply { markedUnread = false }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.isNotEmpty() }

        assertTrue(conversation.markUnread())
        assertTrue(room.markedUnread)
        assertFalse("Its newest message on screen doesn't read it again", conversation.markRead("\$one"))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        conversation.close()
    }

    @Test fun postingInAConversationMarkedUnreadReadsItAgainAsInSlack() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("stable-1", "\$one", "Hello")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        assertTrue(conversation.markUnread())

        timeline.sendResults.send(Result.success(object : SendHandle(NoHandle) {}))
        assertTrue(conversation.send(ComposerMessage("On it", null, emptyList(), false)))
        assertTrue(conversation.markRead("\$one"))
        assertFalse(room.markedUnread)
        conversation.close()
    }

    @Test fun comingBackToAKeptConversationLeavesLastVisitsJumpUnreadStartAndHoldBehind() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello"), conversationItem("b", "\$b", "World")))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, ConversationTimeline(emptyList())), at = "\$a", work = work)
        assertEquals("\$a", conversation.state.first { !it.loading }.highlight)
        conversation.markUnread()

        conversation.revisit()
        val back = conversation.state.first { it.highlight == null }
        assertFalse(back.startsAtUnread)
        assertTrue("Reading works again", conversation.markRead("\$b"))
        conversation.close()
    }

    // capability: conversation.read
    @Test fun onlyVisibleLatestMessagesAreReadAndClosedTimelinesRejectLateUpdates() = runTest {
        val divider = object : TimelineItem(NoHandle) {
            override fun asEvent(): EventTimelineItem? = null
            override fun asVirtual(): VirtualTimelineItem = VirtualTimelineItem.ReadMarker
        }
        val timeline = ConversationTimeline(listOf(
            divider,
            conversationItem("stable-old", "\$old", "Earlier"),
            conversationItem("stable-new", "transaction", "Queued", local = true),
        ))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.loadOlder()
        timeline.pageStarted.await()
        assertEquals(MessageSendState.Sending, conversation.state.first { it.rows.messages.size == 2 }.rows.messages.last().sendState)
        assertTrue("Opening the conversation reads it", conversation.markRead("\$old"))
        repeat(2) { timeline.receipts.receive() }
        room.markedUnread = true

        timeline.emit(listOf(TimelineDiff.Set(2u, conversationItem("stable-new", "\$new", "Delivered"))))
        conversation.state.first { it.rows.messages.last().body == "Delivered" }
        assertEquals("stable-new", conversation.state.value.rows.messages.last().id)
        assertEquals("\$new", conversation.state.value.rows.messages.last().eventId)
        assertEquals(MessageSendState.Sent, conversation.state.value.rows.messages.last().sendState)
        val encrypted = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null,
        ))
        timeline.emit(listOf(TimelineDiff.Set(2u, conversationItem("stable-new", "\$new", "", content = encrypted))))
        conversation.state.first { it.rows.messages.last().kind == MessageKind.Encrypted }
        assertEquals(MessageKind.Encrypted, conversation.state.value.rows.messages.last().kind)
        assertEquals("Waiting for this message", conversation.state.value.rows.messages.last().body)

        assertFalse(conversation.markRead("\$old"))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        assertTrue(room.markedUnread)
        timeline.emit(listOf(TimelineDiff.Set(2u, conversationItem("stable-new", "\$new", "Delivered"))))
        conversation.state.first { it.rows.messages.last().kind == MessageKind.Text }
        assertTrue(conversation.markRead("\$new"))
        assertEquals(ReceiptType.READ to "\$new", timeline.receipts.receive())
        assertEquals(ReceiptType.FULLY_READ to "\$new", timeline.receipts.receive())
        assertFalse(room.markedUnread)
        assertTrue(conversation.markRead("\$new"))
        assertTrue(timeline.receipts.tryReceive().isFailure)
        assertEquals(TimelineFocus.Live(true), room.configuration?.focus)

        conversation.close()
        timeline.listenerCancelled.await()
        timeline.pageCancelled.await()
        val closed = conversation.state.value
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("late", "\$late", "Too late"))))
        assertEquals(closed, conversation.state.value)
    }

    // capability: thread.read-state
    @Test fun aThreadSendsOnlyItsOwnReadReceiptAndLeavesTheChannelUnread() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "Plan?"), conversationItem("reply", "\$reply", "Yes")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", work = work)
        conversation.state.first { it.rows.isNotEmpty() }

        assertTrue(conversation.markRead("\$reply"))
        assertEquals(ReceiptType.READ to "\$reply", timeline.receipts.receive())
        assertTrue("The channel's own read marker must not move", timeline.receipts.tryReceive().isFailure)
        assertTrue("Reading a thread must not clear the channel's unread mark", room.markedUnread)
        conversation.close()
    }

    // capability: thread.read-state
    @Test fun aThreadWithoutReadableRepliesFromOthersNeverCallsMarkAsRead() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "Plan?")))
        val room = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", work = work)
        try {
            conversation.state.first { it.rows.messages.size == 1 }
            assertFalse("Root-only thread must not send threaded markAsRead", conversation.markRead("\$root"))
            assertTrue(timeline.receipts.tryReceive().isFailure)

            timeline.emit(listOf(TimelineDiff.PushBack(
                conversationItem("mine", "\$mine", "My own reply", sender = "@me:example.org", editable = true),
            )))
            conversation.state.first { it.rows.messages.size == 2 }
            assertFalse("Own-replies-only thread must not send threaded markAsRead", conversation.markRead("\$mine"))
            assertTrue(timeline.receipts.tryReceive().isFailure)

            val encrypted = TimelineItemContent.MsgLike(MsgLikeContent(
                MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null,
            ))
            timeline.emit(listOf(TimelineDiff.PushBack(
                conversationItem("other", "\$other", "", content = encrypted),
            )))
            conversation.state.first { it.rows.messages.last().kind == MessageKind.Encrypted }
            assertFalse("Undecrypted reply must not send threaded markAsRead", conversation.markRead("\$other"))
            assertTrue(timeline.receipts.tryReceive().isFailure)

            timeline.emit(listOf(TimelineDiff.Set(2u, conversationItem("other", "\$other", "Looks good"))))
            conversation.state.first { it.rows.messages.last().kind == MessageKind.Text }
            assertTrue("Decrypted reply from someone else marks the thread read", conversation.markRead("\$other"))
            assertEquals(ReceiptType.READ to "\$other", timeline.receipts.receive())
        } finally {
            conversation.close()
        }
    }

    // capability: conversation.jump-to-message
    @Test fun aMessageTheLiveTimelineHoldsOpensLiveAndHighlighted() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("a", "\$a", "Hello"), conversationItem("b", "\$b", "World")))
        val room = JumpRoom(live, ConversationTimeline(emptyList()))
        val conversation = MatrixConversation(backgroundScope, room, at = "\$b", work = work)

        val opened = conversation.state.first { !it.loading }
        assertEquals("\$b", opened.highlight)
        assertFalse(opened.focused)
        assertEquals(listOf<TimelineFocus>(TimelineFocus.Live(true)), room.focuses)
        assertTrue(conversation.markRead("\$b"))
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun anOlderMessageOpensAroundItAndTurnsLiveOnceTheReaderReachesTheNewest() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        val room = JumpRoom(live, around)
        val conversation = MatrixConversation(backgroundScope, room, at = "\$old", work = work)

        val opened = conversation.state.first { !it.loading }
        assertEquals("The live rows that don't reach it never show", listOf("Earlier"), opened.rows.messages.map { it.body })
        assertEquals("\$old", opened.highlight)
        assertTrue(opened.focused)
        assertEquals(TimelineFocus.Event("\$old", 30u, TimelineEventFocusThreadMode.Automatic(true)), room.focuses.last())
        assertFalse("Opening at an old message doesn't mean the newest was read", conversation.markRead("\$old"))

        conversation.loadNewer("\$old")
        live.pageStarted.await()
        live.emit(listOf(TimelineDiff.PushFront(conversationItem("old-live", "\$old", "Earlier"))))
        live.page.complete(false)
        val joined = conversation.state.first { !it.focused }
        assertEquals(listOf("Earlier", "Latest"), joined.rows.messages.map { it.body })
        assertTrue(conversation.markRead("\$new"))
        conversation.close()
    }

    // capability: activity.open-item
    @Test fun acknowledgeSeenSendsForwardOnlyTargetedReceiptAndRespectsGuards() = runTest {
        // 1) Focused timeline (jumped to older message `$old`): sends forward-only ReceiptType.READ without moving backwards.
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest", timestamp = 5_000u)))
        val around = ConversationTimeline(listOf(
            conversationItem("earlier", "\$earlier", "Earlier", timestamp = 2_000u),
            conversationItem("old", "\$old", "Target", timestamp = 2_000u),
            conversationItem("after", "\$after", "After", timestamp = 3_000u),
        ))
        val jumpRoom = JumpRoom(live, around)
        // Existing receipt is on `$earlier` (same millisecond 2000, earlier in timeline order) -> `$old` MUST advance receipt!
        jumpRoom.receipts[ReceiptType.READ to ReceiptThread.Main] = UserReceipt("\$earlier", Receipt(2_000u))
        jumpRoom.eventTimestamps["\$earlier"] = 2_000u
        val focused = MatrixConversation(backgroundScope, jumpRoom, at = "\$old", work = work)
        try {
            focused.state.first { !it.loading && it.focused }
            assertFalse("Edit-mention must not send a targeted receipt", focused.acknowledgeSeen("\$old", 2_000L, isEditMention = true))
            assertTrue(around.receipts.tryReceive().isFailure)

            assertTrue("Focused jump advances receipt past earlier same-ms event", focused.acknowledgeSeen("\$old", 2_000L))
            assertEquals(ReceiptType.READ to "\$old", around.receipts.receive())

            // Receipt is now on `$after` (later in timeline order): acknowledging `$old` must NOT move receipt backwards.
            jumpRoom.receipts[ReceiptType.READ to ReceiptThread.Main] = UserReceipt("\$after", Receipt(3_000u))
            jumpRoom.eventTimestamps["\$after"] = 3_000u
            assertTrue("Already covered by newer receipt returns true without sending", focused.acknowledgeSeen("\$old", 2_000L))
            assertTrue(around.receipts.tryReceive().isFailure)

            // Unknown uncached receipt target must fail closed rather than risk moving backwards.
            jumpRoom.receipts[ReceiptType.READ to ReceiptThread.Main] = UserReceipt("\$uncached", Receipt(9_999u))
            assertFalse("Unknown receipt order must fail closed", focused.acknowledgeSeen("\$old", 2_000L))
            assertTrue(around.receipts.tryReceive().isFailure)

            // loadUserReceipt exception must fail closed rather than look like an absent receipt.
            jumpRoom.receiptFailure = IllegalStateException("store error")
            assertFalse("Receipt lookup failure must fail closed", focused.acknowledgeSeen("\$old", 2_000L))
            assertTrue(around.receipts.tryReceive().isFailure)
            jumpRoom.receiptFailure = null
        } finally {
            focused.close()
        }

        // Own message must never trigger targeted sendReadReceipt (SDK would redirect to preceding event).
        val ownTimeline = ConversationTimeline(listOf(
            conversationItem("other", "\$other", "Earlier", timestamp = 1_000u),
            conversationItem("mine", "\$mine", "My message", sender = "@me:example.org", editable = true, timestamp = 2_000u),
        ))
        val ownConv = MatrixConversation(backgroundScope, ConversationRoom(ownTimeline), work = work)
        try {
            ownConv.state.first { it.rows.messages.size == 2 }
            assertFalse("Own message must not trigger SDK-redirected targeted receipt", ownConv.acknowledgeSeen("\$mine", 2_000L))
            assertTrue(ownTimeline.receipts.tryReceive().isFailure)
        } finally {
            ownConv.close()
        }

        // 2) Live channel mid-scroll + encrypted guard + heldUnread guard.
        val encrypted = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null,
        ))
        val midTimeline = ConversationTimeline(listOf(
            conversationItem("m1", "\$m1", "", content = encrypted, timestamp = 1_000u),
            conversationItem("m2", "\$m2", "Newest", timestamp = 4_000u),
        ))
        val midRoom = ConversationRoom(midTimeline)
        val mid = MatrixConversation(backgroundScope, midRoom, work = work)
        try {
            mid.state.first { it.rows.messages.size == 2 }
            assertFalse("Undecrypted message must not send targeted receipt", mid.acknowledgeSeen("\$m1", 1_000L))
            assertTrue(midTimeline.receipts.tryReceive().isFailure)

            midTimeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("m1", "\$m1", "Decrypted", timestamp = 1_000u))))
            mid.state.first { it.rows.messages.first().kind == MessageKind.Text }

            assertTrue(mid.markUnread())
            assertFalse("heldUnread blocks targeted receipts", mid.acknowledgeSeen("\$m1", 1_000L))
            assertTrue(midTimeline.receipts.tryReceive().isFailure)

            mid.clearVisit()
            assertTrue("Mid-scroll decrypted message sends targeted receipt", mid.acknowledgeSeen("\$m1", 1_000L))
            assertEquals(ReceiptType.READ to "\$m1", midTimeline.receipts.receive())
        } finally {
            mid.close()
        }

        // 3) Thread root must never receive a targeted threaded receipt.
        val threadTimeline = ConversationTimeline(listOf(
            conversationItem("root", "\$root", "Root", timestamp = 1_000u),
            conversationItem("r1", "\$r1", "Reply 1", timestamp = 2_000u),
            conversationItem("r2", "\$r2", "Reply 2", timestamp = 3_000u),
        ))
        val threadRoom = ConversationRoom(threadTimeline)
        val thread = MatrixConversation(backgroundScope, threadRoom, threadRoot = "\$root", work = work)
        try {
            thread.state.first { it.rows.messages.size == 3 }
            assertFalse("Thread root must never receive targeted receipt", thread.acknowledgeSeen("\$root", 1_000L))
            assertTrue(threadTimeline.receipts.tryReceive().isFailure)
            assertTrue("Mid-thread reply sends forward-only receipt", thread.acknowledgeSeen("\$r1", 2_000L))
            assertEquals(ReceiptType.READ to "\$r1", threadTimeline.receipts.receive())
        } finally {
            thread.close()
        }
    }

    // capability: conversation.history
    @Test fun forwardPagingReadsPastHiddenEventsToTheNextMessage() = runTest {
        val next = conversationItem("next", "\$next", "Next visible message")
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        val pages = ArrayDeque(listOf(emptyList(), emptyList(), listOf(next)))
        around.onForward = {
            val page = pages.removeFirst()
            around.emit(page.map { TimelineDiff.PushBack(it) })
            false
        }
        val live = ConversationTimeline(listOf(conversationItem("latest", "\$latest", "Latest")))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
        try {
            conversation.state.first { !it.loading && it.focused }
            conversation.loadNewer("\$old")
            val advanced = conversation.state.first { it.rows.messages.any { row -> row.eventId == "\$next" } }
            assertTrue("The reader is still in history, before the live end", advanced.focused)
            assertEquals("Next visible message", advanced.rows.messages.last().body)
        } finally { conversation.close() }
    }

    // capability: conversation.history
    @Test fun aLongRunOfHiddenForwardPagesStopsWithARetryThatContinuesForward() = runTest {
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        var available = false
        around.onForward = {
            if (available) around.emit(listOf(TimelineDiff.PushBack(conversationItem("next", "\$next", "Next visible message"))))
            false
        }
        val live = ConversationTimeline(listOf(conversationItem("latest", "\$latest", "Latest")))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
        try {
            conversation.state.first { !it.loading && it.focused }
            conversation.loadNewer("\$old")
            conversation.state.first { it.error != null }
            available = true
            assertTrue(conversation.retry())
            val advanced = conversation.state.first { it.rows.messages.last().eventId == "\$next" }
            assertNull("Retry clears the error", advanced.error)
        } finally { conversation.close() }
    }

    // capability: conversation.jump-to-newest
    @Test fun showingTheNewestTurnsAConversationOpenedAtAnOlderMessageLive() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
        assertTrue(conversation.state.first { !it.loading }.focused)

        conversation.showNewest()
        assertEquals(listOf("Latest"), conversation.state.first { !it.focused }.rows.messages.map { it.body })
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpToAMessageNotLoadedKeepsWhatIsOnScreenUntilItsSurroundingsAreThere() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))).apply { aroundReady = CompletableDeferred() }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val before = conversation.state.first { !it.loading }
        val seen = mutableListOf<ConversationState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { conversation.state.collect { seen += it } }

        assertTrue(conversation.goTo("\$old"))
        runCurrent()
        assertEquals(before.rows, conversation.state.value.rows)
        assertEquals("It says what it is looking for", "\$old", conversation.state.value.finding)
        live.emit(listOf(TimelineDiff.PushBack(conversationItem("newer", "\$newer", "Just came"))))
        conversation.state.first { it.rows.messages.last().body == "Just came" }
        checkNotNull(room.aroundReady).complete(Unit)
        val there = conversation.state.first { it.focused }
        assertEquals(listOf("Earlier"), there.rows.messages.map { it.body })
        assertEquals("The rows and what to light up come together", "\$old" to before.jump + 1, there.highlight to there.jump)
        assertNull(there.finding)
        assertTrue("Never empty or loading: $seen", seen.all { it.rows.isNotEmpty() && !it.loading && !it.preview })

        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpThatCantLoadLeavesTheConversationAsItIsAndSaysSo() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        for (room in listOf(JumpRoom(live, ConversationTimeline(emptyList())).apply { aroundFailure = IllegalStateException("Offline") },
            JumpRoom(live, ConversationTimeline(listOf(conversationItem("other", "\$other", "Not it")))))) {
            val conversation = MatrixConversation(backgroundScope, room, work = work)
            val before = conversation.state.first { !it.loading }
            conversation.goTo("\$old")
            val said = conversation.state.first { it.notice != null }
            assertEquals("Couldn’t open this message.", said.notice)
            assertEquals(before, said.copy(notice = null))
            live.emit(listOf(TimelineDiff.PushBack(conversationItem("newer", "\$newer", "Just came"))))
            assertEquals("It is still live", "Just came", conversation.state.first { it.rows.size > before.rows.size }.rows.messages.last().body)
            conversation.close()
        }
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpToALoadedMessageLeavesTheOneStillLoading() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))).apply { aroundReady = CompletableDeferred() }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { !it.loading }
        conversation.goTo("\$old")
        runCurrent()
        conversation.goTo("\$new")
        assertNull("Nothing is being looked for any more", conversation.state.value.finding)
        checkNotNull(room.aroundReady).complete(Unit)
        advanceUntilIdle()
        assertEquals("\$new" to false, conversation.state.value.let { it.highlight to it.focused })
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpThatArrivesAsItStartsIsNoLongerLookedFor() = runTest {
        // Runs what is started at once, so the message is there before the tap goes on.
        val atOnce = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) = block.run()
        }
        val room = JumpRoom(ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest"))),
            ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"))))
        val conversation = MatrixConversation(backgroundScope, room, work = atOnce)
        conversation.state.first { !it.loading }
        conversation.goTo("\$old")
        assertEquals("\$old" to null, conversation.state.value.let { it.highlight to it.finding })
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun goingToTheNewestOrSendingAFileGivesUpAJumpStillLoading() = runTest {
        val file: suspend () -> OutgoingAttachment = { OutgoingAttachment("/cache/a.txt", "a.txt", "text/plain", 1, null, null) }
        for ((what, act) in listOf<Pair<String, suspend (MatrixConversation) -> Unit>>("The newest" to { it.showNewest() },
            "A file" to { it.sendAttachments(listOf(file)) })) {
            val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
            val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))).apply { aroundReady = CompletableDeferred() }
            val conversation = MatrixConversation(backgroundScope, room, work = work)
            conversation.state.first { !it.loading }
            val seen = mutableListOf<ConversationState>()
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { conversation.state.collect { seen += it } }
            conversation.goTo("\$old")
            runCurrent()
            act(conversation)
            runCurrent()
            checkNotNull(room.aroundReady).complete(Unit)
            advanceUntilIdle()
            assertTrue("$what is the reader's last word", seen.none { it.focused })
            conversation.close()
        }
    }

    // capability: conversation.history
    @Test fun aPageAskedForDuringAJumpLoadsOnceTheJumpFails() = runTest {
        for (fails in listOf(true, false)) {
            val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest"))).apply { page.complete(true) }
            val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"))).apply { page.complete(true) }
            val room = JumpRoom(live, around).apply {
                aroundReady = CompletableDeferred()
                if (fails) aroundFailure = IllegalStateException("Offline")
            }
            val conversation = MatrixConversation(backgroundScope, room, work = work)
            conversation.state.first { !it.loading }
            conversation.goTo("\$old")
            runCurrent()
            repeat(3) { conversation.loadOlder() }
            runCurrent()
            assertEquals("The jump goes first", 0, live.pages)
            checkNotNull(room.aroundReady).complete(Unit)
            conversation.state.first { if (fails) !it.hasMore else it.focused }
            advanceUntilIdle()
            assertEquals("Once, and only where it was asked", if (fails) 1 to 0 else 0 to 0, live.pages to around.pages)
            conversation.close()
        }
    }

    // capability: conversation.jump-to-newest
    @Test fun reachingTheNewestDuringAJumpTurnsLiveOnceTheJumpFails() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"))))
        val conversation = MatrixConversation(backgroundScope, room, at = "\$old", work = work)
        conversation.state.first { it.focused && !it.loading }
        live.emit(listOf(TimelineDiff.PushFront(conversationItem("old-live", "\$old", "Earlier"))))
        room.aroundReady = CompletableDeferred()
        room.aroundFailure = IllegalStateException("Offline")
        conversation.goTo("\$older")
        runCurrent()
        conversation.loadNewer("\$old")
        runCurrent()
        checkNotNull(room.aroundReady).complete(Unit)
        advanceUntilIdle()
        assertEquals(listOf("Earlier", "Latest"), conversation.state.value.rows.messages.map { it.body })
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun theNoticeOfAFailedJumpGoesEvenWhenAnotherJumpFollows() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(emptyList())).apply { aroundFailure = IllegalStateException("Offline") }
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        conversation.state.first { !it.loading }
        conversation.goTo("\$old")
        conversation.state.first { it.notice != null }
        conversation.goTo("\$new")
        advanceUntilIdle()
        assertNull(conversation.state.value.notice)
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpInAThreadLoadsRepliesUntilItsOwnIsThere() = runTest {
        val gate = CompletableDeferred<Unit>()
        val timeline = object : Timeline(NoHandle) {
            private var listener: TimelineListener? = null
            private var page = 0
            override suspend fun addListener(listener: TimelineListener): TaskHandle {
                this.listener = listener
                listener.onUpdate(listOf(TimelineDiff.Reset(listOf(conversationItem("root", "\$root", "Root"), conversationItem("r9", "\$r9", "Reply 9")))))
                return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            }
            override suspend fun paginateBackwards(numEvents: UShort): Boolean {
                gate.await()
                page++
                listener?.onUpdate(listOf(TimelineDiff.Insert(1u, conversationItem("r${9 - page}", "\$r${9 - page}", "Reply ${9 - page}"))))
                return page == 4
            }
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        val before = conversation.state.first { !it.loading && !it.preview && it.rows.messages.size == 2 }
        val seen = mutableListOf<ConversationState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { conversation.state.collect { seen += it } }
        assertTrue(conversation.goTo("\$r7"))
        assertEquals("\$r7", conversation.state.value.finding)
        gate.complete(Unit)
        val there = conversation.state.first { it.highlight == "\$r7" }
        assertEquals(before.jump + 1, there.jump)
        assertNull(there.finding)
        assertTrue("The replies on screen stay: $seen", seen.all { state -> !state.preview && state.rows.messages.any { it.eventId == "\$r9" } })
        conversation.goTo("\$gone")
        assertEquals("Couldn’t open this message.", conversation.state.first { it.notice != null }.notice)
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aMessageWhoseSurroundingsCantLoadStillOpensTheConversationLive() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(emptyList())).apply { aroundFailure = IllegalStateException("Offline") }
        val conversation = MatrixConversation(backgroundScope, room, at = "\$old", work = work)

        val opened = conversation.state.first { !it.loading }
        assertEquals(listOf("Latest"), opened.rows.messages.map { it.body })
        assertNull(opened.error)
        assertFalse(opened.focused)
        conversation.close()
    }

    // capability: conversation.unread-line
    @Test fun theNewLineGoesAboveTheFirstMessageAfterTheReadMarkerAndNeverInAThread() = runTest {
        val items = listOf(conversationItem("a", "\$a", "Read"), readMarker(), conversationItem("b", "\$b", "Unread"))
        val timeline = ConversationTimeline(items)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals("\$b", conversation.state.first { !it.loading }.firstUnread)
        // Read on another device, it has no line; read here, it keeps its line for this visit.
        timeline.emit(listOf(TimelineDiff.Remove(1u), TimelineDiff.PushBack(readMarker())))
        conversation.state.first { it.firstUnread == null }
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("c", "\$c", "Later"))))
        conversation.state.first { it.firstUnread == "\$c" }
        assertTrue(conversation.markRead("\$c"))
        timeline.emit(listOf(TimelineDiff.Remove(2u), TimelineDiff.PushBack(readMarker()), TimelineDiff.PushBack(conversationItem("d", "\$d", "Later still"))))
        assertEquals("\$c", conversation.state.first { it.rows.messages.size == 4 }.firstUnread)
        conversation.clearVisit()
        conversation.state.first { it.firstUnread == "\$d" }
        conversation.close()

        val thread = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(items)), threadRoot = "\$a", work = work)
        assertNull(thread.state.first { !it.loading }.firstUnread)
        thread.close()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadConversationOpensAroundWhereItsUnreadMessagesStartWithoutAHighlight() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"), readMarker(),
            conversationItem("next", "\$next", "Unread")))
        val room = JumpRoom(live, around)
        val conversation = MatrixConversation(backgroundScope, room, at = "\$old", resume = true, work = work)

        val opened = conversation.state.first { !it.loading }
        assertEquals(listOf("Earlier", "Unread"), opened.rows.messages.map { it.body })
        assertEquals("\$next", opened.firstUnread)
        assertTrue(opened.startsAtUnread)
        assertNull(opened.highlight)
        assertTrue(opened.focused)
        conversation.close()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadConversationWithoutItsReadMarkerYetHasItsNewLineForThatVisitOnly() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"), conversationItem("next", "\$next", "Unread")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), at = "\$old", resume = true, work = work)
        assertEquals("\$next", conversation.state.first { !it.loading }.firstUnread)

        conversation.clearVisit()
        assertNull("Read by then", conversation.state.first { it.firstUnread == null }.firstUnread)
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("later", "\$later", "Later"))))
        assertNull(conversation.state.first { it.rows.messages.size == 3 }.firstUnread)
        conversation.close()
    }

    private val report = (1..8).joinToString("\n")
    private fun soon() = (System.currentTimeMillis() + 60_000).toULong()

    // capability: conversation.sheets
    @Test fun aLongMessageLiesOnASheetAfterTheNewLineOnlyAndWarmWhereItNamesTheReader() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", report), readMarker(), conversationItem("b", "\$b", report),
            conversationItem("c", "\$c", "$report @me:example.org"), conversationItem("d", "\$d", "@room a look?"),
            conversationItem("e", "\$e", "@sam:example.org a look?"), conversationItem("mine", "\$mine", report, sender = "@me:example.org", editable = true)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val rows = conversation.state.first { !it.loading }.rows.messages
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.NewSheet, MessageSurface.WarmSheet, MessageSurface.WarmBubble,
            MessageSurface.Bubble, MessageSurface.Bubble), rows.map { it.surface })
        assertEquals("A sheet carries its sender, and so does the bubble after it", listOf(false, false, false, false, true, false), rows.map { it.grouped })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatComesWhileAConversationIsOpenIsNewThoughWhereItWasReadToIsUnknown() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", report)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("late", "\$late", report)),
            TimelineDiff.PushBack(conversationItem("b", "\$b", report, timestamp = soon()))))
        val rows = conversation.state.first { it.rows.messages.size == 3 }.rows.messages
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.Bubble, MessageSurface.NewSheet), rows.map { it.surface })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatComesInFrontOfTheReaderHasNoSheetAndGetsNoneLater() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", "Earlier")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        suspend fun comes(id: String, body: String): List<MessageSurface> {
            val count = conversation.state.value.rows.messages.size
            timeline.emit(listOf(TimelineDiff.PushBack(conversationItem(id, "\$$id", body, timestamp = soon()))))
            return conversation.state.first { it.rows.messages.size > count }.rows.messages.map { it.surface }
        }
        conversation.present(true)
        conversation.watching(true)
        comes("b", report)
        assertEquals(List(3) { MessageSurface.Bubble }, comes("c", "@room a look?"))
        conversation.watching(false)
        assertEquals("Further up, the reader has yet to see it", List(3) { MessageSurface.Bubble } + MessageSurface.NewSheet, comes("d", report))
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatWasSentAWhileAgoIsNewThoughTheReaderWatchesItCome() = runTest {
        var now = 1_800_000_000_000L
        val timeline = ConversationTimeline(listOf(readMarker(), conversationItem("a", "\$a", report, timestamp = (now - 60_000).toULong())))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work, clock = { now })
        conversation.state.first { !it.loading }
        conversation.present(true)
        conversation.watching(true)
        // The phone has had no network for an hour.
        now += 3_600_000
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", report, timestamp = (now - 1_800_000).toULong()))))
        assertEquals("And nothing already there changes", listOf(MessageSurface.NewSheet, MessageSurface.NewSheet),
            conversation.state.first { it.rows.messages.size == 2 }.rows.messages.map { it.surface })
        conversation.watching(false)
        conversation.present(false)
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("c", "\$c", report, timestamp = now.toULong()))))
        assertEquals("Seen since, both are read", listOf(MessageSurface.Bubble, MessageSurface.Bubble, MessageSurface.NewSheet),
            conversation.state.first { it.rows.messages.size == 3 }.rows.messages.map { it.surface })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatCameWhileTheAppWasHiddenIsNewAndAfterAWhileWhatWasReadIsNot() = runTest {
        for ((away, first) in listOf(20.seconds to MessageSurface.NewSheet, 10.minutes to MessageSurface.Bubble)) {
            var now = 1_800_000_000_000L
            val timeline = ConversationTimeline(listOf(readMarker(), conversationItem("a", "\$a", report, timestamp = (now - 60_000).toULong())))
            val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work, clock = { now })
            conversation.state.first { !it.loading }
            conversation.present(true)
            conversation.watching(true)
            timeline.emit(listOf(TimelineDiff.Remove(0u), TimelineDiff.PushBack(readMarker())))
            conversation.state.first { it.firstUnread == null }
            now += 1_000
            conversation.watching(false)
            conversation.present(false)
            now += away.inWholeMilliseconds
            conversation.returned(away)
            conversation.present(true)
            conversation.watching(true)
            assertEquals("$away", first, conversation.state.first { state -> state.rows.messages.all { it.surface == first } }.rows.messages.single().surface)
            // Sync brings it once the app shows, in front of the reader.
            timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", report, timestamp = (now - 5_000).toULong()))))
            assertEquals("$away", listOf(first, MessageSurface.NewSheet), conversation.state.first { it.rows.messages.size == 2 }.rows.messages.map { it.surface })
            now += 5_000
            timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("c", "\$c", report, timestamp = now.toULong()))))
            assertEquals("$away", listOf(first, MessageSurface.NewSheet, MessageSurface.Bubble),
                conversation.state.first { it.rows.messages.size == 3 }.rows.messages.map { it.surface })
            conversation.close()
        }
    }

    // capability: conversation.sheets
    @Test fun whatCameToAThreadWhileTheAppWasHiddenIsNewThoughThreadsHaveNoReadMarker() = runTest {
        var now = 1_800_000_000_000L
        fun reply(id: String, sent: Long) = conversationItem(id, "\$$id", report, timestamp = sent.toULong())
        val timeline = ConversationTimeline(listOf(reply("root", now - 120_000), reply("a", now - 60_000)))
        val thread = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work, clock = { now })
        thread.state.first { !it.loading }
        thread.watching(true)
        now += 600_000
        thread.returned(10.minutes)
        timeline.emit(listOf(TimelineDiff.PushBack(reply("b", now - 300_000))))
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.Bubble, MessageSurface.NewSheet),
            thread.state.first { it.rows.messages.size == 3 }.rows.messages.map { it.surface })
        thread.close()
    }

    // capability: conversation.sheets
    @Test fun whatComesOnceTheReaderHasSeenTheNewestAndLeftTakesTheSheetsFromWhatTheySaw() = runTest {
        val timeline = ConversationTimeline(listOf(readMarker(), conversationItem("a", "\$a", report)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals(listOf(MessageSurface.NewSheet), conversation.state.first { !it.loading }.rows.messages.map { it.surface })
        suspend fun comes(id: String, body: String, own: Boolean = false): List<MessageSurface> {
            val count = conversation.state.value.rows.messages.size
            timeline.emit(listOf(TimelineDiff.PushBack(conversationItem(id, "\$$id", body, sender = if (own) "@me:example.org" else "@mira:example.org", editable = own, timestamp = soon()))))
            return conversation.state.first { it.rows.messages.size > count }.rows.messages.map { it.surface }
        }
        conversation.present(true)
        conversation.present(false)
        val sheets = listOf(MessageSurface.NewSheet, MessageSurface.NewSheet)
        assertEquals("They left before they reached the end", sheets, comes("b", report))
        conversation.present(true)
        conversation.watching(true)
        conversation.watching(false)
        conversation.present(false)
        val read = listOf(MessageSurface.Bubble, MessageSurface.Bubble)
        assertEquals(read + MessageSurface.NewSheet, comes("c", report))
        assertEquals(read + sheets, comes("d", report))
        conversation.present(true)
        conversation.watching(true)
        conversation.watching(false)
        assertEquals("In front of a reader who is further up, nothing already there changes", read + sheets + MessageSurface.NewSheet, comes("e", report))
        conversation.present(false)
        assertEquals("Your own, from another device, is no news", read + sheets + MessageSurface.NewSheet + MessageSurface.Bubble, comes("mine", "Thanks", own = true))
        assertEquals("What came further down than they went is still to be seen", read + sheets + MessageSurface.NewSheet + read, comes("f", "@sam:example.org a look?"))
        conversation.present(true)
        conversation.watching(true)
        conversation.watching(false)
        conversation.present(false)
        assertEquals(List(8) { MessageSurface.Bubble }, comes("g", "Short"))
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatAMessageLiesOnHoldsForTheVisitWhateverIsReadEditedOrArrives() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", report), readMarker(), conversationItem("b", "\$b", report),
            conversationItem("c", "\$c", "Short")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        val opened = conversation.state.first { !it.loading }.rows.messages.map { it.surface }
        assertTrue(conversation.markRead("\$c"))
        timeline.emit(listOf(TimelineDiff.Remove(1u), TimelineDiff.PushBack(readMarker()), TimelineDiff.Set(1u, conversationItem("b", "\$b", "Cut")),
            TimelineDiff.Set(2u, conversationItem("c", "\$c", report)), TimelineDiff.PushBack(conversationItem("d", "\$d", "Later", timestamp = soon()))))
        val rows = conversation.state.first { it.rows.messages.size == 4 }.rows.messages
        assertEquals(listOf("Cut", report), rows.subList(1, 3).map { it.body })
        assertEquals(opened, rows.take(3).map { it.surface })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun aReadMarkerThatComesLateTurnsNothingOnScreenIntoASheet() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", report), conversationItem("b", "\$b", report)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        timeline.emit(listOf(TimelineDiff.Insert(1u, readMarker()), TimelineDiff.PushBack(conversationItem("c", "\$c", report))))
        assertEquals("Only what comes after it", listOf(MessageSurface.Bubble, MessageSurface.Bubble, MessageSurface.NewSheet),
            conversation.state.first { it.firstUnread != null }.rows.messages.map { it.surface })
        // Read on another device, which moves the marker.
        timeline.emit(listOf(TimelineDiff.Remove(1u), TimelineDiff.PushBack(readMarker())))
        assertEquals(MessageSurface.NewSheet, conversation.state.first { it.firstUnread == null }.rows.messages.last().surface)
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun aMessageIsLaidOnceItsWordsAreThereAndIsBackOnItsSheetWithThem() = runTest {
        fun file(caption: String?) = conversationItem("file", "\$file", "", content = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Message(MessageContent(
            MessageType.File(FileMessageContent("report.pdf", caption, null, TestMediaSource("mxc://example.org/report"), null)), "report.pdf", false, null)), null, null, null)))
        val locked = conversationItem("locked", "\$locked", "", content = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.UnableToDecrypt(EncryptedMessage.Unknown), null, null, null)))
        val timeline = ConversationTimeline(listOf(readMarker(), file(report), locked))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        assertEquals(listOf(MessageSurface.NewSheet, MessageSurface.Bubble), conversation.state.first { !it.loading }.rows.messages.map { it.surface })
        timeline.emit(listOf(TimelineDiff.Set(1u, file(null)), TimelineDiff.Set(2u, conversationItem("locked", "\$locked", report))))
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.NewSheet), conversation.state.first { it.rows.messages.last().body == report }.rows.messages.map { it.surface })
        timeline.emit(listOf(TimelineDiff.Set(1u, file(report))))
        assertEquals(MessageSurface.NewSheet, conversation.state.first { it.rows.messages.first().caption != null }.rows.messages.first().surface)
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun leavingAConversationChangesNothingUntilItIsGoneAndWhatWasNewIsReadOnTheNextVisit() = runTest {
        val timeline = ConversationTimeline(listOf(readMarker(), conversationItem("a", "\$a", report)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { !it.loading }
        assertTrue(conversation.markRead("\$a"))
        timeline.emit(listOf(TimelineDiff.Remove(0u), TimelineDiff.PushBack(readMarker())))
        conversation.clearVisit()
        runCurrent()
        assertEquals("While it slides away", MessageSurface.NewSheet, conversation.state.value.rows.messages.single().surface)
        advanceTimeBy(1_000)
        runCurrent()
        assertEquals("Before it shows again", MessageSurface.Bubble, conversation.state.value.rows.messages.single().surface)
        conversation.revisit()
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("b", "\$b", report, timestamp = soon()))))
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.NewSheet), conversation.state.first { it.rows.messages.size == 2 }.rows.messages.map { it.surface })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun whatAMessageLiesOnHoldsFromTheRowsShownWhileItsConversationLoads() = runTest {
        fun shown(id: String, body: String, laid: MessageSurface) = ConversationMessage("kept-$id", "\$$id", "@mira:example.org", "Mira Chen", body, null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0, laid = laid)
        val kept = listOf(shown("a", "Short", MessageSurface.Bubble), shown("b", report, MessageSurface.NewSheet), shown("c", report, MessageSurface.Bubble))
        val timeline = ConversationTimeline(listOf(conversationItem("a", "\$a", report), conversationItem("b", "\$b", report), readMarker(), conversationItem("c", "\$c", report)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), cachedRows = kept, work = work)
        assertEquals(kept.map { it.laid }, conversation.state.value.rows.messages.map { it.surface })
        val rows = conversation.state.first { !it.preview }.rows.messages
        assertEquals("What was shown before its place was known gets its sheet as the conversation opens there", listOf(MessageSurface.Bubble, MessageSurface.NewSheet, MessageSurface.NewSheet), rows.map { it.surface })
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun aConversationLoadedAheadLaysItsMessagesAnewUntilItIsOpened() = runTest {
        val timeline = ConversationTimeline(listOf(readMarker(), conversationItem("a", "\$a", "Short")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), ahead = true, work = work)
        conversation.state.first { !it.loading }
        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("a", "\$a", report))))
        assertEquals(MessageSurface.NewSheet, conversation.state.first { it.rows.messages.single().body == report }.rows.messages.single().surface)
        // Read on another device.
        timeline.emit(listOf(TimelineDiff.Remove(0u), TimelineDiff.PushBack(readMarker())))
        assertEquals(MessageSurface.Bubble, conversation.state.first { it.firstUnread == null }.rows.messages.single().surface)
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun goingToTheNewestMessagesLaysThemNewThoughTheNewLineIsFarAbove() = runTest {
        val live = ConversationTimeline(listOf(conversationItem("z", "\$z", report, timestamp = 1_700_000_900_000u)))
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier"), readMarker(),
            conversationItem("next", "\$next", "Unread", timestamp = 1_700_000_100_000u)))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", resume = true, work = work)
        conversation.state.first { !it.loading }
        assertTrue(conversation.markRead("\$next", seen = false))
        conversation.showNewest()
        assertEquals(MessageSurface.NewSheet, conversation.state.first { !it.focused }.rows.messages.single().surface)
        conversation.close()
    }

    // capability: conversation.sheets
    @Test fun aThreadLaysItsRootAsReadFromItsFirstFrameThoughTheChannelShowsItNew() = runTest {
        val root = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", report, null, 1_700_000_000_000L,
            MessageKind.Text, MessageSendState.Sent, false, "MC", 0, laid = MessageSurface.NewSheet)
        assertEquals(MessageSurface.Bubble, opening(root).rows.messages.single().surface)
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = root, work = work)
        assertEquals(MessageSurface.Bubble, conversation.state.value.rows.messages.single().surface)
        // The thread keeps its root as first sent, before the edit that made it long.
        timeline.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("root", "\$root", "Plan?"),
            conversationItem("reply", "\$reply", report, timestamp = soon())))))
        assertEquals(listOf(MessageSurface.Bubble, MessageSurface.NewSheet), conversation.state.first { it.rows.size == 2 }.rows.messages.map { it.surface })
        conversation.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aSecondJumpToTheSameMessageLandsAgain() = runTest {
        val conversation = MatrixConversation(backgroundScope,
            ConversationRoom(ConversationTimeline(listOf(conversationItem("one", "\$one", "Hello")))), at = "\$one", work = work)
        assertFalse(conversation.state.first { it.highlight == "\$one" }.landed)
        conversation.landed()
        assertTrue(conversation.state.value.landed)
        assertTrue(conversation.show("\$one"))
        assertFalse(conversation.state.value.landed)
        conversation.close()
    }

    @Test fun anUnreadConversationWhoseReadMarkerIsOnAThreadReplyOpensLive() = runTest {
        // Around a thread reply the SDK shows only its thread, so the channel stays live, as on the Mac.
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("reply", "\$reply", "In a thread"))),
            threadRoots = mapOf("\$reply" to "\$root"))
        val conversation = MatrixConversation(backgroundScope, room, at = "\$reply", resume = true, work = work)

        assertEquals(listOf("Latest"), conversation.state.first { !it.loading }.rows.messages.map { it.body })
        assertEquals(listOf<TimelineFocus>(TimelineFocus.Live(true)), room.focuses)
        conversation.close()
    }

    // capability: thread.open
    @Test fun aThreadShowsTheRootTheChannelHadAtOnceAndKeepsItsRowWhenTheThreadLoadsIt() = runTest {
        val root = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0, grouped = true)
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = root, work = work)

        val first = conversation.state.value
        assertFalse("The root needs no wait", first.loading)
        assertEquals(listOf("\$root"), first.rows.map { (it as ConversationMessage).eventId })
        assertFalse("The root starts the thread, so it shows its sender", first.rows.messages.single().grouped)

        runCurrent()
        // The day's divider sits above the root in the thread's timeline; above the root, nothing shows.
        timeline.emit(listOf(TimelineDiff.Reset(listOf(dateDivider("day", 1_700_000_000_000u),
            conversationItem("thread-root", "\$root", "Plan?"), conversationItem("reply", "\$reply", "Yes")))))
        val loaded = conversation.state.first { it.rows.size == 2 }
        assertEquals("The root keeps its row, so it never redraws", listOf(first.rows.single().id, "reply"), loaded.rows.map { it.id })
        conversation.close()
    }

    @Test fun aThreadShowsItsRootWithTheChannelsEditsAndDeletionSinceTheThreadKeepsItAsFirstSent() = runTest {
        fun channelCopy(body: String, edited: Boolean = true, kind: MessageKind = MessageKind.Text) = ConversationMessage(
            "channel-row", "\$root", "@mira:example.org", "Mira Chen", body, null, 1_700_000_000_000L, kind, MessageSendState.Sent,
            false, "MC", 0, edited = edited)
        val channel = MutableStateFlow(ConversationState(rows = listOf(channelCopy("Plan for Friday"))))
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root",
            root = channelCopy("Plan for Friday"), work = work)
        backgroundScope.launch { conversation.followRoot(channel) }
        runCurrent()
        timeline.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("thread-root", "\$root", "Plan?"),
            conversationItem("reply", "\$reply", "Yes")))))
        val loaded = conversation.state.first { it.rows.size == 2 }.rows.messages.first()
        assertEquals("Plan for Friday", loaded.body)
        assertTrue(loaded.edited)

        channel.value = ConversationState(rows = listOf(channelCopy("Plan for Saturday")))
        conversation.state.first { it.rows.messages.first().body == "Plan for Saturday" }
        // An edit the server refused goes back in the channel, and so in the thread.
        channel.value = ConversationState(rows = listOf(channelCopy("Plan?", edited = false)))
        assertFalse(conversation.state.first { it.rows.messages.first().body == "Plan?" }.rows.messages.first().edited)
        // capability: message.delete
        channel.value = ConversationState(rows = listOf(channelCopy("This message was deleted", false, MessageKind.Deleted)))
        val deleted = conversation.state.first { it.rows.messages.first().kind == MessageKind.Deleted }.rows.messages.first()
        assertEquals("This message was deleted", deleted.body)
        assertEquals("It keeps its row", loaded.id, deleted.id)
        conversation.close()
    }

    // capability: message.delete
    @Test fun aRootTheChannelNoLongerHoldsShowsAsTheThreadHasItDeletedIncluded() = runTest {
        val file = MessageAttachment(MessageAttachment.Kind.File, "plan.pdf", "application/pdf", 17, null, null,
            TestMediaSource("mxc://example.org/plan"))
        val channelRow = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "plan.pdf", null,
            1_700_000_000_000L, MessageKind.Attachment, MessageSendState.Sent, false, "MC", 0, attachment = file)
        val channel = MutableStateFlow(ConversationState(rows = listOf(channelRow)))
        val timeline = ConversationTimeline(emptyList())
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = channelRow, work = work)
        backgroundScope.launch { conversation.followRoot(channel) }
        runCurrent()
        // The channel lets the row go from its loaded history; then the thread hears it was deleted.
        channel.value = ConversationState(rows = emptyList())
        runCurrent()
        timeline.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("thread-root", "\$root", "",
            content = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Redacted, null, null, null)))))))
        val root = conversation.state.first { it.rows.messages.firstOrNull()?.kind == MessageKind.Deleted }.rows.messages.first()
        assertNull(root.attachment)
        conversation.close()
    }

    // capability: thread.open
    @Test fun aThreadOpenedWithACountSaysItUntilItLoadsToItsRootThenCountsWhatItLoaded() = runTest {
        // Opened from Threads: no channel holds the root, and the thread's newest page has one reply.
        val timeline = ConversationTimeline(listOf(conversationItem("reply-3", "\$reply3", "Third")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", openedWith = 5, work = work)
        assertEquals(5, conversation.state.value.replies)
        assertEquals(5, conversation.state.first { it.rows.messages.any { row -> row.body == "Third" } }.replies)
        // A change to a reply rebuilds the rows; the count stays the one it was opened with.
        timeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("reply-3", "\$reply3", "Third, edited"))))
        assertEquals(5, conversation.state.first { it.rows.messages.any { row -> row.body == "Third, edited" } }.replies)

        // The initial page brings the root with the rest of the replies, which then decide the count.
        timeline.pageStarted.await()
        timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("reply-2", "\$reply2", "Second")),
            TimelineDiff.PushFront(conversationItem("root", "\$root", "Plan?"))))
        timeline.page.complete(true)
        assertEquals(2, conversation.state.first { !it.hasMore && it.rows.messages.any { row -> row.body == "Second" } }.replies)
        conversation.close()
    }

    @Test fun beforeItLoadsAThreadSaysTheCountItsRootCarriesInTheChannelNow() = runTest {
        fun channelRow(thread: MessageThread?) = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen",
            "Plan?", null, 1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0, thread = thread)
        fun replies(count: Int) = MessageThread(count, "Sam Okafor", 1_700_000_100_000L)
        val channel = MutableStateFlow(ConversationState(rows = listOf(channelRow(replies(3)))))
        val timeline = ConversationTimeline(listOf(conversationItem("reply", "\$reply", "Yes")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root",
            root = channelRow(replies(3)), openedWith = 3, work = work)
        backgroundScope.launch { conversation.followRoot(channel) }
        timeline.pageStarted.await()
        assertEquals(3, conversation.state.value.replies)
        // A reply arrives live before the thread has loaded to its root: the channel's count says so.
        channel.value = ConversationState(rows = listOf(channelRow(replies(4))))
        conversation.state.first { it.replies == 4 }
        // A copy of the root without a count falls back to the count the thread was opened with.
        channel.value = ConversationState(rows = listOf(channelRow(null).copy(body = "Plan for Friday?")))
        assertEquals(3, conversation.state.first { it.rows.messages.first().body == "Plan for Friday?" }.replies)
        // Before the thread loads, a count of zero says nothing: the device may know the thread only from a read receipt.
        channel.value = ConversationState(rows = listOf(channelRow(replies(0)).copy(body = "Plan for Monday?")))
        assertEquals(3, conversation.state.first { it.rows.messages.first().body == "Plan for Monday?" }.replies)
        conversation.close()
    }

    @Test fun aThreadLoadedToItsRootCountsItsRepliesAsTheyAreSentAndDeleted() = runTest {
        val channelRow = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0, thread = MessageThread(1, null, null))
        val channel = MutableStateFlow(ConversationState(rows = listOf(channelRow)))
        val timeline = ConversationTimeline(listOf(conversationItem("one", "\$one", "Yes")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root",
            root = channelRow, openedWith = 1, work = work)
        backgroundScope.launch { conversation.followRoot(channel) }
        timeline.pageStarted.await()
        // The page ends before its rows arrive: the count waits for them rather than counting what came before.
        timeline.page.complete(true)
        assertEquals(1, conversation.state.first { !it.hasMore }.replies)
        timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("root", "\$root", "Plan?")),
            TimelineDiff.PushBack(conversationItem("two", "\$two", "Agreed"))))
        assertEquals(2, conversation.state.first { it.rows.messages.any { row -> row.body == "Agreed" } }.replies)

        // Deleted replies aren't replies, though the channel still counts them.
        val deleted = TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Redacted, null, null, null))
        timeline.emit(listOf(TimelineDiff.Set(1u, conversationItem("one", "\$one", "", content = deleted)),
            TimelineDiff.Set(2u, conversationItem("two", "\$two", "", content = deleted))))
        assertNull(conversation.state.first { it.rows.messages.count { row -> row.kind == MessageKind.Deleted } == 2 }.replies)

        // A reply of yours counts from its local echo on, through the server taking it before its remote echo arrives.
        timeline.emit(listOf(TimelineDiff.PushBack(conversationItem("mine", "txn-1", "On it", local = true))))
        assertEquals(1, conversation.state.first { it.rows.messages.any { row -> row.body == "On it" } }.replies)
        timeline.emit(listOf(TimelineDiff.Set(3u, conversationItem("mine", "txn-1", "On it", local = true,
            sendState = EventSendState.Sent("\$mine")))))
        assertEquals(1, conversation.state.first { it.rows.messages.last().sendState == MessageSendState.Sent }.replies)
        conversation.close()
    }

    // capability: message.thread-summary
    @Test fun aRootTheDeviceCountsNoRepliesOnShowsTheServersCountInTheChannel() = runTest {
        // A read receipt from another device leaves a summary of zero for a thread whose replies this device never saw.
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417", content = counted("PR 417", 0u)),
            conversationItem("other", "\$other", "Hello")))
        val room = ConversationRoom(timeline)
        room.threads = listOf(listed("\$root", 5u), listed("\$other", 2u))
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val rows = conversation.state.first { state -> state.rows.messages.any { it.body == "Hello" && it.shownThread != null } }.rows.messages
        assertEquals(5, rows.single { it.body == "PR 417" }.shownThread?.replies)
        conversation.close()
    }

    @Test fun theChannelShowsTheServersCountOverARootsOwnSmallerOne() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417", content = counted("PR 417", 2u)),
            conversationItem("other", "\$other", "Hello")))
        val room = ConversationRoom(timeline)
        room.threads = listOf(listed("\$root", 5u), listed("\$other", 2u))
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val rows = conversation.state.first { state -> state.rows.messages.any { it.body == "Hello" && it.shownThread != null } }.rows.messages
        assertEquals(5, rows.single { it.body == "PR 417" }.shownThread?.replies)
        conversation.close()
    }

    @Test fun theChannelShowsARootsOwnCountOnceItOutgrowsTheServersList() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417", content = counted("PR 417", 7u)),
            conversationItem("other", "\$other", "Hello")))
        val room = ConversationRoom(timeline)
        room.threads = listOf(listed("\$root", 5u), listed("\$other", 2u))
        val conversation = MatrixConversation(backgroundScope, room, work = work)
        val rows = conversation.state.first { state -> state.rows.messages.any { it.body == "Hello" && it.shownThread != null } }.rows.messages
        val root = rows.single { it.body == "PR 417" }
        assertEquals(7, root.shownThread?.replies)
        assertEquals(root.thread, root.shownThread)
        conversation.close()
    }

    /** A message with a thread, as its channel holds it. */
    private fun threadRoot(id: String, body: String, latestId: String, latestSender: String, latestAt: ULong,
        sender: String = "@sam:example.org") =
        conversationItem(id, "\$$id", body, sender = sender, editable = sender == "@me:example.org",
            content = TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null)),
            null, null,
            object : ThreadSummary(NoHandle) {
                override fun numReplies(): ULong = 2u
                override fun latestEvent(): EmbeddedEventDetails = EmbeddedEventDetails.Ready(
                    TimelineItemContent.MsgLike(MsgLikeContent(
                        MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Reply", null)), "Reply", false, null)),
                        null, null, null)),
                    latestSender, ProfileDetails.Ready("Sam", false, null, null, null),
                    latestAt, EventOrTransactionId.EventId(latestId))
            })))

    // capability: message.thread-summary
    @Test fun aThreadYouWroteInHasItsAnswerUnread() = runTest {
        val timeline = ConversationTimeline(listOf(threadRoot("t1", "Lunch?", "\$mine", "@me:example.org", 2_000u)))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), work = work)
        conversation.state.first { it.rows.isNotEmpty() }
        timeline.emit(listOf(TimelineDiff.Set(0u, threadRoot("t1", "Lunch?", "\$answer", "@sam:example.org", 3_000u))))
        assertEquals(setOf("\$t1"), conversation.state.first { it.unreadThreadRoots.isNotEmpty() }.unreadThreadRoots)
        conversation.close()
    }

    // capability: message.thread-summary
    @Test fun aReplyWrittenInItsThreadStillCountsAfterARestart() = runTest {
        var kept: String? = null
        val thread = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(listOf(
            conversationItem("t1", "\$t1", "Lunch?"), conversationItem("mine", "\$mine", "Yes", editable = true, sender = "@me:example.org")))),
            threadRoot = "\$t1", written = WrittenThreads { kept = it }, work = work)
        thread.state.first { state -> state.rows.messages.any { it.eventId == "\$mine" } }
        thread.close()

        val channel = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(listOf(
            threadRoot("t1", "Lunch?", "\$answer", "@sam:example.org", 3_000u),
            threadRoot("t2", "Someone else's thread", "\$other", "@sam:example.org", 3_000u)))), written = WrittenThreads(kept), work = work)
        assertEquals(setOf("\$t1"), channel.state.first { it.unreadThreadRoots.isNotEmpty() }.unreadThreadRoots)
        channel.close()
    }

    // capability: message.thread-summary
    @Test fun channelThreadRepliesTrackUnreadFromPublicAndPrivateReceiptsAndClearLocally() = runTest {
        val timeline = ConversationTimeline(listOf(
            threadRoot("t1", "Unread thread", "\$r1", "@sam:example.org", 2_000u),
            threadRoot("t2", "Own latest reply", "\$r2", "@me:example.org", 2_000u),
            threadRoot("t3", "Privately read", "\$r3", "@sam:example.org", 2_000u),
            threadRoot("t4", "Same-ms unread", "\$r4-new", "@sam:example.org", 2_000u),
            threadRoot("t5", "Someone else's thread", "\$r5", "@sam:example.org", 2_000u),
            threadRoot("t6", "Your thread", "\$r6", "@sam:example.org", 2_000u, sender = "@me:example.org"),
        ))
        val room = ConversationRoom(timeline)
        // Unresolvable unthreaded receipt with huge client time must NOT clear any unread thread.
        room.receipts[ReceiptType.READ to ReceiptThread.Unthreaded] = UserReceipt("\$missing", Receipt(9_999u))
        room.receipts[ReceiptType.READ to ReceiptThread.Thread("\$t3")] = UserReceipt("\$r3-old", Receipt(1_000u))
        room.eventTimestamps["\$r3-old"] = 1_000u
        room.receipts[ReceiptType.READ_PRIVATE to ReceiptThread.Thread("\$t3")] = UserReceipt("\$r3", Receipt(2_000u))
        room.receipts[ReceiptType.READ to ReceiptThread.Thread("\$t4")] = UserReceipt("\$r4-old", Receipt(2_000u))
        // Reading a thread joins it, privately too, as in the Threads list; $t5 was never opened.
        room.receipts[ReceiptType.READ_PRIVATE to ReceiptThread.Thread("\$t1")] = UserReceipt("\$r1-old", Receipt(1_000u))
        room.eventTimestamps["\$r1-old"] = 1_000u
        room.eventTimestamps["\$r3"] = 2_000u
        room.eventTimestamps["\$r4-old"] = 2_000u

        val conversation = MatrixConversation(backgroundScope, room, work = work)
        try {
            val loaded = conversation.state.first { it.unreadThreadRoots == setOf("\$t1", "\$t4", "\$t6") }
            val byId = loaded.rows.messages.associateBy { it.eventId }
            assertEquals(true, byId.getValue("\$t1").shownThread?.unread)
            assertEquals(false, byId.getValue("\$t2").shownThread?.unread)
            assertEquals(false, byId.getValue("\$t3").shownThread?.unread)
            assertEquals(true, byId.getValue("\$t4").shownThread?.unread)

            conversation.markLocalThreadRead("\$t1", "\$r1")
            val afterOne = conversation.state.first { "\$t1" !in it.unreadThreadRoots }
            assertEquals(false, afterOne.rows.messages.single { it.eventId == "\$t1" }.shownThread?.unread)
            assertEquals(setOf("\$t4", "\$t6"), afterOne.unreadThreadRoots)

            val snapshot = conversation.snapshotThreads()
            // A newer reply arriving on `$t4` after the snapshot must keep its unread dot when the snapshot applies.
            timeline.emit(listOf(TimelineDiff.Set(3u, threadRoot("t4", "Same-ms unread", "\$r4-after", "@sam:example.org", 3_000u))))
            conversation.state.first {
                it.rows.messages.single { m -> m.eventId == "\$t4" }.shownThread?.lastReplyEventId == "\$r4-after"
            }
            conversation.markAllLocalThreadsRead(snapshot)
            conversation.markLocalThreadRead("\$t4", "\$r4-old", 2_000L)
            val afterSnapshot = conversation.state.first { "\$t6" !in it.unreadThreadRoots }
            assertEquals("Newer reply after snapshot stays unread", setOf("\$t4"), afterSnapshot.unreadThreadRoots)

            val freshSnapshot = conversation.snapshotThreads()
            conversation.markAllLocalThreadsRead(freshSnapshot)
            val afterAll = conversation.state.first { it.unreadThreadRoots.isEmpty() }
            assertEquals(false, afterAll.rows.messages.single { it.eventId == "\$t4" }.shownThread?.unread)
        } finally {
            conversation.close()
        }
    }

    // capability: thread.open
    @Test fun aThreadThatStartsLoadingBeforeItsOpenerGoesOnStillLoads() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("reply", "\$reply", "Yes")))
        val opening = java.util.concurrent.atomic.AtomicBoolean(true)
        // The phone can pause whoever opens the thread for longer than the thread takes to ask for its first page.
        val work = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) {
                val first = opening.getAndSet(false)
                Dispatchers.Default.dispatch(context, block)
                if (first) runBlocking { withTimeoutOrNull(5_000) { timeline.pageStarted.await() } }
            }
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        assertTrue(timeline.pageStarted.isCompleted)
        assertNull(conversation.state.value.error)
        conversation.close()
    }

    @Test fun aThreadOpenedOnARootThatCountsRepliesSaysSoFromItsFirstFrame() = runTest {
        val root = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null, 1_700_000_000_000L,
            MessageKind.Text, MessageSendState.Sent, false, "MC", 0, thread = MessageThread(4, null, null))
        // Opened from Reply in thread, which shows no count.
        val timeline = ConversationTimeline(listOf(conversationItem("reply", "\$reply", "Yes")))
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = root, work = work)
        assertEquals(4, conversation.state.value.replies)
        assertEquals(4, opening(root).replies)
        timeline.pageStarted.await()
        assertEquals(4, conversation.state.value.replies)
        conversation.close()
    }

    @Test fun aThreadLoadedToItsRootKeepsItsCountWhenTheTimelineStartsOverWithTheSameReplies() = runTest {
        val thread = listOf(conversationItem("root", "\$root", "Plan?"), conversationItem("one", "\$one", "Yes"),
            conversationItem("two", "\$two", "Agreed"))
        val timeline = ConversationTimeline(thread)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        conversation.state.first { it.rows.messages.any { row -> row.body == "Agreed" } }
        timeline.page.complete(true)
        conversation.loadOlder()
        assertEquals(2, conversation.state.first { !it.hasMore }.replies)
        // A reset with the same root and replies asks for older history again; the next page isn't asked for here.
        timeline.emit(listOf(TimelineDiff.Reset(thread)))
        assertEquals(2, conversation.state.first { it.hasMore }.replies)
        conversation.close()
    }

    @Test fun aThreadsLineFollowsItsRootsOwnCountNeverTheServersListCount() = runTest {
        val channelTimeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417", content = counted("PR 417", 0u)),
            conversationItem("other", "\$other", "Hello")))
        val channelRoom = ConversationRoom(channelTimeline)
        channelRoom.threads = listOf(listed("\$root", 5u), listed("\$other", 2u))
        val channel = MatrixConversation(backgroundScope, channelRoom, work = work)
        val root = channel.state.first { state -> state.rows.messages.any { it.body == "Hello" && it.shownThread != null } }
            .rows.messages.first()
        // Opened from Activity, which showed no count, with the thread's older replies still to load.
        val threadTimeline = ConversationTimeline(listOf(conversationItem("reply", "\$reply", "Yes")))
        val thread = MatrixConversation(backgroundScope, ConversationRoom(threadTimeline), threadRoot = "\$root", root = root, work = work)
        backgroundScope.launch { thread.followRoot(channel.state) }
        threadTimeline.pageStarted.await()
        assertNull(thread.state.value.replies)
        // The channel's root loses its count: the server's list, which still counts five, says nothing of the thread.
        channelTimeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("root", "\$root", "PR 417, edited"))))
        assertNull(thread.state.first { it.rows.messages.first().body == "PR 417, edited" }.replies)
        channel.close()
        thread.close()
    }

    @Test fun aThreadOpenedFromABarShowingTheServersCountKeepsItThoughItsRootCountsZero() = runTest {
        val channelTimeline = ConversationTimeline(listOf(conversationItem("root", "\$root", "PR 417", content = counted("PR 417", 0u)),
            conversationItem("other", "\$other", "Hello")))
        val channelRoom = ConversationRoom(channelTimeline)
        channelRoom.threads = listOf(listed("\$root", 5u), listed("\$other", 2u))
        val channel = MatrixConversation(backgroundScope, channelRoom, work = work)
        val root = channel.state.first { state -> state.rows.messages.any { it.body == "Hello" && it.shownThread != null } }
            .rows.messages.first()
        assertEquals(5, root.shownThread?.replies)
        // Opened from the bar, with its five and the thread's older replies still to load.
        val thread = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(
            listOf(conversationItem("reply", "\$reply", "Yes")))), threadRoot = "\$root", root = root, openedWith = 5, work = work)
        backgroundScope.launch { thread.followRoot(channel.state) }
        // Once the channel's copy of the root, still counting zero, has reached the thread, the line says five.
        channelTimeline.emit(listOf(TimelineDiff.Set(0u, conversationItem("root", "\$root", "PR 417, edited",
            content = counted("PR 417, edited", 0u)))))
        assertEquals(5, thread.state.first { it.rows.messages.first().body == "PR 417, edited" }.replies)
        channel.close()
        thread.close()
    }

    // capability: thread.open
    @Test fun coldThreadWithNoCachedRepliesFetchesItsFirstPageImmediately() = runTest {
        val root = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0)
        val timeline = ConversationTimeline(emptyList())
        timeline.onPage = {
            timeline.emit(listOf(
                TimelineDiff.PushFront(conversationItem("reply-1", "\$reply1", "First reply")),
                TimelineDiff.PushFront(conversationItem("thread-root", "\$root", "Plan?")),
            ))
        }
        timeline.page.complete(true)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = root, work = work)
        val loaded = conversation.state.first { it.rows.messages.size == 2 && !it.hasMore }
        assertEquals(listOf("Plan?", "First reply"), loaded.rows.messages.map { it.body })
        conversation.close()
    }

    @Test fun resetAfterBlankPagesAllowsPagingOlderHistoryAgain() = runTest {
        val timeline = ConversationTimeline(emptyList())
        timeline.page.complete(false)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", work = work)
        conversation.state.first { !it.loading && !it.loadingHistory && timeline.pages == 5 }
        // A timeline Reset starts over from the live end, so blankPages must reset and allow loadOlder again.
        timeline.emit(listOf(TimelineDiff.Reset(emptyList())))
        conversation.state.first { it.hasMore }
        timeline.onPage = {
            timeline.emit(listOf(TimelineDiff.PushFront(conversationItem("r1", "\$r1", "After reset"))))
        }
        conversation.loadOlder()
        val after = conversation.state.first { it.rows.messages.any { m -> m.body == "After reset" } }
        assertEquals(listOf("After reset"), after.rows.messages.map { it.body })
        conversation.close()
    }

    // capability: conversation.system-events
    @Test fun channelSystemNoticesBreakGroupingSkipUnreadAndHideInDirectMessagesAndThreads() = runTest {
        val invite = conversationItem(
            "sys-1", "\$sys", "", sender = "@sam:example.org", timestamp = 1_700_000_005_000u,
            content = TimelineItemContent.RoomMembership("@alex:example.org", "Alex", MembershipChange.INVITED, null),
        )
        val topic = conversationItem(
            "sys-2", "\$topic", "", sender = "@sam:example.org", timestamp = 1_700_000_006_000u,
            content = TimelineItemContent.State("", OtherState.RoomTopic("Design review")),
        )
        val profileNoise = conversationItem(
            "noise", "\$noise", "", sender = "@alex:example.org", timestamp = 1_700_000_007_000u,
            content = TimelineItemContent.RoomMembership("@alex:example.org", "Alex", MembershipChange.NONE, null),
        )
        val items = listOf(
            dateDivider("day-1", 1_700_000_000_000u),
            conversationItem("m1", "\$m1", "Before", sender = "@mira:example.org", timestamp = 1_700_000_001_000u),
            readMarker(),
            invite,
            topic,
            profileNoise,
            conversationItem("m2", "\$m2", "After", sender = "@mira:example.org", timestamp = 1_700_000_010_000u),
        )

        val channel = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(items)), work = work)
        val channelState = channel.state.first { !it.loading }
        assertEquals(listOf("day-1", "m1", "sys-1", "sys-2", "m2"), channelState.rows.map { it.id })
        val notice = channelState.rows[2] as SystemNotice
        assertEquals("Sam Okafor invited Alex", notice.event.plainText())
        val after = channelState.rows.last() as ConversationMessage
        assertFalse("System notices break grouping between messages from the same sender", after.grouped)
        assertEquals("New unread line skips system notices", "\$m2", channelState.firstUnread)
        channel.close()

        val dmRoom = ConversationRoom(ConversationTimeline(items)).apply { direct = true }
        val dm = MatrixConversation(backgroundScope, dmRoom, work = work)
        val dmState = dm.state.first { !it.loading }
        assertEquals(listOf("day-1", "m1", "m2"), dmState.rows.map { it.id })
        // Flipping room classification live reconciles notices without reopening the timeline.
        dmRoom.direct = false
        dm.setDirect(false)
        assertEquals(
            listOf("day-1", "m1", "sys-1", "sys-2", "m2"),
            dm.state.first { it.rows.any { row -> row is SystemNotice } }.rows.map { it.id },
        )
        dmRoom.direct = true
        dm.setDirect(true)
        assertEquals(
            listOf("day-1", "m1", "m2"),
            dm.state.first { it.rows.none { row -> row is SystemNotice } }.rows.map { it.id },
        )
        dm.close()

        val thread = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(items)), threadRoot = "\$m1", work = work)
        val threadState = thread.state.first { !it.loading }
        assertTrue(threadState.rows.none { it is SystemNotice })
        thread.close()

        val pins = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(items)), view = ConversationView.Pins, work = work)
        val pinsState = pins.state.first { !it.loading }
        assertTrue(pinsState.rows.none { it is SystemNotice })
        pins.close()
    }

    // capability: conversation.system-events
    @Test fun dayDividerStillShowsAboveADayContainingOnlyASystemNotice() = runTest {
        val items = listOf(
            dateDivider("day-1", 1_700_000_000_000u),
            conversationItem(
                "sys-1", "\$sys", "", sender = "@sam:example.org", timestamp = 1_700_000_001_000u,
                content = TimelineItemContent.State("", OtherState.RoomName("Launch")),
            ),
            dateDivider("day-2", 1_700_100_000_000u),
            conversationItem("m1", "\$m1", "Hello", sender = "@mira:example.org", timestamp = 1_700_100_001_000u),
        )
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(ConversationTimeline(items)), work = work)
        val state = conversation.state.first { !it.loading }
        assertEquals(listOf("day-1", "sys-1", "day-2", "m1"), state.rows.map { it.id })
        conversation.close()
    }

    // capability: conversation.system-events
    @Test fun forwardPaginationThroughSystemNoticesCountsAsProgressWithoutError() = runTest {
        var page = 0
        val around = ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))
        around.onForward = {
            page++
            around.emit(
                listOf(
                    TimelineDiff.PushBack(
                        conversationItem(
                            "sys-$page", "\$sys-$page", "", sender = "@sam:example.org",
                            content = TimelineItemContent.RoomMembership("@u$page:example.org", "User $page", MembershipChange.JOINED, null),
                        ),
                    ),
                ),
            )
            false
        }
        val live = ConversationTimeline(listOf(conversationItem("latest", "\$latest", "Latest")))
        val conversation = MatrixConversation(backgroundScope, JumpRoom(live, around), at = "\$old", work = work)
        try {
            conversation.state.first { !it.loading && it.focused }
            conversation.loadNewer("\$old")
            val advanced = conversation.state.first { it.rows.any { row -> row is SystemNotice && row.eventId == "\$sys-1" } }
            assertEquals("A forward page with a visible system notice finishes without error", null, advanced.error)
            assertEquals("Only one forward page is needed once a notice appears", 1, page)
        } finally {
            conversation.close()
        }
    }

    // capability: thread.open
    @Test fun aThreadWithPartialCachedTailHoldsPreviewUntilPaginationReachesRoot() = runTest {
        val rootRow = ConversationMessage("ch-root", "\$root", "@sam:example.org", "Sam", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val tail = (51..80).map { conversationItem("r$it", "\$r$it", "Reply $it", timestamp = 1_700_000_000_000uL + it.toULong() * 1_000uL) }
        val timeline = ConversationTimeline(tail)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", root = rootRow, openedWith = 80, work = work)
        try {
            timeline.pageStarted.await()
            val held = conversation.state.value
            assertTrue("Partial tail without root stays in preview while paging back to root", held.preview)
            assertEquals("Partial tail does not flash middle replies under root", listOf("Plan?"), held.rows.messages.map { it.body })

            timeline.emit(
                (listOf(conversationItem("t-root", "\$root", "Plan?", timestamp = 1_700_000_000_000uL)) +
                    (1..50).map { conversationItem("r$it", "\$r$it", "Reply $it", timestamp = 1_700_000_000_000uL + it.toULong() * 1_000uL) })
                    .reversed().map { TimelineDiff.PushFront(it) },
            )
            timeline.page.complete(true)
            val ready = conversation.state.first { !it.preview && !it.loading }
            assertEquals("Full thread reveals from root + Reply 1 downward",
                listOf("Plan?", "Reply 1", "Reply 2"), ready.rows.messages.take(3).map { it.body })
            assertEquals(81, ready.rows.messages.size)
        } finally {
            conversation.close()
        }
    }

    // capability: thread.open
    @Test fun jumpingToOlderThreadReplyKeepsPreviewUntilTargetArrives() = runTest {
        val tail = (51..80).map { conversationItem("r$it", "\$r$it", "Reply $it", timestamp = 1_700_000_000_000uL + it.toULong() * 1_000uL) }
        val timeline = ConversationTimeline(tail)
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", at = "\$r10", work = work)
        try {
            timeline.pageStarted.await()
            val seeking = conversation.state.value
            assertTrue("Seeking a jumped-to older reply keeps preview true so screen does not lock on tail", seeking.preview)
            assertTrue(seeking.seekingTarget)
            assertTrue("Notification jump without root must not flash cached tail while seeking", seeking.rows.isEmpty())
            assertTrue(seeking.loading)

            timeline.emit(
                (listOf(conversationItem("t-root", "\$root", "Plan?", timestamp = 1_700_000_000_000uL)) +
                    (1..50).map { conversationItem("r$it", "\$r$it", "Reply $it", timestamp = 1_700_000_000_000uL + it.toULong() * 1_000uL) })
                    .reversed().map { TimelineDiff.PushFront(it) },
            )
            timeline.page.complete(true)
            val landed = conversation.state.first { !it.preview && !it.seekingTarget }
            assertEquals("\$r10", landed.highlight)
        } finally {
            conversation.close()
        }
    }

    // capability: thread.open
    @Test fun expiredTargetSearchClearsTargetSoLaterPagesDoNotHijackHighlight() = runTest {
        val tail = listOf(conversationItem("r100", "\$r100", "Reply 100", timestamp = 1_700_000_100_000uL))
        var pages = 0
        val timeline = object : Timeline(NoHandle) {
            private var listener: TimelineListener? = null
            override suspend fun addListener(listener: TimelineListener): TaskHandle {
                this.listener = listener
                listener.onUpdate(listOf(TimelineDiff.Reset(tail)))
                return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            }
            override suspend fun paginateBackwards(numEvents: UShort): Boolean {
                pages++
                val id = 100 - pages
                val eventId = if (pages == 11) "\$very-old" else "\$r$id"
                listener?.onUpdate(listOf(TimelineDiff.PushFront(
                    conversationItem("r$id", eventId, "Reply $id", timestamp = 1_700_000_000_000uL + id.toULong() * 1_000uL),
                )))
                return pages >= 11
            }
        }
        val conversation = MatrixConversation(backgroundScope, ConversationRoom(timeline), threadRoot = "\$root", at = "\$very-old", work = work)
        try {
            val afterSearch = conversation.state.first { !it.loading && !it.preview && !it.seekingTarget }
            assertNull("Target beyond the search cap is not highlighted", afterSearch.highlight)
            assertEquals(10, pages)
            conversation.loadOlder().join()
            val afterManualPage = conversation.state.first { !it.hasMore }
            assertNull("Expired target must stay cleared so later pages never hijack scroll/highlight", afterManualPage.highlight)
        } finally {
            conversation.close()
        }
    }

    /** A thread as the server's list of the room's threads has it. */
    private fun listed(root: String, replies: UInt) = ThreadListItem(ThreadListItemEvent(root, 1_700_000_000_000u, "@mira:example.org",
        ProfileDetails.Unavailable, false, null), null, replies)
}

internal class JumpRoom(private val live: Timeline, private val around: Timeline,
    private val threadRoots: Map<String, String> = emptyMap()) : Room(NoHandle) {
    val focuses = mutableListOf<TimelineFocus>()
    val receipts = mutableMapOf<Pair<ReceiptType, ReceiptThread>, UserReceipt>()
    val eventTimestamps = mutableMapOf<String, ULong>()
    var receiptFailure: Exception? = null
    override fun id(): String = "!design:example.org"
    override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? {
        receiptFailure?.let { throw it }
        return receipts[receiptType to thread]
    }
    override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
        val ts = eventTimestamps[eventId]
        val root = threadRoots[eventId]
        if (ts == null && root == null) throw IllegalStateException("Unknown event $eventId")
        return object : TimelineEvent(NoHandle) {
            override fun threadRootEventId(): String? = root
            override fun timestamp(): ULong = ts ?: 0u
        }
    }
    var aroundFailure: Exception? = null
    /** Holds the timeline around a message back until it completes, as a slow server does. */
    var aroundReady: CompletableDeferred<Unit>? = null
    override suspend fun isDirect(): Boolean = false
    override suspend fun setUnreadFlag(newValue: Boolean) = Unit
    override fun ownUserId(): String = "@me:example.org"
    override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
        focuses += configuration.focus
        if (configuration.focus is TimelineFocus.Event) { aroundReady?.await(); aroundFailure?.let { throw it } }
        return if (configuration.focus is TimelineFocus.Event) around else live
    }
}

internal class ConversationRoom(private val value: Timeline) : Room(NoHandle) {
    /** The server's list of the room's threads, newest activity first. */
    var threads = emptyList<ThreadListItem>()
    val receipts = mutableMapOf<Pair<ReceiptType, ReceiptThread>, UserReceipt>()
    val eventTimestamps = mutableMapOf<String, ULong>()
    var receiptFailure: Exception? = null
    override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? {
        receiptFailure?.let { throw it }
        return receipts[receiptType to thread]
    }
    override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
        val ts = eventTimestamps[eventId] ?: throw IllegalStateException("Unknown event $eventId")
        return object : TimelineEvent(NoHandle) {
            override fun timestamp(): ULong = ts
        }
    }
    override fun threadListService(): ThreadListService = object : ThreadListService(NoHandle) {
        private var loaded = emptyList<ThreadListItem>()
        override fun items(): List<ThreadListItem> = loaded
        override suspend fun paginate() { loaded = threads }
    }
    var configuration: TimelineConfiguration? = null
    var direct = false
    override suspend fun isDirect(): Boolean = direct
    var markedUnread = true
    val sendQueueEnabled = CompletableDeferred<Boolean>()
    override fun enableSendQueue(enable: Boolean) { sendQueueEnabled.complete(enable) }
    override fun ownUserId(): String = "@me:example.org"
    override fun id(): String = "!design:example.org"
    override suspend fun setUnreadFlag(newValue: Boolean) { markedUnread = newValue }
    override suspend fun timeline(): Timeline = value
    /** The members the device knows; the conversation reads them again once the server's list is in. */
    var members = emptyList<RoomMember>()
    override suspend fun membersNoSync(): RoomMembersIterator = object : RoomMembersIterator(NoHandle) {
        private var chunk: List<RoomMember>? = members
        override fun nextChunk(chunkSize: UInt) = chunk.also { chunk = null }
        override fun close() {}
    }
    override suspend fun matrixToEventPermalink(eventId: String): String = "https://matrix.to/#/!design:example.org/$eventId"
    private val queueListeners = java.util.concurrent.CopyOnWriteArrayList<SendQueueListener>()
    override suspend fun subscribeToSendQueueUpdates(listener: SendQueueListener): TaskHandle {
        queueListeners += listener
        return object : TaskHandle(NoHandle) { override fun cancel() { queueListeners -= listener } }
    }
    /** Tells whoever follows the room's send queue about [update]. */
    fun queue(update: RoomSendQueueUpdate) = queueListeners.forEach { it.onUpdate(update) }
    /** Events sent straight to the room, past its send queue, as their type and JSON content. */
    val raw = Channel<Pair<String, String>>(Channel.UNLIMITED)
    override fun membership() = org.matrix.rustcomponents.sdk.Membership.JOINED
    override suspend fun sendRaw(eventType: String, content: String): String {
        // As the bindings refuse a call on a closed room.
        check(!uniffiIsDestroyed) { "Room object has already been destroyed" }
        raw.send(eventType to content)
        return "\$raw"
    }
    var openFailure: Exception? = null
    override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
        openFailure?.let { throw it }
        this.configuration = configuration
        return value
    }
}

/** A send's handle, naming its transaction. */
private class SentHandle(private val transaction: String) : SendHandle(NoHandle) {
    override fun transactionId(): String = transaction
}

internal class ConversationTimeline(private val cached: List<TimelineItem>) : Timeline(NoHandle) {
    private val listeners = java.util.concurrent.CopyOnWriteArrayList<TimelineListener>()
    val page = CompletableDeferred<Boolean>()
    val pageStarted = CompletableDeferred<Unit>()
    val pageCancelled = CompletableDeferred<Unit>()
    val listenerCancelled = CompletableDeferred<Unit>()
    val receipts = Channel<Pair<ReceiptType, String>>(Channel.UNLIMITED)
    val submissions = Channel<ConversationContent>(Channel.UNLIMITED)
    val sendResults = Channel<Result<SendHandle>>(Channel.UNLIMITED)
    val retried = Channel<EventOrTransactionId>(Channel.UNLIMITED)
    val aborted = Channel<EventOrTransactionId>(Channel.UNLIMITED)
    var onRetry: suspend () -> Unit = {}
    override suspend fun retrySend(itemId: EventOrTransactionId, target: SendTarget): Boolean {
        retried.send(itemId)
        onRetry()
        return true
    }
    override suspend fun abortSend(itemId: EventOrTransactionId, target: SendTarget): Boolean { aborted.send(itemId); return true }
    val reactions = Channel<Pair<EventOrTransactionId, String>>(Channel.UNLIMITED)
    var reactionAdded = true
    override suspend fun toggleReaction(itemId: EventOrTransactionId, key: String): Boolean { reactions.send(itemId to key); return reactionAdded }
    val redacted = Channel<EventOrTransactionId>(Channel.UNLIMITED)
    var redactFailure: Exception? = null
    override suspend fun redactEvent(eventOrTransactionId: EventOrTransactionId, reason: String?) {
        redactFailure?.let { throw it }
        redacted.send(eventOrTransactionId)
    }
    val pins = Channel<Pair<String, Boolean>>(Channel.UNLIMITED)
    var pinFailure: Exception? = null
    override suspend fun pinEvent(eventId: String): Boolean {
        pinFailure?.let { throw it }
        pins.send(eventId to true)
        return true
    }
    override suspend fun unpinEvent(eventId: String): Boolean {
        pinFailure?.let { throw it }
        pins.send(eventId to false)
        return true
    }
    /** The items as the timeline holds them now, each event's latest copy last. */
    private val items = cached.toMutableList()
    override suspend fun getEventTimelineItemByEventId(eventId: String): EventTimelineItem =
        checkNotNull(synchronized(items) { items.toList() }.asReversed().firstNotNullOfOrNull { item -> item.asEvent()?.takeIf {
            (it.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId == eventId } })
    /** Completes when the server's member list is in. */
    var memberFetch = CompletableDeferred(Unit)
    override suspend fun fetchMembers() = memberFetch.await()
    val fetched = Channel<String>(Channel.UNLIMITED)
    /** What the SDK does with a reply asked for its parent, before the request returns. */
    var onFetch: suspend (String) -> Unit = {}
    override suspend fun fetchDetailsForEvent(eventId: String) { fetched.send(eventId); onFetch(eventId) }
    override suspend fun addListener(listener: TimelineListener): TaskHandle {
        listeners += listener
        listener.onUpdate(listOf(TimelineDiff.Reset(synchronized(items) { items.toList() })))
        return object : TaskHandle(NoHandle) { override fun cancel() { listenerCancelled.complete(Unit) } }
    }
    var pageFailure: Exception? = null
    var pages = 0
    /** What a page brings, by its number, sent as the SDK sends it before the page returns. */
    var onPage: (Int) -> Unit = {}
    var onForward: suspend () -> Boolean = { true }
    override suspend fun paginateForwards(numEvents: UShort): Boolean = onForward()
    override suspend fun paginateBackwards(numEvents: UShort): Boolean {
        pages++
        onPage(pages)
        pageStarted.complete(Unit)
        pageFailure?.let { throw it }
        return try { page.await() } finally { pageCancelled.complete(Unit) }
    }
    var receiptFailure: Exception? = null
    /** The event the server takes no receipt for. */
    var refused: String? = null
    /** Holds a receipt on its way until it completes. */
    var receiptSending: CompletableDeferred<Unit>? = null
    override suspend fun sendReadReceipt(receiptType: ReceiptType, eventId: String) {
        receiptFailure?.let { throw it }
        check(eventId != refused) { "Refused" }
        receiptSending?.await()
        receipts.send(receiptType to eventId)
    }
    /** The events this timeline holds, as the SDK keeps them, and one after them it shows no row for, such as a reaction. */
    private val held = cached.map(::eventIdOf).toMutableList()
    var unshownLatest: String? = null
    override suspend fun latestEventId(): String? = unshownLatest ?: held.lastOrNull { it != null }
    override suspend fun markAsRead(receiptType: ReceiptType) = sendReadReceipt(receiptType, checkNotNull(latestEventId()))
    private fun eventIdOf(item: TimelineItem) = (item.asEvent()?.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId
    fun emit(diff: List<TimelineDiff>) {
        // Some checks send changes no real timeline would, to see the conversation survive them.
        runCatching { diff.forEach { held.applyDiff(it, ::eventIdOf) } }
        runCatching { synchronized(items) { diff.forEach { change -> items.applyDiff(change) { it } } } }
        listeners.forEach { it.onUpdate(diff) }
    }
    override fun createMessageContent(msgType: MessageType): RoomMessageEventContentWithoutRelation = ConversationContent(msgType)
    override suspend fun send(msg: RoomMessageEventContentWithoutRelation): SendHandle {
        submissions.send(msg as ConversationContent)
        return sendResults.receive().getOrThrow()
    }
    val replies = Channel<String>(Channel.UNLIMITED)
    override suspend fun sendReply(msg: RoomMessageEventContentWithoutRelation, eventId: String): SendHandle {
        replies.send(eventId)
        return send(msg)
    }
    val attachments = Channel<Pair<UploadParameters, AttachmentKind>>(Channel.UNLIMITED)
    override fun sendAttachment(params: UploadParameters, attachment: AttachmentKind): SendAttachmentJoinHandle {
        attachments.trySend(params to attachment)
        return object : SendAttachmentJoinHandle(NoHandle) {
            override suspend fun join() = Unit
            override fun cancel() = Unit
        }
    }
    val edits = Channel<Pair<EventOrTransactionId, EditedContent>>(Channel.UNLIMITED)
    var editFailure: Exception? = null
    override suspend fun edit(eventOrTransactionId: EventOrTransactionId, newContent: EditedContent) {
        editFailure?.let { throw it }
        edits.send(eventOrTransactionId to newContent)
    }
}

internal class ConversationContent(val type: MessageType) : RoomMessageEventContentWithoutRelation(NoHandle) {
    var mentions: Mentions? = null
    override fun withMentions(mentions: Mentions): RoomMessageEventContentWithoutRelation {
        this.mentions = mentions
        return this
    }
}

/** The parent a quote shows once the SDK has it. */
internal val quotedParent = EmbeddedEventDetails.Ready(
    TimelineItemContent.MsgLike(MsgLikeContent(
        MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Ship it?", null)), "Ship it?", false, null)), null, null, null)),
    "@sam:example.org", ProfileDetails.Ready("Sam Okafor", false, null, null, null), 1_700_000_000_000u, EventOrTransactionId.EventId("\$p"))

/** A reply, "Yes", with what the SDK holds of its parent. */
internal fun counted(body: String, replies: ULong) = TimelineItemContent.MsgLike(MsgLikeContent(
    MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null)), null, null,
    object : ThreadSummary(NoHandle) {
        override fun numReplies(): ULong = replies
        override fun latestEvent(): EmbeddedEventDetails = EmbeddedEventDetails.Unavailable
    }))

internal fun quoting(parent: EmbeddedEventDetails, id: String = "b", parentId: String = "\$p") = conversationItem(id, "\$$id", "Yes", content = TimelineItemContent.MsgLike(MsgLikeContent(
    MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent("Yes", null)), "Yes", false, null)),
    object : InReplyToDetails(NoHandle) {
        override fun eventId(): String = parentId
        override fun event(): EmbeddedEventDetails = parent
    }, null, null)))

internal fun conversationItem(
    stableId: String,
    eventId: String,
    body: String,
    local: Boolean = false,
    sendState: EventSendState? = if (local) EventSendState.NotSentYet(null) else null,
    content: TimelineItemContent? = null,
    reactions: List<Reaction> = emptyList(),
    sender: String = "@mira:example.org",
    timestamp: ULong = 1_700_000_000_000u,
    editable: Boolean = false,
    editState: EventSendState? = null,
    deleting: Boolean = false,
    deletion: EventSendState? = if (deleting) EventSendState.NotSentYet(null) else null,
    readBy: List<String> = emptyList(),
    onMap: () -> Unit = {},
): TimelineItem {
    val event = EventTimelineItem(
        isRemote = !local,
        eventOrTransactionId = if (local) EventOrTransactionId.TransactionId(eventId) else EventOrTransactionId.EventId(eventId),
        sender = sender,
        senderProfile = ProfileDetails.Ready(if (sender == "@mira:example.org") "Mira Chen" else "Sam Okafor", false,
            "mxc://example.org/" + sender.drop(1).substringBefore(':'), null, null),
        forwarder = null, forwarderProfile = null, isOwn = editable, isEditable = editable,
        content = content ?: TimelineItemContent.MsgLike(MsgLikeContent(
            MsgLikeKind.Message(MessageContent(MessageType.Text(TextMessageContent(body, null)), body, false, null)),
            null, null, null,
        )),
        reactions = reactions, eventTypeRaw = "m.room.message", timestamp = timestamp,
        localSendState = sendState, editSendState = editState,
        redactionSendState = deletion, localCreatedAt = null,
        readReceipts = readBy.associateWith { Receipt(null) }, origin = null, canBeRepliedTo = true,
        lazyProvider = object : LazyTimelineItemProvider(NoHandle) {},
    )
    return object : TimelineItem(NoHandle) {
        override fun uniqueId(): TimelineUniqueId = TimelineUniqueId(stableId)
        override fun asEvent(): EventTimelineItem = event.also { onMap() }
    }
}

internal fun readMarker() = object : TimelineItem(NoHandle) {
    override fun uniqueId(): TimelineUniqueId = TimelineUniqueId("read-marker")
    override fun asEvent(): EventTimelineItem? = null
    override fun asVirtual(): VirtualTimelineItem = VirtualTimelineItem.ReadMarker
}

private fun dateDivider(stableId: String, timestamp: ULong) = object : TimelineItem(NoHandle) {
    override fun uniqueId(): TimelineUniqueId = TimelineUniqueId(stableId)
    override fun asEvent(): EventTimelineItem? = null
    override fun asVirtual(): VirtualTimelineItem = VirtualTimelineItem.DateDivider(timestamp)
}

private val List<ConversationRow>.messages get() = filterIsInstance<ConversationMessage>()

internal fun member(id: String, name: String?) = RoomMember(id, name, null, null, null, MembershipState.Join, false, PowerLevel.Value(0), false,
    uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
