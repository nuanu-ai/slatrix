import Foundation
import Observation

@MainActor @Observable final class Accounts {
    private var grants: [String: AgentAccess] = [:]
    /// Permissions being set, by the account's store and the channel. Bringing an agent into a channel takes a while.
    private(set) var changing: [String: [String: AgentPermission]] = [:]
    private(set) var restored = false
    private let credentials: SecureSessionStore
    private let roots: [URL]
    private(set) var services: [MatrixService]
    private(set) var current: MatrixService
    // A quick return must not reuse a view whose attachment store has already closed.
    private(set) var presentationID = UUID()
    private var previous: MatrixService?
    var isAdding: Bool { previous != nil && current.user == nil }

    private var savedAgents: [SavedAgent] = []
    private(set) var creatingAgent = false

    var pendingAgents: [SavedAgent] {
        savedAgents.filter { agent in
            agent.phase != .configured || !services.contains { $0.user?.id == agent.userID && !needsSignIn($0) }
        }
    }

    /// The open account's window has its own way to sign in again.
    private func needsSignIn(_ service: MatrixService) -> Bool { service.sessionExpired && service !== current }

    /// Whether signing an agent in would clear a session that ended or didn't open.
    func replacesSession(_ agent: SavedAgent) -> Bool {
        services.first { $0.credentials.slot == agent.slot }?.agentStoreID == nil
            && (try? credentials.scoped(to: agent.slot).load()).map { agent.accepts($0.userId) } == true
    }

    /// The accounts the window can show. An agent whose session didn't open isn't one: the window would ask for its
    /// password, and only Accounts & Agents has that.
    var switchable: [MatrixService] {
        services.filter { service in
            service.user != nil || service === current
                || !savedAgents.contains { $0.slot == service.credentials.slot }
        }
    }

    func agent(for service: MatrixService) -> SavedAgent? {
        savedAgents.first { $0.phase == .configured && $0.userID == service.user?.id }
    }

    func isAgent(_ service: MatrixService) -> Bool { agent(for: service) != nil }

    enum SettingsAccount {
        case signedIn(MatrixService)
        case pending(SavedAgent)
    }

    var settingsAccounts: [(id: UUID, account: SettingsAccount)] {
        var signedIn = services.filter { $0.user != nil }
        let agents = savedAgents.map { agent -> (UUID, SettingsAccount) in
            // Only the unfinished setup's own session is represented by its retry row.
            if let index = signedIn.firstIndex(where: {
                $0.credentials.slot == agent.slot && $0.user?.id == agent.userID
            }) {
                let service = signedIn.remove(at: index)
                if agent.phase == .configured, !needsSignIn(service) { return (agent.id, .signedIn(service)) }
            } else if agent.phase == .configured,
                let index = signedIn.firstIndex(where: { $0.user?.id == agent.userID })
            {
                return (agent.id, .signedIn(signedIn.remove(at: index)))
            }
            return (agent.id, .pending(agent))
        }
        return signedIn.map { ($0.notificationSessionID, .signedIn($0)) } + agents
    }

    private func updateAgent(_ agent: SavedAgent, remove: Bool = false) throws {
        var next = savedAgents
        if let index = next.firstIndex(where: { $0.id == agent.id }) {
            if remove { next.remove(at: index) } else { next[index] = agent }
        } else if !remove {
            next.append(agent)
        }
        try credentials.saveAgents(next)
        savedAgents = next
    }

    private func beginSetup() throws -> FileHandle {
        let lease = try credentials.lockAgents()
        savedAgents = try credentials.agents()
        return lease
    }

    func forgetAgent(_ id: UUID) throws {
        let lease = try beginSetup()
        defer { try? lease.close() }
        guard !creatingAgent, let agent = pendingAgents.first(where: { $0.id == id }) else { return }
        try updateAgent(agent, remove: true)
    }

