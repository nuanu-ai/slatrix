import Foundation
import Security

/// The agents a person's Macs share through iCloud Keychain, an item each so that two Macs never overwrite each other's
/// agents. Sessions stay out of it: every Mac signs in as a device of its own.
struct AgentCloud: Sendable {
    struct Item: Codable {
        let agent: SavedAgent
        let access: AgentAccess
    }

    /// Stands in for the Keychain in tests.
    var folder: URL?

    func load() throws -> [Item] {
        try ids().compactMap(read).compactMap { try? JSONDecoder().decode(Item.self, from: $0) }
    }

    /// Without `adding`, an agent another Mac took out of iCloud stays out.
    func save(_ item: Item, adding: Bool = false) throws {
        let data = try JSONEncoder().encode(item)
        if try !update(item.agent.id, data), adding { try add(item.agent.id, data) }
    }

    private func ids() throws -> [UUID] {
        if let folder {
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: folder.path).compactMap(UUID.init)
        }
        // The Keychain doesn't return the passwords themselves for more than one item at a time.
        let items = try Self.copy([kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true])
        return (items as? [[CFString: Any]] ?? []).compactMap { ($0[kSecAttrAccount] as? String).flatMap(UUID.init) }
    }

    private func read(_ id: UUID) throws -> Data? {
        if let file = file(id) {
            return FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        }
        return try Self.copy([kSecAttrAccount: id.uuidString, kSecReturnData: true]) as? Data
    }

    private func update(_ id: UUID, _ data: Data) throws -> Bool {
        if let file = file(id) {
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            try data.write(to: file, options: .atomic)
            return true
        }
        let status = SecItemUpdate(
            Self.query([kSecAttrAccount: id.uuidString]), [kSecValueData: data] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecureSessionStore.StoreError.keychain(status)
        }
        return status == errSecSuccess
    }

    private func add(_ id: UUID, _ data: Data) throws {
        if let folder, let file = file(id) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try data.write(to: file, options: .atomic)
        }
        let status = SecItemAdd(
            Self.query([
                kSecAttrAccount: id.uuidString, kSecValueData: data, kSecAttrLabel: "Slatrix agent",
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
            ]), nil)
        guard status == errSecSuccess else { throw SecureSessionStore.StoreError.keychain(status) }
    }

    func remove(_ id: UUID) throws {
        if let file = file(id) {
            do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
            return
        }
        let status = SecItemDelete(Self.query([kSecAttrAccount: id.uuidString]))
        // A build without the team's profile finds nothing in this Keychain, may not change it, and has put nothing there.
        guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else {
            throw SecureSessionStore.StoreError.keychain(status)
        }
    }

    private func file(_ id: UUID) -> URL? { folder?.appendingPathComponent(id.uuidString) }

    private static func copy(_ attributes: [CFString: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(attributes), &result)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecureSessionStore.StoreError.keychain(status)
        }
        return result
    }

    private static func query(_ attributes: [CFString: Any]) -> CFDictionary {
        attributes.merging([
            kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.nuanu.slatrix.agents",
            kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: true,
        ]) { $1 } as CFDictionary
    }
}
