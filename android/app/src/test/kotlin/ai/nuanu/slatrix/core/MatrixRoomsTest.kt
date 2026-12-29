package ai.nuanu.slatrix.core

import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineFocus
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.QueueWedgeError
import org.matrix.rustcomponents.sdk.EventOrTransactionId
import org.matrix.rustcomponents.sdk.EventSendState
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.getAndUpdate
import org.junit.Test
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.File
import org.matrix.rustcomponents.sdk.*
import uniffi.matrix_sdk_base.EncryptionState
import uniffi.ruma_events.MessageLikeEventType
import uniffi.ruma_events.StateEventType

class MatrixRoomsTest {
    @Test fun retryKeepsTheLiveSyncUntilNotificationLookupCompletes() = runTest {
        val client = RoomsClient(emptyList())
        val original = RoomsSync()
        val replacement = RoomsSync()
        client.services.trySend(original)
        client.services.trySend(replacement)
        val fetching = CompletableDeferred<Pair<String, String>>()
        val result = CompletableDeferred<NotificationStatus>()
        client.lookup = { roomId, eventId ->
            fetching.complete(roomId to eventId)
            result.await()
        }
        val rooms = MatrixRooms(backgroundScope, client)
        original.started.await()

        // The lookup's timeout runs on the clock, not the test's virtual time, while the rooms work off the test thread.
        val notification = async(Dispatchers.Default) { rooms.notification("!team:example.org", "\$event") }
        assertEquals("!team:example.org" to "\$event", fetching.await())
        assertSame(original, (client.notificationSetup as NotificationProcessSetup.SingleProcess).syncService)
        rooms.retry()
        original.teardownStarted.await()
        assertFalse("A notification lookup still owns the running sync", original.stopped.isCompleted)

        result.complete(NotificationStatus.EventNotFound)
        assertSame(NotificationStatus.EventNotFound, notification.await())
        replacement.started.await()
        rooms.close()
    }

    @Test fun joinedSpacesExposeSeparateWorkspacesAndNestedChannelMembership() = runTest {
        val client = RoomsClient(listOf(
            TestRoom(roomInfo("!nuanu:example.org", "Nuanu", space = true)),
            TestRoom(roomInfo("!studio:example.org", "Test Studio", space = true)),
            TestRoom(roomInfo("!nested:example.org", "Design", space = true)),
            TestRoom(roomInfo("!work:example.org", "Operations")),
            TestRoom(roomInfo("!test:example.org", "Sandbox")),
            TestRoom(roomInfo("!dm:example.org", "Avery", direct = true)),
            TestRoom(roomInfo("!invited:example.org", "Private", space = true, membership = Membership.INVITED)),
        ))
        client.spaces = RoomsSpaces(mapOf(
            "!nested:example.org" to listOf("!studio:example.org"),
            "!work:example.org" to listOf("!nuanu:example.org"),
            "!test:example.org" to listOf("!nested:example.org"),
        ))
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { state -> state.rooms.any { it.name == "Sandbox" && it.spaceIds.isNotEmpty() } }

        assertEquals(listOf("Design", "Nuanu", "Test Studio"), state.spaces.map { it.name })
        assertEquals(listOf("Nuanu", "Test Studio"), state.spaces.filter { it.isTopLevel }.map { it.name })
        assertEquals(setOf("!nested:example.org", "!studio:example.org"), state.rooms.single { it.name == "Sandbox" }.spaceIds)
        assertEquals(setOf("!nuanu:example.org"), state.rooms.single { it.name == "Operations" }.spaceIds)
        assertEquals(emptySet<String>(), state.rooms.single { it.direct }.spaceIds)
        rooms.close()
    }

    @Test fun aChannelJoinedLaterArrivesInItsWorkspace() = runTest {
        val invited = TestRoom(roomInfo("!work:example.org", "Operations", membership = Membership.INVITED))
        val client = RoomsClient(listOf(TestRoom(roomInfo("!nuanu:example.org", "Nuanu", space = true)), invited))
        client.spaces = RoomsSpaces(mapOf("!work:example.org" to listOf("!nuanu:example.org")))
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.started.await()
        assertEquals(emptyList<RoomSummary>(), rooms.state.first { it.spacesKnown }.rooms)

        invited.emit(invited.info.copy(membership = Membership.JOINED))
        val joined = rooms.state.first { state -> state.rooms.any { it.spaceIds.isNotEmpty() } }
        assertEquals(setOf("!nuanu:example.org"), joined.rooms.single().spaceIds)
        rooms.close()
    }

    // capability: home.invitations
    @Test fun anInvitationIsListedApartWithWhoSentItUntilItIsJoined() = runTest {
        val sam = RoomMember("@sam:example.org", "Sam Lee", null, null, null, MembershipState.Join, false, PowerLevel.Value(0), false,
            uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
        val invited = TestRoom(roomInfo("!design:example.org", "design", membership = Membership.INVITED, inviter = sam))
        val client = RoomsClient(listOf(invited, TestRoom(roomInfo("!harbor:example.org", "Harbor", space = true, membership = Membership.INVITED))))
        val parents = java.util.concurrent.ConcurrentHashMap<String, List<String>>()
        client.spaces = RoomsSpaces(parents)
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.started.await()

        val listed = rooms.state.first { it.invitations.size == 2 }
        assertEquals(listOf(Invitation("!design:example.org", "design", inviter = "Sam Lee"),
            Invitation("!harbor:example.org", "Harbor", space = true)), listed.invitations)
        assertEquals(emptyList<RoomSummary>(), listed.rooms)
        assertEquals(emptyList<SpaceSummary>(), listed.spaces)

        // Added to a workspace while you were only invited, it lands there once joined.
        parents["!design:example.org"] = listOf("!ops:example.org")
        invited.emit(invited.info.copy(membership = Membership.JOINED))
        val joined = rooms.state.first { state -> state.rooms.isNotEmpty() }
        assertEquals(listOf("design"), joined.rooms.map { it.name })
        assertEquals(setOf("!ops:example.org"), rooms.state.first { state -> state.rooms.any { it.spaceIds.isNotEmpty() } }.rooms.single().spaceIds)
        assertEquals(listOf("Harbor"), joined.invitations.map { it.name })
        rooms.close()
    }

    @Test fun aRoomThatCouldNotBeReadIsReadAgainWhenTheListResets() = runTest {
        val room = TestRoom(roomInfo("!a:example.org", "Alpha")).apply { unreadable = true }
        val client = RoomsClient(listOf(room))
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.started.await()
        assertEquals(emptyList<RoomSummary>(), rooms.state.first { !it.loading }.rooms)

        room.unreadable = false
        sync.emitEntries(listOf(RoomListEntriesUpdate.Reset(listOf(room))))
        assertEquals(listOf("Alpha"), rooms.state.first { it.rooms.isNotEmpty() }.rooms.map { it.name })
        rooms.close()
    }

    // capability: home.starred
    @Test fun starredChannelsFollowTheirTag() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha").copy(isFavourite = true))
        val client = RoomsClient(listOf(alpha, TestRoom(roomInfo("!b:example.org", "Beta"))))
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { !it.loading }

        assertEquals(listOf("Alpha"), state.rooms.filter { it.starred }.map { it.name })

        // Another client unstars it.
        alpha.emit(alpha.info.copy(isFavourite = false))
        rooms.state.first { state -> state.rooms.none { it.starred } }
        rooms.close()
    }

    @Test fun aChannelIsPrivateAsItsJoinRuleSaysInEverySharedCase() = runTest {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/channel-privacy.json").readText()).asJsonObject
        val cases = spec["cases"].asJsonArray.map { it.asJsonObject }
        fun rule(case: JsonObject) = when (val value = case["joinRule"].takeUnless { it.isJsonNull }?.asString) {
            null -> null
            "public" -> JoinRule.Public
            "invite" -> JoinRule.Invite
            "knock" -> JoinRule.Knock
            "private" -> JoinRule.Private
            "restricted" -> JoinRule.Restricted(emptyList())
            "knock_restricted" -> JoinRule.KnockRestricted(emptyList())
            else -> JoinRule.Custom(value)
        }
        val client = RoomsClient(cases.mapIndexed { index, case ->
            TestRoom(roomInfo("!$index:example.org", case["name"].asString).copy(joinRule = rule(case)))
        })
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { !it.loading }

        for (case in cases) {
            val name = case["name"].asString
            assertEquals(name, case["private"].asBoolean, state.rooms.single { it.name == name }.isPrivate)
        }
        rooms.close()
    }

