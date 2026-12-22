package ai.nuanu.slatrix.core

import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.matrix.rustcomponents.sdk.*

// Robolectric, for the platform JSON parser that reads a reaction's key.
@RunWith(RobolectricTestRunner::class)
@Config(application = android.app.Application::class, sdk = [35])
class MatrixActivityTest {
    // capability: activity.feed
    @Test fun syncNotificationsBecomeTheNewestFirstFeedWithoutOwnOrRepeatedEvents() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$mention", "Can you review?", at = 1_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(notification("\$reply", "Agreed", at = 3_000u, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$dm", "Lunch?", at = 2_000u, direct = true), "!sam:example.org")
        activity.listener.onNotification(notification("\$own", "Mine", at = 4_000u, sender = "@alex:example.org"), "!team:example.org")
        activity.listener.onNotification(notification("\$mention", "Can you review?", at = 1_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(reaction("\$liked", "👍", at = 5_000u), "!team:example.org")

        assertEquals(listOf("\$mine", "\$reply", "\$dm", "\$mention"), activity.items.first { it.size == 4 }.map { it.eventId })
        val (liked, reply, dm, mention) = activity.items.value
        assertEquals("!team:example.org \$liked", liked.id)
        assertEquals(ActivityKind.Reaction, liked.kind)
        assertEquals("👍", liked.body)
        assertEquals(ActivityKind.ThreadReply, reply.kind)
        assertEquals("\$root", reply.threadRoot)
        assertEquals(ActivityKind.Message, dm.kind)
        assertEquals(true, dm.direct)
        assertEquals(ActivityKind.Mention, mention.kind)
        assertEquals("Team", mention.roomName)
        assertEquals("Sam", mention.senderName)
        assertEquals("mxc://example.org/sam", mention.avatarUrl)
        assertEquals("Can you review?", mention.body)
    }

    // capability: activity.feed
    @Test fun aReactionShowsTheMessageItReactedToAndAnItemStaysUnreadUntilOpened() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { room, event ->
            if (room == "!team:example.org" && event == "\$mine") ReactedEvent("Ship it on Friday?") else null
        }
        activity.listener.onNotification(reaction("\$liked", "👍", at = 5_000u), "!team:example.org")

        val liked = activity.items.first { it.isNotEmpty() }.single()
        assertEquals("\$mine", liked.eventId)
        assertEquals("!team:example.org \$liked", liked.id)
        assertEquals("Ship it on Friday?", liked.reactedTo)
        assertTrue(liked.unread)
        activity.markRead(liked.id)
        assertFalse(activity.items.value.single().unread)
    }

    // capability: activity.open-item
    @Test fun reactionsOnAThreadReplyTargetThatReplyInItsThreadWithoutColliding() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { room, event ->
            if (room == "!team:example.org" && event == "\$reply") ReactedEvent("Ship it on Friday?", threadRoot = "\$root") else null
        }
        activity.listener.onNotification(reaction("\$r1", "👍", at = 5_000u, related = "\$reply"), "!team:example.org")
        activity.listener.onNotification(reaction("\$r2", "🔥", at = 6_000u, related = "\$reply"), "!team:example.org")

        val items = activity.items.first { it.size == 2 }
        assertEquals(listOf("!team:example.org \$r2", "!team:example.org \$r1"), items.map { it.id })
        assertEquals(listOf("\$reply", "\$reply"), items.map { it.eventId })
        assertEquals(listOf("\$root", "\$root"), items.map { it.threadRoot })
        assertEquals(listOf("Ship it on Friday?", "Ship it on Friday?"), items.map { it.reactedTo })
    }

    @Test fun reactedEventReadsBothMessageTextAndThreadRootFromTheRoom() = runTest {
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = object : TimelineEvent(NoHandle) {
                    override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                        MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("In thread", null)), null))
                    override fun threadRootEventId(): String = "\$root"
                }
            }
        }
        assertEquals(ReactedEvent("In thread", "\$root"), reactedEvent(client, "!team:example.org", "\$reply"))
    }

    // capability: activity.feed
    @Test fun aReplyShowsItsOwnTextHoweverLongTheMessageItQuotes() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        val quoted = "> <@bob:example.org> " + "Earlier ".repeat(600) + "\n> and more\n\nMy reply"
        activity.listener.onNotification(notification("\$reply", quoted, at = 1_000u, replyTo = "\$earlier"), "!team:example.org")

        assertEquals("My reply", activity.items.first { it.isNotEmpty() }.single().body)
    }

    // capability: activity.badge
    @Test fun openingAThreadMarksItsRepliesReadAndNoOtherThreads() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$one", "Agreed", at = 1_000u, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$two", "Me too", at = 2_000u, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$other", "Later", at = 3_000u, thread = "\$elsewhere"), "!team:example.org")
        activity.listener.onNotification(notification("\$same", "Hi", at = 4_000u, thread = "\$root"), "!design:example.org")
        activity.items.first { it.size == 4 }

        activity.markThreadRead("!team:example.org", "\$root")
        assertEquals(listOf("\$same", "\$other"), activity.items.value.filter { it.unread }.map { it.eventId })
    }

    // capability: activity.badge
    @Test fun markingARoomReadClearsItsThreadRepliesAndNoOtherRooms() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$one", "Agreed", at = 1_000u, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$two", "Later", at = 2_000u, thread = "\$elsewhere"), "!team:example.org")
        activity.listener.onNotification(notification("\$otherRoom", "Hi", at = 3_000u, thread = "\$root"), "!design:example.org")
        activity.items.first { it.size == 3 }

        activity.markRoomRead("!team:example.org")
        assertEquals(listOf("\$otherRoom"), activity.items.value.filter { it.unread }.map { it.eventId })
    }

    // capability: activity.badge
    @Test fun markingRoomMessagesReadPermanentlyClearsNonThreadItemsWithoutClearingThreadReplies() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$mention", "Ping", at = 1_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(reaction("\$liked", "👍", at = 2_000u), "!team:example.org")
        activity.listener.onNotification(notification("\$reply", "In thread", at = 3_000u, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$other", "Elsewhere", at = 4_000u, mention = true), "!design:example.org")
        activity.items.first { it.size == 4 }

        activity.markRoomMessagesRead("!team:example.org")
        assertEquals(listOf("\$other", "\$reply"), activity.items.value.filter { it.unread }.map { it.eventId })

        // A later unread mention in the same room must not resurrect the earlier read mention.
        val unreadTeam = listOf(RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Count("1"), "T", 0, mentions = 1))
        assertEquals(listOf("\$other", "\$reply"), activity.items.value.readWith(unreadTeam).filter { it.unread }.map { it.eventId })
    }

    // capability: activity.badge
    @Test fun markingRoomMentionsReadPermanentlyClearsMentionsWithoutClearingMessagesOrThreads() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$mention", "Ping", at = 1_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(notification("\$threadMention", "Thread ping", at = 1_500u, mention = true, thread = "\$root"), "!team:example.org")
        activity.listener.onNotification(notification("\$dm", "Normal", at = 2_000u), "!team:example.org")
        activity.listener.onNotification(notification("\$newerMention", "Newer ping", at = 5_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(notification("\$reply", "In thread", at = 3_000u, thread = "\$root"), "!team:example.org")
        activity.items.first { it.size == 5 }

        activity.markRoomMentionsRead("!team:example.org", throughTimestamp = 2_500L)
        // `$mention` clears; `$threadMention` (in thread), `$newerMention` (after cutoff), `$dm`, and `$reply` stay unread.
        assertEquals(listOf("\$newerMention", "\$reply", "\$dm", "\$threadMention"),
            activity.items.value.filter { it.unread }.map { it.eventId })

        val laterMention = listOf(RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Count("1"), "T", 0, mentions = 1))
        assertEquals(listOf("\$newerMention", "\$reply", "\$dm", "\$threadMention"),
            activity.items.value.readWith(laterMention).filter { it.unread }.map { it.eventId })
    }

    // capability: activity.badge
    @Test fun reconcileReceiptsClearsThreadRepliesAndReactionsCoveredByServerReceipts() = runTest {
        val receipts = mutableMapOf<Pair<ReceiptType, ReceiptThread>, UserReceipt>(
            (ReceiptType.READ to ReceiptThread.Main) to UserReceipt("\$mine", Receipt(1_000u)),
            (ReceiptType.READ to ReceiptThread.Thread("\$root")) to UserReceipt("\$r1", Receipt(2_500u)),
            // Uncached target event `$missing` with a high client receipt timestamp must NOT clear newer items.
            (ReceiptType.READ to ReceiptThread.Thread("\$other")) to UserReceipt("\$missing", Receipt(9_999u)),
        )
        val timestamps = mapOf("\$mine" to 1_000uL, "\$r1" to 2_000uL, "\$newer" to 4_000uL)
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? =
                    receipts[receiptType to thread]
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent {
                    val ts = timestamps[eventId] ?: throw IllegalStateException("event not found")
                    return object : TimelineEvent(NoHandle) {
                        override fun timestamp(): ULong = ts
                    }
                }
            }
        }
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.listener.onNotification(notification("\$r1", "Read in thread", at = 2_000u, thread = "\$root"), "!team:example.org")
        // Older than `$r1` (1500ms < 2000ms) in an unrelated thread, proving `$root`'s receipt stays thread-scoped.
        activity.listener.onNotification(notification("\$r2", "Other thread", at = 1_500u, thread = "\$other"), "!team:example.org")
        activity.listener.onNotification(reaction("\$rx", "👍", at = 3_000u, related = "\$mine"), "!team:example.org")
        activity.items.first { it.size == 3 }

        activity.reconcileReceipts(client)
        // `$r1` is cleared by its thread receipt; `$r2` and the 3000ms reaction on `$mine` remain unread.
        assertEquals(listOf("\$mine", "\$r2"), activity.items.value.filter { it.unread }.map { it.eventId })

        // Private unthreaded receipt at 4000ms covers both `$r2` and the 3000ms reaction.
        receipts[ReceiptType.READ_PRIVATE to ReceiptThread.Unthreaded] = UserReceipt("\$newer", Receipt(4_000u))
        activity.reconcileReceipts(client, setOf("!team:example.org"))
        assertTrue(activity.items.value.none { it.unread })
    }

    // capability: people.names
    @Test fun aMentionReadsAsThePeopleItNamesAndASenderWithoutANameByTheirLocalpart() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope, memberNames = { room, ids ->
            if (room == "!team:example.org") mapOf("@mira:example.org" to "Mira Chen").filterKeys { it in ids } else emptyMap()
        }) { _, _ -> null }
        activity.listener.onNotification(notification("\$ask", "@mira:example.org and @kai:example.org, can you look?",
            at = 1_000u, sender = "@sam:example.org", senderName = null), "!team:example.org")

        val ask = activity.items.first { it.isNotEmpty() }.single()
        assertEquals("@Mira Chen and @kai, can you look?", ask.body)
        assertEquals("sam", ask.senderName)
    }

    // capability: activity.feed
    @Test fun livePlainEditsAreIgnoredWhileEditMentionsUseNewContentAndTrackReceiptEventId() = runTest {
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { room, event ->
            if (room == "!team:example.org" && event == "\$orig") ReactedEvent("Before", threadRoot = "\$root") else null
        }
        val plainEditRaw = """{"type":"m.room.message","content":{"body":"* typo fix","m.new_content":{"body":"typo fix"},"m.relates_to":{"rel_type":"m.replace","event_id":"${'$'}old"}}}"""
        val mentionEditRaw = """{"type":"m.room.message","content":{"body":"* @alex please review","m.new_content":{"body":"@alex please review"},"m.relates_to":{"rel_type":"m.replace","event_id":"${'$'}orig"}}}"""
        activity.listener.onNotification(
            item("\$plain-edit", 1_000u, "@sam:example.org",
                TimelineEventContent.MessageLike(MessageLikeEventContent.RoomMessage(
                    MessageType.Text(TextMessageContent("* typo fix", null)), null)),
                plainEditRaw, mention = false, thread = null, direct = false),
            "!team:example.org",
        )
        activity.listener.onNotification(
            item("\$mention-edit", 2_000u, "@sam:example.org",
                TimelineEventContent.MessageLike(MessageLikeEventContent.RoomMessage(
                    MessageType.Text(TextMessageContent("* @alex please review", null)), null)),
                mentionEditRaw, mention = true, thread = null, direct = false),
            "!team:example.org",
        )

        val shown = activity.items.first { it.isNotEmpty() }.single()
        assertEquals("!team:example.org \$mention-edit", shown.id)
        assertEquals("Edit-mention jumps to the original message", "\$orig", shown.eventId)
        assertEquals("Edit-mention tracks the edit event for receipts", "\$mention-edit", shown.receiptEventId)
        assertEquals("@alex please review", shown.body)
        assertEquals("Recovers thread root from original message", "\$root", shown.threadRoot)
        assertEquals(ActivityKind.Mention, shown.kind)
    }

    // capability: activity.feed
    @Test fun serverNotificationParserHandlesHighlightsThreadsEditsReactionsRedactionsAndInvalidTimestamps() {
        val json = """
        {
          "next_token": "tok-2",
          "notifications": [
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify", {"set_tweak": "highlight"}],
              "event": {
                "event_id": "${'$'}m1",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": 5000,
                "content": {"msgtype": "m.text", "body": "@alex check"}
              }
            },
            {
              "room_id": "!team:example.org",
              "read": true,
              "actions": ["notify", {"set_tweak": "highlight", "value": false}],
              "event": {
                "event_id": "${'$'}t1",
                "type": "m.room.message",
                "sender": "@mira:example.org",
                "origin_server_ts": 6000,
                "content": {
                  "msgtype": "m.text",
                  "body": "Thread reply",
                  "m.relates_to": {"rel_type": "m.thread", "event_id": "${'$'}root"}
                }
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify"],
              "event": {
                "event_id": "${'$'}plain-edit",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": 7000,
                "content": {"body": "* fixed", "m.relates_to": {"rel_type": "m.replace", "event_id": "${'$'}m1"}}
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify", {"set_tweak": "highlight", "value": true}],
              "event": {
                "event_id": "${'$'}edit-mention",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": 7500,
                "content": {
                  "body": "* ping @alex",
                  "m.new_content": {"body": "ping @alex", "formatted_body": "<a href=\"https://matrix.to/#/@alex:example.org\">Alex</a>"},
                  "m.relates_to": {"rel_type": "m.replace", "event_id": "${'$'}orig"}
                }
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify"],
              "event": {
                "event_id": "${'$'}rx1",
                "type": "m.reaction",
                "sender": "@sam:example.org",
                "origin_server_ts": 8000,
                "content": {"m.relates_to": {"rel_type": "m.annotation", "event_id": "${'$'}mine", "key": "🚀"}}
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify"],
              "event": {
                "event_id": "${'$'}redacted",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": 8500,
                "unsigned": {"redacted_because": {"event_id": "${'$'}del"}},
                "content": {}
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify"],
              "event": {
                "event_id": "${'$'}bad-ts",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": -5,
                "content": {"body": "negative"}
              }
            },
            {
              "room_id": "!team:example.org",
              "read": false,
              "actions": ["notify"],
              "event": {
                "event_id": "${'$'}bool-ts",
                "type": "m.room.message",
                "sender": "@sam:example.org",
                "origin_server_ts": true,
                "content": {"body": "boolean"}
              }
            }
          ]
        }
        """.trimIndent()

        val page = ServerNotificationParser.parsePage(json)
        assertEquals("tok-2", page.nextToken)
        assertTrue(page.hasRawItems)
        assertEquals(listOf("\$m1", "\$t1", "\$edit-mention", "\$rx1"), page.entries.map { it.eventId })
        assertTrue(page.entries[0].hasHighlight)
        assertFalse("highlight value:false must not set hasHighlight", page.entries[1].hasHighlight)
        assertEquals("\$root", page.entries[1].threadRootId)
        assertTrue(page.entries[1].read)
        assertEquals("\$orig", page.entries[2].editedEventId)
        assertEquals("ping @alex", page.entries[2].body)
        assertEquals("\$mine", page.entries[3].reactionTargetId)
        assertEquals("🚀", page.entries[3].reactionKey)
    }

    // capability: activity.feed
    @Test fun ingestServerNotificationsHydratesEncryptedRehydratesPlaceholdersIgnoresThreadRoomReadAndRespectsTombstones() = runTest {
        val roomSummary = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Bold, "T", 0)
        var keysUnlocked = false
        val events = mutableMapOf<String, () -> TimelineEvent>(
            // Encrypted thread reply: Synapse sent room-level `read: true`, must stay unread until thread receipts cover it.
            "\$enc-thread" to {
                object : TimelineEvent(NoHandle) {
                    override fun eventId(): String = "\$enc-thread"
                    override fun senderId(): String = "@sam:example.org"
                    override fun timestamp(): ULong = 5_000u
                    override fun threadRootEventId(): String = "\$root"
                    override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                        if (!keysUnlocked) MessageLikeEventContent.RoomEncrypted
                        else MessageLikeEventContent.RoomMessage(
                            MessageType.Text(TextMessageContent(
                                "> <@alex:example.org> old quote\n\n<p>ping</p>",
                                FormattedBody(MessageFormat.Html,
                                    "<mx-reply><blockquote><a href=\"https://matrix.to/#/@alex:example.org\">Alex</a></blockquote></mx-reply>" +
                                        "<a href=\"https://matrix.to/#/@alex:example.org\">Alex</a> take a look"),
                            )),
                            "\$parent",
                        ),
                    )
                }
            },
            // Redacted original message: an edit-mention referencing it must be dropped.
            "\$deleted-orig" to {
                object : TimelineEvent(NoHandle) {
                    override fun eventId(): String = "\$deleted-orig"
                    override fun senderId(): String = "@sam:example.org"
                    override fun timestamp(): ULong = 3_000u
                    override fun threadRootEventId(): String? = null
                    override fun content(): TimelineEventContent = throw ClientException.Generic("Failed to get original content", null)
                }
            },
            "\$edit-of-deleted" to {
                object : TimelineEvent(NoHandle) {
                    override fun eventId(): String = "\$edit-of-deleted"
                    override fun senderId(): String = "@sam:example.org"
                    override fun timestamp(): ULong = 6_000u
                    override fun threadRootEventId(): String? = null
                    override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                        MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("@alex secret", null)), null))
                }
            },
            // Tombstoned event: must not be resurrected by in-flight backfill.
            "\$tombstoned" to {
                object : TimelineEvent(NoHandle) {
                    override fun eventId(): String = "\$tombstoned"
                    override fun senderId(): String = "@sam:example.org"
                    override fun timestamp(): ULong = 7_000u
                    override fun threadRootEventId(): String? = null
                    override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                        MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("Gone", null)), null))
                }
            },
        )
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override fun membership(): Membership = Membership.JOINED
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent =
                    events[eventId]?.invoke() ?: throw IllegalStateException("missing $eventId")
                override suspend fun member(userId: String): RoomMember =
                    RoomMember(userId, "Sam", null, null, null, MembershipState.Join, false, PowerLevel.Value(0),
                        false, uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? = null
            }
        }
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.remove("!team:example.org", setOf("\$tombstoned"))

        val entries = listOf(
            ServerNotificationEntry("\$enc-thread", "!team:example.org", "@sam:example.org", "m.room.encrypted", 5_000L,
                read = true, hasHighlight = false, threadRootId = "\$root"),
            ServerNotificationEntry("\$edit-of-deleted", "!team:example.org", "@sam:example.org", "m.room.message", 6_000L,
                read = false, hasHighlight = true, body = "@alex secret", editedEventId = "\$deleted-orig"),
            ServerNotificationEntry("\$tombstoned", "!team:example.org", "@sam:example.org", "m.room.message", 7_000L,
                read = false, hasHighlight = false, body = "Gone"),
        )
        activity.ingestServerNotifications(client, listOf(roomSummary), entries)
        val locked = activity.items.value.single()
        assertEquals("\$enc-thread", locked.eventId)
        assertEquals("Waiting for this message", locked.body)
        assertTrue("Synapse room-level read:true must not mark a thread reply read without a thread receipt", locked.unread)

        // Unlock keys and re-ingest: encrypted placeholder upgrades in place and detects HTML mention pill.
        keysUnlocked = true
        activity.ingestServerNotifications(client, listOf(roomSummary), entries)
        val unlocked = activity.items.value.single()
        assertEquals(ActivityKind.Mention, unlocked.kind)
        assertTrue("Placeholder must upgrade once decrypted", unlocked.body != "Waiting for this message")
        assertTrue(unlocked.unread)
    }

    // capability: activity.feed
    @Test fun backfillFromServerPaginatesUpToThreePagesAndContinuesPastEmptyFilteredPage() = runTest {
        val roomSummary = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Bold, "T", 0)
        val requestedTokens = mutableListOf<String?>()
        val pages = mapOf<String?, String>(
            // Page 1 has only a plain edit (raw items non-empty, parsed entries empty): MUST still fetch page 2!
            null to """{"next_token":"p2","notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}e1","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":1000,"content":{"body":"* edit","m.relates_to":{"rel_type":"m.replace","event_id":"${'$'}orig"}}}}]}""",
            "p2" to """{"next_token":"p3","notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}m2","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":2000,"content":{"body":"Page 2"}}}]}""",
            "p3" to """{"next_token":"p4","notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}m3","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":3000,"content":{"body":"Page 3"}}}]}""",
            "p4" to """{"notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}m4","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":4000,"content":{"body":"Page 4"}}}]}""",
        )
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override fun membership(): Membership = Membership.JOINED
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = throw IllegalStateException("fallback")
                override suspend fun member(userId: String): RoomMember =
                    RoomMember(userId, "Sam", null, null, null, MembershipState.Join, false, PowerLevel.Value(0),
                        false, uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? = null
            }
        }
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.backfillFromServer(client, listOf(roomSummary)) { token ->
            requestedTokens += token
            pages[token]
        }
        assertEquals("Caps at 3 pages and continues past a filtered page", listOf(null, "p2", "p3"), requestedTokens)
        assertEquals(listOf("\$m3", "\$m2"), activity.items.value.map { it.eventId })
    }

    // capability: activity.badge
    @Test fun backfillLeavesReadWhatItsConversationWasReadPast() = runTest {
        val team = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Bold, "T", 0)
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room = object : Room(NoHandle) {
                override fun membership(): Membership = Membership.JOINED
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = throw IllegalStateException("Offline")
                override suspend fun member(userId: String): RoomMember = throw IllegalStateException("Offline")
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? = null
            }
        }
        fun entry(id: String, at: Long, thread: String? = null) =
            ServerNotificationEntry(id, team.id, "@sam:example.org", "m.room.message", at, read = false, hasHighlight = false, body = id, threadRootId = thread)
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        activity.markRoomMessagesRead(team.id, throughTimestamp = 2_000)
        activity.markThreadRead(team.id, "\$root", throughTimestamp = 1_000)

        activity.ingestServerNotifications(client, listOf(team), listOf(entry("\$seen", 2_000), entry("\$new", 3_000),
            entry("\$seen-reply", 1_000, "\$root"), entry("\$new-reply", 2_000, "\$root")))
        assertEquals(setOf("\$new", "\$new-reply"), activity.items.value.filter { it.unread }.mapTo(HashSet()) { it.eventId })
    }

    // capability: activity.badge
    @Test fun reconcileReceiptsChecksBothPublicAndPrivateWhenLookupsFailAndMatchesReceiptEventId() = runTest {
        val receipts = mapOf<Pair<ReceiptType, ReceiptThread>, UserReceipt>(
            // Public receipt has a higher client wall-clock time on an uncached event `$other`, while private receipt matches `$edit1` directly.
            (ReceiptType.READ to ReceiptThread.Main) to UserReceipt("\$other", Receipt(9_999u)),
            (ReceiptType.READ_PRIVATE to ReceiptThread.Main) to UserReceipt("\$edit1", Receipt(1_000u)),
        )
        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? =
                    receipts[receiptType to thread]
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = throw IllegalStateException("uncached")
            }
        }
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { _, _ -> null }
        val editMentionRaw = """{"type":"m.room.message","content":{"body":"* @alex check","m.new_content":{"body":"@alex check"},"m.relates_to":{"rel_type":"m.replace","event_id":"${'$'}orig"}}}"""
        activity.listener.onNotification(
            item("\$edit1", 2_000u, "@sam:example.org",
                TimelineEventContent.MessageLike(MessageLikeEventContent.RoomMessage(
                    MessageType.Text(TextMessageContent("* @alex check", null)), null)),
                editMentionRaw, mention = true, thread = null, direct = false),
            "!team:example.org",
        )
        activity.items.first { it.isNotEmpty() }

        activity.reconcileReceipts(client)
        assertTrue("Private receipt matching receiptEventId clears edit-mention even when public lookup fails with newer client timestamp",
            activity.items.value.none { it.unread })
    }

    // capability: activity.feed
    @Test fun roomV11RedactionAndBackfillRedactionScrubReactionPreviewsAndEncryptedEditsKeepMentions() = runTest {
        val roomSummary = RoomSummary("!team:example.org", "Team", false, "", UnreadBadge.Bold, "T", 0)
        val activity = MatrixActivity("@alex:example.org", backgroundScope) { room, event ->
            if (room == "!team:example.org" && event == "\$target") ReactedEvent("Secret message") else null
        }
        // Live message + reaction quoting it, then live room-v11 RoomRedaction (target in SDK redactedEventId only).
        activity.listener.onNotification(notification("\$target", "Secret message", at = 1_000u, mention = true), "!team:example.org")
        activity.listener.onNotification(reaction("\$rx", "👍", at = 2_000u, related = "\$target"), "!team:example.org")
        activity.items.first { it.size == 2 && it.first().reactedTo == "Secret message" }

        activity.listener.onNotification(
            item("\$redaction", 3_000u, "@sam:example.org",
                TimelineEventContent.MessageLike(MessageLikeEventContent.RoomRedaction("\$target", null)),
                """{"type":"m.room.redaction","content":{"redacts":"${'$'}target"}}""",
                mention = false, thread = null, direct = false),
            "!team:example.org",
        )
        assertEquals(listOf("!team:example.org \$rx"), activity.items.value.map { it.id })
        assertEquals("Reaction preview must be scrubbed once its target is redacted", null, activity.items.value.single().reactedTo)

        // Live message + encrypted edit-mention + backfill page marking live message redacted + page 2 missed mention.
        activity.listener.onNotification(notification("\$live1", "Already seen live", at = 4_000u), "!team:example.org")
        activity.listener.onNotification(notification("\$to-redact", "Old body", at = 4_500u), "!team:example.org")
        activity.items.first { it.size == 3 }

        val client = object : Client(NoHandle) {
            override fun getRoom(roomId: String): Room? = if (roomId != "!team:example.org") null else object : Room(NoHandle) {
                override fun membership(): Membership = Membership.JOINED
                override suspend fun member(userId: String): RoomMember =
                    RoomMember(userId, "Sam", null, null, null, MembershipState.Join, false, PowerLevel.Value(0),
                        false, uniffi.matrix_sdk.RoomMemberRole.USER, null, false)
                override suspend fun loadUserReceipt(receiptType: ReceiptType, thread: ReceiptThread, userId: String): UserReceipt? = null
                override suspend fun loadOrFetchEvent(eventId: String): TimelineEvent = when (eventId) {
                    "\$enc-orig" -> object : TimelineEvent(NoHandle) {
                        override fun eventId(): String = "\$enc-orig"
                        override fun senderId(): String = "@sam:example.org"
                        override fun timestamp(): ULong = 5_000u
                        override fun threadRootEventId(): String = "\$thread1"
                        override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                            MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent("Before", null)), null))
                    }
                    "\$enc-edit" -> object : TimelineEvent(NoHandle) {
                        override fun eventId(): String = "\$enc-edit"
                        override fun senderId(): String = "@sam:example.org"
                        override fun timestamp(): ULong = 6_000u
                        override fun threadRootEventId(): String? = null
                        override fun content(): TimelineEventContent = TimelineEventContent.MessageLike(
                            MessageLikeEventContent.RoomMessage(MessageType.Text(TextMessageContent(
                                "Hey Alex", FormattedBody(MessageFormat.Html,
                                    "<a href=\"https://matrix.to/#/@alex:example.org\">Alex</a> check this"),
                            )), null))
                    }
                    else -> throw IllegalStateException("missing $eventId")
                }
            }
        }
        val pages = mapOf<String?, String>(
            // Page 1 has only already-known `$live1` + redacted `$to-redact`: initial backfill MUST still fetch page 2!
            null to """{"next_token":"p2","notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}live1","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":4000,"content":{"body":"Already seen live"}}},{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}to-redact","type":"m.room.message","sender":"@sam:example.org","origin_server_ts":4500,"unsigned":{"redacted_because":{"event_id":"${'$'}d1"}},"content":{}}}]}""",
            "p2" to """{"notifications":[{"room_id":"!team:example.org","read":false,"actions":["notify"],"event":{"event_id":"${'$'}enc-edit","type":"m.room.encrypted","sender":"@sam:example.org","origin_server_ts":6000,"content":{"m.relates_to":{"rel_type":"m.replace","event_id":"${'$'}enc-orig"}}}}]}""",
        )
        activity.backfillFromServer(client, listOf(roomSummary)) { token -> pages[token] }
        assertTrue("Backfill unsigned.redacted_because removes existing copy",
            activity.items.value.none { it.eventId == "\$to-redact" })
        val encEdit = activity.items.value.firstOrNull { it.id == "!team:example.org \$enc-edit" }
        assertTrue("Encrypted edit introducing mention pill must be kept", encEdit != null)
        assertEquals(ActivityKind.Mention, encEdit?.kind)
        assertEquals("\$enc-orig", encEdit?.eventId)
        assertEquals("\$enc-edit", encEdit?.receiptEventId)
        assertEquals("\$thread1", encEdit?.threadRoot)

        // Same-ms receipt on R1 must not clear distinct reply R2; markThreadRead with cutoff preserves newer reply.
        val r2 = ActivityItem("!team:example.org \$r2", "!team:example.org", "\$r2", "Team", false,
            "Sam", "S", 0, "Reply 2", 100L, ActivityKind.ThreadReply, "\$t")
        assertFalse("Same-ms receipt on R1 must not clear distinct R2", r2.isCoveredByReceipt("\$r1", 100L))
        assertTrue("Strictly newer receipt clears R2", r2.isCoveredByReceipt("\$r1", 101L))
        activity.listener.onNotification(notification("\$tr1", "Older", at = 1_000u, thread = "\$t"), "!team:example.org")
        activity.listener.onNotification(notification("\$tr2", "Newer", at = 2_000u, thread = "\$t"), "!team:example.org")
        activity.items.first { items -> items.any { it.eventId == "\$tr2" } }
        activity.markThreadRead("!team:example.org", "\$t", throughTimestamp = 1_000L)
        assertFalse(activity.items.value.single { it.eventId == "\$tr1" }.unread)
        assertTrue("Newer thread reply past cutoff stays unread", activity.items.value.single { it.eventId == "\$tr2" }.unread)
    }
}