    func knownID(for form: AgentForm) -> String? {
        guard let server = try? form.server(),
            let address = current.homeserverURL, let resolved = URL(string: address),
            resolved.host == server.host, resolved.port == server.port,
            let owner = current.user?.id, let separator = owner.firstIndex(of: ":")
        else { return nil }
        return "@\(form.username)\(owner[separator...])"
    }

    func createAgent(_ form: AgentForm) async throws -> MatrixService? {
        guard !creatingAgent, !current.isPreview, current.user != nil else { throw MatrixServiceError.signedOut }
        let server = try form.server()
        guard form.validUsername, !form.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw MatrixServiceError.request("Enter a display name and use a–z, 0–9, . _ or - in the username.") }
        guard let host = server.host else { throw MatrixServiceError.invalidHomeserver }
        let domain = host + (server.port.map { ":\($0)" } ?? "")
        let userID = knownID(for: form) ?? "@\(form.username):\(domain)"
        guard userID.utf8.count <= 255 else { throw MatrixServiceError.request("Choose a shorter username.") }
        let lease = try beginSetup()
        defer { try? lease.close() }
        if savedAgents.contains(where: { $0.userID == userID }) || services.contains(where: { $0.user?.id == userID }) {
            throw MatrixServiceError.request("This account is already in Slatrix.")
        }
        creatingAgent = true
        defer { creatingAgent = false }
        let agent = SavedAgent(
            id: UUID(), form: form, password: try SecureSessionStore.generateStoreKey().base64EncodedString(),
            userID: userID, phase: .unconfirmed)
        // Commit before the POST. A lost response can still mean the account exists.
        try updateAgent(agent)
        return try await register(agent, retry: false)
    }

    private func register(_ saved: SavedAgent, retry: Bool) async throws -> MatrixService? {
        var agent = saved
        let result: AgentRegistration.Result
        do {
            result = try await AgentRegistration.register(
                homeserver: agent.form.server(),
                username: agent.form.username, password: agent.password)
        } catch {
            throw MatrixServiceError.request("Couldn’t confirm registration. Check your connection and try again.")
        }
        switch result {
        case .awaitingApproval:
            agent.phase = .approval
            try updateAgent(agent)
            return nil
        case .rejected(let message):
            // The first request can still go through after a retry's sign-in failed, and then only this password fits.
            if !retry { try updateAgent(agent, remove: true) }
            throw MatrixServiceError.request(message)
        case .registered(let id):
            agent.userID = id
            agent.phase = .registered
            try updateAgent(agent)
            return try await connect(agent)
        }
    }

    func resumeAgent(_ id: UUID) async throws -> MatrixService? {
        let lease = try beginSetup()
        defer { try? lease.close() }
        guard !creatingAgent, !current.isPreview, let agent = pendingAgents.first(where: { $0.id == id })
        else { throw MatrixServiceError.signedOut }
        creatingAgent = true
        defer { creatingAgent = false }
        guard agent.phase == .unconfirmed else { return try await connect(agent) }
        // The lost answer hides whether the account exists. Only its own password can tell.
        do { return try await connect(agent) } catch let error as MatrixServiceError {
            guard var agent = savedAgents.first(where: { $0.id == id }) else { throw error }
            switch error {
            case .wrongPassword: return try await register(agent, retry: true)
            case .awaitingApproval:
                agent.phase = .approval
                try updateAgent(agent)
                return nil
            default: throw error
            }
        }
    }

    private func connect(_ saved: SavedAgent) async throws -> MatrixService {
        var agent = saved
        // After the last sign-out, the regular sign-in screen can reuse this slot for another person.
        let occupant = try credentials.scoped(to: agent.slot).load()
        if let occupant, !agent.accepts(occupant.userId) {
            agent.slot = UUID().uuidString
            try updateAgent(agent)
        }
        let existing = services.first { $0.credentials.slot == agent.slot }
        let service = existing ?? MatrixService(credentials: credentials.scoped(to: agent.slot), storeRoots: roots)
        // A session that ended or didn't open can't be revived, so the password starts a new one in its place.
        if service.agentStoreID == nil {
            if existing != nil { try await service.logoutLocally() }
            try await service.login(
                homeserver: agent.form.homeserver, username: agent.form.username, password: agent.password,
                acceptUser: agent.accepts)
        }
        if existing == nil { services.append(service) }
        guard let user = service.user, agent.accepts(user.id), let storeID = service.agentStoreID else {
            throw MatrixServiceError.request("Couldn’t restore the agent. Try again.")
        }
        sign(service, for: agent)
        // Signing back in must never restore revoked privileges.
        guard agent.phase != .configured else { return service }
        if agent.phase != .registered {
            agent.phase = .registered
            agent.userID = user.id
            try updateAgent(agent)
        }
        if user.name != agent.form.displayName {
            try await service.setProfile(name: agent.form.displayName)
        }
        guard service.agentStoreID == storeID else { throw MatrixServiceError.signedOut }
        if grants[storeID] == nil {
            try save(AgentAccess(enabled: true), for: service)
        }
        agent.phase = .configured
        try updateAgent(agent)
        return service
    }

    /// Runs beside the setup, which doesn't depend on it, and again at every launch until it succeeds.
    private func sign(_ service: MatrixService, for agent: SavedAgent) {
        Task { try? await service.signDevice(password: agent.password) }
    }

    var senderName: String? {
        guard services.count > 1, let user = current.user else { return nil }
        return cliName(for: current) ?? user.id
    }

    /// What `--as` takes: the username, or the full ID when another account answers to the same name.
    func cliName(for service: MatrixService) -> String? {
        guard access(for: service).enabled, let id = service.user?.id else { return nil }
        let name = MatrixID.localpart(id)
        return agents(named: name).count == 1 ? name : id
    }

    // Accounts without access count too, so turning one off never hands its name to another.
    private func agents(named name: String) -> [MatrixService] {
        if let exact = services.first(where: { $0.user?.id == name }) { return [exact] }
        return services.filter { $0.user.map { MatrixID.localpart($0.id) } == name || access(for: $0).alias == name }
    }

    init(credentials: SecureSessionStore = .shared, roots: [URL] = SessionStores.roots) {
        self.credentials = credentials
        self.roots = roots
        let first = MatrixService(credentials: credentials, storeRoots: roots)
        current = first
        services = [first]
    }

    func add() {
        guard current.user != nil, !current.isPreview else { return }
        let next = MatrixService(credentials: credentials.scoped(to: UUID().uuidString), storeRoots: roots)
        services.append(next)
        let origin = current
        select(next)
        previous = origin
    }

    func cancelAdding() {
        guard isAdding, current.canChangeAuthentication, let previous else { return }
        select(previous)
    }

    /// `agent` is whose expired session it was, if an agent's.
    func signedOut(_ service: MatrixService, signingInAgain: Bool = false, agent: SavedAgent? = nil) {
        guard service === current, service.status == .signedOut, !service.sessionCleanupPending else { return }
        // Only Slatrix knows an agent's password, so its sign-in form can't be left to the person.
        if signingInAgain, let agent {
            Task {
                do { _ = try await resumeAgent(agent.id) } catch {
                    service.errorMessage = MatrixService.safeError(error)
                }
            }
        }
        guard let other = services.first(where: { $0 !== service && $0.user != nil }) else { return }
        if signingInAgain { previous = other } else { select(other) }
    }

    func select(_ service: MatrixService) {
        guard services.contains(where: { $0 === service }), current !== service else { return }
        if current.user == nil && (isAdding || current.status == .signedOut) && !current.sessionCleanupPending {
            let removed = current
            services.removeAll { $0 === removed }
        }
        previous = nil
        current.notificationHandler = nil
        current.notifications = nil
        current = service
        presentationID = UUID()
    }

    func restore() async {
        guard !restored else { return }
        let credentials = credentials
        let roots = roots
        do {
            let (slots, grants) = try await Task.detached(priority: .userInitiated) {
                let (stores, preserved) = try credentials.savedStores()
                let slots = stores.keys.sorted()
                let ids = Set(stores.values)
                SessionStores.removeAll(exceptIDs: ids.union(preserved), roots: roots)
                var grants: [String: AgentAccess] = [:]
                for id in ids {
                    if let data = try? Data(contentsOf: Self.accessURL(id, root: roots[0])) {
                        grants[id] = try? JSONDecoder().decode(AgentAccess.self, from: data)
                    }
                }
                return (slots, grants)
            }.value
            self.grants = grants
            if !slots.isEmpty {
                services = slots.sorted { $0 == "primary" && $1 != "primary" }.map {
                    MatrixService(credentials: credentials.scoped(to: $0), storeRoots: roots)
                }
                await withTaskGroup(of: Void.self) { group in
                    for service in services {
                        group.addTask { await service.restore() }
                    }
                }
                current = services.first { $0.user != nil } ?? services[0]
            }
        } catch {
            current.errorMessage = MatrixService.safeError(error)
        }
        do { savedAgents = try credentials.agents() } catch { current.errorMessage = MatrixService.safeError(error) }
        for agent in savedAgents where agent.phase == .configured {
            if let service = services.first(where: { $0.user?.id == agent.userID }) { sign(service, for: agent) }
        }
        restored = true
    }

    private nonisolated static func accessURL(_ id: String, root: URL) -> URL {
        root.appendingPathComponent("Sessions/\(id)/agent-access.json")
    }

    func access(for service: MatrixService) -> AgentAccess {
        service.agentStoreID.flatMap { grants[$0] } ?? AgentAccess()
    }

    func save(_ access: AgentAccess, for service: MatrixService) throws {
        guard let id = service.agentStoreID, services.contains(where: { $0 === service }) else {
            throw MatrixServiceError.signedOut
        }
        let url = Self.accessURL(id, root: roots[0])
        try JSONEncoder().encode(access).write(to: url, options: .atomic)
        grants[id] = access
    }

    func execute(_ arguments: [String]) async throws -> String {
        let command = try AgentCommand(arguments)
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let denied = MatrixServiceError.request("Identity or channel unavailable. Check slatrix identities and rooms.")
        func account(_ name: String) throws -> MatrixService {
            let matches = agents(named: name)
            guard matches.count == 1, let service = matches.first, access(for: service).enabled else { throw denied }
            return service
        }
        func destination(_ service: MatrixService, _ target: String, write: Bool) throws -> ChatRoom {
            let access = access(for: service)
            let matches = service.rooms.filter { room in
                guard access.permission(for: room) != .off else { return false }
                return target.hasPrefix("!") ? room.id == target : "#" + room.name == target
            }
            if matches.count > 1 {
                throw MatrixServiceError.request("Several channels have that name. Use a room ID from slatrix rooms.")
            }
            guard let room = matches.first else { throw denied }
            if write && access.permission(for: room) != .write {
                throw MatrixServiceError.request("This channel is read-only for this identity.")
            }
            return room
        }
        switch command {
        case .identities:
            return try json(
                services.compactMap { service -> [String: String]? in
                    guard let name = cliName(for: service), let user = service.user else { return nil }
                    return ["id": name, "userID": user.id, "name": user.name]
                })
        case .rooms(let name):
            let service = try account(name)
            let access = access(for: service)
            return try json(
                service.rooms.compactMap { room -> [String: String]? in
                    let permission = access.permission(for: room)
                    guard permission != .off else { return nil }
                    return ["id": room.id, "name": room.name, "access": permission.rawValue]
                })
        case .read(let name, let target, let limit):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: false).id
            let messages = try await AgentRoom.read(service.agentRoom(id), limit: limit)
            guard service.notificationSessionID == session, try destination(service, id, write: false).id == id
            else { throw denied }
            return try json(messages)
        case .send(let name, let target, let body):
            let service = try account(name)
            let id = try destination(service, target, write: true).id
            let event = try await AgentRoom.send(body, to: service.agentRoom(id))
            return try json(["eventID": event])
        }
    }
}