    // capability: channel.read-only
    @Test fun whetherYouMayPostFollowsTheRoomsPowerLevels() = runTest {
        val news = TestRoom(roomInfo("!news:example.org", "News"))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(news)))
        assertTrue("Unknown power levels keep the composer", rooms.state.first { !it.loading }.rooms.single().canPost)

        news.emit(news.info.copy(powerLevels = TestPowers(post = false)))
        rooms.state.first { state -> !state.rooms.single().canPost }
        news.emit(news.info.copy(powerLevels = TestPowers(post = true)))
        rooms.state.first { state -> state.rooms.single().canPost }
        rooms.close()
    }

    // capability: channel.details
    @Test fun aSummaryCarriesItsMemberCountAndWhatYouMayChange() = runTest {
        val design = TestRoom(roomInfo("!design:example.org", "design").copy(joinedMembersCount = 12u))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(design)))
        val unknown = rooms.state.first { !it.loading }.rooms.single()
        assertEquals(12, unknown.memberCount)
        assertFalse("Unknown power levels offer no edit", unknown.canEditName || unknown.canEditTopic)

        design.emit(design.info.copy(powerLevels = TestPowers(name = false, invite = false)))
        val known = rooms.state.first { state -> state.rooms.single().canEditTopic }.rooms.single()
        assertFalse(known.canEditName)
        assertFalse(known.canInvite)
        rooms.close()
    }

    // capability: activity.badge
    @Test fun aSummaryCarriesItsUnreadMentionsForActivity() = runTest {
        val design = TestRoom(roomInfo("!design:example.org", "design").copy(numUnreadMentions = 2u, numUnreadMessages = 5u))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(design)))
        assertEquals(2L, rooms.state.first { !it.loading }.rooms.single().mentions)
        rooms.close()
    }

    // capability: home.unread-badges
    @Test fun nonMessageNotificationsNeverBoldAReadChannelOrInflateDmCounts() = runTest {
        val threadEdited = TestRoom(roomInfo("!design:example.org", "design").copy(
            numUnreadMessages = 0u, numUnreadNotifications = 3u, fullyReadEventId = "\$last",
        ))
        val editMentioned = TestRoom(roomInfo("!ops:example.org", "ops").copy(
            numUnreadMessages = 0u, numUnreadNotifications = 1u, numUnreadMentions = 1u,
        ))
        val manuallyUnread = TestRoom(roomInfo("!manual:example.org", "manual").copy(
            numUnreadMessages = 0u, numUnreadNotifications = 1u, isMarkedUnread = true,
        ))
        val dm = TestRoom(roomInfo("!sam:example.org", "Sam", direct = true).copy(
            numUnreadMessages = 1u, numUnreadNotifications = 4u,
        ))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(threadEdited, editMentioned, manuallyUnread, dm)))
        try {
            val summaries = rooms.state.first { !it.loading }.rooms.associateBy { it.id }
            assertEquals("Non-message notifications alone must not bold a read channel",
                UnreadBadge.None, summaries.getValue("!design:example.org").unread)
            assertNull("Non-message notifications alone must not set resumeAt",
                summaries.getValue("!design:example.org").resumeAt)
            assertEquals("Mentions from edits still count",
                UnreadBadge.Count("1"), summaries.getValue("!ops:example.org").unread)
            assertEquals(1L, summaries.getValue("!ops:example.org").mentions)
            assertEquals("Manual unread mark still bolds the channel",
                UnreadBadge.Bold, summaries.getValue("!manual:example.org").unread)
            assertEquals("DM unread badge caps notifications at unread messages",
                UnreadBadge.Count("1"), summaries.getValue("!sam:example.org").unread)
        } finally {
            rooms.close()
        }
    }

    @Test fun aRoomTransitioningToReadOnSyncEmitsOnReadRooms() = runTest {
        val design = TestRoom(roomInfo("!design:example.org", "design").copy(numUnreadMessages = 3u, numUnreadNotifications = 1u),
            latest = latest(5_000u, "See you", own = false))
        val general = TestRoom(roomInfo("!general:example.org", "general"))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(design, general)))
        val read = Channel<ReadRoom>(Channel.UNLIMITED)
        val collector = backgroundScope.launch { rooms.readRooms.collect { read.trySend(it) } }
        try {
            rooms.state.first { !it.loading }
            general.emit(general.info.copy(topic = "Updated"))
            design.emit(design.info.copy(topic = "Still unread"))
            rooms.state.first { state -> state.rooms.single { it.id == "!design:example.org" }.topic == "Still unread" }
            assertTrue("Non-read updates must not emit on readRooms", read.tryReceive().isFailure)

            design.emit(design.info.copy(topic = "Still unread", numUnreadMessages = 0u, numUnreadNotifications = 0u))
            assertEquals(ReadRoom("!design:example.org", 5_000L), read.receive())

            design.emit(design.info.copy(topic = "Already read", numUnreadMessages = 0u, numUnreadNotifications = 0u))
            rooms.state.first { state -> state.rooms.single { it.id == "!design:example.org" }.topic == "Already read" }
            assertTrue("Staying read must not emit again", read.tryReceive().isFailure)
        } finally {
            collector.cancel()
            rooms.close()
        }
    }

    // capability: conversation.pins
    @Test fun aSummaryCarriesItsPinsInTheOrderPinnedAndWhetherYouMayPin() = runTest {
        val design = TestRoom(roomInfo("!design:example.org", "design").copy(pinnedEventIds = listOf("\$old", "\$new")))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(design)))
        val unknown = rooms.state.first { !it.loading }.rooms.single()
        assertEquals(listOf("\$old", "\$new"), unknown.pinned)
        assertFalse("Unknown power levels offer no pinning", unknown.canPin)

        design.emit(design.info.copy(powerLevels = TestPowers()))
        rooms.state.first { state -> state.rooms.single().canPin }
        rooms.close()
    }

    // capability: home.star-toggle
    @Test fun starringAConversationTagsItAsAFavourite() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha"))
        val client = RoomsClient(listOf(alpha))
        val rooms = MatrixRooms(backgroundScope, client)

        assertTrue(rooms.setStarred("!a:example.org", true))
        assertEquals(true, alpha.favourite)
        assertTrue(rooms.setStarred("!a:example.org", false))
        assertEquals(false, alpha.favourite)
        alpha.failFavourite = true
        assertFalse(rooms.setStarred("!a:example.org", true))
        rooms.close()
    }

    // capability: conversation.mark-read
    // capability: conversation.mark-unread
    @Test fun markingAConversationReadSendsItsReceiptsAndClearsItsFlagAndMarkingItUnreadSetsIt() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha", messages = 3u))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(alpha)))

        assertTrue(rooms.setUnread("!a:example.org", false))
        // The channel's own newest message first, as the room's newest may be a reply in a thread.
        assertEquals(listOf("channel read", "read \$newest", "fully read \$newest", "unread false"), alpha.writes)
        assertTrue(rooms.setUnread("!a:example.org", true))
        assertEquals("unread true", alpha.writes.last())
        alpha.failWrites = true
        assertFalse(rooms.setUnread("!a:example.org", false))
        rooms.close()
    }

    // capability: conversation.mark-read
    @Test fun whatComesWhileAConversationIsMarkedReadStaysUnread() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha", messages = 3u)).apply { onChannelRead = { newest = "\$later" } }
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(alpha)))
        assertTrue(rooms.setUnread("!a:example.org", false))
        assertEquals(listOf("channel read", "read \$newest", "fully read \$newest", "unread false"), alpha.writes)
        rooms.close()
    }

    // capability: conversation.mark-unread
    @Test fun markingUnreadFromHomeDropsAReadThatStillWaitsForTheNetwork() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("one", "\$one", "Hello")))
        val left = ConversationRoom(timeline)
        val conversation = MatrixConversation(backgroundScope, left, work = StandardTestDispatcher(testScheduler))
        conversation.state.first { it.rows.isNotEmpty() }
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(TestRoom(roomInfo(left.id(), "design")))))
        timeline.receiptFailure = IllegalStateException("Offline")
        val read = async { conversation.markRead("\$one") }
        runCurrent()

        assertTrue(rooms.setUnread(left.id(), true))
        timeline.receiptFailure = null
        assertFalse(read.await())
        assertTrue(left.markedUnread)
        conversation.close()
        rooms.close()
    }

    // capability: conversation.mark-unread
    @Test fun markingUnreadAfterMarkingReadStays() = runTest {
        val reading = CompletableDeferred<Unit>()
        val answer = CompletableDeferred<Unit>()
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha", messages = 3u)).apply {
            onMarkRead = { reading.complete(Unit); answer.await() }
        }
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(alpha)))
        val read = async { rooms.setUnread("!a:example.org", false) }
        reading.await()

        assertTrue(rooms.setUnread("!a:example.org", true))
        answer.complete(Unit)
        read.await()
        assertEquals("unread true", alpha.writes.last { it.startsWith("unread") })
        rooms.close()
    }

    // capability: notifications.alert
    @Test fun aRoomYouLeftSaysSoOnReadRooms() = runTest {
        val design = TestRoom(roomInfo("!design:example.org", "design"))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(design)))
        val read = Channel<ReadRoom>(Channel.UNLIMITED)
        backgroundScope.launch { rooms.readRooms.collect { read.trySend(it) } }
        rooms.state.first { !it.loading }

        design.emit(design.info.copy(membership = Membership.LEFT))
        assertEquals(ReadRoom("!design:example.org", null, left = true), read.receive())
        rooms.close()
    }

    // capability: conversation.mark-read
    @Test fun markingEverythingReadReadsEachAndSaysWhichFailed() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha", messages = 3u))
        val beta = TestRoom(roomInfo("!b:example.org", "Beta", messages = 1u)).apply { failWrites = true }
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(alpha, beta)))

        assertEquals(listOf("!b:example.org"), rooms.markAllRead(listOf("!a:example.org", "!b:example.org")))
        assertEquals("unread false", alpha.writes.last())
        rooms.close()
    }

    // capability: home.workspace-switcher
    @Test fun workspacesAndDirectMessagesCarryTheirPictures() = runTest {
        val client = RoomsClient(listOf(
            TestRoom(roomInfo("!harbor:example.org", "Harbor", space = true).copy(avatarUrl = "mxc://example.org/harbor")),
            TestRoom(roomInfo("!sam:example.org", "Sam", direct = true)
                .copy(heroes = listOf(RoomHero("@sam:example.org", "Sam", "mxc://example.org/sam", null, null)))),
            TestRoom(roomInfo("!team:example.org", "Team")),
        ))
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { !it.loading && it.spaces.isNotEmpty() }

        assertEquals("mxc://example.org/harbor", state.spaces.single().avatarUrl)
        assertEquals("A direct message shows the other person", "mxc://example.org/sam", state.rooms.single { it.direct }.avatarUrl)
        assertNull(state.rooms.single { it.name == "Team" }.avatarUrl)
        rooms.close()
    }

    @Test fun anAccountWithNoRoomsFinishesLoading() = runTest {
        val rooms = MatrixRooms(backgroundScope, RoomsClient(emptyList()))
        assertEquals(emptyList<RoomSummary>(), rooms.state.first { !it.loading && it.spacesKnown }.rooms)
        rooms.close()
    }

    @Test fun cachedRoomsShowBeforeTheirWorkspacesAreKnown() = runTest {
        val spacesKnown = CompletableDeferred<Unit>()
        val lookingUp = CompletableDeferred<Unit>()
        val client = RoomsClient(listOf(
            TestRoom(roomInfo("!nuanu:example.org", "Nuanu", space = true)),
            TestRoom(roomInfo("!work:example.org", "Operations")),
            TestRoom(roomInfo("!dm:example.org", "Avery", direct = true)),
        ))
        client.spaces = object : SpaceService(NoHandle) {
            override suspend fun topLevelJoinedSpaces(): List<SpaceRoom> {
                lookingUp.complete(Unit)
                spacesKnown.await()
                return emptyList()
            }
            override suspend fun joinedParentIdsOfChild(childId: String): List<String> =
                if (childId == "!work:example.org") listOf("!nuanu:example.org") else emptyList()
        }
        val rooms = MatrixRooms(backgroundScope, client)
        lookingUp.await()
        val cached = rooms.state.first { !it.loading }
        assertFalse(cached.spacesKnown)
        assertEquals(listOf("Avery", "Operations"), cached.rooms.map { it.name })

        spacesKnown.complete(Unit)
        val known = rooms.state.first { it.spacesKnown }
        assertEquals(setOf("!nuanu:example.org"), known.rooms.single { it.name == "Operations" }.spaceIds)
        rooms.close()
    }

    @Test fun cachedJoinedConversationsAppearBeforeSyncFinishes() = runTest {
        val client = RoomsClient(listOf(
            TestRoom(roomInfo("!z:example.org", "Zebra", direct = true, messages = 3u)),
            TestRoom(roomInfo("!a:example.org", "Alpha")),
            TestRoom(roomInfo("!space:example.org", "Workspace", space = true)),
            TestRoom(roomInfo("!invite:example.org", "Invitation", membership = Membership.INVITED)),
        ))
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { !it.loading }

        assertEquals(listOf("Alpha", "Zebra"), state.rooms.map { it.name })
        assertEquals(UnreadBadge.Count("3"), state.rooms.last().unread)
        assertEquals("Z", state.rooms.last().initials)
        rooms.close()
    }

    // capability: home.dms
    @Test fun directMessagesLeadWithTheNewestAndPreviewIt() = runTest {
        val older = TestRoom(roomInfo("!avery:example.org", "Avery", direct = true), latest(1_000u, "See you at noon", own = false))
        val newer = TestRoom(roomInfo("!blake:example.org", "Blake", direct = true), latest(2_000u, "Shipped it", own = true))
        val client = RoomsClient(listOf(older, newer, TestRoom(roomInfo("!team:example.org", "Team"))))
        val rooms = MatrixRooms(backgroundScope, client)
        val state = rooms.state.first { !it.loading }

        assertEquals(listOf("Blake", "Avery"), state.rooms.filter { it.direct }.map { it.name })
        assertEquals(LatestMessage("Shipped it", 2_000, own = true), state.rooms.first { it.name == "Blake" }.latest)

        older.latest = latest(3_000u, "Running late", own = false)
        older.emit(older.info.copy(numUnreadMessages = 1u))
        val updated = rooms.state.first { state -> state.rooms.any { it.latest?.body == "Running late" } }
        assertEquals(listOf("Avery", "Blake"), updated.rooms.filter { it.direct }.map { it.name })
        rooms.close()
    }

    @Test fun anUpdateToOneRoomKeepsEveryOtherRoomsSummary() = runTest {
        val alpha = TestRoom(roomInfo("!a:example.org", "Alpha"))
        val client = RoomsClient(listOf(alpha, TestRoom(roomInfo("!b:example.org", "Beta"))))
        val rooms = MatrixRooms(backgroundScope, client)
        val before = rooms.state.first { !it.loading }.rooms.single { it.name == "Beta" }

        alpha.emit(alpha.info.copy(numUnreadMessages = 2u))
        val after = rooms.state.first { state -> state.rooms.any { it.unread != UnreadBadge.None } }
        assertSame(before, after.rooms.single { it.name == "Beta" })
        rooms.close()
    }

    @Test fun roomUpdatesMapUnreadAndLeftRoomsIgnoreLateCallbacks() = runTest {
        val room = TestRoom(roomInfo("!a:example.org", "Alpha", direct = true))
        val other = TestRoom(roomInfo("!b:example.org", "Beta"))
        val client = RoomsClient(listOf(room, other))
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.started.await()
        rooms.state.first { !it.loading }

        room.emit(room.info.copy(displayName = "Renamed", topic = "A topic", numUnreadMessages = ULong.MAX_VALUE))
        val renamed = rooms.state.first { state -> state.rooms.any { it.name == "Renamed" } }.rooms.single { it.direct }
        assertEquals("A topic", renamed.topic)
        assertEquals(UnreadBadge.Count("99+"), renamed.unread)

        room.emit(room.info.copy(membership = Membership.LEFT))
        sync.emitEntries(listOf(RoomListEntriesUpdate.Remove(0u)))
        assertEquals(listOf("Beta"), rooms.state.first { state -> state.rooms.none { it.direct } }.rooms.map { it.name })
        room.emit(room.info.copy(displayName = "Stale room", membership = Membership.JOINED))
        other.emit(other.info.copy(displayName = "Beta renamed"))
        assertEquals(listOf("Beta renamed"), rooms.state.first { state -> state.rooms.any { it.name == "Beta renamed" } }.rooms.map { it.name })
        rooms.close()
    }

    // capability: conversation.unread-line
    @Test fun anUnreadRoomKnowsWhereItsUnreadMessagesStart() = runTest {
        val room = TestRoom(roomInfo("!a:example.org", "Alpha", messages = 2u).copy(fullyReadEventId = "\$read"))
        val client = RoomsClient(listOf(room))
        client.services.trySend(RoomsSync())
        val rooms = MatrixRooms(backgroundScope, client)
        assertEquals("\$read", rooms.state.first { !it.loading }.rooms.single().resumeAt)
        rooms.close()
    }

    @Test fun retryReplacesTheSyncAndIgnoresTheOldOnesLateErrorsAndRooms() = runTest {
        val room = TestRoom(roomInfo("!a:example.org", "Alpha"))
        val client = RoomsClient(listOf(room))
        val failed = RoomsSync()
        val replacement = RoomsSync()
        client.services.trySend(failed)
        client.services.trySend(replacement)
        val rooms = MatrixRooms(backgroundScope, client)
        failed.started.await()

        rooms.retry()
        replacement.started.await()
        failed.stopped.await()
        rooms.state.first { it.error == null }
        failed.emitState(SyncServiceState.ERROR)
        failed.emitEntries(listOf(RoomListEntriesUpdate.Reset(listOf(TestRoom(roomInfo("!stale:example.org", "Stale"))))))
        room.emit(room.info.copy(displayName = "Alpha renamed"))
        val state = rooms.state.first { state -> state.rooms.any { it.name == "Alpha renamed" } }
        assertNull(state.error)
        assertEquals(listOf("Alpha renamed"), state.rooms.map { it.name })
        rooms.close()
        replacement.stopped.await()
    }

    @Test fun aBurstOfMessagesAtABusyAccountsScaleStaysWithinBudget() = runTest {
        val spaces = (0 until 10).map { TestRoom(roomInfo("!space$it:example.org", "Space $it", space = true)) }
        val channels = (0 until 440).map { TestRoom(roomInfo("!c$it:example.org", "channel $it")) }
        val people = (0 until 50).map { TestRoom(roomInfo("!d$it:example.org", "Person $it", direct = true)) }
        val listed = (spaces + channels + people).toMutableList<TestRoom>()
        val client = RoomsClient(listed.toList())
        client.spaces = RoomsSpaces(channels.withIndex().associate { (index, room) -> room.info.id to listOf("!space${index % 10}:example.org") })
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.started.await()
        sync.emitEntries(listOf(RoomListEntriesUpdate.Reset(listed.toList())))
        rooms.state.first { state -> state.rooms.size == 490 && state.rooms.none { !it.direct && it.spaceIds.isEmpty() } }

        val started = System.nanoTime()
        repeat(300) { message ->
            val room = if (message % 3 == 0) people[message % people.size] else channels[message % channels.size]
            room.emit(room.info.copy(numUnreadMessages = room.info.numUnreadMessages + 1u))
            val index = listed.indexOf(room)
            listed.removeAt(index)
            listed.add(0, room)
            sync.emitEntries(listOf(RoomListEntriesUpdate.Remove(index.toUInt()), RoomListEntriesUpdate.PushFront(room)))
        }
        val last = channels.last()
        last.emit(last.info.copy(displayName = "last message"))
        rooms.state.first { state -> state.rooms.any { it.name == "last message" } }
        val elapsed = (System.nanoTime() - started) / 1_000_000
        assertTrue("300 messages across 500 rooms took $elapsed ms", elapsed < BurstBudgetMillis)
        rooms.close()
    }

    @Test fun closeStopsEvenSyncThatFinishesAfterCancellationAndRejectsLateRoomChanges() = runTest {
        val room = TestRoom(roomInfo("!a:example.org", "Alpha"))
        val finishing = CompletableDeferred<SyncService>()
        val entered = CompletableDeferred<Unit>()
        val client = RoomsClient(listOf(room))
        client.finish = {
            entered.complete(Unit)
            withContext(NonCancellable) { finishing.await() }
        }
        val rooms = MatrixRooms(backgroundScope, client)
        entered.await()
        val beforeClose = rooms.state.first { !it.loading && it.spacesKnown }
        val closing = async { rooms.close() }
        runCurrent()
        val lateSync = RoomsSync()
        finishing.complete(lateSync)
        closing.await()
        lateSync.stopped.await()

        room.emit(room.info.copy(displayName = "Too late"))
        assertEquals(beforeClose, rooms.state.value)
    }

    // capability: message.send-offline
    @Test fun aSyncThatRunsAgainResumesSendQueuesTheSdkPaused() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        client.sendQueuesEnabled.first { it }
        client.sendQueuesEnabled.value = false

        sync.emitState(SyncServiceState.OFFLINE)
        sync.emitState(SyncServiceState.RUNNING)
        client.sendQueuesEnabled.first { it }
        rooms.close()
    }

    @Test fun aRoomPausedByATemporarySendErrorResumesWhileSyncStaysConnected() = recoverQueueAfterDeleting("later-message")

    private val refusedDeletion = RefusedChange("!a:example.org", "\$refused", RefusedChangeKind.REDACTION)

    // capability: message.delete
    @Test fun aDeletionTheServerRefusesIsCancelledThoughNoConversationIsOpen() = runTest {
        val client = RoomsClient(emptyList())
        client.services.trySend(RoomsSync())
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            client.lookedOnline.first { it }
            val undone = backgroundScope.async { rooms.refusedChanges.first() }
            runCurrent()
            client.wedged.value = listOf(refusedDeletion)
            client.queueUpdates?.onUpdate(refusedDeletion.roomId, RoomSendQueueUpdate.SendError(
                "deletion", QueueWedgeError.GenericApiError("403"), false))
            // What the queue took back is what the conversation on screen hears about.
            assertEquals(listOf(refusedDeletion), withContext(Dispatchers.Default) { withTimeout(5_000) { undone.await() } })
        } finally {
            rooms.close()
        }
    }

    // capability: message.edit
    @Test fun anEditTheServerRefusedBeforeTheAppStartedIsCancelledAtLaunchEvenOffline() = runTest {
        val client = RoomsClient(emptyList())
        client.wedged.value = listOf(RefusedChange("!a:example.org", "\$refused", RefusedChangeKind.EDIT))
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            withContext(Dispatchers.Default) { withTimeout(5_000) { client.wedged.first { it.isEmpty() } } }
        } finally {
            rooms.close()
        }
    }

    // capability: message.delete
    @Test fun aDeletionRefusedWhileOfflineIsCancelledOnceTheQueuesResume() = runTest {
        val client = RoomsClient(emptyList())
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            client.lookedOffline.first { it }
            client.wedged.value = listOf(refusedDeletion)
            client.services.trySend(RoomsSync())
            withContext(Dispatchers.Default) { withTimeout(5_000) { client.wedged.first { it.isEmpty() } } }
        } finally {
            rooms.close()
        }
    }

    @Test fun deletingTheFailedHeadResumesTheRestOfTheRoomQueue() = recoverQueueAfterDeleting("local")

    private fun recoverQueueAfterDeleting(transaction: String) = runTest {
        val room = TestRoom(roomInfo("!paused:example.org", "Paused"))
        val rejected = TestRoom(roomInfo("!rejected:example.org", "Rejected"))
        val client = RoomsClient(listOf(room, rejected))
        client.services.trySend(RoomsSync())
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            client.sendQueuesEnabled.first { it }
            rejected.sendQueueEnabled.value = false
            client.queueUpdates?.onUpdate(rejected.id(), RoomSendQueueUpdate.SendError(
                "rejected", QueueWedgeError.CrossVerificationRequired, false))
            client.queueUpdates?.onUpdate(rejected.id(), RoomSendQueueUpdate.CancelledLocalEvent("unrelated"))
            client.queueUpdates?.onUpdate(room.id(), RoomSendQueueUpdate.NewLocalEvent("local"))
            client.queueUpdates?.onUpdate(room.id(), RoomSendQueueUpdate.NewLocalEvent("later-message"))
            room.sendQueueEnabled.value = false
            client.queueUpdates?.onUpdate(room.id(), RoomSendQueueUpdate.SendError(
                "local", QueueWedgeError.GenericApiError("502 Bad Gateway"), true))

            client.queueUpdates?.onUpdate(room.id(), RoomSendQueueUpdate.CancelledLocalEvent(transaction))
            withContext(Dispatchers.Default) { withTimeout(8_000) { room.sendQueueEnabled.first { it } } }
            assertFalse("Verification failures wait for the user", rejected.sendQueueEnabled.value)
            assertEquals(ConnectionState.Connected, rooms.connection.value)
        } finally {
            rooms.close()
        }
    }

    // capability: composer.send
    @Test fun whatAnExpiredSessionCouldntSendGoesOutAfterSigningInAgain() = runTest {
        val expired = EventSendState.SendingFailed(QueueWedgeError.ExpiredAccessToken, false)
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$old", "Fixed typo", editable = true, editState = expired),
            conversationItem("b", "refused", "Too big", local = true,
                sendState = EventSendState.SendingFailed(QueueWedgeError.GenericApiError("403"), false)),
            conversationItem("c", "txn", "On my way", local = true, sendState = expired)))
        val client = RoomsClient(listOf(TestRoom(roomInfo("!team:example.org", "Team")).also { it.timeline = timeline }))
        client.queued = listOf("edit" to "!team:example.org", "refused" to "!team:example.org", "txn" to "!team:example.org")
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        assertEquals(EventOrTransactionId.EventId("\$old"), timeline.retried.receive())
        assertEquals(EventOrTransactionId.TransactionId("txn"), timeline.retried.receive())
        rooms.close()
    }

    // capability: composer.send
    @Test fun whatAnExpiredSessionCouldntSendGoesOutOnceThoughTheConnectionComesBackMeanwhile() = runTest {
        val expired = EventSendState.SendingFailed(QueueWedgeError.ExpiredAccessToken, false)
        val timeline = ConversationTimeline(listOf(
            conversationItem("a", "\$old", "Fixed typo", editable = true, editState = expired),
            conversationItem("c", "txn", "On my way", local = true, sendState = expired)))
        val sending = CompletableDeferred<Unit>()
        timeline.onRetry = { sending.await() }
        val client = RoomsClient(listOf(TestRoom(roomInfo("!team:example.org", "Team")).also { it.timeline = timeline }))
        client.queued = listOf("edit" to "!team:example.org", "txn" to "!team:example.org")
        val connected = Channel<Unit>(Channel.UNLIMITED)
        client.resumeSending = { connected.trySend(Unit) }
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        assertEquals(EventOrTransactionId.EventId("\$old"), timeline.retried.receive())
        connected.receive()
        // Connections are taken in turn, so hearing the second one means the first has been dealt with.
        repeat(2) {
            sync.emitState(SyncServiceState.OFFLINE)
            sync.emitState(SyncServiceState.RUNNING)
            connected.receive()
        }
        sending.complete(Unit)
        assertEquals(EventOrTransactionId.TransactionId("txn"), timeline.retried.receive())
        rooms.close()
    }

    // capability: composer.send
    @Test fun whatAnExpiredSessionCouldntSendIsTriedAgainWhenItsRoomCouldntBeRead() = runTest {
        val timeline = ConversationTimeline(listOf(conversationItem("c", "txn", "On my way", local = true,
            sendState = EventSendState.SendingFailed(QueueWedgeError.ExpiredAccessToken, false))))
        val room = TestRoom(roomInfo("!team:example.org", "Team"))
        val client = RoomsClient(listOf(room))
        client.queued = listOf("txn" to "!team:example.org")
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        room.opened.receive()
        room.timeline = timeline
        sync.emitState(SyncServiceState.OFFLINE)
        sync.emitState(SyncServiceState.RUNNING)
        assertEquals(EventOrTransactionId.TransactionId("txn"), timeline.retried.receive())
        rooms.close()
    }

    // capability: composer.send
    @Test fun whatStillWaitsGoesOutWhileTheAppIsHidden() = runTest {
        val client = RoomsClient(emptyList())
        client.queued = listOf("offline" to "!a:example.org")
        client.onSend = { client.queueUpdates?.onUpdate("!a:example.org", RoomSendQueueUpdate.SentEvent("offline", "\$sent")) }
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false))
        rooms.unsent.first { it }

        assertTrue(rooms.finishSending())
        assertFalse(rooms.unsent.first())
        rooms.close()
    }

    // capability: composer.attachments
    @Test fun aFileStillOnItsWayToTheSendQueueKeepsTheDeliveryGoing() = runTest {
        val client = RoomsClient(emptyList())
        val holding = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false), outgoing = MutableStateFlow(true))
        assertTrue(holding.unsent.first())
        holding.close()

        var queued = false
        var queuedFirst: Boolean? = null
        client.onSend = { queuedFirst = queued }
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false),
            outgoing = flow { if (!queued) emit(true); queued = true; emit(false) })
        assertTrue(rooms.finishSending())
        assertEquals("The queues can only finish a file they have", true, queuedFirst)
        rooms.close()
    }

    // capability: thread.send-to-channel
    @Test fun aDeliveryStaysForTheChannelCopyOfAReplyItSent() = runTest {
        val client = RoomsClient(emptyList())
        var replied = false
        var copied = false
        client.resumeSending = { replied = true }
        // The copy is on its way once the reply went, and done for whoever waits it out.
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false), outgoing = flow {
            if (replied && !copied) { emit(true); copied = true }
            emit(false)
        })
        assertTrue(rooms.finishSending())
        assertTrue(copied)
        rooms.close()
    }

    // capability: auth.sign-in
    @Test fun theUnsentMessagesOfAnExpiredSessionAreCountedInEveryRoom() = runTest {
        val client = RoomsClient(emptyList())
        client.queued = listOf("first" to "!a:example.org", "second" to "!b:example.org")
        assertEquals(2, unsentCount(client))
    }

    // capability: composer.send
    @Test fun aMessageThatHasntGoneOutByTheTimeTheQueuesGoQuietNeedsAnotherTry() = runTest {
        val client = RoomsClient(emptyList())
        client.queued = listOf("stalled" to "!a:example.org")
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false), sendQuietMillis = 1)
        assertFalse(rooms.finishSending())
        rooms.close()
    }

    // capability: composer.send
    @Test fun whatWaitsBehindARefusedMessageIsNoWorkUntilThatOneIsSentAgain() = runTest {
        val client = RoomsClient(emptyList())
        client.queued = listOf("refused" to "!a:example.org", "behind" to "!a:example.org")
        client.onSend = {
            client.queueUpdates?.onUpdate("!a:example.org", RoomSendQueueUpdate.SendError(
                "refused", QueueWedgeError.GenericApiError("403"), false))
        }
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false))
        assertTrue(rooms.finishSending())
        assertFalse(rooms.unsent.first())

        client.queueUpdates?.onUpdate("!a:example.org", RoomSendQueueUpdate.RetryEvent("refused"))
        assertTrue(rooms.unsent.first())
        rooms.close()
    }

    // capability: composer.send
    @Test fun whatWaitsBehindARefusedDeletionGoesOnceThatIsTakenBack() = runTest {
        val client = RoomsClient(emptyList())
        val room = refusedDeletion.roomId
        client.queued = listOf("deletion" to room, "behind" to room)
        client.onSend = {
            client.wedged.value = listOf(refusedDeletion)
            client.queueUpdates?.onUpdate(room, RoomSendQueueUpdate.SendError("deletion", QueueWedgeError.GenericApiError("403"), false))
        }
        val taking = CompletableDeferred<Unit>()
        val taken = CompletableDeferred<Unit>()
        client.onAbort = { taking.complete(Unit); taken.await() }
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false))
        val sending = async { rooms.finishSending() }
        taking.await()
        assertTrue(rooms.unsent.first())

        taken.complete(Unit)
        client.queueUpdates?.onUpdate(room, RoomSendQueueUpdate.CancelledLocalEvent("deletion"))
        client.queueUpdates?.onUpdate(room, RoomSendQueueUpdate.SentEvent("behind", "\$sent"))
        assertTrue(sending.await())
        assertFalse(rooms.unsent.first())
        rooms.close()
    }

    // capability: composer.send
    @Test fun aRefusedMessageSentAgainWhileItsRefusalSettlesIsWork() = runTest {
        val client = RoomsClient(emptyList())
        client.queued = listOf("refused" to "!a:example.org")
        val looks = Channel<Unit>()
        val rooms = MatrixRooms(backgroundScope, client, foreground = MutableStateFlow(false))
        rooms.unsent.first { it }
        client.lookedOffline.first { it }
        client.onAbort = { looks.send(Unit); looks.receive() }
        fun refuse(transaction: String, room: String) {
            // Taking back a deletion in a room of its own is what keeps the look under way.
            client.wedged.value = listOf(RefusedChange("!c:example.org", "\$refused", RefusedChangeKind.REDACTION))
            client.queueUpdates?.onUpdate(room, RoomSendQueueUpdate.SendError(transaction, QueueWedgeError.GenericApiError("403"), false))
        }
        refuse("refused", "!a:example.org")
        looks.receive()
        client.queueUpdates?.onUpdate("!a:example.org", RoomSendQueueUpdate.RetryEvent("refused"))
        looks.send(Unit)
        client.wedged.first { it.isEmpty() }

        // The next look for refused changes starts once this one has settled.
        refuse("other", "!b:example.org")
        looks.receive()
        client.queueUpdates?.onUpdate("!b:example.org", RoomSendQueueUpdate.CancelledLocalEvent("other"))
        assertTrue(rooms.unsent.first())
        rooms.close()
    }

    // capability: composer.send
    @Test fun aMessageRefusedBeforeTheAppRestartedIsStillNoWork() = runTest {
        val kept = MutableStateFlow(emptySet<String>())
        val before = RoomsClient(emptyList())
        before.queued = listOf("refused" to "!a:example.org")
        before.onSend = {
            before.queueUpdates?.onUpdate("!a:example.org", RoomSendQueueUpdate.SendError(
                "refused", QueueWedgeError.GenericApiError("403"), false))
        }
        val first = MatrixRooms(backgroundScope, before, foreground = MutableStateFlow(false), saveRefused = { kept.value = it })
        assertTrue(first.finishSending())
        withContext(Dispatchers.Default) { withTimeout(5_000) { kept.first { it.isNotEmpty() } } }
        first.close()

        // The SDK gives it back as any other unsent message, and doesn't try it again.
        val after = RoomsClient(emptyList()).apply { queued = before.queued }
        val second = MatrixRooms(backgroundScope, after, foreground = MutableStateFlow(false), sendQuietMillis = 1, refused = kept.value)
        assertTrue(second.finishSending())
        second.close()
    }

    // capability: people.presence
    @Test fun aDirectMessageShowsTheOtherPersonsDotOnceConnected() = runTest {
        val avery = roomInfo("!dm:example.org", "Avery", direct = true)
            .copy(heroes = listOf(RoomHero("@avery:example.org", "Avery", null, null, null)))
        val client = RoomsClient(listOf(TestRoom(avery), TestRoom(roomInfo("!work:example.org", "Operations"))))
        val sync = RoomsSync()
        client.services.trySend(sync)
        val states = mapOf("@me:example.org" to "online", "@avery:example.org" to "online")
        val rooms = MatrixRooms(backgroundScope, client, presenceOf = { states[it] })
        val state = rooms.state.first { state -> state.rooms.any { it.presence != null } }
        assertEquals(mapOf("Avery" to Presence.Active, "Operations" to null), state.rooms.associate { it.name to it.presence })
        rooms.close()
    }

    // capability: home.dm-typing
    @Test fun aDirectMessageSaysWhenTheOtherPersonTypesButNotWhenYouDo() = runTest {
        val dm = TestRoom(roomInfo("!dm:example.org", "Avery", direct = true))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(dm)))
        val typing = dm.typing.filterNotNull().first()
        typing.call(listOf("@me:example.org"))
        typing.call(listOf("@me:example.org", "@avery:example.org"))
        // The list can still be empty here, as the room's typing subscription comes before it's listed.
        rooms.state.first { it.rooms.singleOrNull()?.typing == true }
        typing.call(listOf("@me:example.org"))
        rooms.state.first { it.rooms.singleOrNull()?.typing == false }
        rooms.close()
    }

    // capability: app.offline-banner
    @Test fun aDroppedServerConnectionSaysReconnectingUntilSyncAnswersWithoutAnError() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        // The sync running has been handled, so it can't land after the drop.
        client.sendQueuesEnabled.first { it }

        sync.emitState(SyncServiceState.OFFLINE)
        rooms.connection.first { it == ConnectionState.Reconnecting }
        assertNull("The banner says it, so Home's notice doesn't", rooms.state.value.error)
        sync.emitState(SyncServiceState.RUNNING)
        rooms.connection.first { it == ConnectionState.Connected }
        rooms.close()
    }

    // capability: app.offline-banner
    @Test fun aStalledReconnectingSyncRecyclesAutomaticallyAndBacksOffBetweenAttempts() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client, stalledSyncTimeoutMillis = 120L)
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            var stops = 0
            // Simulate a silent proxy/VPN drop: first stalled restart still gets no response, second recovers.
            sync.confirmsSync = false
            sync.beforeStop = {
                stops++
                if (stops >= 2) sync.confirmsSync = true
            }
            sync.end(SyncServiceState.OFFLINE)
            rooms.connection.first { it == ConnectionState.Reconnecting }
            withContext(Dispatchers.Default) {
                withTimeout(5_000) { rooms.connection.first { it == ConnectionState.Connected } }
            }
            assertEquals(2, stops)
        } finally {
            rooms.close()
        }
    }

    @Test fun aSyncTheServerStopsAnsweringReconnectsByItselfAndOneThatKeepsAnsweringIsLeftAlone() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        // The test's clock: a wait lasts 90 on it, from the moment it starts.
        val now = MutableStateFlow(0)
        val waitingUntil = MutableStateFlow(0)
        val rooms = MatrixRooms(backgroundScope, client, silentSyncWait = {
            val end = now.value + 90
            waitingUntil.value = end
            now.first { it >= end }
        })
        val startAgain = CompletableDeferred<Unit>()
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            waitingUntil.first { it == 90 }
            // An answer starts the wait over, so the end of the first one passes it by.
            now.value = 60
            sync.emitRoomState(RoomListServiceState.RUNNING)
            waitingUntil.first { it == 150 }

            sync.confirmsSync = false
            sync.beforeStart = { startAgain.await() }
            now.value = 150
            rooms.connection.first { it == ConnectionState.Reconnecting }
            sync.stopped.await()
            // What the notice says has changed by now, and the start still goes through.
            startAgain.complete(Unit)
            withContext(Dispatchers.Default) { withTimeout(5_000) { sync.running.first { it } } }
            sync.emitRoomState(RoomListServiceState.RECOVERING)
            rooms.connection.first { it == ConnectionState.Connected }
        } finally {
            startAgain.complete(Unit)
            rooms.close()
        }
    }

    // capability: app.offline-banner
    @Test fun afterAFullWaitWithoutAnAnswerTheNoticeSaysSoUntilSomeoneTriesNowTheNetworkChangesOrTheServerAnswers() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        val again = RoomsSync().apply { confirmsSync = false }
        val third = RoomsSync().apply { confirmsSync = false }
        for (service in listOf(sync, again, third)) client.services.trySend(service)
        val network = MutableSharedFlow<NetworkStatus>()
        // The test's clock: a wait lasts 20 on it, from the moment it starts.
        val now = MutableStateFlow(0)
        val waitingUntil = MutableStateFlow(0)
        val rooms = MatrixRooms(backgroundScope, client, network = network, longWait = {
            val end = now.value + 20
            waitingUntil.value = end
            now.first { it >= end }
        })
        suspend fun connectionBecomes(state: ConnectionState) =
            withContext(Dispatchers.Default) { withTimeout(5_000) { rooms.connection.first { it == state } } }
        suspend fun aWaitStartsAt(time: Int) {
            now.value = time
            withContext(Dispatchers.Default) { withTimeout(5_000) { waitingUntil.first { it == time + 20 } } }
        }
        suspend fun aNewNetwork() {
            network.subscriptionCount.first { it > 0 }
            network.emit(NetworkStatus(true, routeChanged = true))
        }
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            // A sync started over has yet to answer, so it is reconnecting.
            now.value = 100
            rooms.retry()
            connectionBecomes(ConnectionState.Reconnecting)
            aWaitStartsAt(100)
            again.running.first { it }
            // A new network starts the wait over, so the end of the first one passes it by.
            now.value = 110
            aNewNetwork()
            aWaitStartsAt(110)
            now.value = 130
            connectionBecomes(ConnectionState.Stalled)

            // Once it says so, a new network or Try now has it reconnecting again, for another full wait.
            now.value = 200
            aNewNetwork()
            connectionBecomes(ConnectionState.Reconnecting)
            aWaitStartsAt(200)
            now.value = 220
            connectionBecomes(ConnectionState.Stalled)
            now.value = 300
            rooms.retry()
            connectionBecomes(ConnectionState.Reconnecting)
            aWaitStartsAt(300)
            now.value = 320
            connectionBecomes(ConnectionState.Stalled)

            // Once the server has answered, the next break starts from Reconnecting again.
            third.running.first { it }
            third.emitRoomState(RoomListServiceState.RUNNING)
            connectionBecomes(ConnectionState.Connected)
            third.end(SyncServiceState.OFFLINE)
            connectionBecomes(ConnectionState.Reconnecting)
        } finally {
            rooms.close()
        }
    }

    @Test fun aSyncThatKeepsFailingAndStartingAgainByItselfIsStillStartedOver() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync().apply { confirmsSync = false }
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client, stalledSyncTimeoutMillis = 300L, longWait = { awaitCancellation() })
        try {
            sync.running.first { it }
            // The SDK gives up and starts again by itself, over and over, so what the notice says keeps changing.
            val failing = backgroundScope.launch(Dispatchers.Default) {
                while (isActive) {
                    sync.emitState(SyncServiceState.OFFLINE)
                    rooms.connection.first { it == ConnectionState.Reconnecting }
                    sync.emitState(SyncServiceState.RUNNING)
                    rooms.connection.first { it == ConnectionState.Connecting }
                }
            }
            withContext(Dispatchers.Default) { withTimeout(5_000) { sync.stopped.await() } }
            failing.cancel()
        } finally {
            rooms.close()
        }
    }

    @Test fun aNoticeThatSaidItCantConnectStartsOverWhenTheAppReturnsBeforeItsLeavingWasHandled() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync().apply { confirmsSync = false }
        client.services.trySend(sync)
        val foreground = MutableStateFlow(true)
        // The first wait runs out at once; a later one never does.
        val waits = AtomicInteger()
        val rooms = MatrixRooms(backgroundScope, client, foreground,
            longWait = { if (waits.incrementAndGet() > 1) awaitCancellation() })
        try {
            withContext(Dispatchers.Default) { withTimeout(5_000) { rooms.connection.first { it == ConnectionState.Stalled } } }
            // A room that is slow to read keeps what happens next waiting its turn.
            val reading = CompletableDeferred<Unit>()
            val read = CompletableDeferred<Unit>()
            val slow = TestRoom(roomInfo("!team:example.org", "Team")).apply { beforeInfo = { reading.complete(Unit); read.await() } }
            sync.emitEntries(listOf(RoomListEntriesUpdate.Reset(listOf(slow))))
            reading.await()
            foreground.value = false
            sync.running.first { !it }
            foreground.value = true
            sync.running.first { it }
            read.complete(Unit)
            withContext(Dispatchers.Default) { withTimeout(5_000) { rooms.connection.first { it == ConnectionState.Connecting } } }
        } finally {
            rooms.close()
        }
    }

    @Test fun aSyncThatKeepsFailingAndStartingAgainStillSaysWhenThatHasTakenLong() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync().apply { confirmsSync = false }
        client.services.trySend(sync)
        val first = CompletableDeferred<Unit>()
        val waits = AtomicInteger()
        val rooms = MatrixRooms(backgroundScope, client,
            longWait = { if (waits.incrementAndGet() == 1) first.await() else awaitCancellation() })
        try {
            sync.running.first { it }
            // The SDK gives up on a request, finds the server there and starts again, all without an answer.
            sync.emitState(SyncServiceState.OFFLINE)
            rooms.connection.first { it == ConnectionState.Reconnecting }
            sync.emitState(SyncServiceState.RUNNING)
            rooms.connection.first { it == ConnectionState.Connecting }
            // A sync that ends in an error is started again by the app, without an answer either.
            sync.end(SyncServiceState.ERROR)
            sync.running.first { it }

            first.complete(Unit)
            withContext(Dispatchers.Default) { withTimeout(5_000) { rooms.connection.first { it == ConnectionState.Stalled } } }
        } finally {
            rooms.close()
        }
    }

    // capability: app.offline-banner
    @Test fun aNetworkThatComesBackEndsOfflineAtOnce() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val network = MutableSharedFlow<NetworkStatus>(replay = 1)
        val rooms = MatrixRooms(backgroundScope, client, network = network)
        sync.running.first { it }

        // Offline, the SDK polls the server with pauses that grow to minutes; the phone knows sooner.
        sync.end(SyncServiceState.OFFLINE)
        rooms.connection.first { it == ConnectionState.Reconnecting }
        network.tryEmit(NetworkStatus(true))
        sync.running.first { it }
        rooms.connection.first { it == ConnectionState.Connected }
        rooms.close()
    }

    @Test fun networkRecoveryDoesNotWaitForRoomListWorkToPublishOffline() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        val resuming = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        client.resumeSending = { resuming.complete(Unit); release.await() }
        client.services.trySend(sync)
        val network = MutableSharedFlow<NetworkStatus>()
        val rooms = MatrixRooms(backgroundScope, client, network = network)
        try {
            resuming.await()
            network.subscriptionCount.first { it > 0 }
            sync.end(SyncServiceState.OFFLINE)
            network.emit(NetworkStatus(true))
            release.complete(Unit)
            withContext(Dispatchers.Default) { withTimeout(5_000) { sync.running.first { it } } }
        } finally {
            release.complete(Unit)
            rooms.close()
        }
    }

    @Test fun syncRunsOnlyInTheForegroundWhileAPushStillResolvesItsEvent() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val foreground = MutableStateFlow(false)
        val rooms = MatrixRooms(backgroundScope, client, foreground)

        // The lookup waits for the sync on the clock; on the test's virtual time its timeout would fire before the rooms publish it.
        assertSame(NotificationStatus.EventNotFound, withContext(Dispatchers.Default) { rooms.notification("!team:example.org", "\$event") })
        assertSame(sync, (client.notificationSetup as NotificationProcessSetup.SingleProcess).syncService)
        sync.stopped.await()
        assertFalse("A hidden app keeps its sync stopped", sync.running.value)
        foreground.value = true
        sync.running.first { it }
        foreground.value = false
        sync.running.first { !it }
        rooms.close()
    }

    @Test fun aNetworkRestartCannotLeaveSyncRunningAfterTheAppIsHidden() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val foreground = MutableStateFlow(true)
        val network = MutableSharedFlow<NetworkStatus>()
        val rooms = MatrixRooms(backgroundScope, client, foreground, network)
        val starting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            network.subscriptionCount.first { it > 0 }
            sync.beforeStart = { withContext(NonCancellable) { starting.complete(Unit); release.await() } }
            network.emit(NetworkStatus(true))
            starting.await()
            foreground.value = false
            rooms.connection.first { it == ConnectionState.Paused }
            release.complete(Unit)
            network.emit(NetworkStatus(true))
            sync.stopped.await()
            assertFalse("The app is hidden, so its live sync must stay stopped", sync.running.value)
        } finally {
            release.complete(Unit)
            rooms.close()
        }
    }

    @Test fun aLateRoomResponseFromThePreviousRouteCannotConfirmTheNewConnection() = lateRoomResponse(background = false)

    @Test fun returningToTheAppNeedsAFreshRoomResponse() = lateRoomResponse(background = true)

    private fun lateRoomResponse(background: Boolean) = runTest {
        val dm = TestRoom(roomInfo("!dm:example.org", "Avery", direct = true))
        val client = RoomsClient(listOf(dm))
        val sync = RoomsSync()
        client.services.trySend(sync)
        val network = MutableSharedFlow<NetworkStatus>()
        val foreground = MutableStateFlow(true)
        val rooms = MatrixRooms(backgroundScope, client, foreground, network)
        val stopping = CompletableDeferred<Unit>()
        val releaseStop = CompletableDeferred<Unit>()
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            network.subscriptionCount.first { it > 0 }
            val typing = dm.typing.filterNotNull().first()
            val oldResponse = sync.pendingRoomResponse()
            val startedAgain = CompletableDeferred<Unit>()
            sync.confirmsSync = false
            sync.beforeStart = { startedAgain.complete(Unit) }
            sync.beforeStop = { stopping.complete(Unit); releaseStop.await(); sync.emitState(SyncServiceState.IDLE) }
            if (background) foreground.value = false else network.emit(NetworkStatus(true, routeChanged = true))
            stopping.await()
            val interrupted = if (background) ConnectionState.Paused else ConnectionState.Reconnecting
            rooms.connection.first { it == interrupted }

            oldResponse()
            // Typing flows through the same room event queue, so the old response has been handled.
            typing.call(listOf("@avery:example.org"))
            rooms.state.first { it.rooms.singleOrNull()?.typing == true }
            assertEquals(interrupted, rooms.connection.value)
            releaseStop.complete(Unit)
            if (background) foreground.value = true
            startedAgain.await()
            sync.running.first { it }
            oldResponse()
            typing.call(emptyList())
            rooms.state.first { it.rooms.singleOrNull()?.typing == false }
            assertEquals(ConnectionState.Reconnecting, rooms.connection.value)

            sync.emitRoomState(RoomListServiceState.RUNNING)
            rooms.connection.first { it == ConnectionState.Connected }
        } finally {
            releaseStop.complete(Unit)
            rooms.close()
        }
    }

    @Test fun changingTheDefaultRouteRestartsAStaleRunningSyncAndResumesSending() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val network = MutableSharedFlow<NetworkStatus>()
        val rooms = MatrixRooms(backgroundScope, client, network = network)
        try {
            client.sendQueuesEnabled.first { it }
            network.subscriptionCount.first { it > 0 }
            client.sendQueuesEnabled.value = false
            network.emit(NetworkStatus(true, routeChanged = true))
            withContext(Dispatchers.Default) {
                withTimeout(5_000) { client.sendQueuesEnabled.first { it } }
            }
            assertEquals(ConnectionState.Connected, rooms.connection.value)
        } finally {
            rooms.close()
        }
    }

    @Test fun returningToTheAppWaitsForANewServerResponse() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val foreground = MutableStateFlow(true)
        val rooms = MatrixRooms(backgroundScope, client, foreground)
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            foreground.value = false
            rooms.connection.first { it == ConnectionState.Paused }
            sync.stopped.await()
            sync.confirmsSync = false
            foreground.value = true
            sync.running.first { it }
            sync.emitEntries(listOf(RoomListEntriesUpdate.Reset(listOf(TestRoom(roomInfo("!team:example.org", "Team"))))))
            rooms.state.first { it.rooms.any { room -> room.name == "Team" } }
            assertEquals(ConnectionState.Reconnecting, rooms.connection.value)
            sync.emitRoomState(RoomListServiceState.RUNNING)
            rooms.connection.first { it == ConnectionState.Connected }
        } finally {
            rooms.close()
        }
    }

    @Test fun aSyncThatEndsWhileTheAppIsOpenRunsAgain() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        sync.running.first { it }

        // Offline mode covers a lost network; a sync that stopped on its own or failed otherwise waits for nobody.
        for (end in listOf(SyncServiceState.TERMINATED, SyncServiceState.ERROR)) {
            sync.end(end)
            withContext(Dispatchers.Default) { withTimeout(5_000) { sync.running.first { it } } }
        }
        rooms.close()
    }

    @Test fun successfulRecoveriesDoNotAccumulateRetryDelays() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            sync.running.first { it }
            withContext(Dispatchers.Default) {
                withTimeout(5_000) {
                    repeat(8) {
                        sync.end(SyncServiceState.ERROR)
                        sync.running.first { it }
                    }
                }
            }
        } finally {
            rooms.close()
        }
    }

    @Test fun aTemporaryFailurePreparingSyncRecoversWithoutAClick() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        val failNext = java.util.concurrent.atomic.AtomicBoolean(true)
        client.services.trySend(sync)
        client.finish = {
            if (failNext.getAndSet(false)) throw IllegalStateException("Store temporarily busy")
            client.services.receive()
        }
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            withContext(Dispatchers.Default) { withTimeout(5_000) { sync.running.first { it } } }
            assertNull(rooms.state.first { it.error == null }.error)
        } finally {
            rooms.close()
        }
    }

    @Test fun startingSyncDoesNotClaimConnectedBeforeTheServerAnswers() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync().apply { confirmsSync = false }
        client.services.trySend(sync)
        val rooms = MatrixRooms(backgroundScope, client)
        try {
            sync.started.await()
            sync.emitEntries(listOf(RoomListEntriesUpdate.Reset(listOf(TestRoom(roomInfo("!team:example.org", "Team"))))))
            rooms.state.first { it.rooms.any { room -> room.name == "Team" } }
            assertEquals(ConnectionState.Connecting, rooms.connection.value)
            sync.emitRoomState(RoomListServiceState.RUNNING)
            rooms.connection.first { it == ConnectionState.Connected }
        } finally {
            rooms.close()
        }
    }

    @Test fun losingTheNetworkIsDistinctFromWaitingForTheServer() = runTest {
        val client = RoomsClient(emptyList())
        val sync = RoomsSync()
        client.services.trySend(sync)
        val network = MutableStateFlow(NetworkStatus(true))
        val rooms = MatrixRooms(backgroundScope, client, network = network)
        try {
            rooms.connection.first { it == ConnectionState.Connected }
            network.value = NetworkStatus(false)
            withContext(Dispatchers.Default) { withTimeout(5_000) { rooms.connection.first { it == ConnectionState.Offline } } }
            sync.confirmsSync = false
            sync.end(SyncServiceState.OFFLINE)
            network.value = NetworkStatus(true)
            rooms.connection.first { it == ConnectionState.Reconnecting }
            sync.emitRoomState(RoomListServiceState.RUNNING)
            rooms.connection.first { it == ConnectionState.Connected }
        } finally {
            rooms.close()
        }
    }

    // capability: home.dms
    @Test fun directMessagePreviewsSanitizeMarkdownBackticksLinksAndMentions() = runTest {
        val cyrillicBackticks = TestRoom(roomInfo("!c:example.org", "Alex", direct = true),
            latest(4_000u, "Запускаю живой план для `revit-work` и **деплой**", own = false))
        val markdownMention = TestRoom(roomInfo("!m:example.org", "Dmitry", direct = true),
            latest(3_000u, "[Dmitry Ukhanov](https://matrix.to/#/@dmitry.ukhanov:matrix.org) посмотри [релиз](https://example.org/r)", own = false))
        val htmlMention = TestRoom(roomInfo("!h:example.org", "Mira", direct = true),
            latest(2_000u, "[Dmitry Ukhanov](https://matrix.to/#/@dmitry.ukhanov:matrix.org)\n\n`sshd`", own = false,
                html = "<p><a href=\"https://matrix.to/#/@dmitry.ukhanov:matrix.org\">Dmitry Ukhanov</a></p><p><code>sshd</code></p>"))
        val reply = TestRoom(roomInfo("!r:example.org", "Sam", direct = true),
            latest(1_000u, "> <@bob:example.org> Old line\n\nNew `fix_1` ready", own = true))
        val rooms = MatrixRooms(backgroundScope, RoomsClient(listOf(cyrillicBackticks, markdownMention, htmlMention, reply)))
        val state = rooms.state.first { !it.loading }
        val previews = state.rooms.associate { it.name to it.latest?.body }
        assertEquals("Запускаю живой план для revit-work и деплой", previews["Alex"])
        assertEquals("@Dmitry Ukhanov посмотри релиз", previews["Dmitry"])
        assertEquals("@Dmitry Ukhanov sshd", previews["Mira"])
        assertEquals("New fix_1 ready", previews["Sam"])
        rooms.close()
    }

    @Test fun previewSanitizerPreservesCodeFencesIdentifiersUrlsAndHandlesLargeBacktickInput() {
        assertEquals("See @sam", sanitizePreviewText("See https://matrix.to/#/@sam:example.org",
            "<p>See https://matrix.to/#/@sam:example.org</p>", singleLine = true))
        assertEquals("https://example.org/docs#/@alice:example.org",
            sanitizePreviewText("https://example.org/docs#/@alice:example.org", null, singleLine = true))
        assertEquals("foo__bar__baz Release [v2]",
            sanitizePreviewText("foo__bar__baz [Release [v2]](https://example.org/v2)", null, singleLine = true))
        assertEquals("> keep\n**literal**",
            sanitizePreviewText("```\n> keep\n**literal**\n```", null, singleLine = false))
        val pathological = (1..2_000).joinToString(" ") { "`".repeat((it % 5) + 1) }
        val started = System.nanoTime()
        val result = sanitizePreviewText(pathological, null, singleLine = true)
        val elapsedMs = (System.nanoTime() - started) / 1_000_000
        assertTrue("Bounded preview sanitization took $elapsedMs ms", elapsedMs < 250 && result.isNotEmpty())
    }
}

