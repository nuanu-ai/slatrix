import Foundation
import Security

/// The agents a person's Macs share through iCloud Keychain, an item each so that two Macs never overwrite each other's
/// agents. Sessions stay out of it: every Mac signs in as a device of its own.
struct AgentCloud: Sendable {
    struct Item: Codable {
        let agent: SavedAgent
        var access: AgentAccess
    }

    /// Stands in for the Keychain in tests.
    var folder: URL?

    func load() throws -> [Item] {
        try read().compactMap { try? JSONDecoder().decode(Item.self, from: $0) }
    }

    /// Without `adding`, an agent another Mac has forgotten stays forgotten.
    func save(_ item: Item, adding: Bool = false) throws {
        let data = try JSONEncoder().encode(item)
        if let file = file(item.agent.id) {
            guard adding || FileManager.default.fileExists(atPath: file.path) else { return }
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try data.write(to: file, options: .atomic)
        }
        let query = Self.query(item.agent.id)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            guard adding else { return }
            status = SecItemAdd(
                query.merging([
                    kSecValueData: data, kSecAttrLabel: "Slatrix agent",
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
                ]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecureSessionStore.StoreError.keychain(status) }
    }

    func remove(_ id: UUID) throws {
        if let file = file(id) {
            do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
            return
        }
        let status = SecItemDelete(Self.query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecureSessionStore.StoreError.keychain(status)
        }
    }

    private func file(_ id: UUID) -> URL? { folder?.appendingPathComponent(id.uuidString) }

    private func read() throws -> [Data] {
        if let folder {
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .map { try Data(contentsOf: $0) }
        }
        var result: CFTypeRef?
        let query = Self.query().merging([kSecMatchLimit: kSecMatchLimitAll, kSecReturnData: true]) { $1 }
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecureSessionStore.StoreError.keychain(status) }
        return result as? [Data] ?? []
    }

    /// Only a build signed with the team's provisioning profile can use this Keychain. Any other finds nothing in it and
    /// fails to add.
    private static func query(_ id: UUID? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.nuanu.slatrix.agents",
            kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: true,
        ]
        if let id { query[kSecAttrAccount] = id.uuidString }
        return query
    }
}