extension Accounts {
    struct ChannelAgent: Identifiable {
        let id: String
        let service: MatrixService
        let user: ChatUser
        let permission: AgentPermission
        let canPost: Bool
        let busy: Bool
    }

    /// The open account's channels that this account isn't in and can join or be invited to.
    func channelsToAdd(for service: MatrixService) -> [ChatRoom] {
        guard service !== current else { return [] }
        let known = Dictionary(service.rooms.map { ($0.id, $0.membership) }) { first, _ in first }
        return current.rooms.compactMap { room in
            let membership = known[room.id]
            guard AgentAccess.isEligibleChannel(room), membership != "join",
                !room.isPrivate || room.canInvite != false || membership == "invite"
            else { return nil }
            var room = room
            // The open account's posting rights say nothing about this one's.
            room.canPostMessages = nil
            return room
        }
    }

    func channelAgents(in roomID: String) -> [ChannelAgent] {
        guard current.rooms.contains(where: { $0.id == roomID && AgentAccess.isEligibleChannel($0) }) else { return [] }
        return services.compactMap { service in
            let access = access(for: service)
            guard access.enabled, let id = service.agentStoreID, let user = service.user else { return nil }
            let room = service.rooms.first { $0.id == roomID && AgentAccess.isEligibleChannel($0) }
            guard room != nil || channelsToAdd(for: service).contains(where: { $0.id == roomID }) else { return nil }
            let pending = changing[id]?[roomID]
            return ChannelAgent(
                id: id, service: service, user: user, permission: pending ?? access.permissions[roomID] ?? .off,
                canPost: room?.canPostMessages != false, busy: pending != nil)
        }
    }