// About three times the 14–38 ms measured locally; rebuilding the whole list per message took 400–750 ms.
private const val BurstBudgetMillis = 120L

private class RoomsClient(var cached: List<Room>) : Client(NoHandle) {
    var notificationSetup: NotificationProcessSetup? = null
    var lookup: suspend (String, String) -> NotificationStatus = { _, _ -> NotificationStatus.EventNotFound }
    override suspend fun notificationClient(processSetup: NotificationProcessSetup): NotificationClient {
        notificationSetup = processSetup
        return object : NotificationClient(NoHandle) {
            override suspend fun getNotification(roomId: String, eventId: String): NotificationStatus = lookup(roomId, eventId)
        }
    }
    @Volatile var queueUpdates: SendQueueRoomUpdateListener? = null
    /** What waits in the send queues since before, by transaction and room. */
    var queued = emptyList<Pair<String, String>>()
    /** Changes the server refused, still at the head of their rooms' send queues. */
    val wedged = MutableStateFlow(emptyList<RefusedChange>())
    /** Whether the app has looked for refused changes while the send queues were held, and once they ran. */
    val lookedOffline = MutableStateFlow(false)
    val lookedOnline = MutableStateFlow(false)
    /** Holds back the answer about [wedged]. */
    var onAbort: suspend () -> Unit = {}
    override suspend fun abortRefusedChanges(): List<RefusedChange> {
        if (wedged.value.isNotEmpty()) onAbort()
        (if (sendQueuesEnabled.value) lookedOnline else lookedOffline).value = true
        return wedged.getAndUpdate { emptyList() }
    }
    override suspend fun subscribeToSendQueueUpdates(listener: SendQueueRoomUpdateListener): TaskHandle {
        queueUpdates = listener
        // As the SDK does before it returns.
        queued.forEach { (transaction, room) -> listener.onUpdate(room, RoomSendQueueUpdate.NewLocalEvent(transaction)) }
        return RoomsHandle()
    }
    val sendQueuesEnabled = MutableStateFlow(false)
    var resumeSending: suspend () -> Unit = {}
    /** What the queues do once they run, after the call that woke them, as in the SDK. */
    var onSend: () -> Unit = {}
    override suspend fun enableAllSendQueues(enable: Boolean) {
        resumeSending()
        // Told to run again while they run, they don't send a second time.
        if (!sendQueuesEnabled.getAndUpdate { enable } && enable) CoroutineScope(Dispatchers.Default).launch { onSend() }
    }
    var spaces: SpaceService = RoomsSpaces()
    override suspend fun spaceService(): SpaceService = spaces
    val services = Channel<SyncService>(Channel.UNLIMITED)
    var finish: suspend () -> SyncService = { services.receive() }
    override fun rooms(): List<Room> = cached
    override fun userId(): String = "@me:example.org"
    override fun getRoom(roomId: String): Room? = cached.firstOrNull { it.id() == roomId }
    override fun syncService(): SyncServiceBuilder = object : SyncServiceBuilder(NoHandle) {
        override fun withOfflineMode(): SyncServiceBuilder = this
        override suspend fun finish(): SyncService = this@RoomsClient.finish()
    }
}

