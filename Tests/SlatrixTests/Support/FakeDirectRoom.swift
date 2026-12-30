import Foundation
import MatrixRustSDK

@testable import Slatrix

private final class Members: RoomMembersIterator, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [RoomMember]
    init(_ members: [RoomMember]) {
        remaining = members
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func nextChunk(chunkSize: UInt32) -> [RoomMember]? {
        lock.withLock {
            guard !remaining.isEmpty else { return nil }
            defer { remaining = [] }
            return remaining
        }
    }
}

/// A conversation marked direct that the account is in, with the members it says it has.
final class DirectRoom: Room, @unchecked Sendable {
    let identifier: String
    let users: [RoomMember]
    var encryptionFails = false
    private let lock = NSLock()
    private var encrypted: Bool
    private var enabled = false
    var encryptionEnabled: Bool { lock.withLock { enabled } }
    init(_ id: String, members: [RoomMember], encrypted: Bool) {
        identifier = id
        users = members
        self.encrypted = encrypted
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func id() -> String { identifier }
    override func membership() -> Membership { .joined }
    override func isDirect() async -> Bool { true }
    override func members() async throws -> RoomMembersIterator { Members(users) }
    override func isEncrypted() async -> Bool { lock.withLock { encrypted } }
    override func enableEncryption() async throws {
        if encryptionFails { throw MatrixServiceError.request("encryption failed") }
        lock.withLock {
            enabled = true
            encrypted = true
        }
    }
}
