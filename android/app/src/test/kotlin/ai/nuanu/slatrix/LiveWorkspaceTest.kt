package ai.nuanu.slatrix

import org.robolectric.Shadows.shadowOf
import androidx.test.core.app.ApplicationProvider
import android.app.NotificationManager
import android.Manifest
import ai.nuanu.slatrix.core.MatrixActivity
import ai.nuanu.slatrix.core.MatrixMedia
import ai.nuanu.slatrix.core.MatrixRooms
import ai.nuanu.slatrix.core.roomInfo
import ai.nuanu.slatrix.core.MatrixWorkspace
import ai.nuanu.slatrix.core.conversationItem
import ai.nuanu.slatrix.core.Trip
import ai.nuanu.slatrix.core.counted
import ai.nuanu.slatrix.core.quotedParent
import ai.nuanu.slatrix.core.quoting
import ai.nuanu.slatrix.push.PushNotifications
import ai.nuanu.slatrix.ui.account.LiveConversation
import ai.nuanu.slatrix.ui.account.LiveHome
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Composer
import androidx.compose.runtime.CompositionTracer
import androidx.compose.runtime.InternalComposeTracingApi
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.performTextInput
import kotlinx.coroutines.CompletableDeferred
import androidx.compose.ui.test.isEnabled
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import org.junit.Assert.assertNull
import org.matrix.rustcomponents.sdk.*
import android.app.Application
import ai.nuanu.slatrix.core.RoomListState
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.SpaceSummary
import ai.nuanu.slatrix.core.UnreadBadge
import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.ui.account.LiveHomeScreen
import ai.nuanu.slatrix.ui.account.LiveChannelScreen
import ai.nuanu.slatrix.ui.designsystem.LocalGlassActive
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.glass
import ai.nuanu.slatrix.ui.designsystem.glassBar
import ai.nuanu.slatrix.ui.designsystem.glassSource
import ai.nuanu.slatrix.ui.designsystem.rememberGlass
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.chrisbanes.haze.HazeState
import org.junit.Assert.assertTrue
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.runtime.mutableStateOf
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.runtime.CompositionLocalProvider
import org.junit.Assert.assertEquals
import ai.nuanu.slatrix.ui.account.LiveWorkspace
import ai.nuanu.slatrix.ui.account.WorkspaceCover
import androidx.activity.compose.BackHandler
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import org.junit.Assert.assertFalse
import androidx.compose.runtime.produceState
import androidx.compose.runtime.snapshots.Snapshot
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class LiveWorkspaceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun anUnreadRoomOpensFromTheLiveHome() {
        val rooms = RoomListState(listOf(RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Count("3"), "T", 0)), loading = false)
        var opened: String? = null
        compose.setContent { SlatrixTheme { LiveHomeScreen("@alex:example.org", rooms, { opened = it }, {}, {}) } }
        compose.onNodeWithText("3").assertExists()
        compose.onNodeWithText("Team").performClick()
        compose.runOnIdle { assertEquals("!team:example.org", opened) }
    }

    // capability: home.workspace-switcher
    @Test fun choosingATestWorkspaceHidesOtherWorkspacesChannels() {
        val nuanu = RoomSummary("!work:example.org", "Work channel", false, "", UnreadBadge.None, "W", 0, setOf("!nuanu:example.org"))
        val test = RoomSummary("!test:example.org", "Test channel", false, "", UnreadBadge.None, "T", 1, setOf("!studio:example.org"))
        val direct = RoomSummary("!sam:example.org", "Sam", true, "", UnreadBadge.None, "S", 2)
        val rooms = RoomListState(listOf(nuanu, test, direct), loading = false, spacesKnown = true, spaces = listOf(
            SpaceSummary("!nuanu:example.org", "Nuanu", true, "N", 0),
            SpaceSummary("!studio:example.org", "Test Studio", true, "TS", 1),
        ))
        val selected = mutableStateOf<String?>(null)
        compose.setContent { SlatrixTheme { LiveHomeScreen("@alex:example.org", rooms, {}, {}, {}, selected.value, { selected.value = it }) } }
        compose.onNodeWithContentDescription("Switch workspace").performClick()
        compose.onNodeWithText("Test Studio").performClick()
        compose.onNodeWithText("Test channel").assertExists()
        compose.onNodeWithText("Sam").assertExists()
        compose.onNodeWithText("Work channel").assertDoesNotExist()
    }

    // capability: composer.send
    @Test fun theComposerStaysEditableWhileThePreviousMessageIsSending() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        val draft = mutableStateOf(ComposerState(text = "First message", loading = false))
        var submitted: String? = null
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, ConversationState(loading = false), draft.value,
                    { draft.value = draft.value.copy(text = it) },
                    { submitted = draft.value.text; draft.value = draft.value.copy(sending = true) }, {}, {}, {}, {}, {}, {})
            }
        }
        compose.onNode(hasContentDescription("Message #Team") and hasSetTextAction()).performClick()
        compose.onNodeWithContentDescription("Send message").performClick()
        compose.runOnIdle { assertEquals("First message", submitted) }
        compose.onNodeWithContentDescription("Message #Team").performTextReplacement("Another thought")
        compose.runOnIdle { assertEquals("Another thought", draft.value.text) }
    }

    // Back to a profile redrew it from nothing: its photo from an empty circle, its name small and then full size.
    @Test fun aPageUnderAnotherIsAsItWasWhenItShowsAgain() {
        val editing = mutableStateOf(false)
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(listOfNotNull(
                    WorkspaceCover("profile") {
                        val name by produceState("…") { value = "Mira Chen" }
                        Text("Profile of $name")
                    },
                    WorkspaceCover("edit") { Text("Edit profile") }.takeIf { editing.value },
                )) { Text("Home") }
            }
        }
        compose.onNodeWithText("Profile of Mira Chen").assertIsDisplayed()
        compose.runOnIdle { editing.value = true }
        compose.onNodeWithText("Edit profile").assertIsDisplayed()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { editing.value = false; Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeByFrame()
        compose.onNodeWithText("Profile of Mira Chen").assertIsDisplayed()
    }

    @Test fun aConversationUnderAnotherPageReadsNothingAndTakesNoBack() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        fun message(id: String) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", id, null,
            0, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val timeline = mutableStateOf(ConversationState(listOf(message("First")), loading = false, hasMore = false))
        val profile = mutableStateOf(false)
        var read: String? = null
        var watching = false
        var present = false
        var left = false
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(listOfNotNull(
                    WorkspaceCover("team") {
                        LiveChannelScreen(room, timeline.value, ComposerState(loading = false), {}, {}, { left = true }, {}, { read = it }, {}, {}, {},
                            onWatching = { watching = it }, onPresent = { present = it })
                    },
                    WorkspaceCover("profile") { BackHandler { profile.value = false }; Text("Profile") }.takeIf { profile.value },
                )) { Text("Home") }
            }
        }
        compose.waitUntil { read == "\$First" }
        compose.runOnIdle { assertTrue("A message that arrives now is seen", watching && present) }
        compose.runOnIdle { profile.value = true }
        compose.onNodeWithText("Profile").assertIsDisplayed()
        compose.runOnIdle { timeline.value = timeline.value.copy(rows = timeline.value.rows + message("Next")) }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals("\$First", read) }
        compose.runOnIdle { assertFalse("What arrives under a page still alerts", watching || present) }
        compose.runOnIdle { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.onNodeWithText("Next").assertIsDisplayed()
        compose.runOnIdle { assertFalse("Back closed the page on top, not the conversation under it", left) }
        compose.waitUntil { read == "\$Next" }
    }

    // capability: conversation.read
    @Test fun onlyTheLatestVisibleMessageIsReadWhileTheActivityIsResumed() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        fun message(id: String) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", id, null,
            0, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val timeline = mutableStateOf(ConversationState(listOf(message("First")), loading = false, hasMore = false))
        val owner = object : LifecycleOwner { override val lifecycle = LifecycleRegistry(this) }
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        var read: String? = null
        compose.setContent {
            SlatrixTheme { CompositionLocalProvider(LocalLifecycleOwner provides owner) {
                LiveChannelScreen(room, timeline.value, ComposerState(loading = false), {}, {}, {}, {}, { read = it }, {}, {}, {})
            } }
        }
        compose.onNodeWithText("First").assertExists()
        compose.waitUntil { read == "\$First" }
        compose.runOnIdle {
            owner.lifecycle.currentState = Lifecycle.State.STARTED
            timeline.value = timeline.value.copy(rows = timeline.value.rows + message("Next"))
        }
        compose.onNodeWithText("Next").assertIsDisplayed()
        compose.runOnIdle { assertEquals("\$First", read) }
        compose.runOnIdle { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        compose.waitForIdle()
        compose.waitUntil { read == "\$Next" }
    }

    // capability: conversation.read
    @Test fun anUpdatedAckTokenMarksTheLatestVisibleMessageReadAgain() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        fun message(id: String) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", id, null,
            0, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val timeline = mutableStateOf(ConversationState(listOf(message("First")), loading = false, hasMore = false))
        val reads = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, timeline.value, ComposerState(loading = false), {}, {}, {}, {}, { reads += it }, {}, {}, {})
            }
        }
        compose.waitUntil { reads.size == 1 }
        compose.runOnIdle { timeline.value = timeline.value.copy(ackToken = timeline.value.ackToken + 1) }
        compose.waitForIdle()
        assertEquals(listOf("\$First", "\$First"), reads)
    }

    // capability: conversation.read
    @Test fun theNewestMessageIsReportedAgainOnceItDecrypts() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        fun message(id: String, kind: MessageKind) = ConversationMessage(id, "\$$id", "@sam:example.org", "Sam", id, null,
            0, kind, MessageSendState.Sent, false, "S", 0)
        val timeline = mutableStateOf(ConversationState(listOf(message("First", MessageKind.Encrypted)), loading = false, hasMore = false))
        val reads = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, timeline.value, ComposerState(loading = false), {}, {}, {}, {}, { reads += it }, {}, {}, {})
            }
        }
        compose.waitUntil { reads.size == 1 }

        compose.runOnIdle { timeline.value = timeline.value.copy(rows = listOf(message("First", MessageKind.Text))) }
        compose.waitForIdle()
        assertEquals(listOf("\$First", "\$First"), reads)
    }

    // capability: conversation.jump-to-message
    @Test fun whileSeekingAThreadJumpTargetLiveChannelScreenHoldsBackAutoRead() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        val latest = ConversationMessage("Latest", "\$Latest", "@sam:example.org", "Sam", "Latest", null,
            0, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val timeline = mutableStateOf(ConversationState(listOf(latest), loading = false, hasMore = false, seekingTarget = true))
        val reads = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                LiveChannelScreen(room, timeline.value, ComposerState(loading = false), {}, {}, {}, {}, { reads += it }, {}, {}, {})
            }
        }
        compose.waitForIdle()
        assertEquals("Must not mark newest reply read while paginating backwards for an older jump target",
            emptyList<String>(), reads)

        compose.runOnIdle { timeline.value = timeline.value.copy(seekingTarget = false) }
        compose.waitForIdle()
        assertEquals(listOf("\$Latest"), reads)
    }

    // capability: conversation.read
    @Test fun reconnectingRetriesMarkingTheLatestVisibleMessageRead() {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        val msg = ConversationMessage("First", "\$First", "@sam:example.org", "Sam", "Hello", null,
            0, MessageKind.Text, MessageSendState.Sent, false, "S", 0)
        val connection = kotlinx.coroutines.flow.MutableStateFlow(ai.nuanu.slatrix.core.ConnectionState.Offline)
        val reads = mutableListOf<String>()
        compose.setContent {
            SlatrixTheme {
                ai.nuanu.slatrix.ui.account.ProvideConnection(connection) {
                    LiveChannelScreen(room, ConversationState(listOf(msg), loading = false, hasMore = false),
                        ComposerState(loading = false), {}, {}, {}, {}, { reads += it }, {}, {}, {})
                }
            }
        }
        compose.waitForIdle()
        assertEquals(1, reads.size)

        connection.value = ai.nuanu.slatrix.core.ConnectionState.Connected
        compose.waitForIdle()
        assertEquals(2, reads.size)

        connection.value = ai.nuanu.slatrix.core.ConnectionState.Offline
        compose.waitForIdle()
        assertEquals("Going offline must not fire a wasted read", 2, reads.size)

        connection.value = ai.nuanu.slatrix.core.ConnectionState.Connected
        compose.waitForIdle()
        assertEquals(3, reads.size)
    }

    // capability: activity.badge
    @Test fun aThreadReadsItsActivityOnlyWhileResumedAndOnlyThroughItsNewestReply() = withChannel(inThread = true) { channel ->
        val activity = MatrixActivity("@alex:example.org", channel.scope) { _, _ -> null }
        fun arrives(id: String, at: Long) = activity.listener.onNotification(notification(id, at, threadRoot = "\$one"), channel.room.id)
        fun unread() = activity.items.value.filter { it.unread }.map { it.eventId }
        arrives("\$reply", READ_AT)
        // One the thread itself hasn't got yet.
        arrives("\$next", READ_AT + 1_000)
        val owner = object : LifecycleOwner { override val lifecycle = LifecycleRegistry(this) }
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.STARTED }
        compose.setContent { SlatrixTheme { CompositionLocalProvider(LocalLifecycleOwner provides owner) { channel.Show(activity) } } }
        channel.settle { channel.conversation?.state?.value?.rows?.any { it.id == "reply" } == true }
        compose.waitForIdle()
        channel.scheduler.runCurrent()
        assertEquals(listOf("\$next", "\$reply"), unread())

        compose.runOnIdle { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        channel.settle { "\$reply" !in unread() }
        assertEquals(listOf("\$next"), unread())

        // Its notification can come after the message itself was read.
        arrives("\$earlier", READ_AT - 1_000)
        assertEquals(listOf("\$next"), unread())
        activity.close()
    }

    // capability: conversation.read
    @Test fun aReadThatGoesOutAfterLeavingClearsOnlyWhatCameNoLater() = withChannel { channel ->
        channel.online = false
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val alerts = PushNotifications(context)
        val activity = MatrixActivity("@alex:example.org", channel.scope) { _, _ -> null }
        // A push can bring the next message before the conversation does.
        for ((id, at) in listOf("\$one" to READ_AT, "\$next" to READ_AT + 1_000)) {
            alerts.show("@alex:example.org", channel.room.id, id, NotificationStatus.Event(notification(id, at)))
            activity.listener.onNotification(notification(id, at), channel.room.id)
        }
        val open = mutableStateOf(true)
        compose.setContent { SlatrixTheme { if (open.value) channel.Show(activity) } }
        channel.settle { channel.tried }
        compose.runOnIdle { open.value = false }
        compose.waitForIdle()
        assertEquals(2, activity.items.value.count { it.unread })

        channel.online = true
        compose.waitUntil(10_000) {
            channel.scheduler.advanceUntilIdle()
            activity.items.value.any { !it.unread }
        }
        assertEquals(listOf("\$next"), activity.items.value.filter { it.unread }.map { it.eventId })
        assertEquals(listOf("\$next"), context.getSystemService(NotificationManager::class.java).activeNotifications
            .map { it.notification.extras.getString(PushNotifications.EVENT_ID) })
        activity.close()
    }

    // capability: conversation.read
    @Test fun readingAMessageCoversTheReactionsShownOnIt() = withChannel { channel ->
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        for ((id, at) in listOf("\$reaction" to READ_AT + 500, "\$next" to READ_AT + 1_000)) {
            PushNotifications(context).show("@alex:example.org", channel.room.id, id, NotificationStatus.Event(notification(id, at)))
        }
        // Your own is no news to you, however late.
        channel.items[0] = conversationItem("one", "\$one", "Hello", reactions = listOf(Reaction("👍", listOf(
            ReactionSenderData("@sam:example.org", (READ_AT + 500).toULong(), null),
            ReactionSenderData("@alex:example.org", (READ_AT + 2_000).toULong(), null)))))
        compose.setContent { SlatrixTheme { channel.Show() } }
        channel.settle { channel.reads.isNotEmpty() }
        compose.waitForIdle()
        assertEquals(listOf("\$next"), context.getSystemService(NotificationManager::class.java).activeNotifications
            .map { it.notification.extras.getString(PushNotifications.EVENT_ID) })
    }

    // A message, its neighbours and all their text laid out again for one reaction is what drops frames in a busy channel.
    @OptIn(InternalComposeTracingApi::class)
    @Test fun aReactionRedrawsItsMessageAlone() = withChannel { channel ->
        channel.items += (1..12).map { conversationItem("m$it", "\$m$it", "Message $it", timestamp = (READ_AT + it).toULong()) }
        compose.setContent { SlatrixTheme { channel.Show() } }
        channel.settle { channel.reads.isNotEmpty() }
        compose.onNodeWithText("Message 5").assertIsDisplayed()

        val drawn = java.util.concurrent.ConcurrentLinkedQueue<String>()
        Composer.setTracer(object : CompositionTracer {
            override fun isTraceInProgress() = true
            override fun traceEventStart(key: Int, dirty1: Int, dirty2: Int, info: String) { drawn += info.substringBefore(' ').substringAfterLast('.') }
            override fun traceEventEnd() = Unit
        })
        try {
            channel.change(5, conversationItem("m5", "\$m5", "Message 5", timestamp = (READ_AT + 5).toULong(),
                reactions = listOf(Reaction("👍", listOf(ReactionSenderData("@sam:example.org", READ_AT.toULong(), null))))))
            channel.settle { compose.onAllNodesWithText("👍", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
            compose.waitForIdle()
        } finally {
            Composer.setTracer(null)
        }
        assertEquals("Messages redrawn", 1, drawn.count { it == "LiveMessageRow" })
        assertEquals("Texts styled and laid out again", 0, drawn.count { it == "PillText" })
    }

    // capability: conversation.jump-to-message
    @Test fun theLastQuoteTappedWinsAndSendingGivesItUp() = withChannel { channel ->
        channel.items += listOf(quoting(quotedParent, "b", "\$quick"), quoting(quotedParent, "c", "\$slow"))
        compose.setContent { SlatrixTheme { channel.Show() } }
        val quotes = compose.onAllNodesWithText("Ship it?", substring = true, useUnmergedTree = true)
        channel.settle { quotes.fetchSemanticsNodes().size == 2 }
        // The list counts from its newest message.
        fun tap(quote: Int, id: String) {
            quotes[quote].performClick()
            channel.settle { channel.lookups.containsKey(id) }
        }
        tap(0, "\$slow")
        tap(1, "\$quick")
        channel.settle { "\$slow" in channel.givenUp }
        channel.lookups.getValue("\$quick").complete(Unit)
        channel.settle { channel.jumps.isNotEmpty() }
        assertEquals(listOf("\$quick"), channel.jumps)

        channel.givenUp.clear()
        channel.lookups.clear()
        tap(0, "\$slow")
        compose.onNode(hasSetTextAction()).performTextInput("On it")
        channel.settle { compose.onAllNodes(hasContentDescription("Send message") and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Send message").performClick()
        channel.settle { "\$slow" in channel.givenUp }
        assertNull("It no longer looks for it", channel.conversation?.state?.value?.finding)
    }

    // capability: conversation.jump-to-message
    @Test fun aQuoteIsLookedForFromTheTapThroughATurnOfThePhoneUntilTheReaderLeaves() = withChannel { channel ->
        channel.items += quoting(quotedParent, "b", "\$slow")
        var composed by mutableStateOf(true)
        compose.setContent { SlatrixTheme { if (composed) channel.Show() } }
        val quote = compose.onNodeWithText("Ship it?", substring = true, useUnmergedTree = true)
        channel.settle { compose.onAllNodesWithText("Ship it?", substring = true, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        fun tap() {
            channel.lookups.clear()
            quote.performClick()
            channel.settle { channel.lookups.containsKey("\$slow") }
        }
        tap()
        channel.settle { compose.onAllNodes(hasContentDescription("Loading")).fetchSemanticsNodes().isNotEmpty() }
        // As the activity starts over, its screens go and come back over the same conversation.
        composed = false
        compose.waitForIdle()
        composed = true
        compose.waitForIdle()
        channel.lookups.getValue("\$slow").complete(Unit)
        channel.settle { channel.jumps.isNotEmpty() }
        assertEquals(listOf("\$slow"), channel.jumps)

        channel.settle { compose.onAllNodesWithText("Ship it?", substring = true, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        channel.givenUp.clear()
        tap()
        channel.workspace.back()
        channel.settle { "\$slow" in channel.givenUp }
    }

    // capability: conversation.jump-to-message
    @Test fun aQuoteTappedBeforeTheConversationIsLiveIsGivenUpByLeaving() = withChannel { channel ->
        channel.items += quoting(quotedParent, "b", "\$slow")
        compose.setContent { SlatrixTheme { channel.Show(live = false) } }
        channel.settle { compose.onAllNodesWithText("Ship it?", substring = true, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Ship it?", substring = true, useUnmergedTree = true).performClick()
        channel.settle { channel.lookups.containsKey("\$slow") }
        channel.workspace.back()
        channel.settle { "\$slow" in channel.givenUp }
    }

    // capability: conversation.jump-to-message
    @Test fun openingAThreadGivesUpTheQuoteStillLookedFor() = withChannel { channel ->
        channel.items[0] = conversationItem("one", "\$one", "Hello", content = counted("Hello", 3u))
        channel.items += quoting(quotedParent, "b", "\$slow")
        compose.setContent { SlatrixTheme { channel.Show() } }
        channel.settle { compose.onAllNodesWithText("Ship it?", substring = true, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Ship it?", substring = true, useUnmergedTree = true).performClick()
        channel.settle { channel.lookups.containsKey("\$slow") }
        compose.onNodeWithText("3 replies", useUnmergedTree = true).performClick()
        channel.settle { "\$slow" in channel.givenUp }
        assertEquals("\$one", channel.threads.selected.value?.threadRoot)
    }

    // capability: conversation.jump-to-message
    @Test fun theLastSavedMessageTappedWinsAndOpeningAnythingElseGivesItUp() = withChannel { channel ->
        var open: (RoomSummary, String) -> Unit = { _, _ -> }
        compose.setContent { SlatrixTheme {
            LiveHome("@alex:example.org", null, null, channel.workspace, null, null, null, { _, id, _ -> channel.jumps += id }, {}, null, {}, {}, {}, {}, { _, _ -> },
                { null to null }, { _, _ -> }, later = { open = it }) {}
        } }
        compose.onNodeWithText("Later").performClick()
        fun tap(id: String) {
            compose.runOnIdle { open(channel.room, id) }
            channel.settle { channel.lookups.containsKey(id) }
        }
        tap("\$slow")
        tap("\$quick")
        channel.settle { "\$slow" in channel.givenUp }
        channel.lookups.getValue("\$quick").complete(Unit)
        channel.settle { channel.jumps.isNotEmpty() }
        assertEquals(listOf("\$quick"), channel.jumps)

        tap("\$next")
        channel.workspace.open(channel.room.copy(id = "!other:example.org"))
        channel.settle { "\$next" in channel.givenUp }
    }

    // capability: conversation.read
    @Test fun readingAMessageJumpedToClearsWhatCameNoLater() = withChannel(at = "\$old") { channel ->
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val activity = MatrixActivity("@alex:example.org", channel.scope) { _, _ -> null }
        for ((id, at) in listOf("\$earlier" to READ_AT - 2_000, "\$old" to READ_AT - 1_000, "\$one" to READ_AT)) {
            PushNotifications(context).show("@alex:example.org", channel.room.id, id, NotificationStatus.Event(notification(id, at)))
            activity.listener.onNotification(notification(id, at), channel.room.id)
        }
        // Enough after it that the newest message stays out of sight, and so unread.
        channel.items.addAll(0, (-40..40).map {
            if (it == 0) conversationItem("old", "\$old", "Old", timestamp = (READ_AT - 1_000).toULong())
            else conversationItem("m$it", "\$m$it", "Message $it", timestamp = (READ_AT - 1_000 + it).toULong())
        })
        compose.setContent { SlatrixTheme { channel.Show(activity) } }
        channel.settle { activity.items.value.any { !it.unread } }
        compose.waitForIdle()
        assertEquals(listOf("\$one"), activity.items.value.filter { it.unread }.map { it.eventId })
        assertEquals(listOf("\$one"), context.getSystemService(NotificationManager::class.java).activeNotifications
            .map { it.notification.extras.getString(PushNotifications.EVENT_ID) })
        activity.close()
    }

    // capability: conversation.read
    @Test fun theForwardPageOverTheConversationKeepsNewMessagesUnread() = withChannel { channel ->
        compose.setContent { SlatrixTheme { channel.Show() } }
        channel.settle { channel.reads.lastOrNull() == "\$one" && PushNotifications.watched == channel.room.id to null }

        compose.onNodeWithText("Hello").performTouchInput { longClick() }
        compose.onNodeWithText("Forward").performScrollTo().performClick()
        channel.settle { compose.onAllNodesWithText("Forward message").fetchSemanticsNodes().isNotEmpty() }
        compose.runOnIdle { assertNull(PushNotifications.watched) }
        channel.add(conversationItem("two", "\$two", "Anyone?"))
        channel.settle { channel.conversation?.state?.value?.rows?.any { it.id == "two" } == true }
        compose.waitForIdle()
        channel.scheduler.runCurrent()
        assertEquals("\$one", channel.reads.last())

        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        channel.settle { channel.reads.last() == "\$two" && PushNotifications.watched == channel.room.id to null }
    }

    // capability: message.forward
    @Test fun aForwardThatWentThroughClosesThePageAndSaysWhere() = withChannel { channel ->
        val sent = java.util.concurrent.atomic.AtomicInteger()
        val rooms = MatrixRooms(channel.scope, ForwardingClient(sent))
        compose.setContent { SlatrixTheme { channel.Show(rooms = rooms) } }
        channel.settle { channel.conversation?.state?.value?.rows?.isNotEmpty() == true && rooms.state.value.rooms.isNotEmpty() }

        compose.onNodeWithText("Hello").performTouchInput { longClick() }
        compose.onNodeWithText("Forward").performScrollTo().performClick()
        channel.settle { compose.onAllNodesWithText("general").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("general").performClick()
        compose.onNodeWithText("Forward").performClick()
        channel.settle { sent.get() > 0 }
        channel.settle { compose.onAllNodesWithText("Forward message").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithText("Forwarded to #general.").assertIsDisplayed()
        assertEquals(1, sent.get())
    }

    // capability: notifications.alert
    @Test fun aThreadThatCouldNotLoadIsNeitherWatchedNorRead() = withChannel(opens = false, inThread = true) { channel ->
        val activity = MatrixActivity("@alex:example.org", channel.scope) { _, _ -> null }
        activity.listener.onNotification(notification("\$reply", READ_AT, threadRoot = "\$one"), channel.room.id)
        compose.setContent { SlatrixTheme { channel.Show(activity) } }
        channel.settle { channel.conversation?.state?.value?.error != null }
        compose.runOnIdle {
            assertNull(PushNotifications.watched)
            assertEquals(true, activity.items.value.single().unread)
        }
        activity.close()
    }

    private fun withChannel(opens: Boolean = true, inThread: Boolean = false, at: String? = null, test: (OpenedChannel) -> Unit) {
        val channel = OpenedChannel(opens, inThread, at)
        PushNotifications.watched = null
        try { test(channel) } finally {
            PushNotifications.watched = null
            channel.scope.cancel()
        }
    }

    /** A channel open in its workspace, [at] an older message or not, or a thread on its one message, with a network this turns off. */
    private inner class OpenedChannel(opens: Boolean, inThread: Boolean, at: String?) {
        val room = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.None, "T", 0)
        val scheduler = TestCoroutineScheduler()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        /** Threads being looked up for a jump, each answered once completed. */
        val lookups = java.util.concurrent.ConcurrentHashMap<String, CompletableDeferred<Unit>>()
        val givenUp = java.util.concurrent.CopyOnWriteArrayList<String>()
        val jumps = java.util.concurrent.CopyOnWriteArrayList<String>()
        val reads = java.util.concurrent.CopyOnWriteArrayList<String>()
        @Volatile var online = true
        @Volatile var tried = false
        val items = listOfNotNull(conversationItem("one", "\$one", "Hello"),
            conversationItem("reply", "\$reply", "Hi", timestamp = READ_AT.toULong()).takeIf { inThread }).toMutableList()
        private var listener: TimelineListener? = null
        private val timeline = object : Timeline(NoHandle) {
            override suspend fun addListener(listener: TimelineListener): TaskHandle {
                this@OpenedChannel.listener = listener
                listener.onUpdate(listOf(TimelineDiff.Reset(items.toList())))
                return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            }
            override suspend fun paginateBackwards(numEvents: UShort): Boolean = true
            override suspend fun getEventTimelineItemByEventId(eventId: String): EventTimelineItem = items.first().asEvent()!!
            override suspend fun markAsRead(receiptType: ReceiptType) { tried = true; check(online) { "Offline" } }
            override suspend fun latestEventId(): String? = (items.last().asEvent()?.eventOrTransactionId as? EventOrTransactionId.EventId)?.eventId
            override suspend fun sendReadReceipt(receiptType: ReceiptType, eventId: String) {
                tried = true
                check(online) { "Offline" }
                if (receiptType == ReceiptType.FULLY_READ) reads += eventId
            }
        }
        private val client = object : Client(NoHandle) {
            override suspend fun getRecentEmojis(): List<RecentEmoji> = emptyList()
            override fun getRoom(roomId: String): Room = object : Room(NoHandle) {
                override fun id(): String = roomId
                override fun ownUserId(): String = "@alex:example.org"
                override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
                    check(opens) { "Store busy" }
                    return timeline
                }
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
                    try { lookups.getOrPut(eventId) { CompletableDeferred() }.await() }
                    catch (cancelled: CancellationException) { givenUp += eventId; throw cancelled }
                    return object : TimelineEvent(NoHandle) { override fun threadRootEventId(): String? = null }
                }
                override suspend fun setUnreadFlag(newValue: Boolean) = Unit
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? = null
                override fun subscribeToTypingNotifications(listener: TypingNotificationsListener): TaskHandle =
                    object : TaskHandle(NoHandle) { override fun cancel() = Unit }
                override suspend fun loadComposerDraft(threadRoot: String?): ComposerDraft? = null
                override suspend fun saveComposerDraft(draft: ComposerDraft, threadRoot: String?) = Unit
                override suspend fun clearComposerDraft(threadRoot: String?) = Unit
            }
        }
        private val trip = Trip()
        val workspace = MatrixWorkspace(scope, client, StandardTestDispatcher(scheduler), trip = trip)
            .also { it.open(room, threadRoot = "\$one".takeIf { inThread }, at = at) }
        val threads = MatrixWorkspace(scope, client, StandardTestDispatcher(scheduler), trip = trip)
        val conversation get() = workspace.selected.value?.conversation
        private val media = MatrixMedia(object : Client(NoHandle) {}, "@alex:example.org", compose.activity.cacheDir)

        fun change(index: Int, item: TimelineItem) { items[index] = item; listener!!.onUpdate(listOf(TimelineDiff.Set(index.toUInt(), item))) }
        fun add(item: TimelineItem) { items += item; listener!!.onUpdate(listOf(TimelineDiff.PushBack(item))) }

        /** Runs the conversation's work, without letting its waits pass, until [ready]. */
        fun settle(ready: () -> Boolean) = compose.waitUntil(10_000) { scheduler.runCurrent(); shadowOf(android.os.Looper.getMainLooper()).idle(); ready() }

        /** [live] or as it shows before its conversation attaches, from the rows of an earlier visit. */
        @Composable fun Show(activity: MatrixActivity? = null, live: Boolean = true, rooms: MatrixRooms? = null) {
            workspace.selected.collectAsState().value?.let { selected ->
                val rows = selected.conversation?.state?.collectAsState()?.value?.rows.orEmpty()
                val open = if (live) selected else selected.copy(conversation = null, composer = null, cachedRows = rows)
                LiveConversation(open, workspace, workspace, { _, id, _ -> jumps += id }, rooms, media, emptyList(), { _, _, _ -> }, null, { _, _ -> },
                    activity = activity) { root, row, openedWith, replying ->
                    threads.open(open.room, root, root = row, openedWith = openedWith, replying = replying)
                }
            }
        }
    }

    /** A signed-in client with one other channel, "general", that counts what is sent there. */
    private class ForwardingClient(private val sent: java.util.concurrent.atomic.AtomicInteger) : Client(NoHandle) {
        private class Handle : TaskHandle(NoHandle) { override fun cancel() = Unit }
        private class Content : RoomMessageEventContentWithoutRelation(NoHandle) {
            override fun withMentions(mentions: Mentions): RoomMessageEventContentWithoutRelation = this
        }
        private inner class Channel(private val id: String) : Room(NoHandle) {
            override fun id(): String = id
            override fun ownUserId(): String = "@alex:example.org"
            override fun membership(): Membership = Membership.JOINED
            override suspend fun roomInfo(): RoomInfo = roomInfo(id, "general")
            override suspend fun latestEvent(): LatestEventValue = LatestEventValue.None
            override fun subscribeToRoomInfoUpdates(listener: RoomInfoListener): TaskHandle = Handle()
            override fun subscribeToTypingNotifications(listener: TypingNotificationsListener): TaskHandle = Handle()
            override suspend fun latestEncryptionState() = uniffi.matrix_sdk_base.EncryptionState.NOT_ENCRYPTED
            override suspend fun getPowerLevels(): RoomPowerLevels = object : RoomPowerLevels(NoHandle) {
                override fun canOwnUserSendMessage(message: uniffi.ruma_events.MessageLikeEventType): Boolean = true
            }
            override suspend fun timeline(): Timeline = object : Timeline(NoHandle) {
                override fun createMessageContent(msgType: MessageType): RoomMessageEventContentWithoutRelation = Content()
                override suspend fun send(msg: RoomMessageEventContentWithoutRelation): SendHandle {
                    sent.incrementAndGet()
                    return object : SendHandle(NoHandle) {}
                }
            }
        }
        override fun userId(): String = "@alex:example.org"
        override fun rooms(): List<Room> = listOf(Channel("!general:example.org"))
        override fun getRoom(roomId: String): Room = Channel(roomId)
    }

    private fun notification(id: String, at: Long, threadRoot: String? = null) = NotificationItem(
        event = NotificationEvent.Timeline(object : TimelineEvent(NoHandle) {
            override fun content() = TimelineEventContent.MessageLike(
                MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent(id, null)), null))
            override fun eventId() = id
            override fun senderId() = "@sam:example.org"
            override fun timestamp(): ULong = at.toULong()
            override fun threadRootEventId(): String? = threadRoot
        }),
        rawEvent = "{}", senderInfo = NotificationSenderInfo("Sam", null, false),
        roomInfo = NotificationRoomInfo("Team", null, null, null, null, 2u, 0u, emptyList(), true, false, false, false),
        isNoisy = true, hasMention = false, threadId = threadRoot, actions = null,
    )

    @Test fun leavingAPageDiscardsItsSavedStateSoReopeningStartsFresh() {
        val open = mutableStateOf(true)
        var mutate: (() -> Unit)? = null
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(listOfNotNull(
                    WorkspaceCover("channel-a") {
                        var marker by androidx.compose.runtime.saveable.rememberSaveable { mutableStateOf("fresh") }
                        mutate = { marker = "scrolled" }
                        Text("Marker: $marker")
                    }.takeIf { open.value },
                )) { Text("Home") }
            }
        }
        compose.onNodeWithText("Marker: fresh").assertIsDisplayed()
        compose.runOnIdle { mutate?.invoke() }
        compose.onNodeWithText("Marker: scrolled").assertIsDisplayed()
        compose.runOnIdle { open.value = false }
        compose.onNodeWithText("Home").assertIsDisplayed()
        compose.runOnIdle { open.value = true }
        compose.onNodeWithText("Marker: fresh").assertIsDisplayed()
    }

    @Test fun coveredAndExitingPagesDisableLiveGlassWhileTopPageKeepsItActive() {
        val stack = mutableStateOf(emptyList<String>())
        var homeGlass = false
        var channelGlass = false
        var threadGlass = false
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(stack.value.map { key ->
                    WorkspaceCover(key) {
                        when (key) {
                            // Nested LiveWorkspace inside Channel must inherit inactive glass when Channel is covered by Thread.
                            "channel" -> LiveWorkspace(emptyList()) {
                                channelGlass = LocalGlassActive.current
                                Text("Channel")
                            }
                            else -> {
                                threadGlass = LocalGlassActive.current
                                Text("Thread")
                            }
                        }
                    }
                }) {
                    homeGlass = LocalGlassActive.current
                    Text("Home")
                }
            }
        }
        compose.waitForIdle()
        assertTrue("Home has active glass while uncovered", homeGlass)

        compose.runOnIdle { stack.value = listOf("channel") }
        compose.waitForIdle()
        assertFalse("Home disables glass when covered by a channel", homeGlass)
        assertTrue("Top channel has active glass", channelGlass)

        compose.runOnIdle { stack.value = listOf("channel", "thread") }
        compose.waitForIdle()
        assertFalse("Home keeps glass disabled at depth 2", homeGlass)
        assertFalse("Covered channel (and its nested workspace) disables glass", channelGlass)
        assertTrue("Top thread has active glass", threadGlass)

        // Mid-pop exit: the sliding-out thread disables live glass immediately while the revealed channel turns it back on.
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { stack.value = listOf("channel"); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        assertFalse("Exiting thread disables live glass immediately during slide-out", threadGlass)
        assertTrue("Revealed channel activates live glass", channelGlass)
        assertFalse("Home remains covered with glass disabled", homeGlass)
        compose.mainClock.advanceTimeBy(1_000)
        assertTrue(channelGlass)
    }

    @Test fun inactiveGlassSkipsHazeSourceAndEffectRegistrations() {
        val active = mutableStateOf(true)
        lateinit var glassState: HazeState
        var barModifier: Modifier = Modifier
        var capsuleModifier: Modifier = Modifier
        fun Modifier.hasHazeEffect() = foldIn(false) { acc, element ->
            acc || element.javaClass.name.startsWith("dev.chrisbanes.haze.")
        }
        compose.setContent {
            SlatrixTheme {
                CompositionLocalProvider(LocalGlassActive provides active.value) {
                    val glass = rememberGlass()
                    glassState = glass
                    barModifier = Modifier.size(48.dp).glassBar(glass)
                    capsuleModifier = Modifier.size(48.dp).glass(glass, SlatrixTheme.colors.glass, CircleShape)
                    Box(Modifier.fillMaxSize()) {
                        Box(Modifier.fillMaxSize().glassSource(glass))
                        Box(barModifier)
                        Box(capsuleModifier)
                    }
                }
            }
        }
        compose.waitForIdle()
        assertTrue("Active glass registers its Haze source area", glassState.areas.isNotEmpty())
        assertTrue("Active glassBar attaches Haze effect", barModifier.hasHazeEffect())
        assertTrue("Active glass attaches Haze effect", capsuleModifier.hasHazeEffect())

        compose.runOnIdle { active.value = false }
        compose.waitForIdle()
        assertTrue("Inactive glass unregisters Haze areas", glassState.areas.isEmpty())
        assertFalse("Inactive glassBar falls back to translucent tint without Haze effect", barModifier.hasHazeEffect())
        assertFalse("Inactive glass falls back to translucent tint without Haze effect", capsuleModifier.hasHazeEffect())
    }

    @Test fun pushingAPageKeepsLiveGlassActiveFromFrameZeroSoTheHeaderNeverPopsOnSettle() {
        val stack = mutableStateOf(emptyList<String>())
        var homeGlass = true
        var channelGlass = false
        compose.setContent {
            SlatrixTheme {
                LiveWorkspace(stack.value.map { key ->
                    WorkspaceCover(key) {
                        channelGlass = LocalGlassActive.current
                        Text("Channel")
                    }
                }) {
                    homeGlass = LocalGlassActive.current
                    Text("Home")
                }
            }
        }
        compose.waitForIdle()

        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { stack.value = listOf("channel"); Snapshot.sendApplyNotifications() }
        compose.mainClock.advanceTimeByFrame()
        assertFalse("Covered Home disables live blur immediately on push", homeGlass)
        assertTrue("Pushing page keeps live blur active on frame 0 so the header never snaps on settle", channelGlass)
        compose.mainClock.advanceTimeByFrame()
        assertTrue("Pushing page keeps live blur steady while sliding in", channelGlass)

        compose.mainClock.advanceTimeBy(1_000)
        assertTrue("Top page stays on live blur once the slide settles", channelGlass)
    }
}

/** When the newest message in these conversations was sent. */
private const val READ_AT = 1_700_000_000_000L
