import Foundation

enum AgentPermission: String, Codable, CaseIterable {
    case off, read, write
}

struct AgentAccess: Codable, Equatable {
    /// The name an agent set up before usernames became the identity was given; its prompt still uses it.
    var alias = ""
    var enabled = false
    var permissions: [String: AgentPermission] = [:]
    /// Whether an agent may start a direct message with anyone. Access saved before there was such a choice has none.
    var startsDirect: Bool?

    func permission(for room: ChatRoom) -> AgentPermission {
        guard enabled, Self.isEligible(room) else { return .off }
        let permission = permissions[room.id] ?? .off
        return permission == .write && room.canPostMessages == false ? .read : permission
    }

    func channelCounts(in rooms: [ChatRoom]) -> (allowed: Int, writable: Int) {
        var counts = (allowed: 0, writable: 0)
        for room in rooms {
            let level = permission(for: room)
            if level != .off { counts.allowed += 1 }
            if level == .write { counts.writable += 1 }
        }
        return counts
    }

    /// What is open, in a line: direct messages apart from channels, and only when there are any.
    func summary(in rooms: [ChatRoom]) -> String {
        let counts = channelCounts(in: rooms)
        let direct = rooms.count { $0.isDirect && permission(for: $0) != .off }
        let channels = counts.allowed - direct
        var parts: [String] = []
        if channels > 0 || direct == 0 { parts.append(channels == 1 ? "1 channel" : "\(channels) channels") }
        if direct > 0 { parts.append(direct == 1 ? "1 DM" : "\(direct) DMs") }
        return (parts + ["\(counts.writable) can send"]).joined(separator: " · ")
    }

    /// A channel or direct message the account is in.
    static func isEligible(_ room: ChatRoom) -> Bool { room.membership == "join" && !room.isSpace }
}
