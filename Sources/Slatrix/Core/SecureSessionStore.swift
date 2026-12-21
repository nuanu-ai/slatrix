import Foundation
import Security

struct StoredSession: Codable, Equatable {
    let accessToken: String
    let refreshToken: String?
    let userId: String
    let deviceId: String
    let homeserverUrl: String
    let oidcData: String?
    let storeID: String
    let storeKey: Data

    init(
        accessToken: String, refreshToken: String? = nil, userId: String, deviceId: String, homeserverUrl: String,
        oidcData: String? = nil, storeID: String, storeKey: Data
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.userId = userId
        self.deviceId = deviceId
        self.homeserverUrl = homeserverUrl
        self.oidcData = oidcData
        self.storeID = storeID
        self.storeKey = storeKey
    }

    func validate() throws {
        let fields = [accessToken, userId, deviceId, homeserverUrl, storeID]
        guard
            fields.allSatisfy({
                !$0.isEmpty && $0.utf8.count <= 131_072 && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }),
            userId.hasPrefix("@"), userId.contains(":"),
            let url = URLComponents(string: homeserverUrl),
            let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.scheme == "https"
                || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)),
            UUID(uuidString: storeID) != nil, storeKey.count == 32
        else {
            throw SecureSessionStore.StoreError.invalidSession
        }
    }
}

struct CredentialEnvelope: Codable, Equatable {
    var version = 1
    var session: StoredSession?
    var additionalSessions: [String: StoredSession]?
    // Preserve the encrypted store and its key if other fields of the sign-in are damaged.
    var preservedStores: [String: Data]?
    var vaultKeys: [String: Data] = [:]

    var sessions: [String: StoredSession] {
        var all = additionalSessions ?? [:]
        all["primary"] = session
        return all
    }

    subscript(slot: String) -> StoredSession? {
        get { slot == "primary" ? session : additionalSessions?[slot] }
        set {
            if slot == "primary" {
                session = newValue
            } else {
                // Older builds must refuse this record before they can sweep another account's store.
                version = 2
                if additionalSessions == nil { additionalSessions = [:] }
                additionalSessions?[slot] = newValue
            }
        }
    }

    func validate() throws {
        guard version == (additionalSessions == nil ? 1 : 2), vaultKeys.count <= 128,
            additionalSessions?.keys.allSatisfy({ UUID(uuidString: $0) != nil }) != false
        else { throw SecureSessionStore.StoreError.invalidSession }
        let all = sessions.values
        guard Set(all.map(\.storeID)).count == all.count, Set(all.map(\.userId)).count == all.count
        else { throw SecureSessionStore.StoreError.invalidSession }
        for session in all { try session.validate() }
        for (account, key) in vaultKeys {
            guard SecureSessionStore.validAccountID(account), key.count == 32 else {
                throw SecureSessionStore.StoreError.invalidSession
            }
        }
    }
}

/// The saved session and each account's vault key. Whoever reads or writes them is handed one of these.
final class SecureSessionStore: @unchecked Sendable {
    /// The app's own: Keychain in release builds, a file in the development build's folder in debug ones.
    static let shared = SecureSessionStore(file: nil)
    private let lock: NSLock
    let slot: String
    private let file: URL?

    /// With `file`, the record lives in that file, as a test's does.
    init(file: URL?, slot: String = "primary", lock: NSLock = NSLock()) {
        self.file = file
        self.slot = slot
        self.lock = lock
    }

    func scoped(to slot: String) -> SecureSessionStore {
        SecureSessionStore(file: file, slot: slot, lock: lock)
    }

    func savedStores() throws -> (active: [String: String], preserved: Set<String>) {
        try lock.withLock {
            let envelope = try readEnvelope()
            return (envelope.sessions.mapValues(\.storeID), Set((envelope.preservedStores ?? [:]).keys))
        }
    }

    enum StoreError: LocalizedError {
        case keychain(OSStatus)
        case invalidSession, duplicateAccount

