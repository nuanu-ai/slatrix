import Foundation
import Security

/// The agents a person's Macs share through iCloud Keychain, an item each so that two Macs never overwrite each other's
/// agents. Sessions stay out of it: every Mac signs in as a device of its own.
///
/// iCloud keeps the last write, so a Mac that hasn't heard yet can bring a deleted item back. Forgetting an agent
/// therefore leaves a mark in an item of its own, which nothing changes or deletes.
struct AgentCloud: Sendable {
    struct Item: Codable {
        let agent: SavedAgent
        let access: AgentAccess
    }

    /// Stands in for the Keychain in tests.
    var folder: URL?

    func load() throws -> [Item] {
        try names().compactMap(UUID.init).compactMap { id in
            if try isForgotten(id) { try? delete(id.uuidString) }
            return try item(id)
        }
    }

    func item(_ id: UUID) throws -> Item? {
        guard try !isForgotten(id), let data = try read(id.uuidString) else { return nil }
        return try? JSONDecoder().decode(Item.self, from: data)
    }

    /// Leaves an item that's already there as it is.
    func add(_ item: Item) throws {
        guard try !isForgotten(item.agent.id) else { return }
        try add(item.agent.id.uuidString, JSONEncoder().encode(item))
    }

    /// Changes nothing when the item isn't there.
    func update(_ item: Item) throws {
        let data = try JSONEncoder().encode(item)
        if let file = file(item.agent.id.uuidString) {
            if FileManager.default.fileExists(atPath: file.path) { try data.write(to: file, options: .atomic) }
            return
        }
        try Self.check(
            SecItemUpdate(
                Self.query([kSecAttrAccount: item.agent.id.uuidString]), [kSecValueData: data] as CFDictionary))
    }

    func forget(_ id: UUID) throws {
        try add(Self.mark(id), Data("forgotten".utf8))
        try delete(id.uuidString)
    }

    private static func mark(_ id: UUID) -> String { "\(id.uuidString).forgotten" }

    private func isForgotten(_ id: UUID) throws -> Bool { try read(Self.mark(id)) != nil }

    private func names() throws -> [String] {
        if let folder {
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: folder.path)
        }
        // The Keychain doesn't return the passwords themselves for more than one item at a time.
        let items = try Self.copy([kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true])
        return (items as? [[CFString: Any]] ?? []).compactMap { $0[kSecAttrAccount] as? String }
    }

    private func read(_ name: String) throws -> Data? {
        if let file = file(name) {
            return FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        }
        return try Self.copy([kSecAttrAccount: name, kSecReturnData: true]) as? Data
    }

    private func add(_ name: String, _ data: Data) throws {
        if let folder, let file = file(name) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do { try data.write(to: file, options: .withoutOverwriting) } catch CocoaError.fileWriteFileExists {}
            return
        }
        try Self.check(
            SecItemAdd(
                Self.query([
                    kSecAttrAccount: name, kSecValueData: data, kSecAttrLabel: "Slatrix agent",
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
                ]), nil))
    }

    private func delete(_ name: String) throws {
        if let file = file(name) {
            do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
            return
        }
        try Self.check(SecItemDelete(Self.query([kSecAttrAccount: name])))
    }

    private func file(_ name: String) -> URL? { folder?.appendingPathComponent(name) }

    private static func copy(_ attributes: [CFString: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query(attributes), &result))
        return result
    }

    /// An item already there or already gone is no failure. Neither is a build without the team's profile, which finds
    /// nothing in this Keychain and may not change it.
    private static func check(_ status: OSStatus) throws {
        guard
            [errSecSuccess, errSecItemNotFound, errSecDuplicateItem, errSecMissingEntitlement].contains(status)
        else { throw SecureSessionStore.StoreError.keychain(status) }
    }

    private static func query(_ attributes: [CFString: Any]) -> CFDictionary {
        attributes.merging([
            kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.nuanu.slatrix.agents",
            kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: true,
        ]) { $1 } as CFDictionary
    }
}
