package ai.nuanu.slatrix.core

import com.google.gson.JsonElement
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.matrix.rustcomponents.sdk.MembershipChange
import org.matrix.rustcomponents.sdk.OtherState
import org.matrix.rustcomponents.sdk.ProfileDetails
import org.matrix.rustcomponents.sdk.TimelineItemContent

class RoomSystemEventTest {
    private val spec = JsonParser.parseString(
        File(System.getProperty("slatrix.root"), "spec/system-events.json").readText(),
    ).asJsonObject

    // capability: conversation.system-events
    @Test fun `every shared system event case renders the expected segments`() {
        for (item in spec["cases"].asJsonArray) {
            val case = item.asJsonObject
            val actorId = case["actorId"].asString
            val actorName = case["actorName"].orNull()
            val actorAmbiguous = case["actorAmbiguous"]?.takeUnless { it.isJsonNull }?.asBoolean == true
            val event = when (case["kind"].asString) {
                "membership" -> RoomSystemEvent.fromMembership(
                    change = membershipChange(case["change"].orNull()),
                    actorId = actorId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                    targetId = case["targetId"].orNull() ?: actorId,
                    targetName = case["targetName"].orNull(),
                )
                "room_name" -> RoomSystemEvent.fromState(
                    state = OtherState.RoomName(case["value"].orNull()),
                    actorId = actorId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                )
                "room_topic" -> RoomSystemEvent.fromState(
                    state = OtherState.RoomTopic(case["value"].orNull()),
                    actorId = actorId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                )
                else -> null
            }
            val members = case["members"]?.takeUnless { it.isJsonNull }?.asJsonObject?.entrySet()
                ?.associate { it.key to it.value.asString }.orEmpty()
            val actual = event?.segments(isDirect = case["isDirect"].asBoolean, members = members)
            val expected = case["expected"]?.takeUnless { it.isJsonNull }?.asJsonArray?.map { part ->
                val obj = part.asJsonObject
                val person = obj["person"].orNull()
                val text = obj["text"].asString
                if (person != null) RoomSystemEvent.Segment.Person(person, text) else RoomSystemEvent.Segment.Text(text)
            }
            assertEquals(case["name"].asString, expected, actual)
        }
    }

    // capability: conversation.system-events
    @Test fun `SDK timeline content maps membership and state events and ignores noise`() {
        val ready = ProfileDetails.Ready("Dmitry", false, null, null, null)
        val invite = RoomSystemEvent.from(
            TimelineItemContent.RoomMembership("@alexey:example.org", "Alexey", MembershipChange.INVITED, null),
            "@dmitry:example.org",
            ready,
        )
        assertEquals("Dmitry invited Alexey", invite?.plainText())

        val rename = RoomSystemEvent.from(
            TimelineItemContent.State("", OtherState.RoomName("Design")),
            "@dmitry:example.org",
            ready,
        )
        assertEquals("Dmitry renamed the channel to Design", rename?.plainText())

        val topic = RoomSystemEvent.from(
            TimelineItemContent.State("", OtherState.RoomTopic("UI craft")),
            "@dmitry:example.org",
            ready,
        )
        assertEquals("Dmitry set the channel topic: UI craft", topic?.plainText())

        assertNull(
            RoomSystemEvent.from(
                TimelineItemContent.RoomMembership("@alexey:example.org", "Alexey", MembershipChange.NONE, null),
                "@dmitry:example.org",
                ready,
            ),
        )
        assertNull(
            RoomSystemEvent.from(
                TimelineItemContent.State("", OtherState.RoomEncryption),
                "@dmitry:example.org",
                ready,
            ),
        )
    }

    private fun membershipChange(raw: String?): MembershipChange? = when (raw) {
        "none" -> MembershipChange.NONE
        "error" -> MembershipChange.ERROR
        "joined" -> MembershipChange.JOINED
        "left" -> MembershipChange.LEFT
        "banned" -> MembershipChange.BANNED
        "unbanned" -> MembershipChange.UNBANNED
        "kicked" -> MembershipChange.KICKED
        "invited" -> MembershipChange.INVITED
        "kicked_and_banned" -> MembershipChange.KICKED_AND_BANNED
        "invitation_accepted" -> MembershipChange.INVITATION_ACCEPTED
        "invitation_rejected" -> MembershipChange.INVITATION_REJECTED
        "invitation_revoked" -> MembershipChange.INVITATION_REVOKED
        "knocked" -> MembershipChange.KNOCKED
        "knock_accepted" -> MembershipChange.KNOCK_ACCEPTED
        "knock_retracted" -> MembershipChange.KNOCK_RETRACTED
        "knock_denied" -> MembershipChange.KNOCK_DENIED
        "not_implemented" -> MembershipChange.NOT_IMPLEMENTED
        else -> null
    }

    private fun JsonElement?.orNull(): String? = this?.takeUnless { it.isJsonNull }?.asString
}