class ActivityWorkspaceTest {
    // capability: activity.feed
    @Test fun aWorkspaceShowsItsChannelsAndEveryDmButNotOtherWorkspacesOrUnknownRooms() {
        fun item(roomId: String) = ActivityItem("$roomId \$e", roomId, "\$e", "", false, "Sam", "S", 0, "Hi", 0, ActivityKind.Message, null)
        fun room(id: String, direct: Boolean, space: String?) =
            RoomSummary(id, id, direct, "", UnreadBadge.None, "R", 0, setOfNotNull(space))
        val rooms = listOf(room("!ours", false, "!studio"), room("!theirs", false, "!other"), room("!dm", true, null))
        val items = listOf(item("!ours"), item("!theirs"), item("!dm"), item("!left"))

        assertEquals(listOf("!ours", "!dm"), items.inWorkspace(rooms, "!studio").map { it.roomId })
        assertEquals(listOf("!ours", "!theirs", "!dm"), items.inWorkspace(rooms, null).map { it.roomId })
    }

    @Test fun aMentionReadInItsConversationReadsInActivityButAThreadReplyWaitsToBeOpened() {
        fun item(id: String, kind: ActivityKind, root: String? = null) =
            ActivityItem(id, "!team", "\$$id", "", false, "Sam", "S", 0, "Hi", 0, kind, root)
        val items = listOf(
            item("mention", ActivityKind.Mention),
            item("message", ActivityKind.Message),
            item("reply", ActivityKind.ThreadReply, "\$root"),
        )
        fun room(unread: UnreadBadge, mentions: Long = 0) =
            listOf(RoomSummary("!team", "team", false, "", unread, "T", 0, emptySet(), mentions = mentions))

        assertEquals(listOf(false, false, true), items.readWith(room(UnreadBadge.None)).map { it.unread })
        assertEquals(listOf(false, true, true), items.readWith(room(UnreadBadge.Bold, mentions = 0)).map { it.unread })
        assertEquals(listOf(true, true, true), items.readWith(room(UnreadBadge.Count("1"), mentions = 1)).map { it.unread })
    }
}