    /// Whether the server turned a join down, as it does without an invitation. One wouldn't help with anything else.
    private static func isRefusal(_ error: Error) -> Bool {
        guard case .MatrixApi(let kind, _, _, _)? = error as? ClientError else { return false }
        switch kind {
        case .limitExceeded, .unknownToken: return false
        default: return true
        }
    }

    /// Brings the agent into a channel it isn't in yet: it joins if it may, and otherwise the open account invites it.
    func setPermission(_ permission: AgentPermission, for service: MatrixService, in roomID: String) async throws {
        let changed = MatrixServiceError.request("Channel access changed. Check the account and try again.")
        guard let store = service.agentStoreID, changing[store]?[roomID] == nil else { throw changed }
        changing[store, default: [:]][roomID] = permission
        defer { changing[store]?[roomID] = nil }
        let room = service.rooms.first { $0.id == roomID && AgentAccess.isEligibleChannel($0) }
        if permission != .off, room == nil {
            let owner = current
            let session = owner.notificationSessionID
            guard let id = service.user?.id, channelsToAdd(for: service).contains(where: { $0.id == roomID }) else {
                throw changed
            }
            do { _ = try await service.joinRoom(roomID) } catch  where Self.isRefusal(error) {
                // Another person can sign in to the window meanwhile.
                guard owner.notificationSessionID == session else { throw changed }
                try await owner.invite(userID: id, roomID: roomID)
                _ = try await service.joinRoom(roomID)
            }
        }
        // The account and its posting rights can change while the menu is open or the server answers.
        guard service.agentStoreID == store, permission != .write || room?.canPostMessages != false else {
            throw changed
        }
        var value = access(for: service)
        value.permissions[roomID] = permission == .off ? nil : permission
        try save(value, for: service)
    }
}
