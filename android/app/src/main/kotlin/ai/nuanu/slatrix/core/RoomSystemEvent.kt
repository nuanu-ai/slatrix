package ai.nuanu.slatrix.core

import org.matrix.rustcomponents.sdk.MembershipChange
import org.matrix.rustcomponents.sdk.OtherState
import org.matrix.rustcomponents.sdk.ProfileDetails
import org.matrix.rustcomponents.sdk.TimelineItemContent

/**
 * A quiet channel notice shown in the timeline when members change or someone updates the channel name or topic.
 * Keeps actor/target IDs structured so names resolve against room members and stay clickable without reparsing text.
 */
data class RoomSystemEvent(
    val kind: Kind,
    val actorId: String,
    /** Raw display name from the event's sender profile, null when unavailable so room members can fill it in. */
    val actorName: String? = null,
    val actorAmbiguous: Boolean = false,
    val targetId: String? = null,
    val targetName: String? = null,
) {
    sealed interface Kind {
        data object Invited : Kind
        data object Joined : Kind
        data object Left : Kind
        data object Removed : Kind
        data object InvitationRevoked : Kind
        data object InvitationRejected : Kind
        data class Renamed(val name: String?) : Kind
        data class Topic(val topic: String?) : Kind
    }

    sealed interface Segment {
        data class Person(val id: String, val name: String) : Segment
        data class Text(val value: String) : Segment
    }

    /** Inline segments matching `spec/system-events.json`; returns null in direct messages. */
    fun segments(isDirect: Boolean = false, members: Map<String, String> = emptyMap()): List<Segment>? {
        if (isDirect) return null
        val actorDisambiguated = actorAmbiguous || isDisambiguated(members[actorId], actorId)
        val actor = Segment.Person(actorId, resolveName(actorId, actorName, actorDisambiguated, members))
        val targetUserId = targetId ?: actorId
        val rawTarget = targetName ?: if (targetUserId == actorId) actorName else null
        val targetDisambiguated =
            (targetUserId == actorId && actorAmbiguous) || isDisambiguated(members[targetUserId], targetUserId)
        val target = Segment.Person(targetUserId, resolveName(targetUserId, rawTarget, targetDisambiguated, members))
        return when (kind) {
            Kind.Invited -> listOf(actor, Segment.Text(" invited "), target)
            Kind.Joined -> listOf(target, Segment.Text(" joined the channel"))
            Kind.Left -> listOf(target, Segment.Text(" left the channel"))
            Kind.Removed -> listOf(actor, Segment.Text(" removed "), target)
            Kind.InvitationRevoked -> listOf(actor, Segment.Text(" cancelled "), target, Segment.Text("’s invitation"))
            Kind.InvitationRejected -> listOf(target, Segment.Text(" declined the invitation"))
            is Kind.Renamed -> normalizeOneLine(kind.name)?.let {
                listOf(actor, Segment.Text(" renamed the channel to $it"))
            } ?: listOf(actor, Segment.Text(" cleared the channel name"))
            is Kind.Topic -> normalizeOneLine(kind.topic)?.let {
                listOf(actor, Segment.Text(" set the channel topic: $it"))
            } ?: listOf(actor, Segment.Text(" cleared the channel topic"))
        }
    }

    fun plainText(isDirect: Boolean = false, members: Map<String, String> = emptyMap()): String? =
        segments(isDirect = isDirect, members = members)?.joinToString("") { segment ->
            when (segment) {
                is Segment.Person -> segment.name
                is Segment.Text -> segment.value
            }
        }

    companion object {
        fun from(content: TimelineItemContent, senderId: String, senderProfile: ProfileDetails): RoomSystemEvent? {
            val ready = senderProfile as? ProfileDetails.Ready
            val actorName = ready?.displayName
            val actorAmbiguous = ready?.displayNameAmbiguous == true
            return when (content) {
                is TimelineItemContent.RoomMembership -> fromMembership(
                    change = content.change,
                    actorId = senderId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                    targetId = content.userId,
                    targetName = content.userDisplayName,
                )
                is TimelineItemContent.State -> fromState(
                    state = content.content,
                    actorId = senderId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                )
                else -> null
            }
        }

        fun fromMembership(
            change: MembershipChange?,
            actorId: String,
            actorName: String?,
            actorAmbiguous: Boolean = false,
            targetId: String,
            targetName: String?,
        ): RoomSystemEvent? {
            val kind = when (change) {
                MembershipChange.INVITED -> if (actorId == targetId) null else Kind.Invited
                MembershipChange.JOINED, MembershipChange.INVITATION_ACCEPTED -> Kind.Joined
                MembershipChange.LEFT -> Kind.Left
                MembershipChange.KICKED, MembershipChange.BANNED, MembershipChange.KICKED_AND_BANNED ->
                    if (actorId == targetId) Kind.Left else Kind.Removed
                MembershipChange.INVITATION_REVOKED -> if (actorId == targetId) null else Kind.InvitationRevoked
                MembershipChange.INVITATION_REJECTED -> Kind.InvitationRejected
                null,
                MembershipChange.NONE,
                MembershipChange.ERROR,
                MembershipChange.UNBANNED,
                MembershipChange.KNOCKED,
                MembershipChange.KNOCK_ACCEPTED,
                MembershipChange.KNOCK_RETRACTED,
                MembershipChange.KNOCK_DENIED,
                MembershipChange.NOT_IMPLEMENTED -> null
            } ?: return null
            return RoomSystemEvent(
                kind = kind,
                actorId = actorId,
                actorName = actorName,
                actorAmbiguous = actorAmbiguous,
                targetId = targetId,
                targetName = targetName,
            )
        }

        fun fromState(
            state: OtherState,
            actorId: String,
            actorName: String?,
            actorAmbiguous: Boolean = false,
        ): RoomSystemEvent? = when (state) {
            is OtherState.RoomName -> state.name?.let {
                // A redacted m.room.name event decodes as null in matrix-rust-sdk; an actual clear carries an empty string.
                RoomSystemEvent(
                    kind = Kind.Renamed(normalizeOneLine(it)),
                    actorId = actorId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                )
            }
            is OtherState.RoomTopic -> state.topic?.let {
                // A redacted m.room.topic event decodes as null; only a non-nil empty/blank string is an intentional clear.
                RoomSystemEvent(
                    kind = Kind.Topic(normalizeOneLine(it)),
                    actorId = actorId,
                    actorName = actorName,
                    actorAmbiguous = actorAmbiguous,
                )
            }
            else -> null
        }

        fun normalizeOneLine(value: String?): String? {
            if (value == null) return null
            val out = StringBuilder(value.length)
            var inSpace = false
            for (ch in value) {
                if (ch.isWhitespace()) {
                    if (out.isNotEmpty()) inSpace = true
                } else {
                    if (inSpace) {
                        out.append(' ')
                        inSpace = false
                    }
                    out.append(ch)
                }
            }
            return out.toString().takeIf { it.isNotEmpty() }
        }

        private fun isDisambiguated(memberName: String?, id: String): Boolean =
            memberName?.endsWith("($id)") == true

        private fun resolveName(
            id: String,
            raw: String?,
            ambiguous: Boolean,
            members: Map<String, String>,
        ): String {
            val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() && it != id }
            if (trimmed != null) return DisplayNames.name(id, trimmed, ambiguous = ambiguous)
            // `members` already holds display-ready room names, so returning it directly avoids double-suffixing
            // disambiguated entries like "Alex (@alex:example.org)".
            val known = members[id]?.trim()?.takeIf { it.isNotEmpty() && it != id }
            if (known != null) return known
            return DisplayNames.localpart(id)
        }
    }
}
