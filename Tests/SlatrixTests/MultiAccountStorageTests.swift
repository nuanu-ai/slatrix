import Foundation
import Testing

@testable import Slatrix

struct MultiAccountStorageTests {
    @Test("Damage to another session leaves the owner signed in with the original draft key")
    func damagedSibling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("credentials")
        let store = SecureSessionStore(file: file)
        let session = StoredSession(
            accessToken: "test", userId: "@owner:example.org", deviceId: "TEST",
            homeserverUrl: "https://example.org", storeID: UUID().uuidString,
            storeKey: try SecureSessionStore.generateStoreKey())
        try store.save(session)
        let key = try store.localStateKey(accountID: session.userId)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["version"] = 2
        let slot = UUID().uuidString
        let protectedID = UUID().uuidString
        object["additionalSessions"] = [
            slot: [
                "deviceId": "incomplete", "storeID": protectedID,
                "storeKey": try SecureSessionStore.generateStoreKey().base64EncodedString(),
            ]
        ]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        #expect(try store.load() == session)
        try store.scoped(to: slot).delete()
        #expect(try store.savedStores().preserved.contains(protectedID))
        #expect(try store.load() == session)
        #expect(try store.localStateKey(accountID: session.userId) == key)
    }

    // capability: accounts.switch
    @Test("Adding and removing a second sign-in keeps the first session and each account's encrypted drafts readable")
    func retained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("credentials")
        let primary = SecureSessionStore(file: file)
        let slot = UUID().uuidString
        let other = primary.scoped(to: slot)
        func session(_ name: String) throws -> StoredSession {
            StoredSession(
                accessToken: "test", userId: "@" + name + ":example.org", deviceId: "TEST",
                homeserverUrl: "https://example.org", storeID: UUID().uuidString,
                storeKey: try SecureSessionStore.generateStoreKey())
        }
        let a = try session("owner")
        let b = try session("agent")
        try primary.save(a)
        let key = try primary.localStateKey(accountID: a.userId)
        #expect(throws: (any Error).self) { try other.save(a) }
        try other.save(b)
        let reopened = SecureSessionStore(file: file)
        #expect(try reopened.load() == a)
        #expect(try reopened.scoped(to: slot).load() == b)
        let keyB = try reopened.localStateKey(accountID: b.userId)
        #expect(keyB != key)
        try other.delete()
        #expect(try reopened.savedStores().active == ["primary": a.storeID])
        #expect(try reopened.localStateKey(accountID: a.userId) == key)
        #expect(try reopened.localStateKey(accountID: b.userId) == keyB)
    }
}
