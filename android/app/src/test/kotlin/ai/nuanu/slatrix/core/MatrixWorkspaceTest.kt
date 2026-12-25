package ai.nuanu.slatrix.core

import ai.nuanu.slatrix.push.NotificationTarget
import ai.nuanu.slatrix.ui.account.openNotification
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.matrix.rustcomponents.sdk.*

class MatrixWorkspaceTest {
    @Test fun cancellingTheOwnerFlushesTheDraftBeforeClosingItsRoomAndRejectsQueuedChannels() = runTest {
        val saveStarted = CompletableDeferred<Unit>()
        val allowSave = CompletableDeferred<Unit>()
        val client = WorkspaceClient {
            saveStarted.complete(Unit)
            allowSave.await()
        }
        val owner = Job(backgroundScope.coroutineContext[Job])
        val workspace = MatrixWorkspace(CoroutineScope(backgroundScope.coroutineContext + owner), client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        runCurrent()
        val composer = requireNotNull(workspace.selected.value?.composer)
        composer.state.first { !it.loading }
        composer.edit("Finish after reopening")
        saveStarted.await()
        workspace.open(workspaceRoom("!beta:example.org", "Beta"))
        runCurrent()
        workspace.open(workspaceRoom("!gamma:example.org", "Gamma"))
        owner.cancel()
        runCurrent()
        allowSave.complete(Unit)
        owner.join()

        assertNull(workspace.selected.value)
        assertEquals(true, client.handles.all { it.uniffiIsDestroyed })
        assertEquals(setOf(alpha.id), client.handles.map { it.id() }.toSet())

        val reopened = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        reopened.open(alpha)
        runCurrent()
        val restored = requireNotNull(reopened.selected.value?.composer)
        assertEquals("Finish after reopening", restored.state.first { !it.loading }.text)
        reopened.close()
    }

    @Test fun failedDraftSaveBringsTheChannelBackUntilTheDraftCanBeSaved() = runTest {
        val saveStarted = CompletableDeferred<Unit>()
        val allowSave = CompletableDeferred<Unit>()
        val client = WorkspaceClient {
            saveStarted.complete(Unit)
            allowSave.await()
        }.also { it.failSaves = true }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        runCurrent()
        val current = requireNotNull(workspace.selected.value)
        val composer = requireNotNull(current.composer)
        composer.state.first { !it.loading }
        composer.edit("Keep this even while storage is unavailable")
        saveStarted.await()

        workspace.back()
        allowSave.complete(Unit)
        composer.state.first { it.error != null }
        runCurrent()
        assertSame("A failed save brings the same channel back", current, workspace.selected.value)

        workspace.open(workspaceRoom("!beta:example.org", "Beta"))
        runCurrent()
        assertSame("A refused channel change brings the same channel back", current, workspace.selected.value)
        assertEquals("Keep this even while storage is unavailable", workspace.selected.value?.composer?.state?.value?.text)

        client.failSaves = false
        composer.retry()
        workspace.back()
        runCurrent()
        assertNull(workspace.selected.value)
        workspace.open(alpha)
        runCurrent()
        val restored = requireNotNull(workspace.selected.value?.composer)
        assertEquals("Keep this even while storage is unavailable", restored.state.first { !it.loading }.text)
        workspace.close()
    }

    @Test fun queuedBackAndRepeatedOpenKeepTheLatestChannelLive() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        workspace.open(workspaceRoom("!alpha:example.org", "Alpha"))
        workspace.back()
        val beta = workspaceRoom("!beta:example.org", "Beta")
        workspace.open(beta)
        workspace.open(beta)
        runCurrent()

        assertEquals(beta, workspace.selected.value?.room)
        assertNotNull("The last repeated selection must finish opening", workspace.selected.value?.conversation)
        assertNotNull(workspace.selected.value?.composer)
        workspace.close()
    }

    @Test fun leavingShowsWhereYouWentWhileTheDraftSaves() = runTest {
        val saveStarted = CompletableDeferred<Unit>()
        val allowSave = CompletableDeferred<Unit>()
        val client = WorkspaceClient {
            saveStarted.complete(Unit)
            allowSave.await()
        }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        workspace.open(workspaceRoom("!alpha:example.org", "Alpha"))
        runCurrent()
        val composer = requireNotNull(workspace.selected.value?.composer)
        composer.state.first { !it.loading }
        composer.edit("Saved on the way out")
        saveStarted.await()

        workspace.back()
        assertNull("Back shows Home at once", workspace.selected.value)
        val beta = workspaceRoom("!beta:example.org", "Beta")
        workspace.open(beta)
        assertEquals("The next room shows at once, never the one left", beta, workspace.selected.value?.room)
        allowSave.complete(Unit)
        runCurrent()
        assertEquals(beta, workspace.selected.value?.room)
        assertNotNull(workspace.selected.value?.conversation)
        workspace.close()
    }

    // capability: composer.drafts
    @Test fun navigationRestoresEachRoomsDraftAndReleasesAllButTheKeptTimelines() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val beta = workspaceRoom("!beta:example.org", "Beta")

        workspace.open(alpha)
        assertEquals(alpha, workspace.selected.value?.room)
        runCurrent()
        val first = workspace.selected.value!!
        assertNotNull("An opened channel must expose its live timeline", first.conversation)
        val composer = requireNotNull(first.composer)
        composer.state.first { !it.loading }
        composer.edit("Finish Alpha tomorrow")

        workspace.open(beta)
        runCurrent()
        assertEquals(beta, workspace.selected.value?.room)
        val betaComposer = requireNotNull(workspace.selected.value?.composer)
        betaComposer.state.first { !it.loading }
        assertEquals("", betaComposer.state.value.text)
        betaComposer.edit("Beta has a different draft")

        workspace.open(alpha)
        runCurrent()
        val restored = requireNotNull(workspace.selected.value?.composer)
        assertEquals("Finish Alpha tomorrow", restored.state.first { !it.loading }.text)
        restored.edit("Last edit before Back")
        workspace.back()
        runCurrent()
        assertNull(workspace.selected.value)
        assertEquals("Only Alpha's and Beta's timelines stay open, kept for coming back", 2,
            client.handles.count { !it.uniffiIsDestroyed })