private fun notification(eventId: String, body: String, at: ULong, mention: Boolean = false, thread: String? = null,
    direct: Boolean = false, sender: String = "@sam:example.org", senderName: String? = "Sam", replyTo: String? = null) =
    item(eventId, at, sender, TimelineEventContent.MessageLike(MessageLikeEventContent.RoomMessage(
        MessageType.Text(TextMessageContent(body, null)), replyTo)), "{}", mention, thread, direct, senderName)

private fun reaction(eventId: String, key: String, at: ULong, related: String = "\$mine") = item(eventId, at, "@sam:example.org",
    TimelineEventContent.MessageLike(MessageLikeEventContent.ReactionContent(related)),
    """{"type":"m.reaction","content":{"m.relates_to":{"rel_type":"m.annotation","event_id":"$related","key":"$key"}}}""",
    mention = false, thread = null, direct = false)

private fun item(eventId: String, at: ULong, sender: String, content: TimelineEventContent, raw: String, mention: Boolean,
    thread: String?, direct: Boolean, senderName: String? = "Sam") = NotificationItem(
    event = NotificationEvent.Timeline(object : TimelineEvent(NoHandle) {
        override fun content(): TimelineEventContent = content
        override fun eventId(): String = eventId
        override fun senderId(): String = sender
        override fun timestamp(): ULong = at
        override fun threadRootEventId(): String? = thread
    }),
    rawEvent = raw, senderInfo = NotificationSenderInfo(senderName, "mxc://example.org/sam", false),
    roomInfo = NotificationRoomInfo(if (direct) "Sam" else "Team", null, null, null, null, 2u, 0u, emptyList(), true, direct, false, direct),
    isNoisy = true, hasMention = mention, threadId = thread, actions = null,
)