        var errorDescription: String? {
            switch self {
            case .keychain(let status):
                return
                    "Couldn’t read your session from Keychain (\(status)). Unlock Keychain and try again."
            case .duplicateAccount: return "This account is already signed in."
            case .invalidSession:
                return "Your saved session is damaged. Sign in again."
            }
        }
    }

    static func generateStoreKey() throws -> Data {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        return data
    }

    static func validAccountID(_ account: String) -> Bool {
        MatrixID.isValid(account, sigil: "@") && account.contains(":")
    }

    static func decodeEnvelope(_ data: Data) throws -> CredentialEnvelope {
        guard let envelope = try? JSONDecoder().decode(CredentialEnvelope.self, from: data) else {
            throw StoreError.invalidSession
        }
        try envelope.validate()
        return envelope
    }

    static func encodeEnvelope(_ envelope: CredentialEnvelope) throws -> Data {
        try envelope.validate()
        return try JSONEncoder().encode(envelope)
    }

    private func readEnvelope() throws -> CredentialEnvelope {
        guard let data = try readData() else { return CredentialEnvelope() }
        if let envelope = try? Self.decodeEnvelope(data) { return envelope }
        let recovered = try Self.repairing(data)
        guard recovered.additionalSessions != nil else { throw StoreError.invalidSession }
        return recovered
    }

    /// Recover independent sessions and draft keys only for formats this build understands.
    private static func repairing(_ data: Data) throws -> CredentialEnvelope {
        if let envelope = try? decodeEnvelope(data) { return envelope }
        let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let version = (record?["version"] as? NSNumber)?.doubleValue ?? 0
        var envelope = CredentialEnvelope()
        if version == 2, let slots = record?["additionalSessions"] as? [String: Any] {
            envelope.version = 2
            envelope.additionalSessions = [:]
            var preserved = (record?["preservedStores"] as? [String: String] ?? [:]).compactMapValues {
                Data(base64Encoded: $0)
            }
            var records = slots.filter { UUID(uuidString: $0.key) != nil }
            records["primary"] = record?["session"]
            for (slot, value) in records {
                guard JSONSerialization.isValidJSONObject(value),
                    let session = try? JSONDecoder().decode(
                        StoredSession.self, from: JSONSerialization.data(withJSONObject: value)),
                    (try? session.validate()) != nil
                else {
                    if let raw = value as? [String: Any], let id = raw["storeID"] as? String,
                        UUID(uuidString: id) != nil,
                        let encoded = raw["storeKey"] as? String, let key = Data(base64Encoded: encoded),
                        key.count == 32
                    {
                        preserved[id] = key
                    }
                    continue
                }
                envelope[slot] = session
            }
            envelope.preservedStores = preserved.isEmpty ? nil : preserved
        } else if version > 1 || record?["additionalSessions"] != nil {
            throw StoreError.invalidSession
        }
        for case (let account, let text as String) in record?["vaultKeys"] as? [String: Any] ?? [:] {
            if validAccountID(account), let key = Data(base64Encoded: text), key.count == 32 {
                envelope.vaultKeys[account] = key
            }
        }
        try envelope.validate()
        return envelope
    }

    private func writeEnvelope(_ envelope: CredentialEnvelope) throws {
        try writeData(Self.encodeEnvelope(envelope))
    }

    func load() throws -> StoredSession? {
        lock.lock()
        defer { lock.unlock() }
        return try readEnvelope()[slot]
    }

    func save(_ session: StoredSession) throws {
        try session.validate()
        lock.lock()
        defer { lock.unlock() }
        var envelope = try readData().map(Self.repairing) ?? CredentialEnvelope()
        if envelope.sessions.contains(where: { $0.key != slot && $0.value.userId == session.userId }) {
            throw StoreError.duplicateAccount
        }
        envelope[slot] = session
        try writeEnvelope(envelope)
    }