private class TestRoom(var info: RoomInfo, var latest: LatestEventValue = LatestEventValue.None) : Room(NoHandle) {
    var timeline: Timeline? = null
    /** The channel's own messages, without the replies in its threads. */
    private val channel = object : Timeline(NoHandle) {
        override suspend fun markAsRead(receiptType: ReceiptType) {
            if (failWrites) throw IllegalStateException("Offline")
            if (receiptType == ReceiptType.READ) writes += "channel read"
            onChannelRead()
        }
    }
    var onChannelRead: () -> Unit = {}
    /** The room's newest event, which may be a reply in a thread. */
    var newest = "\$newest"
    private val whole = object : Timeline(NoHandle) {
        override suspend fun latestEventId(): String = newest
        override suspend fun sendReadReceipt(receiptType: ReceiptType, eventId: String) {
            if (failWrites) throw IllegalStateException("Offline")
            onMarkRead()
            writes += (if (receiptType == ReceiptType.READ) "read " else "fully read ") + eventId
        }
    }
    override suspend fun timeline(): Timeline = whole
    val opened = Channel<Unit>(Channel.UNLIMITED)
    override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
        if (configuration.focus == TimelineFocus.Live(hideThreadedEvents = true)) return channel
        val now = timeline
        opened.trySend(Unit)
        return checkNotNull(now)
    }
    val sendQueueEnabled = MutableStateFlow(true)
    override fun isSendQueueEnabled() = sendQueueEnabled.value
    override fun enableSendQueue(enable: Boolean) { sendQueueEnabled.value = enable }
    private var listener: RoomInfoListener? = null
    val typing = MutableStateFlow<TypingNotificationsListener?>(null)
    override fun ownUserId(): String = "@me:example.org"
    override fun subscribeToTypingNotifications(listener: TypingNotificationsListener): TaskHandle {
        typing.value = listener
        return RoomsHandle()
    }
    var unreadable = false
    var favourite: Boolean? = null
    var failFavourite = false
    val writes = mutableListOf<String>()
    var failWrites = false
    override suspend fun markAsRead(receiptType: ReceiptType) = whole.sendReadReceipt(receiptType, newest)
    var onMarkRead: suspend () -> Unit = {}
    override suspend fun setUnreadFlag(newValue: Boolean) {
        if (failWrites) throw IllegalStateException("Offline")
        writes += "unread $newValue"
    }
    override suspend fun setIsFavourite(isFavourite: Boolean, tagOrder: Double?) {
        if (failFavourite) throw IllegalStateException("Offline")
        favourite = isFavourite
    }
    override fun id(): String = info.id
    var beforeInfo: suspend () -> Unit = {}
    override suspend fun roomInfo(): RoomInfo {
        beforeInfo()
        return if (unreadable) throw IllegalStateException("Store busy") else info
    }
    override suspend fun latestEvent(): LatestEventValue = latest
    override fun subscribeToRoomInfoUpdates(listener: RoomInfoListener): TaskHandle {
        this.listener = listener
        return RoomsHandle()
    }
    fun emit(info: RoomInfo) {
        this.info = info
        listener?.call(info)
    }
}

