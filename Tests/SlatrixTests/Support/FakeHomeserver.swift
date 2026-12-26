import Foundation
import Network

/// A loopback homeserver with one room. History is newest first, as returned by backward pagination.
final class FakeHomeserver: @unchecked Sendable {
    let room: String
    private var messages: [[String: Any]]
    private let highlightsRead: Bool?
    /// Answers sync, with no rooms, so devices hear of changes to their account's keys. Otherwise sync fails.
    private let syncs: Bool
    private let dropFirstSendResponse: Bool
    private let refusesDeletions: Bool
    private let refusesEdits: Bool
    /// Answers deletions as if the access token had expired.
    private let rejectsTokenOnDeletions: Bool
    /// Answers sync and authenticated endpoints as if the session had been revoked.
    private var rejectsToken: Bool
    private var syncCount = 0
    var syncRequests: Int { queue.sync { syncCount } }
    func revokeToken() { queue.sync { rejectsToken = true } }
    /// Deletions whose response waits for `releaseDeletions()`.
    private var heldDeletions: [() -> Void] = []
    private var holdsDeletions: Bool
    var deletionsHeld: Int { queue.sync { heldDeletions.count } }
    /// The bodies of the messages the room holds, oldest first.
    var bodies: [String] {
        queue.sync { messages.reversed().compactMap { ($0["content"] as? [String: Any])?["body"] as? String } }
    }
    /// The `content` dictionaries of the messages the room holds, oldest first.
    var contents: [[String: Any]] {
        queue.sync { messages.reversed().compactMap { $0["content"] as? [String: Any] } }
    }
    private let encrypted: Bool
    /// What the server reads at a web address, as OpenGraph values.
    private let pages: [String: [String: String]]
    private var readPages: [String] = []
    /// The addresses clients asked about.
    var pagesRead: [String] { queue.sync { readPages } }
    private var fetchedEvents = 0
    /// How many single events clients asked for.
    var eventFetches: Int { queue.sync { fetchedEvents } }
    private var sent: [String: String] = [:]
    /// Accounts whose registration this server has seen, answered or not.
    private var registrations: [String] = []
    private var passwords: [String: String] = [:]
    private func attempts(_ username: String) -> Int { registrations.count { $0 == username } }
    private var logins: [String: Int] = [:]
    private var loginError: String?
    private var beforeLogin: (@Sendable () -> Void)?
    /// Runs this when the next sign-in reaches the server, before it answers.
    func onNextLogin(_ action: @escaping @Sendable () -> Void) { queue.sync { beforeLogin = action } }
    /// Turns every sign-in down with this error code, or accepts them again.
    func refuseLogins(_ code: String?) { queue.sync { loginError = code } }
    private var deviceKeys: [String: [String: [String: Any]]] = [:]
    /// The public cross-signing keys, as uploaded: one account's worth.
    private var identity: [String: [String: Any]] = [:]
    private var accountData: [String: [String: Any]] = [:]
    private var backup: [String: Any]?
    /// The account's identity as others see it. Resetting the identity changes it.
    var identityKey: String? { queue.sync { Self.publicKey(identity["master_key"]) } }
    /// The devices the account's current identity vouches for.
    var signedDevices: Set<String> {
        queue.sync {
            guard let key = Self.publicKey(identity["self_signing_key"]) else { return [] }
            return Set(
                deviceKeys.flatMap { user, devices in
                    devices.filter {
                        ($0.value["signatures"] as? [String: [String: String]])?[user]?["ed25519:" + key] != nil
                    }.keys
                })
        }
    }
    private static func publicKey(_ key: [String: Any]?) -> String? {
        (key?["keys"] as? [String: String])?.values.first
    }
    private var dropped: String?
    private var replayed = false
    var retriedDroppedSend: Bool { queue.sync { replayed } }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeHomeserver")
    private(set) var url = ""

