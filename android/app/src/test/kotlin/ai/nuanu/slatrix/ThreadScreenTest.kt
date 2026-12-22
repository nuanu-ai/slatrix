package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.core.MessageThread
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.MatrixThreadFeed
import ai.nuanu.slatrix.core.MatrixWorkspace
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.core.conversationItem
import ai.nuanu.slatrix.core.waiting
import ai.nuanu.slatrix.ui.account.ThreadsFeed
import ai.nuanu.slatrix.ui.account.ComposerActions
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assert
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.focus.FocusManager
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.unit.dp
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isToggleable
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.ComposerDraft
import org.matrix.rustcomponents.sdk.MessageContent
import org.matrix.rustcomponents.sdk.MessageType
import org.matrix.rustcomponents.sdk.MsgLikeContent
import org.matrix.rustcomponents.sdk.MsgLikeKind
import org.matrix.rustcomponents.sdk.NoHandle
import org.matrix.rustcomponents.sdk.ProfileDetails
import org.matrix.rustcomponents.sdk.Receipt
import org.matrix.rustcomponents.sdk.ReceiptThread
import org.matrix.rustcomponents.sdk.ReceiptType
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.SendQueueListener
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.TextMessageContent
import org.matrix.rustcomponents.sdk.ThreadListEntriesListener
import org.matrix.rustcomponents.sdk.ThreadListItem
import org.matrix.rustcomponents.sdk.ThreadListItemEvent
import org.matrix.rustcomponents.sdk.ThreadListService
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineDiff
import org.matrix.rustcomponents.sdk.TimelineItemContent
import org.matrix.rustcomponents.sdk.TimelineListener
import org.matrix.rustcomponents.sdk.UserReceipt
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class ThreadScreenTest {
    @get:Rule val compose = createComposeRule()
    private val work = TestCoroutineScheduler()

    /** Runs what the conversation does off the main thread, here, so a busy machine can't hold it up. */
    private fun settle(ready: () -> Boolean) = compose.waitUntil(5_000) { work.runCurrent(); compose.waitForIdle(); ready() }

    // capability: thread.reply
    @Test fun aThreadShowsItsRootAboveItsRepliesAndRepliesFromItsOwnComposer() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val rows = listOf(message("root", "Ship on Friday?", 0), message("a", "Yes, after QA", 1), message("b", "Agreed", 30))
        val draft = mutableStateOf(ComposerState(loading = false))
        var sent: String? = null
        var back = false
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(rows, loading = false, hasMore = false, replies = 5), draft.value,
                    { draft.value = draft.value.copy(text = it) }, { sent = draft.value.text }, { back = true },
                    {}, {}, {}, {}, {}, threadRoot = "\$root")
            }
        }

        compose.onNodeWithText("Thread").assertExists()
        compose.onNodeWithText("#design").assertExists()
        compose.onNodeWithText("5 replies").assertExists()
        compose.onNodeWithText("This is the very beginning", substring = true).assertDoesNotExist()
        val root = compose.onNodeWithText("Ship on Friday?").getUnclippedBoundsInRoot()
        val reply = compose.onNodeWithText("Yes, after QA").getUnclippedBoundsInRoot()
        assertTrue("The root tops the thread", root.bottom <= reply.top)

        compose.onNodeWithContentDescription("Add a reply").performTextReplacement("Shipping it")
        compose.onNodeWithContentDescription("Send message").performClick()
        compose.runOnIdle { assertEquals("Shipping it", sent) }
        compose.onNodeWithContentDescription("Back").performClick()
        compose.runOnIdle { assertTrue(back) }
    }

    // capability: thread.open
    @Test fun aThreadOpenedFromThreadsShowsItsRootAtOnceInTheRowItKeeps() {
        val design = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val client = ThreadClient()
        // On the main thread, which the screen recomposes on; what the conversation does off it runs in settle.
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        try {
            val threads = runBlocking { MatrixThreadFeed(scope, client, "@me:example.org", listOf(design)).state.first { !it.loading } }
            val workspace = MatrixWorkspace(scope, client, StandardTestDispatcher(work))
            compose.setContent {
                SlatrixTheme {
                    val open = workspace.selected.collectAsState().value
                    if (open == null) ThreadsFeed(threads) { workspace.open(design, it) }
                    else LiveChannelScreen(open.room, open.conversation?.state?.collectAsState()?.value ?: open.waiting(),
                        ComposerState(loading = false), {}, {}, {}, { open.conversation?.loadOlder() }, {}, {}, {}, {},
                        threadRoot = open.threadRoot)
                }
            }
            // The bubble's text, apart from the row's merged semantics.
            fun bounds(text: String) = compose.onNodeWithText(text, useUnmergedTree = true).getUnclippedBoundsInRoot()

            compose.onNodeWithText("Ship on Friday?").performClick()
            compose.onNodeWithText("Thread").assertExists()
            val root = bounds("Ship on Friday?")
            compose.onNodeWithText("5 replies").assertExists()
            settle { client.pageStarted.isCompleted }
            assertEquals("Held at its first page, the thread still shows its root", root, bounds("Ship on Friday?"))
            compose.onNodeWithText("5 replies").assertExists()

            client.page.complete(Unit)
            settle { compose.onAllNodesWithText("Reply 1", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
            val loadedRoot = bounds("Ship on Friday?")
            assertEquals("The thread's own root keeps its horizontal layout", root.left, loadedRoot.left)
            assertTrue("The root tops the thread", loadedRoot.bottom <= bounds("Reply 1").top)
            compose.onNodeWithText("5 replies").assertExists()
        } finally {
            scope.cancel()
        }
    }

    // capability: thread.reply
    @Test fun aThreadOpenedToReplyIsReadyToTypeOnceItsDraftLoads() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val root = ConversationMessage("root", "\$root", "@sam:example.org", "Sam", "Ship on Friday?", null, 0L, MessageKind.Text,
            MessageSendState.Sent, false, "S", 0)
        val draft = mutableStateOf(ComposerState(loading = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(root), loading = false, hasMore = false), draft.value,
                    {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root", replying = true)
            }
        }
        // The field can't take the keyboard until the draft is in.
        compose.waitForIdle()
        draft.value = ComposerState(loading = false)
        compose.onNode(hasContentDescription("Add a reply") and hasSetTextAction()).assertIsFocused()
    }

    // capability: thread.reply
    @Test fun aKeyboardPutAwayInAThreadOpenedToReplyStaysAwayWhenThePhoneTurns() {
        val restoration = StateRestorationTester(compose)
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val root = ConversationMessage("root", "\$root", "@sam:example.org", "Sam", "Ship on Friday?", null, 0L, MessageKind.Text,
            MessageSendState.Sent, false, "S", 0)
        val draft = mutableStateOf(ComposerState(loading = true))
        lateinit var focus: FocusManager
        restoration.setContent {
            focus = LocalFocusManager.current
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(root), loading = false, hasMore = false), draft.value,
                    {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root", replying = true)
            }
        }
        compose.waitForIdle()
        draft.value = ComposerState(loading = false)
        val field = compose.onNode(hasContentDescription("Add a reply") and hasSetTextAction())
        field.assertIsFocused()
        compose.runOnIdle { focus.clearFocus() }
        restoration.emulateSavedInstanceStateRestore()
        field.assertIsNotFocused()
    }

    // capability: thread.send-to-channel
    @Test fun theThreadComposerOffersToAlsoSendTheReplyToItsChannel() {
        val channel = RoomSummary("!ops:example.org", "ops", false, "", UnreadBadge.None, "O", 0, isPrivate = true)
        val root = ConversationMessage("root", "\$root", "@sam:example.org", "Sam", "Ship on Friday?", null, 0L, MessageKind.Text,
            MessageSendState.Sent, false, "S", 0)
        val room = mutableStateOf(channel)
        val draft = mutableStateOf(ComposerState(loading = false))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room.value, ConversationState(listOf(root), loading = false, hasMore = false), draft.value,
                    { draft.value = draft.value.copy(text = it) }, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root",
                    composerActions = ComposerActions(onAlsoToChannel = { draft.value = draft.value.copy(alsoToChannel = it) }))
            }
        }
        compose.onNode(hasContentDescription("Add a reply") and hasSetTextAction()).performClick()

        // Slack names the channel as its header does: a private one by its lock.
        val box = compose.onNode(isToggleable())
        box.assert(hasText("Also send to") and hasText("ops") and hasContentDescription("Private channel")).assertIsOff()
        box.performClick()
        compose.runOnIdle { assertTrue(draft.value.alsoToChannel) }
        box.assertIsOn()

        room.value = channel.copy(name = "Mira", direct = true, isPrivate = false)
        compose.onNode(isToggleable()).assert(hasText("Also send as direct message"))
    }

    // capability: thread.open
    @Test fun aTallColdThreadOpensAtItsRootTopWhenRepliesArrive() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val root = message("thread-root", "Ship on Friday?", 0).copy(eventId = "\$root")
        val state = mutableStateOf(ConversationState(listOf(root), loading = true, hasMore = false, replies = 40))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    threadRoot = "\$root")
            }
        }
        compose.onNodeWithText("Ship on Friday?").assertExists()

        // When 40 replies arrive (well taller than the viewport), the thread opens at the root's top so the reader
        // starts from the root rather than being dumped at Reply 40.
        val replies = (1..40).map { message("r-$it", "Reply $it", it) }
        compose.runOnIdle {
            state.value = ConversationState(listOf(root) + replies, loading = false, hasMore = false, replies = 40)
        }
        compose.waitForIdle()
        compose.onNodeWithText("Ship on Friday?", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Reply 1", useUnmergedTree = true).assertIsDisplayed()
        val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
        val rootBounds = compose.onNodeWithText("Ship on Friday?", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Cold tall thread opens with root below header ($rootBounds vs header $headerBottom)",
            rootBounds.top >= headerBottom && rootBounds.top - headerBottom < 120.dp)
    }

    // capability: thread.reply
    @Test fun aThreadOpenedToReplyReservesItsExpandedComposerHeightBeforeDraftLoads() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val root = ConversationMessage("thread-root", "\$root", "@sam:example.org", "Sam", "Ship on Friday?", null, 0L,
            MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val draft = mutableStateOf(ComposerState(loading = true))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(root), loading = false, hasMore = false), draft.value,
                    {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root", replying = true)
            }
        }
        compose.waitForIdle()
        compose.onNode(isToggleable()).assert(hasText("Also send to") and hasText("design"))
        val before = compose.onNodeWithContentDescription("Add a reply").getUnclippedBoundsInRoot()

        draft.value = ComposerState(loading = false)
        compose.waitForIdle()
        val after = compose.onNodeWithContentDescription("Add a reply").getUnclippedBoundsInRoot()
        assertEquals("Expanded composer should not shift vertically once the draft loads", before.top, after.top)
    }

    // capability: thread.open
    @Test fun aShortThreadStartsBelowTheHeaderAndRootNeverMovesWhenRepliesArrive() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val root = message("thread-root", "Ship on Friday?", 0).copy(eventId = "\$root")
        val state = mutableStateOf(
            ConversationState(listOf(root), loading = false, hasMore = true, preview = true, replies = 2),
        )
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    threadRoot = "\$root")
            }
        }
        compose.waitForIdle()
        val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
        val before = compose.onNodeWithText("Ship on Friday?", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Short thread preview root starts below header ($before vs header $headerBottom)",
            before.top >= headerBottom && before.top - headerBottom < 120.dp)

        compose.runOnIdle {
            state.value = ConversationState(
                listOf(root, message("r-1", "Yes, ready.", 1), message("r-2", "Me too.", 2)),
                loading = false, hasMore = false, preview = false, replies = 2,
            )
        }
        compose.waitForIdle()
        val after = compose.onNodeWithText("Ship on Friday?", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Root stays put at the top when replies load (before $before, after $after)",
            kotlin.math.abs((after.top - before.top).value) < 1f)
        compose.onNodeWithText("Yes, ready.", useUnmergedTree = true).assertIsDisplayed()
    }

    // capability: thread.open
    @Test fun aMultiPageThreadWithPartialCachedTailOpensAtRootAndFirstReplyNotTheMiddle() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val rootRow = ConversationMessage("ch-root", "\$root", "@sam:example.org", "Sam", "Release plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val fakeRoom = object : Room(NoHandle) {
            override fun id(): String = room.id
            override fun ownUserId(): String = "@me:example.org"
            override suspend fun isDirect(): Boolean = false
            override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline = object : Timeline(NoHandle) {
                private var listener: TimelineListener? = null
                private val at = 1_700_000_000_000uL
                override suspend fun addListener(listener: TimelineListener): TaskHandle {
                    this.listener = listener
                    // Initial SDK Reset delivers only the newest tail (r51..r80), without the root event yet.
                    val tail = (51..80).map { conversationItem("t-$it", "\$r$it", "Reply $it", timestamp = at + it.toULong() * 60_000uL) }
                    listener.onUpdate(listOf(TimelineDiff.Reset(tail)))
                    return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
                }
                override suspend fun paginateBackwards(numEvents: UShort): Boolean {
                    val older = listOf(conversationItem("t-root", "\$root", "Release plan?", timestamp = at)) +
                        (1..50).map { conversationItem("t-$it", "\$r$it", "Reply $it", timestamp = at + it.toULong() * 60_000uL) }
                    listener?.onUpdate(older.reversed().map { TimelineDiff.PushFront(it) })
                    return true
                }
            }
        }
        val conversation = ai.nuanu.slatrix.core.MatrixConversation(scope, fakeRoom, threadRoot = "\$root", root = rootRow, openedWith = 80,
            work = StandardTestDispatcher(work))
        try {
            compose.setContent {
                SlatrixTheme {
                    val state = conversation.state.collectAsState().value
                    LiveChannelScreen(room, state, ComposerState(loading = false), {}, {}, {}, { conversation.loadOlder() },
                        {}, {}, {}, {}, threadRoot = "\$root")
                }
            }
            settle {
                compose.onAllNodesWithText("Reply 1", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
            }
            compose.waitForIdle()
            compose.onNodeWithText("Release plan?", useUnmergedTree = true).assertIsDisplayed()
            compose.onNodeWithText("Reply 1", useUnmergedTree = true).assertIsDisplayed()
            val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
            val rootBounds = compose.onNodeWithText("Release plan?", useUnmergedTree = true).getUnclippedBoundsInRoot()
            assertTrue("Multi-page thread opens at root below header ($rootBounds vs header $headerBottom)",
                rootBounds.top >= headerBottom && rootBounds.top - headerBottom < 120.dp)
        } finally {
            scope.cancel()
        }
    }

    // capability: thread.open
    @Test fun jumpingToTheFirstReplyInAThreadKeepsItVisibleBelowTheHeader() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val root = message("thread-root", "Release plan?", 0).copy(eventId = "\$root")
        val replies = (1..40).map { message("r-$it", "Reply $it", it).copy(eventId = "\$r$it") }
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(
                    room,
                    ConversationState(listOf(root) + replies, loading = false, hasMore = false, highlight = "\$r1", replies = 40),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root",
                )
            }
        }
        compose.waitForIdle()
        val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
        val replyBounds = compose.onNodeWithText("Reply 1", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Jumping to Reply 1 must not push it above the header ($replyBounds vs header $headerBottom)",
            replyBounds.top >= headerBottom)
    }

    // capability: thread.open
    @Test fun aTallThreadOpensAtItsRootTopInsteadOfDumpingAtTheBottomOfALongReply() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val root = message("thread-root", "Release plan?", 0).copy(eventId = "\$root")
        val longReply = message("r-1", (1..80).joinToString("\n") { "Step $it of the checklist" }, 1)
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(listOf(root, longReply), loading = false, hasMore = false, replies = 1),
                    ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root")
            }
        }
        compose.onNodeWithText("Release plan?", useUnmergedTree = true).assertIsDisplayed()
        val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
        val rootBounds = compose.onNodeWithText("Release plan?", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Tall thread positions root below header ($rootBounds vs header $headerBottom)",
            rootBounds.top >= headerBottom && rootBounds.top - headerBottom < 120.dp)
    }

    // capability: thread.open
    @Test fun aTallColdThreadWhoseInitialResetIsEmptyStillOpensAtRootTopOnceAutoPagedRepliesArrive() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        val rootRow = ConversationMessage("ch-root", "\$root", "@sam:example.org", "Sam", "Release plan?", null,
            1_700_000_000_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val pageStarted = CompletableDeferred<Unit>()
        val allowPage = CompletableDeferred<Unit>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val reads = mutableListOf<String>()
        val fakeRoom = object : Room(NoHandle) {
            override fun id(): String = room.id
            override fun ownUserId(): String = "@me:example.org"
            override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline = object : Timeline(NoHandle) {
                private var listener: TimelineListener? = null
                override suspend fun addListener(listener: TimelineListener): TaskHandle {
                    this.listener = listener
                    // SDK publishes an empty initial Reset before MatrixConversation auto-pages the first reply batch.
                    listener.onUpdate(listOf(TimelineDiff.Reset(emptyList())))
                    return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
                }
                override suspend fun paginateBackwards(numEvents: UShort): Boolean {
                    pageStarted.complete(Unit)
                    allowPage.await()
                    val at = 1_700_000_000_000uL
                    val items = listOf(conversationItem("t-root", "\$root", "Release plan?", timestamp = at)) +
                        (1..40).map { conversationItem("t-$it", "\$r$it", "Reply $it", timestamp = at + it.toULong() * 60_000uL) }
                    listener?.onUpdate(listOf(TimelineDiff.Reset(items)))
                    return true
                }
            }
        }
        val conversation = ai.nuanu.slatrix.core.MatrixConversation(scope, fakeRoom, threadRoot = "\$root", root = rootRow, openedWith = 40,
            work = StandardTestDispatcher(work))
        try {
            compose.setContent {
                SlatrixTheme {
                    val state = conversation.state.collectAsState().value
                    LiveChannelScreen(room, state, ComposerState(loading = false), {}, {}, {}, { conversation.loadOlder() },
                        { reads += it }, {}, {}, {}, threadRoot = "\$root")
                }
            }
            // Wait until the empty Reset has rendered root-only state and auto-pagination is blocked in flight.
            settle { pageStarted.isCompleted }
            compose.onNodeWithText("Release plan?", useUnmergedTree = true).assertIsDisplayed()

            allowPage.complete(Unit)
            settle {
                compose.onAllNodesWithText("Reply 1", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
            }
            compose.waitForIdle()
            compose.onNodeWithText("Release plan?", useUnmergedTree = true).assertIsDisplayed()
            compose.onNodeWithText("Reply 1", useUnmergedTree = true).assertIsDisplayed()
            val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
            val rootBounds = compose.onNodeWithText("Release plan?", useUnmergedTree = true).getUnclippedBoundsInRoot()
            assertTrue("Auto-paged tall thread aligns root below header ($rootBounds vs header $headerBottom)",
                rootBounds.top >= headerBottom && rootBounds.top - headerBottom < 120.dp)
            assertTrue("Opening at root top must not prematurely mark newest Reply 40 read: $reads", "\$r40" !in reads)
        } finally {
            scope.cancel()
        }
    }

    // capability: thread.open
    @Test fun aTallThreadRootInPreviewStartsBelowHeaderAndStaysAlignedWhenTallerLiveRootArrives() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun rootWithLines(count: Int) = ConversationMessage("thread-root", "\$root", "@sam:example.org", "Sam",
            (1..count).joinToString("\n") { "Root line $it" }, null, 1_700_000_000_000L,
            MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val state = mutableStateOf(ConversationState(listOf(rootWithLines(60)), loading = false, hasMore = true, preview = true, replies = 1))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {}, threadRoot = "\$root")
            }
        }
        compose.waitForIdle()
        compose.onNodeWithText("Root line 1", substring = true, useUnmergedTree = true).assertIsDisplayed()
        val headerBottom = compose.onNodeWithContentDescription("Back").getUnclippedBoundsInRoot().bottom
        val previewBounds = compose.onNodeWithText("Root line 1", substring = true, useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Tall preview root starts below header ($previewBounds vs header $headerBottom)",
            previewBounds.top >= headerBottom && previewBounds.top - headerBottom < 120.dp)

        // When the live batch replaces the preview with an even taller edited root plus a reply, the root top must not
        // clip behind the header due to a stale preview scroll offset.
        val reply = ConversationMessage("r-1", "\$r1", "@mira:example.org", "Mira", "Sounds good", null,
            1_700_000_060_000L, MessageKind.Text, MessageSendState.Sent, false, "M", 1)
        compose.runOnIdle {
            state.value = ConversationState(listOf(rootWithLines(90), reply), loading = false, hasMore = false, preview = false, replies = 1)
        }
        compose.waitForIdle()
        compose.onNodeWithText("Root line 1", substring = true, useUnmergedTree = true).assertIsDisplayed()
        val liveBounds = compose.onNodeWithText("Root line 1", substring = true, useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("Taller live root must stay below header ($liveBounds vs header $headerBottom)",
            liveBounds.top >= headerBottom && liveBounds.top - headerBottom < 120.dp)
    }

    // capability: thread.open
    @Test fun editingTheNewestReplyTallerAtTheBottomKeepsFollowingNewArrivals() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun message(id: String, body: String, minutes: Int) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", body,
            null, minutes * 60_000L, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val root = message("thread-root", "Release plan?", 0).copy(eventId = "\$root")
        val initialReplies = (1..30).map { message("r-$it", "Reply $it", it) }
        val state = mutableStateOf(
            ConversationState(listOf(root) + initialReplies, loading = false, hasMore = false, replies = 30),
        )
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    threadRoot = "\$root")
            }
        }
        compose.waitForIdle()
        // Scroll to the bottom of the long thread via the jump button so bottom-following becomes active.
        compose.onNodeWithContentDescription("Jump to recent messages").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("Reply 30", useUnmergedTree = true).assertIsDisplayed()

        // Edit Reply 30 taller in place, then append Reply 31: following must remain active so Reply 31 scrolls into view.
        val expanded = initialReplies.dropLast(1) + initialReplies.last().copy(
            body = (1..12).joinToString("\n") { "Expanded line $it of Reply 30" },
            edited = true,
        )
        compose.runOnIdle {
            state.value = ConversationState(listOf(root) + expanded, loading = false, hasMore = false, replies = 30)
        }
        compose.waitForIdle()
        compose.runOnIdle {
            state.value = ConversationState(
                listOf(root) + expanded + message("r-31", "Reply 31 arrived", 31),
                loading = false, hasMore = false, replies = 31,
            )
        }
        compose.waitForIdle()
        compose.onNodeWithText("Reply 31 arrived", useUnmergedTree = true).assertIsDisplayed()
    }

    // capability: message.thread-summary
    @Test fun anUnreadThreadRepliesBarReportsUnreadSemanticsWithoutChangingRowHeight() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun rootMessage(unread: Boolean) = ConversationMessage(
            "root", "\$root", "@sam:example.org", "Sam", "Ship on Friday?", null, 1_700_000_000_000L,
            MessageKind.Text, MessageSendState.Sent, false, "S", 0,
            thread = MessageThread(2, "Mira", 1_700_000_060_000L, unread = unread),
        )
        val state = mutableStateOf(ConversationState(listOf(rootMessage(unread = false)), loading = false, hasMore = false))
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onOpenReplies = { _, _ -> })
            }
        }
        compose.waitForIdle()
        val readRow = compose.onNodeWithText("2 replies")
        readRow.assert(SemanticsMatcher.keyNotDefined(SemanticsProperties.StateDescription))
        val readHeight = readRow.getUnclippedBoundsInRoot().let { it.bottom - it.top }

        compose.runOnIdle {
            state.value = ConversationState(listOf(rootMessage(unread = true)), loading = false, hasMore = false)
        }
        compose.waitForIdle()
        val unreadRow = compose.onNodeWithText("2 replies")
        unreadRow.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Unread replies"))
        val unreadHeight = unreadRow.getUnclippedBoundsInRoot().let { it.bottom - it.top }
        assertEquals("Unread indicator dot must not change the thread bar's height", readHeight, unreadHeight)
    }

    // capability: activity.open-item
    @Test fun jumpingToAHighlightedMessageFiresOnHighlightSeenOnlyOnceDecryptedAndVisible() {
        val room = RoomSummary("!design:example.org", "design", false, "", UnreadBadge.None, "D", 0)
        fun msg(kind: MessageKind, body: String) = ConversationMessage(
            "row-target", "\$target", "@sam:example.org", "Sam", body, null, 2_000L,
            kind, MessageSendState.Sent, false, "S", 0,
        )
        val state = mutableStateOf(ConversationState(
            rows = listOf(msg(MessageKind.Encrypted, "Waiting for this message")),
            loading = false, hasMore = false, focused = true, highlight = "\$target", jump = 1,
        ))
        val seen = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, state.value, ComposerState(loading = false), {}, {}, {}, {}, {}, {}, {}, {},
                    onHighlightSeen = { row -> row.eventId?.let(seen::add) })
            }
        }
        compose.waitForIdle()
        assertTrue("Undecrypted highlighted message must not fire onHighlightSeen", seen.isEmpty())

        compose.runOnIdle {
            state.value = state.value.copy(rows = listOf(msg(MessageKind.Text, "Decrypted mention")))
        }
        compose.waitForIdle()
        assertEquals(listOf("\$target"), seen)
    }
}

