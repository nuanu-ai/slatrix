import Foundation

enum AgentPermission: String, Codable, CaseIterable {
    case off, read, write
}

struct AgentAccess: Codable, Equatable {
    static let maxAliasLength = 32

    var alias = ""
    var enabled = false
    var permissions: [String: AgentPermission] = [:]

    /// Short lowercase ASCII slug starting with a letter or number, so aliases are safe in CLI flags and paths.
    var validAlias: Bool {
        let bytes = alias.utf8
        guard let first = bytes.first, bytes.count <= Self.maxAliasLength else { return false }
        guard Self.isLowercaseAlphanumeric(first) else { return false }
        return bytes.allSatisfy(Self.isAliasByte)
    }

    func permission(for room: ChatRoom) -> AgentPermission {
        guard enabled, validAlias, Self.isEligibleChannel(room) else { return .off }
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

    private static func isLowercaseAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isAliasByte(_ byte: UInt8) -> Bool {
        isLowercaseAlphanumeric(byte)
            || byte == UInt8(ascii: "_")
            || byte == UInt8(ascii: "-")
            || byte == UInt8(ascii: ".")
    }
}
