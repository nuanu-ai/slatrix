package ai.nuanu.slatrix.push

import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import ai.nuanu.slatrix.core.IdentityState
import ai.nuanu.slatrix.core.IdentityStatus
import ai.nuanu.slatrix.core.NotificationPreferences
import ai.nuanu.slatrix.core.NotifyAbout
import ai.nuanu.slatrix.core.ReadRoom
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.*
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class PushNotificationsTest {
    @Test fun identityConfirmationKeepsResolvedMessageContentPrivateByDefault() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)

        for ((event, identity) in listOf(
            "\$default" to null,
            "\$unknown" to IdentityState(),
            "\$unverified" to IdentityState(status = IdentityStatus.Unverified),
        )) {
            manager.cancelAll()
            PushNotifications(context).show("@alex:example.org", "!team:example.org", event, notificationMessage(), identity)

            val notification = manager.activeNotifications.single().notification
            assertEquals("Slatrix", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
            assertEquals("New message", notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        }

        manager.cancelAll()
        PushNotifications(context).show("@alex:example.org", "!team:example.org", "\$new-account", notificationMessage(),
            IdentityState(status = IdentityStatus.Unverified, hasIdentity = false))
        assertEquals("Sam: Review budget?", manager.activeNotifications.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    // capability: people.names
    @Test fun aNotificationNamesItsSenderAndWhoItMentionsNeverByTheirIDs() = runTest {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        val room = object : Room(NoHandle) {
            override suspend fun member(userId: String) = RoomMember(userId, "Mira Chen", null, null, null, MembershipState.Join, false,
                PowerLevel.Value(0), false, uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
            override fun close() {}
        }
        val client = object : Client(NoHandle) { override fun getRoom(roomId: String) = room }

        PushNotifications(context).deliver(client, "@alex:example.org", "!team:example.org", "\$names",
            notificationMessage("Can you look, @mira:example.org?", senderName = null), IdentityState(status = IdentityStatus.Unverified, hasIdentity = false))

        assertEquals("sam: Can you look, @Mira Chen?",
            manager.activeNotifications.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    @Test fun sdkPrivacyDecisionsAndDismissedDuplicatesSurviveNotificationDelivery() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        val notifications = PushNotifications(context)
        val user = "@alex:example.org"
        val room = "!team:example.org"

        notifications.show(user, room, "\$filtered", NotificationStatus.EventFilteredOut)
        notifications.show(user, room, "\$redacted", NotificationStatus.EventRedacted)
        assertTrue(manager.activeNotifications.isEmpty())

        notifications.show(user, room, "\$resolved", notificationMessage(), identity = IdentityState(status = IdentityStatus.Verified))
        val notification = manager.activeNotifications.single().notification
        assertEquals("Team", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals("Sam: Review budget?", notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertEquals(Notification.VISIBILITY_PRIVATE, notification.visibility)
        assertEquals("New message", notification.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertTrue(notification.contentIntent.isImmutable)
        val target = shadowOf(notification.contentIntent).savedIntent
        assertEquals(user, target.getStringExtra(PushNotifications.USER_ID))
        assertEquals(room, target.getStringExtra(PushNotifications.ROOM_ID))

        manager.cancelAll()
        PushNotifications(context).show(user, room, "\$resolved", notificationMessage(), identity = IdentityState(status = IdentityStatus.Verified))
        assertTrue("A repeated gateway delivery must not resurrect a dismissed notification", manager.activeNotifications.isEmpty())

        notifications.show(user, room, "\$missing", NotificationStatus.EventNotFound)
        val fallback = manager.activeNotifications.single().notification
        assertEquals("Slatrix", fallback.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals("New message", fallback.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    // capability: notifications.alert
    @Test fun aPushForAnEventNobodyCanFindAlertsOnlyInAJoinedRoom() = runTest {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        val notifications = PushNotifications(context)
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override fun membership() = Membership.JOINED
            }
        }

        assertFalse("A room not yet available must leave delivery retryable",
            notifications.deliver(client, "@alex:example.org", "!forged:example.org", "\$missing", NotificationStatus.EventNotFound, null))
        assertFalse(notifications.deliver(client, "@alex:example.org", "!forged:example.org", "\$unresolved", null, null))
        assertTrue(manager.activeNotifications.isEmpty())

        assertTrue(notifications.deliver(client, "@alex:example.org", "!team:example.org", "\$missing", NotificationStatus.EventNotFound, null))
        assertEquals("New message", manager.activeNotifications.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    // capability: notifications.previews
    @Test fun withoutPreviewsAnAlertHidesSenderConversationAndTextButStillOpensItsMessage() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        val verified = IdentityState(status = IdentityStatus.Verified)
        PushNotifications(context).show("@alex:example.org", "!team:example.org", "\$shown", notificationMessage(), verified)

        NotificationPreferences(context, "@alex:example.org").previews = false
        assertTrue("Alerts already showing text come down", manager.activeNotifications.isEmpty())
        PushNotifications(context).show("@alex:example.org", "!team:example.org", "\$hidden", notificationMessage(), verified)
        val notification = manager.activeNotifications.single().notification
        assertEquals("Slatrix", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals("New message", notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        val shown = notification.extras.keySet().joinToString { notification.extras.get(it).toString() }
        assertFalse(shown, "Review budget" in shown || "Sam" in shown || "Team" in shown)
        assertEquals("!team:example.org", shadowOf(notification.contentIntent).savedIntent.getStringExtra(PushNotifications.ROOM_ID))
    }

    // capability: notifications.defaults
    @Test fun choosingNothingRaisesNoAlertsOnThisPhone() = runTest {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        NotificationPreferences(context, "@alex:example.org").setNotifyAbout(object : NotificationSettings(NoHandle) {}, NotifyAbout.None)

        PushNotifications(context).show("@alex:example.org", "!team:example.org", "\$quiet", notificationMessage(),
            IdentityState(status = IdentityStatus.Verified))
        assertTrue(manager.activeNotifications.isEmpty())

        PushNotifications(context).show("@sam:example.org", "!team:example.org", "\$for-sam", notificationMessage(),
            IdentityState(status = IdentityStatus.Verified))
        assertEquals("Sam: Review budget?", manager.activeNotifications.single().notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    @Test fun aColdStartWaitsBrieflyForTheIdentityBeforeChoosingWhatToShow() = runTest {
        val identity = MutableStateFlow(IdentityState())
        val known = async { PushNotifications.knownIdentity(identity) }
        runCurrent()
        identity.value = IdentityState(status = IdentityStatus.Verified)
        assertEquals(IdentityStatus.Verified, known.await()?.status)

        identity.value = IdentityState()
        assertEquals(IdentityStatus.Unknown, PushNotifications.knownIdentity(identity)?.status)
    }

    @Test fun theOpenConversationRaisesNoAlertAndClearingARoomRemovesOnlyItsAlerts() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)

        PushNotifications.watched = "!team:example.org" to null
        try {
            notifications.show("@alex:example.org", "!team:example.org", "\$while-open", notificationMessage(), verified)
            assertTrue(manager.activeNotifications.isEmpty())
        } finally {
            PushNotifications.watched = null
        }

        notifications.show("@alex:example.org", "!team:example.org", "\$first", notificationMessage(), verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$second", notificationMessage(), verified)
        notifications.show("@alex:example.org", "!other:example.org", "\$elsewhere", notificationMessage(), verified)
        notifications.clear("!team:example.org")

        val remaining = manager.activeNotifications.single().notification
        assertEquals("!other:example.org", shadowOf(remaining.contentIntent).savedIntent.getStringExtra(PushNotifications.ROOM_ID))
    }

    @Test fun clearMessagesRemovesMessageAlertsWithoutCancellingLaterReminders() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)

        notifications.show("@alex:example.org", "!team:example.org", "\$m1", notificationMessage(), verified)
        notifications.show("@alex:example.org", "!other:example.org", "\$m2", notificationMessage(), verified)
        notifications.remind("@alex:example.org", "!team:example.org", "\$r1", "Team", "Reminder: Ship it")

        notifications.clearMessages("!team:example.org")
        assertEquals(setOf("\$m2", "\$r1"), manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        }.toSet())

        notifications.clearMessages()
        assertEquals(listOf("\$r1"), manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        })
    }

    @Test fun anOpenThreadSuppressesAndClearsOnlyItsOwnAlerts() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)

        PushNotifications.watched = "!team:example.org" to "\$root"
        try {
            notifications.show("@alex:example.org", "!team:example.org", "\$same-thread",
                notificationMessage(threadId = "\$root"), verified)
            notifications.show("@alex:example.org", "!team:example.org", "\$channel-mention",
                notificationMessage(threadId = null), verified)
            notifications.show("@alex:example.org", "!team:example.org", "\$other-thread",
                notificationMessage(threadId = "\$other"), verified)
            assertEquals(setOf("\$channel-mention", "\$other-thread"), manager.activeNotifications.map {
                shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
            }.toSet())
        } finally {
            PushNotifications.watched = null
        }

        notifications.show("@alex:example.org", "!team:example.org", "\$thread-alert",
            notificationMessage(threadId = "\$root"), verified)
        notifications.remind("@alex:example.org", "!team:example.org", "\$rem", "Team", "Reminder")

        notifications.clearMessages("!team:example.org", threadRoot = "\$root")
        assertEquals(setOf("\$channel-mention", "\$other-thread", "\$rem"), manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        }.toSet())
    }

    // capability: notifications.alert
    @Test fun aThreadReplyAlertsOverItsOpenChannelAndStaysWhenTheChannelIsRead() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)
        fun shown() = manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        }.toSet()

        notifications.show("@alex:example.org", "!team:example.org", "\$earlier", notificationMessage(), verified)
        PushNotifications.watched = "!team:example.org" to null
        try {
            // The channel shows its own new messages; a reply shows only inside its thread.
            notifications.show("@alex:example.org", "!team:example.org", "\$on-screen", notificationMessage(), verified)
            notifications.show("@alex:example.org", "!team:example.org", "\$reply", notificationMessage(threadId = "\$root"), verified)
            assertEquals(setOf("\$earlier", "\$reply"), shown())
        } finally {
            PushNotifications.watched = null
        }

        notifications.clearMessages("!team:example.org")
        assertEquals(setOf("\$reply"), shown())
    }

    // capability: notifications.alert
    @Test fun leavingARoomTakesBackItsThreadAlertsToo() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$message", notificationMessage(), verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$reply", notificationMessage(threadId = "\$root"), verified)
        notifications.show("@alex:example.org", "!other:example.org", "\$elsewhere", notificationMessage(), verified)

        notifications.clearRead(ReadRoom("!team:example.org", null, left = true))
        assertEquals(listOf("!other:example.org"), manager.activeNotifications.map { it.tag })
    }

    // capability: notifications.alert
    @Test fun theAlertOfADeletedMessageIsTakenBack() = runTest {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)
        for (id in listOf("\$deleted", "\$kept", "\$unreachable")) {
            notifications.show("@alex:example.org", "!team:example.org", id, notificationMessage(), verified)
        }
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room = object : Room(NoHandle) {
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = object : TimelineEvent(NoHandle) {
                    override fun content(): TimelineEventContent = when (eventId) {
                        // What the SDK says of a redacted event.
                        "\$deleted" -> throw ClientException.Generic("Failed to get original content", null)
                        "\$unreachable" -> throw ClientException.Generic("Connection lost", null)
                        else -> TimelineEventContent.MessageLike(
                            MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("Hello", null)), null))
                    }
                }
            }
        }

        notifications.clearDeleted(client, "!other:example.org")
        assertEquals("Only the room asked about", 3, manager.activeNotifications.size)
        notifications.clearDeleted(client)
        assertEquals(setOf("\$kept", "\$unreachable"), manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        }.toSet())
    }

    @Test fun clearMessagesThroughTimestampPreservesNewerAlerts() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancelAll()
        val notifications = PushNotifications(context)
        val verified = IdentityState(status = IdentityStatus.Verified)

        notifications.show("@alex:example.org", "!team:example.org", "\$old",
            notificationMessage(timestamp = 1_000u), verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$exact",
            notificationMessage(timestamp = 2_000u), verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$newer",
            notificationMessage(timestamp = 3_000u), verified)
        notifications.show("@alex:example.org", "!team:example.org", "\$fallback",
            NotificationStatus.EventNotFound, verified)

        notifications.clearMessages("!team:example.org", throughTimestamp = 2_000L)
        assertEquals(listOf("\$newer"), manager.activeNotifications.map {
            shadowOf(it.notification.contentIntent).savedIntent.getStringExtra(PushNotifications.EVENT_ID)
        })
    }
}

private fun notificationMessage(body: String = "Review budget?", noisy: Boolean = true, senderName: String? = "Sam",
    threadId: String? = null, timestamp: ULong = 0u) = NotificationStatus.Event(NotificationItem(
    event = NotificationEvent.Timeline(object : TimelineEvent(NoHandle) {
        override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
            MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent(body, null)), null))
        override fun senderId(): String = "@sam:example.org"
        override fun timestamp(): ULong = timestamp
    }),
    rawEvent = """{"type":"m.room.message","content":{"msgtype":"m.text","body":"Review budget?"}}""",
    senderInfo = NotificationSenderInfo(senderName, null, false),
    roomInfo = NotificationRoomInfo("Team", null, null, null, null, 2u, 0u, emptyList(), true, false, false, false),
    isNoisy = noisy, hasMention = false, threadId = threadId, actions = null,
))