private class RoomsSync : SyncService(NoHandle) {
    var beforeStart: suspend () -> Unit = {}
    var beforeStop: suspend () -> Unit = {}
    var confirmsSync = true
    private var roomStateListener: RoomListServiceStateListener? = null
    private var lastRoomState = RoomListServiceState.INITIAL
    val started = CompletableDeferred<Unit>()
    val stopped = CompletableDeferred<Unit>()
    val teardownStarted = CompletableDeferred<Unit>()
    private var stateListener: SyncServiceStateObserver? = null
    private var entriesListener: RoomListEntriesListener? = null
    private var activeFilter = false
    override fun roomListService(): RoomListService = object : RoomListService(NoHandle) {
        override fun state(listener: RoomListServiceStateListener): TaskHandle {
            roomStateListener = listener
            listener.onUpdate(lastRoomState)
            return RoomsHandle()
        }
        override suspend fun allRooms(): RoomList = object : RoomList(NoHandle) {
            override fun close() { super.close(); teardownStarted.complete(Unit) }
            override fun entriesWithDynamicAdapters(pageSize: UInt, listener: RoomListEntriesListener): RoomListEntriesWithDynamicAdaptersResult {
                entriesListener = listener
                return object : RoomListEntriesWithDynamicAdaptersResult(NoHandle) {
                    override fun entriesStream(): TaskHandle = RoomsHandle()
                    override fun controller(): RoomListDynamicEntriesController = object : RoomListDynamicEntriesController(NoHandle) {
                        override fun setFilter(kind: RoomListEntriesDynamicFilterKind): Boolean {
                            activeFilter = kind is RoomListEntriesDynamicFilterKind.All
                            return activeFilter
                        }
                    }
                }
            }
        }
    }
    override fun state(listener: SyncServiceStateObserver): TaskHandle {
        stateListener = listener
        return RoomsHandle()
    }
    val running = MutableStateFlow(false)
    override suspend fun start() {
        beforeStart()
        if (running.value) return
        // Queued before a test sees the sync run, so a state the test emits next lands after it rather than being cleared by it.
        emitState(SyncServiceState.RUNNING)
        running.value = true
        started.complete(Unit)
    }
    override suspend fun stop() {
        beforeStop()
        running.value = false
        stopped.complete(Unit)
    }
    fun emitState(state: SyncServiceState) {
        stateListener?.onUpdate(state)
        if (confirmsSync && state == SyncServiceState.RUNNING) emitRoomState(RoomListServiceState.RUNNING)
    }
    fun pendingRoomResponse(): () -> Unit {
        val listener = checkNotNull(roomStateListener)
        return { listener.onUpdate(RoomListServiceState.RUNNING) }
    }
    fun emitRoomState(state: RoomListServiceState) {
        lastRoomState = state
        roomStateListener?.onUpdate(state)
    }
    fun end(state: SyncServiceState) {
        running.value = false
        emitState(state)
    }
    fun emitEntries(updates: List<RoomListEntriesUpdate>) {
        if (activeFilter) entriesListener?.onUpdate(updates)
    }
}

