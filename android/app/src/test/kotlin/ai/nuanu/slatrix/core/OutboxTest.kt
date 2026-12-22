package ai.nuanu.slatrix.core

import android.app.Application
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonParser
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.AttachmentKind
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.ClientException
import org.matrix.rustcomponents.sdk.ErrorKind
import org.matrix.rustcomponents.sdk.Membership
import org.matrix.rustcomponents.sdk.Mentions
import org.matrix.rustcomponents.sdk.MessageLikeEventContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.NoHandle
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.RoomMessageEventContentWithoutRelation
import org.matrix.rustcomponents.sdk.RoomSendQueueUpdate
import org.matrix.rustcomponents.sdk.SendAttachmentJoinHandle
import org.matrix.rustcomponents.sdk.SendHandle
import org.matrix.rustcomponents.sdk.SendQueueListener
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.TextMessageContent
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineDiff
import org.matrix.rustcomponents.sdk.TimelineEvent
import org.matrix.rustcomponents.sdk.TimelineEventContent
import org.matrix.rustcomponents.sdk.TimelineListener
import org.matrix.rustcomponents.sdk.UploadParameters
import org.matrix.rustcomponents.sdk.UploadSource
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class OutboxTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val me = "@me:example.org"
    private val TestScope.work get() = StandardTestDispatcher(testScheduler)
    /** One run of the app; cancelling it is the process ending. */
    private fun TestScope.process() = CoroutineScope(backgroundScope.coroutineContext + Job(backgroundScope.coroutineContext.job))
    private fun TestScope.outbox() = Outbox(context, work = work)
    private fun TestScope.reopen(outbox: Outbox, room: Room, userId: String = me,
        connection: MutableStateFlow<ConnectionState> = MutableStateFlow(ConnectionState.Connected)) = outbox.resume(backgroundScope,
        object : Client(NoHandle) { override fun getRoom(roomId: String): Room? = room.takeIf { it.id() == roomId } },
        userId, MutableStateFlow(RoomListState()), connection)

    // capability: composer.attachments
    @Test fun filesPickedBeforeTheAppClosedGoOutInTheirOrderOnceItOpensAgainForTheirAccountAlone() = runTest {
        val sources = listOf("a.txt", "b.txt", "c.txt").map { File(context.filesDir, it).apply { writeText(name) } }
        val process = process()
        val outbox = outbox()
        // The connection is too slow to open anything, so the first is copied and the rest wait behind it.
        val slow = QueueRoom(opens = false)
        MatrixConversation(process, slow, outbox = outbox, work = work).attach(sources.take(2).map(Uri::fromFile))
        runCurrent()
        MatrixConversation(process, slow, threadRoot = "\$root", outbox = outbox, work = work).attach(listOf(Uri.fromFile(sources[2])))
        repeat(3) { slow.opening.receive() }
        process.cancel()
        runCurrent()
        // The picker's permission ends with the app, so what was copied goes from its copy.
        sources[0].delete()

        val next = outbox()
        val room = QueueRoom()
        reopen(next, room, userId = "@someone-else:example.org").join()
        assertTrue(room.files.isEmpty)
        reopen(next, room)
        assertEquals(listOf("a.txt" to null, "b.txt" to null, "c.txt" to "\$root"), List(3) { room.files.receive() })
        next.waits.first { !it }
        assertEquals("Each goes once", emptyList<PickedFile>(), outbox().picks(me))
    }

    // capability: composer.attachments
    @Test fun aFilePickedLaterWaitsForTheOnesBeforeItInItsRoom() = runTest {
        val outbox = outbox()
        val room = QueueRoom()
        val copied = CompletableDeferred<Unit>()
        val channel = MatrixConversation(backgroundScope, room, outbox = outbox, work = work)
        val thread = MatrixConversation(backgroundScope, room, threadRoot = "\$root", outbox = outbox, work = work)
        channel.sendAttachments(listOf({ copied.await(); file("film.txt") }))
        runCurrent()
        thread.sendAttachments(listOf({ file("note.txt") }))
        runCurrent()
        assertTrue(room.files.isEmpty)
        copied.complete(Unit)
        assertEquals(listOf("film.txt" to null, "note.txt" to "\$root"), List(2) { room.files.receive() })
    }

    // capability: composer.attachments
    @Test fun aFileStillBeingCopiedGoesOutWhenOnlyTheScreenCloses() = runTest {
        val outbox = outbox()
        val room = QueueRoom()
        val client = object : Client(NoHandle) {}
        val screen = process()
        val copied = CompletableDeferred<Unit>()
        MatrixConversation(screen, room, outbox = outbox, sends = outbox.session(client), work = work)
            .sendAttachments(listOf({ copied.await(); file("film.txt") }))
        runCurrent()
        screen.cancel()
        runCurrent()
        copied.complete(Unit)
        assertEquals("film.txt" to null, room.files.receive())
        outbox.session(null)
    }

    // capability: thread.send-to-channel
    @Test fun aThreadReplysCopyStillReachesTheChannelWhenTheAppClosesBeforeItGoes() = runTest {
        for (replySent in listOf(false, true)) {
            val process = process()
            val before = QueueRoom(copies = false)
            val conversation = MatrixConversation(process, before, threadRoot = "\$root", outbox = outbox(), work = work)
            assertTrue(conversation.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = true)))
            if (replySent) {
                before.queue(RoomSendQueueUpdate.SentEvent("txn", "\$reply"))
                before.copying.receive()
            }
            process.cancel()
            runCurrent()

            val room = QueueRoom(queued = listOf("txn").filterNot { replySent })
            val resumed = reopen(outbox(), room)
            if (!replySent) {
                runCurrent()
                assertTrue("Not before the reply it quotes", room.raw.isEmpty)
                room.queue(RoomSendQueueUpdate.SentEvent("txn", "\$reply"))
            }
            val copy = JsonParser.parseString(room.raw.receive()).asJsonObject
            assertEquals("On it", copy["body"].asString)
            assertEquals("\$reply", copy["m.relates_to"].asJsonObject["m.in_reply_to"].asJsonObject["event_id"].asString)
            resumed.join()
            assertEquals(emptyList<OwedCopy>(), outbox().copies.owed(me))
        }
    }

    // capability: thread.send-to-channel
    @Test fun aReplyDeletedBeforeItWentOwesTheChannelNothing() = runTest {
        outbox().copies.owe(me, OwedCopy("!team:example.org", "txn"))
        val room = QueueRoom(queued = listOf("another"))
        reopen(outbox(), room).join()
        assertTrue(room.raw.isEmpty)
        assertEquals(emptyList<OwedCopy>(), outbox().copies.owed(me))
    }

    // capability: thread.send-to-channel
    @Test fun aBackgroundRunSendsAnOwedCopyWithoutAConnectionAndWaitsForOneOnlyWhenThatFails() = runTest {
        for (fails in listOf(false, true)) {
            outbox().copies.owe(me, OwedCopy("!team:example.org", "txn", "\$reply"))
            val connection = MutableStateFlow<ConnectionState>(ConnectionState.Paused)
            val outbox = outbox()
            val room = QueueRoom(failures = if (fails) 1 else 0)
            reopen(outbox, room, connection = connection)
            assertTrue("The run stays until it was tried", outbox.waits.first())
            outbox.waits.first { !it }
            runCurrent()
            assertEquals(fails, room.raw.isEmpty)
            connection.value = ConnectionState.Connected
            room.raw.receive()
            runCurrent()
            assertEquals(emptyList<OwedCopy>(), outbox().copies.owed(me))
        }
    }

    // capability: thread.send-to-channel
    @Test fun aLiveCopyWithoutAnAnswerGoesOnceTheConnectionIsBackAndARefusedOneEndsAndIsSaid() = runTest {
        val refusal = ClientException.MatrixApi(ErrorKind.Forbidden, "M_FORBIDDEN", "", null)
        for (refused in listOf(false, true)) {
            val outbox = outbox()
            val connection = MutableStateFlow(ConnectionState.Connected)
            val room = QueueRoom(failures = if (refused) 0 else 1, refusal = refusal.takeIf { refused })
            reopen(outbox, room, connection = connection)
            val conversation = MatrixConversation(backgroundScope, room, threadRoot = "\$root", outbox = outbox, work = work)
            assertTrue(conversation.send(ComposerMessage("On it", null, emptyList(), false, alsoToChannel = true)))
            room.queue(RoomSendQueueUpdate.SentEvent("txn", "\$reply"))
            runCurrent()
            assertTrue(room.raw.isEmpty)
            assertEquals(refused, conversation.state.value.notice != null)
            assertEquals(refused, outbox().copies.owed(me).isEmpty())
            if (!refused) {
                connection.value = ConnectionState.Offline
                runCurrent()
                connection.value = ConnectionState.Connected
                assertTrue(room.raw.receive().contains("On it"))
            }
            conversation.close()
        }
    }

    // capability: thread.send-to-channel
    @Test fun aCopyOwedToARoomYouLeftEnds() = runTest {
        outbox().copies.owe(me, OwedCopy("!team:example.org", "txn", "\$reply"))
        val room = QueueRoom(membership = Membership.LEFT)
        reopen(outbox(), room).join()
        assertTrue(room.raw.isEmpty)
        assertEquals(emptyList<OwedCopy>(), outbox().copies.owed(me))
    }

    // capability: composer.attachments
    @Test fun aRestoredFileThatCouldNotBeWrittenIsTriedAgainAndOneThatIsGoneIsDropped() = runTest {
        val source = File(context.filesDir, "a.txt").apply { writeText("a") }
        val pick = outbox().pick(me, "!team:example.org", null, listOf(Uri.fromFile(source), Uri.fromFile(File(context.filesDir, "gone.txt")))).first()
        // Something in the way of the copy, as a full disk would be.
        val inTheWay = File(pick.folder, "a.txt/full").apply { mkdirs() }
        reopen(outbox(), QueueRoom()).join()
        assertEquals(listOf(pick.folder), outbox().picks(me).map { it.folder })
        inTheWay.parentFile!!.deleteRecursively()
        val room = QueueRoom()
        reopen(outbox(), room).join()
        assertEquals("a.txt" to null, room.files.receive())
    }

    // capability: composer.attachments
    @Test fun aFileThatCouldNotBeWrittenWhileItsConversationIsOpenDoesNotGoLater() = runTest {
        val source = File(context.filesDir, "a.txt").apply { writeText("a") }
        val outbox = outbox()
        val room = QueueRoom()
        val held = CompletableDeferred<Unit>()
        val conversation = MatrixConversation(backgroundScope, room, outbox = outbox, work = work)
        conversation.sendAttachments(listOf({ held.await(); file("film.txt") }))
        conversation.attach(listOf(Uri.fromFile(source)))
        runCurrent()
        // Something in the way of the copy, as a full disk would be.
        File(outbox.picks(me).single().folder, "a.txt/full").mkdirs()
        held.complete(Unit)
        assertEquals("Couldn’t send this file.", conversation.state.first { it.notice != null }.notice)
        assertEquals(emptyList<PickedFile>(), outbox().picks(me))
    }

    // capability: conversation.jump-to-message
    @Test fun pickingAFileGivesUpAJumpStillLoading() = runTest {
        val source = File(context.filesDir, "a.txt").apply { writeText("a") }
        val live = ConversationTimeline(listOf(conversationItem("new", "\$new", "Latest")))
        val room = JumpRoom(live, ConversationTimeline(listOf(conversationItem("old", "\$old", "Earlier")))).apply { aroundReady = CompletableDeferred() }
        val conversation = MatrixConversation(backgroundScope, room, outbox = outbox(), work = work)
        conversation.state.first { !it.loading }
        val seen = mutableListOf<ConversationState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { conversation.state.collect { seen += it } }
        conversation.goTo("\$old")
        runCurrent()
        conversation.attach(listOf(Uri.fromFile(source)))
        // The connection is back before the file has been copied.
        checkNotNull(room.aroundReady).complete(Unit)
        advanceUntilIdle()
        assertTrue(seen.none { it.focused })
        conversation.close()
    }

    // capability: thread.send-to-channel
    @Test fun aDamagedLineLeavesTheOtherCopies() = runTest {
        outbox().copies.owe(me, OwedCopy("!team:example.org", "txn", "\$reply"))
        val saved = Outbox.directory(context).walk().single { it.isFile }
        saved.writeText("!team:exa\n\n" + saved.readText())
        val room = QueueRoom()
        reopen(outbox(), room).join()
        assertTrue(room.raw.receive().contains("On it"))
    }

    // capability: composer.attachments
    @Test fun aBatchThatCannotBeRecordedLeavesNothingToSendLater() = runTest {
        val outbox = outbox()
        val uri = Uri.fromFile(File(context.filesDir, "a.txt"))
        val first = outbox.pick(me, "!team:example.org", null, listOf(uri)).single()
        // Something in the way of the second file's folder.
        File(first.folder.parentFile, "3").writeText("")
        assertTrue(runCatching { outbox.pick(me, "!team:example.org", null, listOf(uri, uri)) }.isFailure)
        assertEquals(listOf(first.folder), outbox().picks(me).map { it.folder })
    }

    // capability: composer.attachments
    @Test fun twoPicksOfOneFileShareItsPermission() = runTest {
        val uri = Uri.parse("content://com.example.files/plan.txt")
        org.robolectric.Shadows.shadowOf(context.contentResolver).registerInputStream(uri, "plan".byteInputStream())
        val outbox = outbox()
        val picks = outbox.pick(me, "!team:example.org", null, listOf(uri, uri))
        outbox.prepare(picks.first())
        assertEquals(listOf(uri), context.contentResolver.persistedUriPermissions.map { it.uri })
    }

    // capability: composer.attachments
    @Test fun onlyFilesStillToBeReadKeepTheirPermission() = runTest {
        val resolver = context.contentResolver
        val (waiting, left) = listOf("waiting", "left").map { Uri.parse("content://com.example.files/$it") }
        val outbox = outbox()
        for (uri in listOf(waiting, left)) resolver.takePersistableUriPermission(uri, android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
        outbox.pick(me, "!elsewhere:example.org", null, listOf(waiting))
        reopen(outbox(), QueueRoom())
        assertEquals(listOf(waiting), resolver.persistedUriPermissions.map { it.uri })
    }

    private fun file(name: String) = OutgoingAttachment("/cache/1/$name", name, "text/plain", 1, null, null)

    private inner class QueueRoom(private val opens: Boolean = true, private val copies: Boolean = true,
        private val queued: List<String> = emptyList(), private var failures: Int = 0,
        private val membership: Membership = Membership.JOINED, private val refusal: Exception? = null) : Room(NoHandle) {
        val opening = Channel<Unit>(Channel.UNLIMITED)
        /** Files handed to the send queue, with the thread each goes to. */
        val files = Channel<Pair<String, String?>>(Channel.UNLIMITED)
        val copying = Channel<Unit>(Channel.UNLIMITED)
        val raw = Channel<String>(Channel.UNLIMITED)
        private val listeners = java.util.concurrent.CopyOnWriteArrayList<SendQueueListener>()
        fun queue(update: RoomSendQueueUpdate) = listeners.forEach { it.onUpdate(update) }
        override fun id() = "!team:example.org"
        override fun ownUserId() = me
        override suspend fun subscribeToSendQueueUpdates(listener: SendQueueListener): TaskHandle {
            queued.forEach { listener.onUpdate(RoomSendQueueUpdate.NewLocalEvent(it)) }
            listeners += listener
            return object : TaskHandle(NoHandle) { override fun cancel() { listeners -= listener } }
        }
        override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = object : TimelineEvent(NoHandle) {
            override fun content() = TimelineEventContent.MessageLike(
                MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("On it", null)), null))
        }
        override fun membership() = membership
        override suspend fun sendRaw(eventType: String, content: String): String {
            if (failures-- > 0) error("offline")
            refusal?.let { throw it }
            copying.send(Unit)
            if (!copies) awaitCancellation()
            raw.send(content)
            return "\$copy"
        }
        override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
            opening.send(Unit)
            if (!opens) awaitCancellation()
            return object : Timeline(NoHandle) {
                override suspend fun addListener(listener: TimelineListener): TaskHandle {
                    listener.onUpdate(listOf(TimelineDiff.Reset(emptyList())))
                    return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
                }
                override suspend fun paginateBackwards(numEvents: UShort) = true
                override suspend fun fetchMembers() = Unit
                override fun createMessageContent(msgType: MessageType): RoomMessageEventContentWithoutRelation =
                    object : RoomMessageEventContentWithoutRelation(NoHandle) { override fun withMentions(mentions: Mentions) = this }
                override suspend fun send(msg: RoomMessageEventContentWithoutRelation): SendHandle =
                    object : SendHandle(NoHandle) { override fun transactionId() = "txn" }
                override fun sendAttachment(params: UploadParameters, attachment: AttachmentKind): SendAttachmentJoinHandle {
                    val thread = params.extraContentJson?.let { JsonParser.parseString(it).asJsonObject["m.relates_to"].asJsonObject["event_id"].asString }
                    files.trySend(File((params.source as UploadSource.File).filename).name to thread)
                    return object : SendAttachmentJoinHandle(NoHandle) { override suspend fun join() = Unit }
                }
            }
        }
    }
}