    init(
        room: String, messages: [[String: Any]], dropFirstSendResponse: Bool = false, refusesDeletions: Bool = false,
        holdsDeletions: Bool = false, refusesEdits: Bool = false, rejectsTokenOnDeletions: Bool = false,
        rejectsToken: Bool = false, highlightsRead: Bool? = nil, syncs: Bool = false, encrypted: Bool = false,
        pages: [String: [String: String]] = [:]
    ) async throws {
        self.encrypted = encrypted
        self.pages = pages
        self.highlightsRead = highlightsRead
        self.syncs = syncs
        self.rejectsTokenOnDeletions = rejectsTokenOnDeletions
        self.rejectsToken = rejectsToken
        self.dropFirstSendResponse = dropFirstSendResponse
        self.refusesDeletions = refusesDeletions
        self.holdsDeletions = holdsDeletions
        self.refusesEdits = refusesEdits
        self.room = room
        self.messages = messages
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [unowned self] connection in
            connection.start(queue: queue)
            read(connection, Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
        url = "http://127.0.0.1:\(port)"
    }

    deinit { listener.cancel() }

    /// Answers the deletions held so far, and every later one at once.
    func releaseDeletions() {
        queue.sync {
            holdsDeletions = false
            for answer in heldDeletions { answer() }
            heldDeletions = []
        }
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            guard error == nil else { return connection.cancel() }
            var buffer = received + (data ?? Data())
            while let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n")
                let length =
                    lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                guard buffer.count >= end.upperBound + length else { break }
                let payload = Data(buffer[end.upperBound..<(end.upperBound + length)])
                buffer = Data(buffer[(end.upperBound + length)...])
                let request = lines.first?.split(separator: " ").map(String.init) ?? []
                let (method, target) = (request.first ?? "", request.count > 1 ? request[1] : "")
                let answer = { [self] in
                    guard let (status, body) = respond(method, target, payload) else { return connection.cancel() }
                    let json = try! JSONSerialization.data(withJSONObject: body)
                    let head =
                        "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Not Found")\r\n"
                        + "Content-Type: application/json\r\nContent-Length: \(json.count)\r\n\r\n"
                    connection.send(content: Data(head.utf8) + json, completion: .idempotent)
                }
                // Counted as it arrives: its late answer says nothing about when it was sent.
                if target.contains("/sync") { syncCount += 1 }
                if syncs, target.contains("/sync") {
                    queue.asyncAfter(deadline: .now() + .milliseconds(50), execute: answer)
                } else if holdsDeletions, method == "PUT", target.contains("/redact/") {
                    heldDeletions.append(answer)
                } else {
                    answer()
                }
            }
            if done { connection.cancel() } else { read(connection, buffer) }
        }
    }

    private func respond(_ method: String, _ target: String, _ payload: Data) -> (Int, Any)? {
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let segments = path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        if method == "POST", path == "/_matrix/client/v3/register",
            let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
            let password = body["password"] as? String, !password.isEmpty,
            body["inhibit_login"] as? Bool == true, let auth = body["auth"] as? [String: String],
            auth["type"] == "m.login.dummy", let username = body["username"] as? String
        {
            registrations.append(username)
            passwords[username] = password
            switch username {
            // The server took "lost" but its answer went missing. It never took the first "interrupted", and took the
            // first "late" only by the time of the second.
            case "lost",
                "interrupted" where attempts(username) == 1, "late" where attempts(username) == 1:
                return (502, [:])
            case "late": return (400, ["errcode": "M_USER_IN_USE"])
            case "refused": return (400, ["errcode": "M_UNKNOWN", "error": "Refused"])
            case "waiting", "waiting2": return (403, ["errcode": "ORG.MATRIX.MSC3866_USER_AWAITING_APPROVAL"])
            case "taken": return (400, ["errcode": "M_USER_IN_USE"])
            default:
                if auth["session"] == "challenge" { return (200, ["user_id": "@\(username):localhost"]) }
                return (401, ["flows": [["stages": ["m.login.dummy"]]], "session": "challenge"])
            }
        }
        if path == "/_matrix/client/versions" {
            return (
                200, ["versions": ["v1.11", "v1.16"], "unstable_features": ["org.matrix.simplified_msc3575": true]]
            )
        }
        if method == "POST", path.hasSuffix("/login") {
            let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            let identifier = body?["identifier"] as? [String: String]
            let user = identifier?["user"] ?? ""
            beforeLogin?()
            beforeLogin = nil
            if let loginError { return (403, ["errcode": loginError, "error": "Refused"]) }
            if let password = passwords[user], body?["password"] as? String != password {
                return (403, ["errcode": "M_FORBIDDEN", "error": "Wrong password"])
            }
            if ["interrupted", "late"].contains(user), attempts(user) < 2 {
                return (403, ["errcode": "M_FORBIDDEN", "error": "No such account"])
            }
            let id =
                ["waiting", "lost", "interrupted", "late", "nameless"].contains(user)
                ? "@\(user):localhost" : "@me:localhost"
            logins[id, default: 0] += 1
            let device = logins[id] == 1 ? "TEST" : "TEST\(logins[id]!)"
            return (200, ["access_token": "test", "user_id": id, "device_id": device])
        }
        if method == "POST", path.hasSuffix("/logout") { return (200, [:]) }
        if method == "PUT", path.hasSuffix("/displayname") { return (200, [:]) }
        if method == "POST", path.hasSuffix("/keys/upload") {
            let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            if let keys = body?["device_keys"] as? [String: Any], let user = keys["user_id"] as? String,
                let device = keys["device_id"] as? String
            {
                deviceKeys[user, default: [:]][device] = keys
            }
            return (200, ["one_time_key_counts": ["signed_curve25519": 50]])
        }
        if method == "POST", path.hasSuffix("/keys/query") {
            var answer: [String: Any] = ["device_keys": deviceKeys]
            for (kind, key) in identity {
                if let user = key["user_id"] as? String { answer[kind + "s"] = [user: key] }
            }
            return (200, answer)
        }
        // /_matrix/client/v3/user/{user}/account_data/{type}
        if segments.count == 7, segments[5] == "account_data" {
            if method == "PUT" {
                accountData[segments[6]] = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
                return (200, [:])
            }
            if let content = accountData[segments[6]] { return (200, content) }
        }
        if path.hasSuffix("/room_keys/version") {
            if method == "POST" {
                backup = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
                backup?.merge(["version": "1", "count": 0, "etag": "0"]) { $1 }
            }
            if let backup { return (200, backup) }
        }
        if method == "POST", path.hasSuffix("/keys/device_signing/upload") {
            let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            guard body?["master_key"] != nil, let auth = body?["auth"] as? [String: Any],
                let password = auth["password"] as? String, passwords.values.contains(password)
            else { return (401, ["flows": [["stages": ["m.login.password"]]], "params": [:], "session": "identity"]) }
            identity = body?.filter { $0.key.hasSuffix("_key") }.compactMapValues { $0 as? [String: Any] } ?? [:]
            return (200, [:])
        }
        if method == "POST", path.hasSuffix("/keys/signatures/upload") {
            let body = try? JSONSerialization.jsonObject(with: payload) as? [String: [String: [String: Any]]]
            for (user, objects) in body ?? [:] {
                for (id, object) in objects where deviceKeys[user]?[id] != nil {
                    var signatures = deviceKeys[user]?[id]?["signatures"] as? [String: [String: String]] ?? [:]
                    signatures.merge(object["signatures"] as? [String: [String: String]] ?? [:]) {
                        $0.merging($1) { $1 }
                    }
                    deviceKeys[user]?[id]?["signatures"] = signatures
                }
            }
            return (200, ["failures": [:]])
        }
        if path.hasSuffix("/sync") {
            if rejectsToken { return (401, ["errcode": "M_UNKNOWN_TOKEN", "error": "Revoked"]) }
            if syncs {
                let changed = ["e2ee": ["device_lists": ["changed": Array(deviceKeys.keys)]]]
                return (200, ["pos": "\(syncCount)", "lists": [:], "rooms": [:], "extensions": changed])
            }
        }
        if rejectsToken { return (401, ["errcode": "M_UNKNOWN_TOKEN", "error": "Revoked"]) }
        if path == "/_matrix/client/v3/notifications", let highlightsRead {
            let entries: [[String: Any]] =
                target.contains("only=highlight")
                ? messages.map {
                    ["room_id": room, "event": $0, "read": highlightsRead, "actions": [["set_tweak": "highlight"]]]
                }
                : []
            let query = URLComponents(string: target)?.queryItems ?? []
            func number(_ key: String) -> Int? {
                query.first { $0.name == key }?.value.flatMap(Int.init)
            }
            let start = number("from") ?? 0
            let page = entries.dropFirst(start).prefix(number("limit") ?? entries.count)
            var result: [String: Any] = ["notifications": Array(page)]
            if page.endIndex < entries.count { result["next_token"] = String(page.endIndex) }
            return (200, result)
        }
        // GET /_matrix/client/v3/profile/{user}[/{field}], which the app reads once signed in.
        if method == "GET", segments.count >= 5, segments[3] == "profile" {
            let nameless = segments[4] == "@nameless:localhost"
            return (200, nameless ? ["avatar_url": "mxc://localhost/photo"] : ["displayname": "Me"])
        }
        // GET /_matrix/client/v1/media/preview_url?url=…
        if method == "GET", segments.last == "preview_url" {
            let page = URLComponents(string: target)?.queryItems?.first { $0.name == "url" }?.value ?? ""
            readPages.append(page)
            if let found = pages[page] { return (200, found) }
        }
        // GET /_matrix/client/v3/rooms/{room}/state/m.room.encryption
        if method == "GET", encrypted, segments.count >= 7, segments[4] == room, segments[6] == "m.room.encryption" {
            return (200, ["algorithm": "m.megolm.v1.aes-sha2"])
        }
        // POST /_matrix/client/v3/rooms/{room}/join
        if method == "POST", segments.count == 6, segments[4] == room, segments[5] == "join" {
            return (200, ["room_id": room])
        }
        if method == "PUT", segments.count == 8, segments[4] == room, segments[5] == "send",
            segments[6] == "m.room.message",
            let content = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
        {
            let transaction = segments[7]
            if refusesEdits, content["m.new_content"] != nil {
                return (403, ["errcode": "M_FORBIDDEN", "error": "Not allowed"])
            }
            if let eventID = sent[transaction] {
                if transaction == dropped { replayed = true }
                return (200, ["event_id": eventID])
            }
            let eventID = "$message-\(sent.count + 1)"
            sent[transaction] = eventID
            messages.insert(
                [
                    "type": "m.room.message", "event_id": eventID, "sender": "@me:localhost",
                    "origin_server_ts": sent.count, "content": content,
                ], at: 0)
            if dropFirstSendResponse, dropped == nil {
                dropped = transaction
                return nil
            }
            return (200, ["event_id": eventID])
        }
        // PUT /_matrix/client/v3/rooms/{room}/redact/{event}/{transaction}
        if method == "PUT", segments.count == 8, segments[4] == room, segments[5] == "redact" {
            if rejectsTokenOnDeletions { return (401, ["errcode": "M_UNKNOWN_TOKEN", "error": "Expired"]) }
            if refusesDeletions { return (403, ["errcode": "M_FORBIDDEN", "error": "Not allowed"]) }
            let redaction: [String: Any] = [
                "type": "m.room.redaction", "event_id": "$redaction-\(segments[7])", "sender": "@me:localhost",
                "origin_server_ts": messages.count + 1, "redacts": segments[6], "content": ["redacts": segments[6]],
            ]
            // As a server keeps a deleted message: its type and envelope, no content, and what deleted it.
            messages = messages.map { message in
                guard message["event_id"] as? String == segments[6] else { return message }
                return message.filter { ["type", "event_id", "sender", "origin_server_ts"].contains($0.key) }
                    .merging(["content": [:], "unsigned": ["redacted_because": redaction]]) { $1 }
            }
            return (200, ["event_id": redaction["event_id"]!])
        }
        // GET /_matrix/client/v3/rooms/{room}/event/{event}
        if method == "GET", segments.count == 7, segments[4] == room, segments[5] == "event" {
            fetchedEvents += 1
            guard let event = messages.first(where: { $0["event_id"] as? String == segments[6] }) else {
                return (404, ["errcode": "M_NOT_FOUND", "error": "Not found"])
            }
            return (200, event)
        }
        // GET /_matrix/client/v3/rooms/{room}/messages: everything in one page, then the start of the room.
        if segments.count == 6, segments[4] == room, segments[5] == "messages" {
            return target.contains("from=")
                ? (200, ["chunk": [], "start": "end"]) : (200, ["chunk": messages, "start": "start", "end": "end"])
        }
        // GET /_matrix/client/v1/rooms/{room}/relations/{root}/…: the whole thread in one page.
        if method == "GET", segments.count >= 7, segments[4] == room, segments[5] == "relations" {
            let replies = messages.filter {
                let relation = ($0["content"] as? [String: Any])?["m.relates_to"] as? [String: Any]
                return relation?["rel_type"] as? String == "m.thread" && relation?["event_id"] as? String == segments[6]
            }
            return (200, ["chunk": replies])
        }
        return (404, ["errcode": "M_NOT_FOUND", "error": "Not found"])
    }
}