    func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try readData() else { return }
        var envelope = try Self.repairing(data)
        envelope[slot] = nil
        // Keep the local-state keys so drafts saved by this account stay readable after a future sign-in.
        try writeEnvelope(envelope)
    }

    func localStateKey(accountID: String) throws -> Data {
        guard Self.validAccountID(accountID) else { throw StoreError.invalidSession }
        lock.lock()
        defer { lock.unlock() }
        var envelope = try readEnvelope()
        if let key = envelope.vaultKeys[accountID] { return key }
        guard envelope.sessions.values.contains(where: { $0.userId == accountID }) else {
            throw StoreError.invalidSession
        }
        let key = try Self.generateStoreKey()
        // What a lost key sealed for this account can't be read with a new one, so it goes aside first and the
        // drafts vault and attachment drafts open empty.
        let root = fileURL?.deletingLastPathComponent() ?? AppPaths.applicationSupport
        let vault = ProtectedLocalStateStore.fileURL(accountID, in: ProtectedLocalStateStore.directory(in: root))
        // Once the folders check out only the attachment drafts' lease can refuse, so it goes first and nothing
        // moves unless everything can.
        _ = try ProtectedLocalStateCodec.existingFolder(vault.deletingLastPathComponent())
        try AttachmentDraftStore.setAside(accountID, in: AttachmentDraftStore.directory(in: root))
        try ProtectedLocalStateCodec.setAside(vault)
        envelope.vaultKeys[accountID] = key
        try writeEnvelope(envelope)
        return key
    }

    // Debug builds are not stably signed, so each rebuild would land in a new Keychain partition and prompt again.
    private var fileURL: URL? {
        #if DEBUG
        file ?? AppPaths.applicationSupport.appendingPathComponent("credentials.json")
        #else
        file
        #endif
    }

    // Registration can outlive a login. Older builds that rewrite the session must leave passwords intact.
    // A second app instance may be running without the CLI socket. Serialize the whole setup,
    // including the server round trip, so an older request cannot resurrect a forgotten password.
    func lockAgents() throws -> FileHandle {
        let directory = fileURL?.deletingLastPathComponent() ?? AppPaths.applicationSupport
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(".agent-accounts.lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw MatrixServiceError.request("Agent setup is already open in another window.")
        }
        return lease
    }

    func agents() throws -> [SavedAgent] {
        try lock.withLock {
            guard let data = try readData(agents: true) else { return [] }
            return try JSONDecoder().decode([SavedAgent].self, from: data)
        }
    }

    func saveAgents(_ agents: [SavedAgent]) throws {
        try lock.withLock { try writeData(JSONEncoder().encode(agents), agents: true) }
    }

    private func readData(agents: Bool = false) throws -> Data? {
        guard let fileURL = agents ? fileURL?.appendingPathExtension("agents") : fileURL else {
            return try Self.readKeychain(agents: agents)
        }
        do { return try Data(contentsOf: fileURL) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func writeData(_ data: Data, agents: Bool = false) throws {
        guard let fileURL = agents ? fileURL?.appendingPathExtension("agents") : fileURL else {
            return try Self.writeKeychain(data, agents: agents)
        }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = directory.appendingPathComponent(".credentials-" + UUID().uuidString)
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(staging.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(staging.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func keychainItem(agents: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ai.nuanu.slatrix",
            kSecAttrAccount as String: agents ? "agent-accounts" : "matrix-session",
        ]
    }

    private static func readKeychain(agents: Bool) throws -> Data? {
        var query = keychainItem(agents: agents)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        guard let data = result as? Data else { throw StoreError.invalidSession }
        return data
    }

    private static func writeKeychain(_ data: Data, agents: Bool) throws {
        let keychainItem = Self.keychainItem(agents: agents)
        var status = SecItemUpdate(keychainItem as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychainItem
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrLabel as String] = agents ? "Slatrix agents" : "Slatrix Matrix session"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }
}
