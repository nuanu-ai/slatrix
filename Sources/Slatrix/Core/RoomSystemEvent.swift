import Foundation
import MatrixRustSDK

/// A quiet channel notice shown in the timeline when members change or someone updates the channel name or topic.
/// Keeps actor/target IDs structured so names resolve against room members and stay clickable without reparsing text.
struct RoomSystemEvent: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case invited
        case joined
        case left
        case removed
        case invitationRevoked
        case invitationRejected
        case renamed(String?)
        case topic(String?)
    }

    enum Segment: Hashable, Sendable {
        case person(id: String, name: String)
        case text(String)
    }

    var kind: Kind
    var actorID: String
    /// Raw display name from the event's sender profile, nil when unavailable so room members can fill it in.
    var actorName: String? = nil
    var actorAmbiguous: Bool = false
    var targetID: String? = nil
    var targetName: String? = nil

    static func from(_ content: TimelineItemContent, senderID: String, senderProfile: ProfileDetails)
        -> RoomSystemEvent?
    {
        let (actorName, actorAmbiguous): (String?, Bool) =
            if case .ready(let name, let ambiguous, _, _, _) = senderProfile {
                (name, ambiguous)
            } else {
                (nil, false)
            }
        switch content {
        case .roomMembership(let userID, let userDisplayName, let change, _):
            return fromMembership(
                change: change, actorID: senderID, actorName: actorName, actorAmbiguous: actorAmbiguous,
                targetID: userID, targetName: userDisplayName)
        case .state(_, let state):
            return fromState(state, actorID: senderID, actorName: actorName, actorAmbiguous: actorAmbiguous)
        default:
            return nil
        }
    }

    static func fromMembership(
        change: MembershipChange?, actorID: String, actorName: String?, actorAmbiguous: Bool = false,
        targetID: String, targetName: String?
    ) -> RoomSystemEvent? {
        guard let change else { return nil }
        let kind: Kind? =
            switch change {
            case .invited: actorID == targetID ? nil : .invited
            case .joined, .invitationAccepted: .joined
            case .left: .left
            case .kicked, .banned, .kickedAndBanned: actorID == targetID ? .left : .removed
            case .invitationRevoked: actorID == targetID ? nil : .invitationRevoked
            case .invitationRejected: .invitationRejected
            case .none, .error, .unbanned, .knocked, .knockAccepted, .knockRetracted, .knockDenied, .notImplemented:
                nil
            }
        guard let kind else { return nil }
        return RoomSystemEvent(
            kind: kind, actorID: actorID, actorName: actorName, actorAmbiguous: actorAmbiguous,
            targetID: targetID, targetName: targetName)
    }

    static func fromState(
        _ state: OtherState, actorID: String, actorName: String?, actorAmbiguous: Bool = false
    ) -> RoomSystemEvent? {
        switch state {
        case .roomName(let name):
            // A redacted m.room.name event decodes as nil in matrix-rust-sdk; an actual clear carries an empty string.
            guard let name else { return nil }
            return RoomSystemEvent(
                kind: .renamed(normalizeOneLine(name)), actorID: actorID, actorName: actorName,
                actorAmbiguous: actorAmbiguous)
        case .roomTopic(let topic):
            // A redacted m.room.topic event decodes as nil; only a non-nil empty/blank string is an intentional clear.
            guard let topic else { return nil }
            return RoomSystemEvent(
                kind: .topic(normalizeOneLine(topic)), actorID: actorID, actorName: actorName,
                actorAmbiguous: actorAmbiguous)
        default:
            return nil
        }
    }

    /// Inline segments matching `spec/system-events.json`; returns nil in direct messages.
    func segments(isDirect: Bool = false, members: [String: String] = [:]) -> [Segment]? {
        guard !isDirect else { return nil }
        let actorDisambiguated = actorAmbiguous || Self.isDisambiguated(members[actorID], id: actorID)
        let actor = Segment.person(
            id: actorID,
            name: Self.resolveName(id: actorID, raw: actorName, ambiguous: actorDisambiguated, members: members))
        let targetUserID = targetID ?? actorID
        let rawTarget = targetName ?? (targetUserID == actorID ? actorName : nil)
        let targetDisambiguated =
            (targetUserID == actorID && actorAmbiguous) || Self.isDisambiguated(members[targetUserID], id: targetUserID)
        let target = Segment.person(
            id: targetUserID,
            name: Self.resolveName(
                id: targetUserID, raw: rawTarget, ambiguous: targetDisambiguated, members: members))
        switch kind {
        case .invited:
            return [actor, .text(" invited "), target]
        case .joined:
            return [target, .text(" joined the channel")]
        case .left:
            return [target, .text(" left the channel")]
        case .removed:
            return [actor, .text(" removed "), target]
        case .invitationRevoked:
            return [actor, .text(" cancelled "), target, .text("’s invitation")]
        case .invitationRejected:
            return [target, .text(" declined the invitation")]
        case .renamed(let name):
            if let cleaned = Self.normalizeOneLine(name) {
                return [actor, .text(" renamed the channel to \(cleaned)")]
            }
            return [actor, .text(" cleared the channel name")]
        case .topic(let topic):
            if let cleaned = Self.normalizeOneLine(topic) {
                return [actor, .text(" set the channel topic: \(cleaned)")]
            }
            return [actor, .text(" cleared the channel topic")]
        }
    }

    func plainText(isDirect: Bool = false, members: [String: String] = [:]) -> String? {
        guard let parts = segments(isDirect: isDirect, members: members) else { return nil }
        return parts.map { segment in
            switch segment {
            case .person(_, let name): name
            case .text(let value): value
            }
        }.joined()
    }

    /// SF Symbol representing this system notice in the macOS timeline gutter.
    var symbolName: String {
        switch kind {
        case .invited: "person.badge.plus"
        case .joined: "arrow.right.to.line"
        case .left: "arrow.left.to.line"
        case .removed, .invitationRevoked, .invitationRejected: "person.badge.minus"
        case .renamed, .topic: "pencil"
        }
    }

    static func normalizeOneLine(_ value: String?) -> String? {
        guard let value else { return nil }
        let parts = value.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func isDisambiguated(_ memberName: String?, id: String) -> Bool {
        memberName?.hasSuffix("(\(id))") == true
    }

    private static func resolveName(
        id: String, raw: String?, ambiguous: Bool, members: [String: String]
    ) -> String {
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, trimmed != id {
            return DisplayNames.name(id, member: trimmed, ambiguous: ambiguous)
        }
        // `members` already holds display-ready room names, so returning it directly avoids double-suffixing
        // disambiguated entries like "Alex (@alex:example.org)".
        if let known = members[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !known.isEmpty, known != id {
            return known
        }
        return DisplayNames.name(id, member: nil)
    }
}