        workspace.open(alpha)
        runCurrent()
        val reopened = requireNotNull(workspace.selected.value?.composer)
        assertEquals("Last edit before Back", reopened.state.first { !it.loading }.text)
        workspace.close()
        assertEquals(true, client.handles.all { it.uniffiIsDestroyed })
        assertEquals(false, client.uniffiIsDestroyed)
    }

    // capability: thread.open
    @Test fun aThreadShowsItsRootWhileItOpensInTheRowItThenKeeps() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val root = ConversationMessage("channel-row", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0)

        workspace.open(workspaceRoom("!alpha:example.org", "Alpha"), threadRoot = "\$root", root = root)
        val opening = requireNotNull(workspace.selected.value).waiting()
        assertEquals(listOf("Plan?"), opening.rows.map { (it as ConversationMessage).body })
        runCurrent()
        val opened = requireNotNull(workspace.selected.value?.conversation).state.value
        assertEquals("The root keeps its row, so it never redraws", opening.rows.map { it.id }, opened.rows.map { it.id })
    }

    // capability: threads.feed
    @Test fun aThreadOpenedFromThreadsSaysTheCountThreadsShowedThoughItsFirstPageHasOneReply() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val item = ThreadFeedItem("!alpha:example.org", "Alpha", false, "\$root", ThreadFeedMessage("Sam", "S", 0, "Ship?", 1_000),
            ThreadFeedMessage("Mira", "M", 1, "Friday", 2_000), replies = 5, unread = false)

        workspace.open(workspaceRoom("!alpha:example.org", "Alpha"), item)
        assertEquals(5, requireNotNull(workspace.selected.value).waiting().replies)
        val conversation = requireNotNull(workspace.selected.first { it?.conversation != null }?.conversation)
        client.emit(listOf(TimelineDiff.PushBack(conversationItem("latest", "\$latest", "Friday"))))
        assertEquals(5, conversation.state.first { it.rows.any { row -> (row as? ConversationMessage)?.body == "Friday" } }.replies)
        workspace.close()
    }

    // capability: thread.open
    @Test fun aRootFromThreadsGivesWayToTheThreadsOwnOnceItLoads() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val waiting = ConversationMessage("\$root", "\$root", "@mira:example.org", "Mira Chen", "Waiting for this message", null,
            1_700_000_000_000L, MessageKind.Encrypted, MessageSendState.Sent, false, "MC", 0)
        val item = ThreadFeedItem("!alpha:example.org", "Alpha", false, "\$root", ThreadFeedMessage("Mira Chen", "MC", 0, "", 1_000),
            null, replies = 1, unread = false, rootRow = waiting)

        workspace.open(workspaceRoom("!alpha:example.org", "Alpha"), item)
        val conversation = requireNotNull(workspace.selected.first { it?.conversation != null }?.conversation)
        client.emit(listOf(TimelineDiff.PushBack(conversationItem("root", "\$root", "Ship?")),
            TimelineDiff.PushBack(conversationItem("reply", "\$reply", "Friday"))))
        val opened = conversation.state.first { it.rows.any { row -> (row as? ConversationMessage)?.body == "Friday" } }
        assertEquals("The thread decrypted its root since Threads listed it", "Ship?", (opened.rows.first() as ConversationMessage).body)
        workspace.close()
    }

    @Test fun retryingAThreadThatFailedToOpenKeepsTheRootAndCountItOpenedWith() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val root = ConversationMessage("channel-row", "\$root", "@sam:example.org", "Sam", "Ship?", null, 1_000, MessageKind.Text,
            MessageSendState.Sent, false, "S", 0, thread = MessageThread(3, null, null))
        val failed = OpenChannel(workspaceRoom("!alpha:example.org", "Alpha"), threadRoot = "\$root", root = root, openedWith = 3,
            replying = true, error = "Couldn’t open this conversation.")

        workspace.retry(failed)
        assertTrue("Still opened to reply", requireNotNull(workspace.selected.value).replying)
        val waiting = requireNotNull(workspace.selected.value).waiting()
        assertEquals("Ship?", (waiting.rows.single() as ConversationMessage).body)
        assertEquals(3, waiting.replies)
        workspace.close()
    }

    @Test fun aThreadOpensOnItsRootWithADraftApartFromItsChannel() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        // Leaving a timeline waits for its rows, which map off the test's dispatcher, so this waits for the composer.
        suspend fun opened() = requireNotNull(workspace.selected.first { it?.composer != null }).also { runCurrent() }

        workspace.open(alpha, threadRoot = "\$root")
        val thread = opened()
        assertEquals("\$root", thread.threadRoot)
        assertEquals(TimelineFocus.Thread("\$root"), client.focuses.last())
        val reply = requireNotNull(thread.composer)
        reply.state.first { !it.loading }
        reply.edit("A reply in the thread")

        workspace.open(alpha)
        val channel = requireNotNull(opened().composer)
        assertEquals(TimelineFocus.Live(true), client.focuses.last())
        assertEquals("", channel.state.first { !it.loading }.text)

        workspace.open(alpha, threadRoot = "\$root")
        assertEquals("A reply in the thread", requireNotNull(opened().composer).state.first { !it.loading }.text)
        workspace.close()
    }

    // capability: thread.send-to-channel
    @Test fun aThreadReplysCopyToTheChannelGoesAfterTheThreadClosesButNotAfterTheSessionEnds() = runTest {
        for (signedOut in listOf(false, true)) {
            val client = WorkspaceClient()
            val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
            workspace.open(workspaceRoom("!alpha:example.org", "Alpha"), threadRoot = "\$root")
            runCurrent()
            val thread = requireNotNull(workspace.selected.value?.conversation)
            assertTrue(thread.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = true)))

            if (signedOut) {
                // Signing out closes the workspace before the reply is sent, so the copy's wait ends and lets go of the room.
                workspace.close()
                runCurrent()
                assertTrue(client.handles.all { it.uniffiIsDestroyed })
                client.queue(RoomSendQueueUpdate.SentEvent("txn", "\$reply"))
                runCurrent()
                assertTrue(client.raw.isEmpty)
            } else {
                workspace.back()
                runCurrent()
                client.queue(RoomSendQueueUpdate.SentEvent("txn", "\$reply"))
                assertTrue("\"event_id\":\"\$reply\"" in client.raw.receive())
                workspace.close()
            }
        }
    }

    // capability: composer.attachments
    @Test fun filesStillBeingPreparedGoOutThoughTheirConversationClosed() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        runCurrent()
        val copied = CompletableDeferred<Unit>()
        requireNotNull(workspace.selected.value?.conversation).sendAttachments(listOf(
            { copied.await(); OutgoingAttachment("/cache/1/clip.mov", "clip.mov", "application/octet-stream", 1, null, null) },
            { OutgoingAttachment("/cache/2/notes.pdf", "notes.pdf", "application/pdf", 1, null, null) },
        ))
        runCurrent()

        // Something new arrived while the reader was away, so the kept conversation closes for a fresh one.
        workspace.back()
        workspace.open(alpha.copy(unread = UnreadBadge.Bold))
        runCurrent()
        copied.complete(Unit)
        runCurrent()

        assertEquals("/cache/1/clip.mov", client.files.tryReceive().getOrNull())
        assertEquals("/cache/2/notes.pdf", client.files.tryReceive().getOrNull())
        workspace.close()
        assertTrue("The closed conversation lets go of its room once its files are queued", client.handles.all { it.uniffiIsDestroyed })
    }

    // capability: composer.attachments
    @Test fun aPickedFileGoesOutThoughItsConversationNeverOpened() = runTest {
        val openings = listOf<suspend () -> Unit>({ awaitCancellation() }, { error("Store busy") })
        for ((closes, opening) in listOf(true, false).flatMap { closes -> openings.map { closes to it } }) {
            var first = true
            val client = WorkspaceClient(beforeTimeline = { if (first) { first = false; opening() } })
            val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
            workspace.open(workspaceRoom("!alpha:example.org", "Alpha"))
            runCurrent()
            val conversation = requireNotNull(workspace.selected.value?.conversation)
            val copied = CompletableDeferred<Unit>()
            conversation.sendAttachments(listOf(
                { copied.await(); OutgoingAttachment("/cache/1/notes.pdf", "notes.pdf", "application/pdf", 1, null, null) }))
            runCurrent()
            if (closes) conversation.close()
            copied.complete(Unit)
            runCurrent()
            assertEquals("/cache/1/notes.pdf", client.files.tryReceive().getOrNull())
            workspace.close()
            runCurrent()
            assertTrue(client.handles.all { it.uniffiIsDestroyed })
            assertTrue("$closes", client.timelines.isNotEmpty() && client.timelines.all { it.uniffiIsDestroyed })
        }
    }

    // capability: conversation.jump-to-message
    // capability: activity.open-item
    @Test fun aJumpOpensTheChannelAtTheMessageAndAThreadReplyAtItsRoot() = runTest {
        val client = WorkspaceClient(threadRoots = mapOf("\$reply" to "\$root"))
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")

        workspace.jump(alpha, "\$plain", threadRoot = null, threads = null)
        runCurrent()
        assertEquals("\$plain", workspace.selected.value?.at)
        // A caller that doesn't know, such as a search result, asks first.
        val root = workspace.threadRootOf(alpha.id, "\$reply")
        assertEquals("\$root", root)
        assertNull(workspace.threadRootOf(alpha.id, "\$plain"))
        workspace.back()
        runCurrent()
        workspace.jump(alpha, "\$reply", root, threads = null)
        runCurrent()
        assertEquals("\$root", workspace.selected.value?.at)
        workspace.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpToAMessageTheOpenConversationShowsHighlightsItThereWithoutReloading() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        val conversation = requireNotNull(workspace.selected.first { it?.conversation != null }?.conversation)
        conversation.state.first { !it.loading }
        client.emit(listOf(TimelineDiff.PushBack(conversationItem("a", "\$a", "Plan"))))
        conversation.state.first { state -> state.rows.any { (it as? ConversationMessage)?.eventId == "\$a" } }

        workspace.jump(alpha, "\$a", threadRoot = null, threads = null)
        runCurrent()
        assertSame(conversation, workspace.selected.value?.conversation)
        assertEquals("\$a", conversation.state.value.highlight)
        // One that isn't loaded takes the open conversation there too, so what is on screen and the draft stay.
        workspace.jump(alpha, "\$old", threadRoot = null, threads = null)
        runCurrent()
        assertSame(conversation, workspace.selected.value?.conversation)
        workspace.close()
    }

    // capability: conversation.jump-to-message
    @Test fun leavingAConversationThatIsNotKeptGivesUpTheMessageItLooksFor() = runTest {
        val client = WorkspaceClient().apply { eventReady = CompletableDeferred() }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha, at = "\$plain")
        val conversation = requireNotNull(workspace.selected.first { it?.conversation != null }?.conversation)
        runCurrent()
        assertFalse(conversation.canKeep)
        workspace.follow(conversation, alpha, "\$reply") { _, id, _ -> throw AssertionError("Went to $id after leaving") }
        client.eventAsked.await()
        workspace.back()
        client.eventGivenUp.await()
        workspace.close()
    }

    // capability: conversation.jump-to-message
    @Test fun sendingGivesUpAMessageLookedForAtTheTap() = runTest {
        val client = WorkspaceClient().apply { eventReady = CompletableDeferred() }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        val open = requireNotNull(workspace.selected.first { it?.composer != null })
        val composer = requireNotNull(open.composer)
        composer.state.first { !it.loading }
        composer.edit("On it")
        workspace.follow(open.conversation, alpha, "\$plain") { _, id, _ -> throw AssertionError("Went to $id after sending") }
        client.eventAsked.await()
        composer.editMessage(ComposerTarget.Edit("\$one", "Hello"))
        composer.send()
        assertEquals("Saving an edit posts nothing", "\$plain", requireNotNull(open.conversation).state.value.finding)
        composer.state.first { !it.sending }
        composer.cancelTarget()
        // Found, but not yet gone to as Send is tapped.
        checkNotNull(client.eventReady).complete(Unit)
        composer.send()
        runCurrent()
        assertNull(requireNotNull(open.conversation).state.value.finding)
        workspace.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpElsewhereGivesUpTheMessageLookedFor() = runTest {
        val client = WorkspaceClient().apply { eventReady = CompletableDeferred() }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        workspace.follow(null, workspaceRoom("!alpha:example.org", "Alpha"), "\$reply") { _, id, _ -> throw AssertionError("Went to $id after another") }
        client.eventAsked.await()
        workspace.jump(workspaceRoom("!beta:example.org", "Beta"), "\$plain", threadRoot = null, threads = null)
        client.eventGivenUp.await()
        assertEquals("\$plain", workspace.selected.value?.at)
        workspace.close()
    }

    // capability: conversation.jump-to-message
    @Test fun aJumpIsOnItsWayStillAsItOpensOrClosesTheThread() = runTest {
        val trip = Trip()
        val client = WorkspaceClient()
        val work = StandardTestDispatcher(testScheduler)
        val workspace = MatrixWorkspace(backgroundScope, client, work, trip = trip)
        val threads = MatrixWorkspace(backgroundScope, client, work, trip = trip)
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        val conversation = requireNotNull(workspace.selected.first { it?.conversation != null }?.conversation)
        conversation.state.first { !it.loading }
        for ((id, root) in listOf("\$reply" to "\$root", "\$old" to null)) {
            workspace.jump(alpha, id, root, threads)
            assertEquals(root ?: id, conversation.state.value.finding)
        }
        workspace.open(alpha, threadRoot = "\$other")
        assertNull("Opening anything else ends it", conversation.state.value.finding)
        threads.close()
        workspace.close()
    }

    // capability: thread.from-notification
    @Test fun whatTheReaderOpensWhileANotificationIsLookedUpStaysOpen() = runTest {
        val client = WorkspaceClient().apply { eventReady = CompletableDeferred() }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val opening = launch { openNotification(NotificationTarget("@me:example.org", alpha.id, "\$plain", null), alpha, workspace, null) }
        client.eventAsked.await()
        val beta = workspaceRoom("!beta:example.org", "Beta")
        workspace.open(beta)
        checkNotNull(client.eventReady).complete(Unit)
        opening.join()
        assertFalse("It has been dealt with", opening.isCancelled)
        assertEquals(beta.id, workspace.selected.value?.room?.id)
        workspace.close()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadConversationOpensWhereItsUnreadMessagesStartUnlessAJumpOrThreadSaysWhere() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha").copy(resumeAt = "\$read")

        workspace.open(alpha)
        runCurrent()
        assertEquals("\$read", workspace.selected.value?.at)
        assertTrue(workspace.selected.value?.resume == true)
        workspace.back()
        runCurrent()
        workspace.jump(alpha, "\$plain", threadRoot = null, threads = null)
        runCurrent()
        assertEquals("\$plain", workspace.selected.value?.at)
        assertFalse(workspace.selected.value?.resume == true)
        workspace.open(alpha, threadRoot = "\$root")
        runCurrent()
        assertNull(workspace.selected.value?.at)
        workspace.close()
    }

    // capability: composer.typing
    @Test fun aChannelSaysWhoIsTypingButAThreadDoesNotSinceTypingIsRoomWide() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        assertNotNull(workspace.selected.first { it?.conversation != null }?.typing)
        workspace.open(alpha, threadRoot = "\$root")
        assertNull(workspace.selected.first { it?.threadRoot != null && it.conversation != null }?.typing)
        workspace.close()
    }

    @Test fun aConversationLeftStaysOpenForComingBackToUntilNewerOnesPushItOutOrItHasSomethingNew() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val rooms = (1..12).map { workspaceRoom("!r$it:example.org", "R$it") }
        suspend fun visit(room: RoomSummary): MatrixConversation? {
            workspace.open(room)
            return workspace.selected.first { it?.room?.id == room.id && it.conversation != null }?.conversation
        }

        val first = visit(rooms[0])
        workspace.back()
        runCurrent()
        assertSame("Back to Home and in again finds the same timeline", first, visit(rooms[0]))
        val kept = (1..11).map { visit(rooms[it]) }
        assertNotSame("Ten newer ones pushed it out", first, visit(rooms[0]))
        assertSame("The tenth most recent room still stays warm", kept[10], visit(rooms[11]))
        assertSame("The second newest evicted only the oldest", kept[2], visit(rooms[3]))
        workspace.back()
        runCurrent()
        val reopened = visit(rooms[11].copy(resumeAt = "\$read"))
        assertNotSame("Unread messages open fresh, at the New line", kept[10], reopened)
        workspace.back()
        runCurrent()
        assertNotSame("So does one marked unread", reopened, visit(rooms[11].copy(unread = UnreadBadge.Bold)))
        workspace.close()
    }

    @Test fun reopeningAnEvictedOrUnreadRoomShowsItsCachedSnapshotOnFrameZeroUntilLiveTimelineEmits() = runTest {
        var gate: CompletableDeferred<Unit>? = null
        val client = WorkspaceClient(beforeTimeline = { gate?.await() })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")

        workspace.open(alpha)
        val first = workspace.selected.first { it?.room?.id == alpha.id && it.conversation != null }!!.conversation!!
        first.state.first { !it.loading }
        client.emit(listOf(TimelineDiff.Reset((1..35).map { conversationItem("m$it", "\$m$it", "Message $it") })))
        first.state.first { it.rows.size == 35 }

        // Push Alpha out of the 10-slot live LRU so reopening it is a cold open.
        for (i in 1..11) {
            val other = workspaceRoom("!other$i:example.org", "Other $i")
            workspace.open(other)
            workspace.selected.first { it?.room?.id == other.id && it.composer != null }
        }
        workspace.back()
        runCurrent()

        // Hold the live timeline so we observe frame 0 (waiting) and the attached-but-loading conversation.
        val openGate = CompletableDeferred<Unit>()
        gate = openGate
        workspace.open(alpha)
        val frameZero = requireNotNull(workspace.selected.value).waiting()
        assertEquals("Snapshot caps at the newest 30 rows on frame 0", (6..35).map { "Message $it" },
            frameZero.rows.filterIsInstance<ConversationMessage>().map { it.body })
        assertTrue("Waiting snapshot stays loading until live rows reconcile", frameZero.loading)
        assertFalse("Waiting snapshot does not trigger early pagination", frameZero.hasMore)

        runCurrent()
        val attached = requireNotNull(workspace.selected.value?.conversation)
        assertEquals("Attached conversation keeps cached snapshot rows until live timeline emits",
            (6..35).map { "Message $it" }, attached.state.value.rows.filterIsInstance<ConversationMessage>().map { it.body })
        assertTrue(attached.state.value.loading)

        openGate.complete(Unit)
        attached.state.first { !it.loading }
        client.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("live", "\$live", "Live message")))))
        val reconciled = attached.state.first { it.rows.filterIsInstance<ConversationMessage>().any { m -> m.body == "Live message" } }
        assertEquals(listOf("Live message"), reconciled.rows.filterIsInstance<ConversationMessage>().map { it.body })

        // An unread reopen is also cold (cannot reuse recent) and still shows cached rows on frame 0.
        workspace.back()
        runCurrent()
        val unreadGate = CompletableDeferred<Unit>()
        gate = unreadGate
        workspace.open(alpha.copy(unread = UnreadBadge.Bold, resumeAt = "\$new"))
        assertEquals(listOf("Live message"),
            requireNotNull(workspace.selected.value).waiting().rows.filterIsInstance<ConversationMessage>().map { it.body })

        // An explicit jump to an older event must not flash the bottom-of-room snapshot.
        workspace.jump(alpha, "\$old", threadRoot = null, threads = null)
        assertTrue(requireNotNull(workspace.selected.value).waiting().rows.isEmpty())
        unreadGate.complete(Unit)
        workspace.close()
    }

    // capability: thread.open
    @Test fun threadSnapshotKeepsHeadRepliesUnderRootInsteadOfTail() = runTest {
        var gate: CompletableDeferred<Unit>? = null
        val client = WorkspaceClient(beforeTimeline = { gate?.await() })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val rootRow = ConversationMessage("ch-root", "\$root", "@sam:example.org", "Sam", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)

        workspace.open(alpha, threadRoot = "\$root", root = rootRow, openedWith = 40)
        val first = workspace.selected.first { it?.threadRoot == "\$root" && it.conversation != null }!!.conversation!!
        val full = listOf(conversationItem("t-root", "\$root", "Plan?")) +
            (1..40).map { conversationItem("r$it", "\$r$it", "Reply $it") }
        client.emit(listOf(TimelineDiff.Reset(full)))
        first.state.first { !it.preview && it.rows.size == 41 }

        // Evict this thread from the recent thread cache (RECENT = 10) so reopening reads the snapshot.
        for (i in 1..12) {
            val otherRoot = rootRow.copy(id = "ch-other-$i", eventId = "\$other-$i", body = "Other $i")
            workspace.open(alpha, threadRoot = "\$other-$i", root = otherRoot)
            workspace.selected.first { it?.threadRoot == "\$other-$i" && it.composer != null }
        }
        workspace.back()
        runCurrent()

        val reopenGate = CompletableDeferred<Unit>()
        gate = reopenGate
        workspace.open(alpha, threadRoot = "\$root", root = rootRow, openedWith = 40)
        val cachedBodies = requireNotNull(workspace.selected.value).waiting().rows
            .filterIsInstance<ConversationMessage>().map { it.body }
        assertEquals(
            "Thread snapshot must keep root + head replies (Reply 1..29), never the tail",
            listOf("Plan?") + (1..29).map { "Reply $it" },
            cachedBodies,
        )
        reopenGate.complete(Unit)
        workspace.close()
    }

    @Test fun aJumpDuringCachedSnapshotSkipsShowShortcutAndFailedReopenClearsStaleRows() = runTest {
        var gate: CompletableDeferred<Unit>? = null
        var failOpen = false
        val client = WorkspaceClient(beforeTimeline = {
            gate?.await()
            if (failOpen) error("Timeline unavailable")
        })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")

        workspace.open(alpha)
        val first = workspace.selected.first { it?.room?.id == alpha.id && it.conversation != null }!!.conversation!!
        first.state.first { !it.loading }
        client.emit(listOf(TimelineDiff.Reset(listOf(conversationItem("m1", "\$m1", "Sensitive photo")))))
        first.state.first { it.rows.size == 1 }
        workspace.back()
        runCurrent()

        // Reopen as unread while holding the live timeline so the attached conversation shows only cached preview rows.
        val openGate = CompletableDeferred<Unit>()
        gate = openGate
        workspace.open(alpha.copy(unread = UnreadBadge.Bold, resumeAt = "\$m2"))
        runCurrent()
        val cached = requireNotNull(workspace.selected.value?.conversation)
        assertTrue(cached.state.value.preview)
        assertFalse("show() must reject cached preview rows so jumps open properly", cached.show("\$m1"))

        workspace.jump(alpha, "\$m1", threadRoot = null, threads = null)
        assertEquals("Jump must not short-circuit against cached preview rows", "\$m1", workspace.selected.value?.at)
        assertNotSame(cached, workspace.selected.value?.conversation)
        openGate.complete(Unit)
        runCurrent()

        // A failed reopen clears stale cached rows on error instead of leaving deleted/stale content visible.
        workspace.back()
        runCurrent()
        failOpen = true
        gate = null
        workspace.open(alpha.copy(unread = UnreadBadge.Bold, resumeAt = "\$m2"))
        val failed = workspace.selected.first { it?.room?.id == alpha.id && it.conversation != null }!!.conversation!!
        val errored = failed.state.first { it.error != null }
        assertTrue("Failed reopen must clear cached preview rows", errored.rows.isEmpty())
        assertFalse(errored.preview)
        workspace.close()
    }

    @Test fun leavingBeforeDraftLoadsNeverFlashesPreviousChannelOverTheNextOne() = runTest {
        val client = WorkspaceClient().also { it.failLoads = true }
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val beta = workspaceRoom("!beta:example.org", "Beta")

        workspace.open(alpha)
        runCurrent()
        assertEquals(alpha.id, workspace.selected.value?.room?.id)

        val seenAfterBack = mutableListOf<String?>()
        val collector = backgroundScope.launch { workspace.selected.collect { seenAfterBack += it?.room?.id } }
        workspace.back()
        workspace.open(beta)
        runCurrent()
        collector.cancel()

        assertFalse("Alpha must never flash back once the user went back and opened Beta: $seenAfterBack",
            alpha.id in seenAfterBack.drop(1))
        assertEquals(beta.id, workspace.selected.value?.room?.id)
        assertNotNull(workspace.selected.value?.conversation)
        workspace.close()
    }

    @Test fun reopeningRecentChannelOrThreadShowsItsKeptTimelineOnTheFirstFrame() = runTest {
        val workspace = MatrixWorkspace(backgroundScope, WorkspaceClient(), StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")

        workspace.open(alpha)
        val firstChannel = workspace.selected.first { it?.room?.id == alpha.id && it.conversation != null }?.conversation
        workspace.back()
        runCurrent()

        // Synchronously before the worker even resumes, the warm channel already carries its timeline (no blank frame).
        workspace.open(alpha)
        assertSame(firstChannel, workspace.selected.value?.conversation)
        runCurrent()
        assertSame(firstChannel, workspace.selected.value?.conversation)

        workspace.open(alpha, threadRoot = "\$root")
        val firstThread = workspace.selected.first { it?.threadRoot == "\$root" && it.conversation != null }?.conversation
        workspace.back()
        runCurrent()

        workspace.open(alpha, threadRoot = "\$root")
        assertSame("A recently opened thread also stays warm for instant reopen", firstThread, workspace.selected.value?.conversation)
        runCurrent()
        assertSame(firstThread, workspace.selected.value?.conversation)
        workspace.close()
    }

    @Test fun warmThreadReopenClearsOldJumpTargetUpdatesRootAndPreservesFourRecentTimelines() = runTest {
        val client = WorkspaceClient()
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val room = workspaceRoom("!review:example.org", "Review")
        val initialRoot = ConversationMessage("ch-root", "\$root", "@mira:example.org", "Mira Chen", "Plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "MC", 0)
        assertFalse("Waiting placeholder must not trigger pagination before a conversation attaches",
            OpenChannel(room, threadRoot = "\$root", root = initialRoot).waiting().hasMore)

        // Open thread at an old target $old, receive it, go back, then reopen normally.
        workspace.open(room, threadRoot = "\$root", at = "\$old", root = initialRoot, openedWith = 3)
        val conv = workspace.selected.first { it?.threadRoot == "\$root" && it.conversation != null }!!.conversation!!
        client.emit(listOf(TimelineDiff.PushBack(conversationItem("r-old", "\$old", "Old reply"))))
        conv.state.first { it.highlight == "\$old" }
        workspace.back()
        runCurrent()

        val editedRoot = initialRoot.copy(body = "Plan for Monday?", edited = true)
        workspace.open(room, threadRoot = "\$root", root = editedRoot, openedWith = 5, listedRoot = true)
        assertNull("Frame 1 of warm reopen must not flash the previous jump highlight",
            workspace.selected.value?.conversation?.state?.value?.highlight)
        runCurrent()
        client.emit(listOf(TimelineDiff.PushBack(conversationItem("r-new", "\$new", "New reply"))))
        val afterReply = conv.state.first { it.rows.filterIsInstance<ConversationMessage>().any { m -> m.eventId == "\$new" } }
        assertNull("A subsequent reply must never restore the old jump highlight", afterReply.highlight)
        assertEquals("Warm reopen updates the root preview and reply count", "Plan for Monday?",
            afterReply.rows.filterIsInstance<ConversationMessage>().first().body)
        assertEquals(5, afterReply.replies)

        // Switching directly to a warm thread keeps all four other recent timelines instead of evicting an extra one.
        val threads = listOf("\$b", "\$c", "\$d", "\$e", "\$a")
        val kept = mutableMapOf<String, MatrixConversation>()
        for (id in threads) {
            workspace.open(room, threadRoot = id)
            kept[id] = workspace.selected.first { it?.threadRoot == id && it.composer != null }!!.conversation!!
        }
        workspace.open(room, threadRoot = "\$b")
        assertSame(kept["\$b"], workspace.selected.first { it?.threadRoot == "\$b" && it.composer != null }!!.conversation)
        workspace.open(room, threadRoot = "\$c")
        assertSame("Switching to B must not have evicted C from the 4-slot cache",
            kept["\$c"], workspace.selected.first { it?.threadRoot == "\$c" && it.composer != null }!!.conversation)
        workspace.close()
    }

    @Test fun warmingTopRoomsPreloadsRecentTimelinesForInstantFirstOpenAndYieldsToSelection() = runTest {
        val gate = CompletableDeferred<Unit>()
        val betaStarted = CompletableDeferred<Unit>()
        val slowStarted = CompletableDeferred<Unit>()
        val started = java.util.concurrent.CopyOnWriteArrayList<String>()
        val client = WorkspaceClient(beforeTimeline = { id ->
            started += id
            if (id == "!beta:example.org") betaStarted.complete(Unit)
            if (id == "!slow:example.org") {
                slowStarted.complete(Unit)
                gate.await()
            }
        })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val beta = workspaceRoom("!beta:example.org", "Beta")
        val gamma = workspaceRoom("!gamma:example.org", "Gamma")

        workspace.warm(listOf(alpha.id, beta.id, alpha.id))
        betaStarted.await()
        assertEquals(listOf(alpha.id, beta.id), started.toList())

        // First open of a warmed room attaches its live conversation synchronously on frame 0 without rebuilding it.
        workspace.open(alpha)
        val instant = workspace.selected.value?.conversation
        assertNotNull("Warmed room must attach a live conversation on frame 0", instant)
        workspace.selected.first { it?.room == alpha && it.composer != null }
        assertSame(instant, workspace.selected.value?.conversation)
        assertEquals("Opening a warmed room must not build a second timeline", listOf(alpha.id, beta.id), started.toList())

        // Warming yields immediately and cancels/closes abandoned in-flight warmups when the reader opens another room.
        workspace.back()
        workspace.selected.first { it == null }
        runCurrent()
        workspace.warm(listOf("!slow:example.org", gamma.id))
        slowStarted.await()
        val slowHandle = client.handles.last { it.id() == "!slow:example.org" }
        assertFalse("Sequential warm must not start gamma while slow is pending", started.contains(gamma.id))
        workspace.open(gamma)
        workspace.selected.first { it?.room == gamma && it.composer != null }
        assertEquals(gamma, workspace.selected.value?.room)
        runCurrent()
        assertTrue("Opening another room must tear down the abandoned in-flight warmup immediately", slowHandle.uniffiIsDestroyed)
        gate.complete(Unit)
        runCurrent()

        workspace.close()
        assertTrue("Closing the workspace destroys all warmed room handles", client.handles.all { it.uniffiIsDestroyed })
    }

    // capability: conversation.unread-line
    @Test fun anUnreadRoomLoadedAheadShowsWhereItsUnreadMessagesStartFromItsFirstFrame() = runTest {
        var gate: CompletableDeferred<Unit>? = null
        val client = WorkspaceClient(beforeTimeline = { gate?.await() })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha").copy(unread = UnreadBadge.Bold, resumeAt = "\$m5")
        workspace.warm(listOf(alpha.id))
        runCurrent()
        client.emit(listOf(TimelineDiff.Reset((1..5).map { conversationItem("m$it", "\$m$it", "Message $it") } + readMarker() +
            (6..45).map { conversationItem("m$it", "\$m$it", "Message $it") })))
        runCurrent()

        val openGate = CompletableDeferred<Unit>()
        gate = openGate
        workspace.open(alpha)
        val waiting = requireNotNull(workspace.selected.value).waiting()
        runCurrent()
        for (state in listOf(waiting, requireNotNull(workspace.selected.value?.conversation).state.value)) {
            assertTrue("Still what was loaded ahead", state.preview)
            assertEquals("\$m6", state.firstUnread)
            assertTrue(state.startsAtUnread)
            assertTrue("Its rows reach back to it", state.rows.any { (it as? ConversationMessage)?.eventId == "\$m6" })
        }
        openGate.complete(Unit)
        workspace.close()
    }

    // capability: conversation.unread-line
    @Test fun rowsKeptFromAnEarlierVisitOpenAtWhatIsUnreadNowAndNotAtThatVisitsLine() = runTest {
        var gate: CompletableDeferred<Unit>? = null
        val client = WorkspaceClient(beforeTimeline = { gate?.await() })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        workspace.open(alpha)
        val first = workspace.selected.first { it?.room?.id == alpha.id && it.conversation != null }!!.conversation!!
        first.state.first { !it.loading }
        client.emit(listOf(TimelineDiff.Reset((1..20).map { conversationItem("m$it", "\$m$it", "Message $it") } + readMarker() +
            (21..35).map { conversationItem("m$it", "\$m$it", "Message $it") })))
        first.state.first { it.firstUnread == "\$m21" }
        // Pushes it out of the conversations kept live, so only its rows are left.
        for (i in 1..11) {
            val other = workspaceRoom("!other$i:example.org", "Other $i")
            workspace.open(other)
            workspace.selected.first { it?.room?.id == other.id && it.composer != null }
        }
        workspace.back()
        runCurrent()

        val openGate = CompletableDeferred<Unit>()
        gate = openGate
        for ((read, unread) in listOf("\$m33" to "\$m34", "\$m35" to null)) {
            workspace.open(alpha.copy(unread = UnreadBadge.Bold, resumeAt = read))
            val waiting = requireNotNull(workspace.selected.value).waiting()
            assertEquals("Read through $read", unread, waiting.firstUnread)
            assertEquals("Message 35", (waiting.rows.last() as ConversationMessage).body)
        }
        openGate.complete(Unit)
        workspace.close()
    }

    @Test fun warmingASparseRoomBackPaginatesOnePageSoFirstOpenIsNotBlank() = runTest {
        val paged = java.util.concurrent.CopyOnWriteArrayList<String>()
        val betaStarted = CompletableDeferred<Unit>()
        val client = WorkspaceClient(
            beforeTimeline = { id -> if (id == "!beta:example.org") betaStarted.complete(Unit) },
            onPaginate = { id -> paged += id },
        )
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")
        val beta = workspaceRoom("!beta:example.org", "Beta")

        workspace.warm(listOf(alpha.id, beta.id))
        // Once beta starts warming, alpha has finished both initial timeline load and its sparse-room history page.
        betaStarted.await()
        assertEquals(listOf(alpha.id), paged.toList())

        // Opening alpha attaches the warmed, already-paginated conversation synchronously on frame 0.
        workspace.open(alpha)
        val instant = workspace.selected.value?.conversation
        assertNotNull("Warmed sparse room must attach on frame 0 after pre-paginating", instant)
        workspace.close()
    }

    @Test fun tappingAnInflightWarmingChannelReusesItWithoutRestarting() = runTest {
        val gate = CompletableDeferred<Unit>()
        val started = CompletableDeferred<Unit>()
        var opens = 0
        val client = WorkspaceClient(beforeTimeline = { id ->
            if (id == "!alpha:example.org") {
                opens++
                started.complete(Unit)
                gate.await()
            }
        })
        val workspace = MatrixWorkspace(backgroundScope, client, StandardTestDispatcher(testScheduler))
        val alpha = workspaceRoom("!alpha:example.org", "Alpha")

        workspace.warm(listOf(alpha.id))
        started.await()

        // Tap alpha while its warmed timeline is still loading: it must be promoted and reused, not torn down.
        workspace.open(alpha)
        val promoted = workspace.selected.value?.conversation
        assertNotNull("In-flight warmed channel must attach immediately on tap", promoted)
        runCurrent()
        gate.complete(Unit)
        val settled = workspace.selected.first { it?.composer != null }
        assertSame("Worker must reuse the promoted warming conversation instead of restarting", promoted, settled?.conversation)
        assertEquals("Timeline must only be opened once", 1, opens)
        workspace.close()
    }
}

private class WorkspaceClient(private val threadRoots: Map<String, String> = emptyMap(),
    private val beforeTimeline: suspend (String) -> Unit = {},
    private val onPaginate: (String) -> Unit = {},
    private val beforeSave: suspend () -> Unit = {}) : Client(NoHandle) {
    private val drafts = mutableMapOf<String, ComposerDraft>()
    val handles = mutableListOf<Room>()
    val timelines = mutableListOf<Timeline>()
    val focuses = mutableListOf<TimelineFocus>()
    var failSaves = false
    var failLoads = false
    /** Holds an event asked for back until it completes, as a slow server does. */
    var eventReady: CompletableDeferred<Unit>? = null
    val eventAsked = CompletableDeferred<Unit>()
    val eventGivenUp = CompletableDeferred<Unit>()
    private val listeners = java.util.concurrent.CopyOnWriteArrayList<TimelineListener>()
    fun emit(diff: List<TimelineDiff>) = listeners.forEach { it.onUpdate(diff) }
    private val queueListeners =java.util.concurrent.CopyOnWriteArrayList<SendQueueListener>()
    /** Tells whoever follows a room's send queue about [update]. */
    fun queue(update: RoomSendQueueUpdate) = queueListeners.forEach { it.onUpdate(update) }
    /** The content of events sent straight to a room, past its send queue. */
    val raw = kotlinx.coroutines.channels.Channel<String>(kotlinx.coroutines.channels.Channel.UNLIMITED)
    /** The files handed to a room's send queue. */
    val files = kotlinx.coroutines.channels.Channel<String>(kotlinx.coroutines.channels.Channel.UNLIMITED)
    override suspend fun getRecentEmojis(): List<RecentEmoji> = emptyList()
    override fun getRoom(roomId: String): Room = object : Room(NoHandle) {
        override fun id(): String = roomId
        override fun ownUserId(): String = "@me:example.org"
        override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
            beforeTimeline(roomId)
            focuses += configuration.focus
            return object : Timeline(NoHandle) {
                override suspend fun addListener(listener: TimelineListener): TaskHandle {
                    listeners += listener
                    listener.onUpdate(listOf(TimelineDiff.Reset(emptyList())))
                    return object : TaskHandle(NoHandle) { override fun cancel() { listeners -= listener } }
                }
                override suspend fun paginateBackwards(numEvents: UShort): Boolean {
                    onPaginate(roomId)
                    return true
                }
                override fun createMessageContent(msgType: MessageType): RoomMessageEventContentWithoutRelation =
                    object : RoomMessageEventContentWithoutRelation(NoHandle) {
                        override fun withMentions(mentions: Mentions): RoomMessageEventContentWithoutRelation = this
                    }
                override suspend fun send(msg: RoomMessageEventContentWithoutRelation): SendHandle = object : SendHandle(NoHandle) {
                    override fun transactionId(): String = "txn"
                }
                override fun sendAttachment(params: UploadParameters, attachment: AttachmentKind): SendAttachmentJoinHandle {
                    check(!uniffiIsDestroyed) { "Timeline object has already been destroyed" }
                    files.trySend((params.source as UploadSource.File).filename)
                    return object : SendAttachmentJoinHandle(NoHandle) { override suspend fun join() = Unit }
                }
            }.also { timelines += it }
        }
        override suspend fun loadComposerDraft(threadRoot: String?): ComposerDraft? {
            check(!failLoads) { "Draft store busy" }
            return drafts["$roomId $threadRoot"]
        }
        override suspend fun saveComposerDraft(draft: ComposerDraft, threadRoot: String?) {
            beforeSave()
            check(!failSaves) { "Storage is unavailable" }
            check(!uniffiIsDestroyed) { "The room was closed before its draft was saved" }
            drafts["$roomId $threadRoot"] = draft
        }
        override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
            eventAsked.complete(Unit)
            try { eventReady?.await() } catch (cancelled: CancellationException) { eventGivenUp.complete(Unit); throw cancelled }
            return object : TimelineEvent(NoHandle) { override fun threadRootEventId(): String? = threadRoots[eventId] }
        }
        override suspend fun clearComposerDraft(threadRoot: String?) { drafts.remove("$roomId $threadRoot") }
        override suspend fun subscribeToSendQueueUpdates(listener: SendQueueListener): TaskHandle {
            queueListeners += listener
            return object : TaskHandle(NoHandle) { override fun cancel() { queueListeners -= listener } }
        }
        override fun membership() = org.matrix.rustcomponents.sdk.Membership.JOINED
        override suspend fun sendRaw(eventType: String, content: String): String {
            // As the bindings refuse a call on a closed room.
            check(!uniffiIsDestroyed) { "Room object has already been destroyed" }
            raw.send(content)
            return "\$raw"
        }
    }.also(handles::add)
}

private fun workspaceRoom(id: String, name: String) = RoomSummary(
    id = id, name = name, direct = false, topic = "", unread = UnreadBadge.None,
    initials = name.take(1), colorIndex = 0,
)
