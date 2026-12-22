import Foundation

enum AgentPermission: String, Codable, CaseIterable {
    case off, read, write
}

struct AgentAccess: Codable, Equatable {
    /// The name an agent set up before usernames became the identity was given; its prompt still uses it.
    var alias = ""
    var enabled = false
    var permissions: [String: AgentPermission] = [:]

    func permission(for room: ChatRoom) -> AgentPermission {
        guard enabled, Self.isEligibleChannel(room) else { return .off }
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

    static func isEligibleChannel(_ room: ChatRoom) -> Bool {
        room.membership == "join" && !room.isSpace && !room.isDirect
    }
}