/** One room with a thread of five replies, whose timeline waits for [page]; the room's other calls answer nothing. */
private class ThreadClient : Client(NoHandle) {
    val page = CompletableDeferred<Unit>()
    val pageStarted = CompletableDeferred<Unit>()
    private val sam = "@sam:example.org"
    private val at = 1_700_000_000_000uL
    private val root = conversationItem("t-root", "\$root", "Ship on Friday?", sender = sam, timestamp = at)
    private val replies = (1..5).map { conversationItem("t-$it", "\$r$it", "Reply $it", timestamp = at + it.toULong() * 60_000uL) }

    override fun getRoom(roomId: String): Room = object : Room(NoHandle) {
        override fun id(): String = roomId
        override fun ownUserId(): String = "@me:example.org"
        override fun threadListService(): ThreadListService = object : ThreadListService(NoHandle) {
            override fun items(): List<ThreadListItem> = listOf(ThreadListItem(ThreadListItemEvent("\$root", at, sam,
                ProfileDetails.Ready("Sam Okafor", false, "mxc://example.org/sam", null, null), false,
                TimelineItemContent.MsgLike(MsgLikeContent(MsgLikeKind.Message(MessageContent(
                    MessageType.Text(TextMessageContent("Ship on Friday?", null)), "Ship on Friday?", false, null)), null, null, null))),
                null, 5u))
            override suspend fun paginate() = Unit
            override fun subscribeToItemsUpdates(listener: ThreadListEntriesListener): TaskHandle = NoTask()
        }
        override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt =
            UserReceipt("\$r5", Receipt(at + 300_000uL))
        override suspend fun loadComposerDraft(threadRoot: String?): ComposerDraft? = null
        override suspend fun subscribeToSendQueueUpdates(listener: SendQueueListener): TaskHandle = NoTask()
        // As the SDK does, a thread's timeline loads its first page before it opens; this one holds all five replies.
        override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
            pageStarted.complete(Unit)
            page.await()
            return object : Timeline(NoHandle) {
                override suspend fun addListener(listener: TimelineListener): TaskHandle {
                    listener.onUpdate(listOf(TimelineDiff.Reset(listOf(root) + replies)))
                    return NoTask()
                }
                override suspend fun paginateBackwards(numEvents: UShort): Boolean = true
            }
        }
    }

    private class NoTask : TaskHandle(NoHandle) { override fun cancel() = Unit }
}