/** What you may do in a room; the event type objects compare through the SDK, so they're told apart by type. */
internal class TestPowers(private val post: Boolean = true, private val name: Boolean = true, private val topic: Boolean = true,
    private val invite: Boolean = true, private val pin: Boolean = true, private val spaceChild: Boolean = true) : RoomPowerLevels(NoHandle) {
    override fun canOwnUserSendMessage(message: MessageLikeEventType): Boolean = post || message !is MessageLikeEventType.RoomMessage
    override fun canOwnUserSendState(stateEvent: StateEventType): Boolean = when (stateEvent) {
        is StateEventType.RoomName -> name
        is StateEventType.RoomTopic -> topic
        is StateEventType.SpaceChild -> spaceChild
        else -> true
    }
    override fun canOwnUserInvite(): Boolean = invite
    override fun canOwnUserPinUnpin(): Boolean = pin
}

private class RoomsHandle : TaskHandle(NoHandle) {
    override fun cancel() = Unit
}

internal fun roomInfo(
    id: String,
    name: String,
    direct: Boolean = false,
    messages: ULong = 0u,
    space: Boolean = false,
    membership: Membership = Membership.JOINED,
    inviter: RoomMember? = null,
) = RoomInfo(
    id = id, encryptionState = EncryptionState.NOT_ENCRYPTED, creators = null,
    displayName = name, rawName = name, topic = null, avatarUrl = null,
    isDirect = direct, isDm = direct, isPublic = null, isSpace = space,
    successorRoom = null, isFavourite = false, isLowPriority = false,
    canonicalAlias = null, alternativeAliases = emptyList(), membership = membership,
    inviter = inviter, heroes = emptyList(), activeMembersCount = 2u, invitedMembersCount = 0u,
    joinedMembersCount = 2u, activeServiceMembersCount = 0u, serviceMembers = emptyList(),
    highlightCount = 0u, notificationCount = 0u, cachedUserDefinedNotificationMode = null,
    hasRoomCall = false, activeRoomCallParticipants = emptyList(),
    activeRoomCallConsensusIntent = RtcCallIntentConsensus.None, isMarkedUnread = false,
    numUnreadMessages = messages, numUnreadNotifications = 0u, numUnreadMentions = 0u,
    fullyReadEventId = null, pinnedEventIds = emptyList(), joinRule = null,
    historyVisibility = RoomHistoryVisibility.Shared, powerLevels = null, roomVersion = null,
    privilegedCreatorsRole = false,
)

private fun latest(timestamp: ULong, body: String, own: Boolean, html: String? = null) = LatestEventValue.Remote(
    timestamp = timestamp, sender = "@sam:example.org", isOwn = own,
    profile = ProfileDetails.Ready("Sam", false, null, null, null),
    content = TimelineItemContent.MsgLike(MsgLikeContent(
        MsgLikeKind.Message(MessageContent(
            MessageType.Text(TextMessageContent(body, html?.let { FormattedBody(MessageFormat.Html, it) })), body, false, null)),
        null, null, null,
    )),
)

private class RoomsSpaces(private val parents: Map<String, List<String>> = emptyMap()) : SpaceService(NoHandle) {
    override suspend fun topLevelJoinedSpaces(): List<SpaceRoom> = emptyList()
    override suspend fun joinedParentIdsOfChild(childId: String): List<String> = parents[childId].orEmpty()
}
