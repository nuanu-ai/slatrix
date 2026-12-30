import Foundation
import Observation

@MainActor @Observable final class Accounts {
    private var grants: [String: AgentAccess] = [:]
    /// Permissions being set, by the account's store and the channel. Bringing an agent into a channel takes a while.
    private(set) var changing: [String: [String: AgentPermission]] = [:]
    private(set) var restored = false
    private let credentials: SecureSessionStore
    private let roots: [URL]
    private let cloud: AgentCloud?
    private(set) var services: [MatrixService]
    private(set) var current: MatrixService
    // A quick return must not reuse a view whose attachment store has already closed.
    private(set) var presentationID = UUID()
    private var previous: MatrixService?
    var isAdding: Bool { previous != nil && current.user == nil }

    private var savedAgents: [SavedAgent] = []
    private(set) var creatingAgent = false
    private var syncing = false
    /// The agent from another Mac that's signing in at the moment. It has no row in Accounts & Agents until it's in.
    private var arriving: UUID?

    var pendingAgents: [SavedAgent] {
        savedAgents.filter { $0.id != arriving }.filter { agent in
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
        let agents = savedAgents.filter { $0.id != arriving }.map { agent -> (UUID, SettingsAccount) in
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
        // Without its key it has never been in iCloud.
        if agent.recoveryKey != nil { try cloud?.forget(id) }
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
            try locked { try updateAgent(agent) }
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
        if agent.arriving != nil { try await finishArrival(agent, on: service) }
        if existing == nil { services.append(service) }
        guard let user = service.user, agent.accepts(user.id), let storeID = service.agentStoreID else {
            throw MatrixServiceError.request("Couldn’t restore the agent. Try again.")
        }
        // Signing back in must never restore revoked privileges.
        guard agent.phase != .configured else {
            sign(service, for: agent)
            return service
        }
        if agent.phase != .registered {
            agent.phase = .registered
            agent.userID = user.id
            try updateAgent(agent)
        }
        try await service.setProfile(name: agent.form.displayName)
        guard service.agentStoreID == storeID else { throw MatrixServiceError.signedOut }
        if grants[storeID] == nil {
            try save(AgentAccess(enabled: true), for: service)
        }
        agent.phase = .configured
        try updateAgent(agent)
        sign(service, for: agent)
        return service
    }

    /// Runs after the setup, which doesn't depend on it, and again at every launch until it succeeds.
    private func sign(_ service: MatrixService, for agent: SavedAgent) {
        Task {
            guard
                let key = try? await service.signDevice(password: agent.password, recoveryKey: agent.recoveryKey)
            else { return }
            // A key that couldn't be saved is replaced at the next launch.
            try locked {
                guard var agent = savedAgents.first(where: { $0.id == agent.id }) else { return }
                agent.recoveryKey = key
                try updateAgent(agent)
                share(agent)
            }
        }
    }

    /// Changes the saved agents under the setup lock, which a running setup already holds.
    private func locked(_ change: () throws -> Void) throws {
        guard !creatingAgent else { return try change() }
        let lease = try beginSetup()
        defer { try? lease.close() }
        try change()
    }

    /// Whether this Mac exchanges agents. An agent's account never opens before its owner's.
    var sharesAgents: Bool {
        restored && !current.isPreview && services.contains { $0.user != nil && !isAgent($0) }
    }

    private func share(_ agent: SavedAgent) {
        guard agent.recoveryKey != nil, let service = services.first(where: { $0.user?.id == agent.userID })
        else { return }
        try? cloud?.add(.init(agent: agent, access: access(for: service)))
    }

    /// Puts in iCloud the agents it lacks, and signs in the ones that came from the owner's other Macs.
    func syncAgents(now: Date = .now) async {
        guard let cloud, sharesAgents, !syncing else { return }
        syncing = true
        defer { syncing = false }
        // The Keychain can keep its caller waiting.
        guard let items = try? await Task.detached(operation: { try cloud.load() }).value else { return }
        for agent in savedAgents where !items.contains(where: { $0.agent.id == agent.id }) {
            if agent.arriving == nil { share(agent) } else { try? locked { try updateAgent(agent, remove: true) } }
        }
        for item in items where !savedAgents.contains(where: { $0.id == item.agent.id && $0.arriving == nil }) {
            guard let agent = try? claim(item.agent.id, now) else { continue }
            arriving = agent.id
            _ = try? await connect(agent)
            arriving = nil
        }
    }

    /// Writes an agent down before it signs in, so that whatever its owner decides meanwhile, in any running copy of
    /// Slatrix, has something to change. Another attempt has to wait ten minutes.
    private func claim(_ id: UUID, _ now: Date) throws -> SavedAgent? {
        var claimed: SavedAgent?
        try locked {
            guard sharesAgents, var agent = try cloud?.item(id)?.agent else { return }
            let here = services.first { $0.user?.id == agent.userID }
            if let saved = savedAgents.first(where: { $0.userID == agent.userID }) {
                // Signed in already in its own slot, it only has to finish what a quit cut short.
                guard let began = saved.arriving,
                    here.map({ $0.credentials.slot == saved.slot }) ?? (now.timeIntervalSince(began) >= 600)
                else { return }
                agent = saved
            } else if here != nil {
                return
            }
            agent.arriving = now
            try updateAgent(agent)
            claimed = agent
        }
        return claimed
    }

    /// An arrival gets its access and is over in one step, or leaves nothing behind.
    private func finishArrival(_ agent: SavedAgent, on service: MatrixService) async throws {
        do {
            try locked {
                guard var saved = savedAgents.first(where: { $0.id == agent.id }), saved.arriving == agent.arriving,
                    let storeID = service.agentStoreID
                else { throw MatrixServiceError.signedOut }
                guard let item = try cloud?.item(agent.id) else {
                    try updateAgent(saved, remove: true)
                    throw MatrixServiceError.signedOut
                }
                // After a quit cut it short, its owner may have changed the access here.
                if grants[storeID] == nil { try keep(item.access, storeID) }
                saved.arriving = nil
                try updateAgent(saved)
            }
        } catch {
            do { try await service.logout() } catch { try? await service.logoutLocally() }
            if service === current { signedOut(service) } else { services.removeAll { $0 === service } }
            throw error
        }
    }

    /// Who is writing, once there is more than one account: your name, with your ID when another account shares it.
    var senderName: String? {
        guard services.count > 1, let user = current.user else { return nil }
        let shared = services.contains { $0 !== current && $0.user?.name == user.name }
        return shared ? "\(user.name) (\(user.id))" : user.name
    }

    var hasAgents: Bool { grants.values.contains(where: \.enabled) }

    /// Whom `--as` may mean: a full ID, or a username when only one account has it. An old prompt's name stays with
    /// the account it was made for, even without access or with its session closed, so it never reaches another.
    private func agents(named name: String) -> [MatrixService] {
        if let exact = services.first(where: { $0.user?.id == name }) { return [exact] }
        let owners = Set(grants.filter { $0.value.alias == name }.keys)
        if !owners.isEmpty { return services.filter { $0.agentStoreID.map(owners.contains) == true } }
        return services.filter { $0.user.map { MatrixID.localpart($0.id) } == name }
    }

    init(
        credentials: SecureSessionStore = .shared, roots: [URL] = SessionStores.roots, cloud: AgentCloud? = nil
    ) {
        self.credentials = credentials
        self.roots = roots
        self.cloud = cloud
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
        try keep(access, id)
        // Another Mac starts with the access the agent has when it gets there.
        if let agent = agent(for: service), agent.arriving == nil {
            try cloud?.update(.init(agent: agent, access: access))
        }
    }

    private func keep(_ access: AgentAccess, _ storeID: String) throws {
        try JSONEncoder().encode(access).write(to: Self.accessURL(storeID, root: roots[0]), options: .atomic)
        grants[storeID] = access
    }

    /// The event each agent has heard its channels up to, by its account's store and what it waits for. It is saved
    /// beside the agent's access, so signing out removes it.
    // shortcut: a place stays for every thread ever waited on, about 150 bytes each; prune when the files grow
    @ObservationIgnored private var places: [String: [String: String]] = [:]

    private nonisolated static func placesURL(_ id: String, root: URL) -> URL {
        root.appendingPathComponent("Sessions/\(id)/agent-places.json")
    }

    /// Starting over when the file can't be read would skip what came since, so that fails instead.
    private func places(in store: String) throws -> [String: String] {
        if let saved = places[store] { return saved }
        let url = Self.placesURL(store, root: roots[0])
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        places[store] = saved
        return saved
    }

    private func move(_ key: String, to event: String, in store: String) throws {
        var saved = try places(in: store)
        guard saved[key] != event else { return }
        saved[key] = event
        try JSONEncoder().encode(saved).write(to: Self.placesURL(store, root: roots[0]), options: .atomic)
        places[store] = saved
    }

    /// A direct message the account has just started is in its list a moment later, and known as one later still.
    /// No command finds it before, and until it is known as one, waiting for mentions hears nothing said in it.
    /// After ten seconds the answer goes out anyway: the conversation is there, and asking again could start another.
    private func listed(_ id: String, in service: MatrixService) async {
        let deadline = ContinuousClock.now + .seconds(10)
        // Whoever asked may be gone by now, and a cancelled wait would come straight back round.
        while !Task.isCancelled, ContinuousClock.now < deadline,
            !service.rooms.contains(where: { $0.id == id && AgentAccess.isEligible($0) && $0.isDirect })
        {
            let (changes, changed) = AsyncStream.makeStream(of: Void.self)
            withObservationTracking {
                _ = service.rooms
            } onChange: {
                changed.finish()
            }
            let late = Task {
                try? await Task.sleep(until: deadline)
                changed.finish()
            }
            for await _ in changes {}
            late.cancel()
        }
    }

    func execute(_ arguments: [String], delivery: AgentDelivery = AgentDelivery()) async throws -> String {
        let command = try AgentCommand(arguments)
        func json(_ value: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let changed = MatrixServiceError.request("This account’s access changed. Try again.")
        let noChannels = MatrixServiceError.request(
            "This account has no channels yet. Add them in Slatrix, in Accounts & Agents.")
        func list(_ names: [String]) -> String { names.map { "“\($0)”" }.joined(separator: ", ") }
        func account(_ name: String) throws -> MatrixService {
            let matches = agents(named: name)
            guard matches.count == 1, let service = matches.first, access(for: service).enabled else {
                let allowed = services.filter { access(for: $0).enabled }.compactMap(\.user?.id)
                throw MatrixServiceError.request(
                    allowed.isEmpty
                        ? "No account has agent access. Turn it on in Slatrix, in Accounts & Agents."
                        : matches.count > 1
                            ? "Several accounts are called “\(name)”. Use \(list(allowed))."
                            : "“\(name)” has no agent access. Turn it on in Slatrix, in Accounts & Agents. "
                                + "Accounts that have it: \(list(allowed)).")
            }
            return service
        }
        func destination(_ service: MatrixService, _ target: String, write: Bool) throws -> ChatRoom {
            let access = access(for: service)
            let allowed = service.rooms.filter { access.permission(for: $0) != .off }
            // What may be an ID is never a name, so a channel can't take the messages meant for one closed to the agent.
            // A direct message goes by its ID alone: its name is the other person's to choose, and could be a channel's.
            let matches = allowed.filter {
                target.hasPrefix("!") || $0.isDirect ? $0.id == target : target == $0.name || target == "#" + $0.name
            }
            if matches.count > 1 {
                throw MatrixServiceError.request("Several channels have that name. Use an id from rooms.")
            }
            guard let room = matches.first else {
                guard !allowed.isEmpty else { throw noChannels }
                let names = allowed.filter { !$0.isDirect }.map(\.name)
                throw MatrixServiceError.request(
                    "This account has no channel “\(target)”. "
                        + (names.isEmpty ? "" : "It has \(list(names)). ")
                        + (names.count < allowed.count ? "A direct message goes by its id from rooms. " : "")
                        + "Others can be opened to it in Slatrix, in Accounts & Agents.")
            }
            if write && access.permission(for: room) != .write {
                throw MatrixServiceError.request(
                    access.permissions[room.id] == .write
                        ? "This account can only read this channel. Its admins decide who posts there."
                        : "This account can only read this channel. "
                            + "To change that, choose Read & send for it in Slatrix, in Accounts & Agents.")
            }
            return room
        }
        switch command {
        case .identities:
            return try json(
                services.compactMap { service -> [String: String]? in
                    guard access(for: service).enabled, let user = service.user else { return nil }
                    return ["id": user.id, "name": user.name]
                })
        case .rooms(let name):
            let service = try account(name)
            let access = access(for: service)
            return try json(
                service.rooms.compactMap { room -> [String: String]? in
                    let permission = access.permission(for: room)
                    guard permission != .off else { return nil }
                    var listed = ["id": room.id, "name": room.name, "access": permission.rawValue]
                    if !room.topic.isEmpty { listed["topic"] = room.topic }
                    if room.isDirect { listed["kind"] = "dm" }
                    if let partner = room.partnerID { listed["user"] = partner }
                    return listed
                })
        case .direct(let name, let typed):
            let service = try account(name)
            let user = try PeopleMapping.validatedID(typed)
            let session = service.notificationSessionID
            func allowed() -> Bool {
                let value = access(for: service)
                return service.notificationSessionID == session && value.enabled && value.startsDirect == true
            }
            guard allowed() else {
                throw MatrixServiceError.request(
                    "This account can’t start direct messages. "
                        + "To change that, turn on Start direct messages for it in Slatrix, in Accounts & Agents.")
            }
            let closed = MatrixServiceError.request(
                "This account has a direct message with \(user) that is closed to it. "
                    + "It can be opened in Slatrix, in Accounts & Agents.")
            // The agent changes and joins nothing that is there already: it gets back what a person opened to it,
            // and has access to a conversation only when this very command made it.
            var made = false
            var found = try await service.existingDM(userID: user)
            if found == nil {
                guard await service.directInvitation(from: user) == nil else {
                    throw MatrixServiceError.request(
                        "\(user) has invited this account to a direct message. "
                            + "It can be accepted in Slatrix, in Accounts & Agents.")
                }
                guard allowed() else { throw changed }
                // In a task of its own: an agent that hangs up now must not leave a room made and closed to it.
                let started = try await Task { try await service.startDM(userID: user) }.value
                (found, made) = (started.id, started.created)
            }
            // Starting a conversation is no way into one a person has kept closed, with all that was said in it.
            guard let id = found, made || (access(for: service).permissions[id] ?? .off) != .off else { throw closed }
            await listed(id, in: service)
            guard allowed() else { throw changed }
            var value = access(for: service)
            if made {
                // Only now that the list knows it as a direct message: until then a name could have reached it.
                value.permissions[id] = .write
                try save(value, for: service)
            }
            // What it may do there now: less than was saved where no one may write, nothing if a person closed it.
            let now = service.rooms.first { $0.id == id }.map(value.permission(for:)) ?? value.permissions[id] ?? .off
            guard now != .off else { throw closed }
            return try json(["id": id, "kind": "dm", "user": user, "access": now.rawValue])
        case .members(let name, let target):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: false).id
            let members = try await AgentRoom.members(of: service.agentRoom(id))
            guard service.notificationSessionID == session, try destination(service, id, write: false).id == id
            else { throw changed }
            return try json(members.map { ["id": $0.id, "name": $0.name] })
        case .react(let name, let target, let message, let emoji):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: true).id
            try await AgentRoom.react(emoji, to: message, in: service.agentRoom(id)) {
                guard service.notificationSessionID == session, try destination(service, id, write: true).id == id
                else { throw changed }
            }
            return try json(["reactedTo": message])
        case .upload(let name, let target, let path, let thread, let caption):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: true).id
            let file = URL(filePath: path)
            let (kind, poster) = try await service.attachment(at: file)
            defer { if let poster { try? FileManager.default.removeItem(at: poster) } }
            let event = try await AgentRoom.upload(
                file, as: kind, caption: caption, thread: thread, to: service.agentRoom(id)
            ) {
                guard service.notificationSessionID == session, try destination(service, id, write: true).id == id
                else { throw changed }
            }
            return try json(["eventID": event])
        case .download(let name, let target, let message, let folder):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: false).id
            let file = try await AgentRoom.attachment(of: message, in: service.agentRoom(id))
            let copy = try await service.agentDownload(file, to: URL(filePath: folder)) {
                guard service.notificationSessionID == session, try destination(service, id, write: false).id == id
                else { throw changed }
            }
            return try json(["path": copy.path])
        case .search(let name, let text, let targets, let limit):
            let service = try account(name)
            let session = service.notificationSessionID
            let chosen = Set(try targets.map { try destination(service, $0, write: false).id })
            guard let query = MessageSearchQuery(text).sdkQuery() else { return "[]" }
            let search = try await service.agentSearch()
            func allowed() throws -> [String: ChatRoom] {
                guard service.notificationSessionID == session else { throw changed }
                let access = access(for: service)
                let rooms = service.rooms.filter {
                    access.enabled && access.permission(for: $0) != .off && (chosen.isEmpty || chosen.contains($0.id))
                }
                return Dictionary(rooms.map { ($0.id, $0) }) { first, _ in first }
            }
            let found = try await AgentRoom.search(query, in: Set(allowed().keys), limit: limit, with: search)
            let rooms = try allowed()
            return try json(
                found.map { hit in
                    guard let room = rooms[hit.roomID] else { throw changed }
                    var message = AgentMessage(hit)
                    (message.channel, message.channelName) = (room.id, room.name)
                    return message
                })
        case .read(let name, let target, let thread, let after, let limit):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: false).id
            let messages = try await AgentRoom.read(
                service.agentRoom(id), thread: thread, after: after, limit: limit)
            guard service.notificationSessionID == session, try destination(service, id, write: false).id == id
            else { throw changed }
            return try json(messages)
        case .wait(let name, let targets, let thread, let after, let mentionsOnly, let seconds):
            let deadline = ContinuousClock.now + .seconds(seconds)
            let service = try account(name)
            let session = service.notificationSessionID
            guard let store = service.agentStoreID, let user = service.user?.id else {
                throw MatrixServiceError.signedOut
            }
            let access = access(for: service)
            let channels =
                targets.isEmpty
                ? service.rooms.filter { access.permission(for: $0) != .off }
                : try targets.map { try destination(service, $0, write: false) }
            guard !channels.isEmpty else { throw noChannels }
            // One channel by its name and its ID is still one.
            var named = Set<String>()
            let rooms = try channels.filter { named.insert($0.id).inserted }.map { try service.agentRoom($0.id) }
            var root: String?
            if let thread { root = try await AgentRoom.threadRoot(thread, in: rooms[0]) }
            // Hearing a message in one wait doesn't hide it from another that listens for something else.
            let key = { [root] (room: String) in
                ([room] + [root, mentionsOnly ? "mentions" : nil].compactMap(\.self)).joined(separator: " ")
            }
            // A napping app would answer late, and its client gives up on one that is silent.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "An agent waits for messages")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let news = try await AgentRoom.wait(
                in: rooms, isDirect: { id in service.rooms.first { $0.id == id }?.isDirect == true }, root: root,
                after: after, mentionsOnly: mentionsOnly, user: user, until: deadline,
                place: { try self.places(in: store)[key($0)] }, move: { try self.move(key($0), to: $1, in: store) })
            let messages = try news.flatMap { part in
                guard service.notificationSessionID == session,
                    let room = try? destination(service, part.roomID, write: false)
                else { throw changed }
                return part.messages.map { message in
                    var message = message
                    (message.channel, message.channelName) = (room.id, room.name)
                    return message
                }
            }
            delivery.confirm = { for part in news { try self.move(key(part.roomID), to: part.place, in: store) } }
            return try json(messages)
        case .send(let name, let target, let thread, let notice, let body):
            let service = try account(name)
            let session = service.notificationSessionID
            let id = try destination(service, target, write: true).id
            let event = try await AgentRoom.send(body, thread: thread, notice: notice, to: service.agentRoom(id)) {
                guard service.notificationSessionID == session, try destination(service, id, write: true).id == id
                else { throw changed }
            }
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

    /// What this account isn't in and can enter: the direct messages it is invited to, and the open account's channels
    /// it can join or be invited to. Nobody is added to a direct message.
    func conversationsToAdd(for service: MatrixService) -> [ChatRoom] {
        let invited = service.rooms.filter { $0.membership == "invite" && $0.isDirect && !$0.isSpace }
        guard service !== current else { return invited }
        let known = Dictionary(service.rooms.map { ($0.id, $0.membership) }) { first, _ in first }
        return invited
            + current.rooms.compactMap { room in
                let membership = known[room.id]
                guard AgentAccess.isEligible(room), !room.isDirect, membership != "join",
                    !room.isPrivate || room.canInvite != false || membership == "invite",
                    !invited.contains(where: { $0.id == room.id })
                else { return nil }
                var room = room
                // The open account's posting rights say nothing about this one's.
                room.canPostMessages = nil
                return room
            }
    }

    func channelAgents(in roomID: String) -> [ChannelAgent] {
        guard current.rooms.contains(where: { $0.id == roomID && AgentAccess.isEligible($0) }) else { return [] }
        return services.compactMap { service in
            let access = access(for: service)
            guard access.enabled, let id = service.agentStoreID, let user = service.user else { return nil }
            let room = service.rooms.first { $0.id == roomID && AgentAccess.isEligible($0) }
            guard room != nil || conversationsToAdd(for: service).contains(where: { $0.id == roomID }) else {
                return nil
            }
            let pending = changing[id]?[roomID]
            return ChannelAgent(
                id: id, service: service, user: user, permission: pending ?? access.permissions[roomID] ?? .off,
                canPost: room?.canPostMessages != false, busy: pending != nil)
        }
    }

    /// Brings the agent into a channel it isn't in yet, on the open account's invitation, and into a direct message by
    /// accepting the one it has.
    func setPermission(_ permission: AgentPermission, for service: MatrixService, in roomID: String) async throws {
        let changed = MatrixServiceError.request("Channel access changed. Check the account and try again.")
        guard let store = service.agentStoreID, changing[store]?[roomID] == nil else { throw changed }
        changing[store, default: [:]][roomID] = permission
        defer { changing[store]?[roomID] = nil }
        let room = service.rooms.first { $0.id == roomID && AgentAccess.isEligible($0) }
        if permission != .off, room == nil {
            guard let user = service.user?.id,
                let target = conversationsToAdd(for: service).first(where: { $0.id == roomID })
            else { throw changed }
            // What the account had here before it left gives way to the new choice before it is back, not after.
            var value = access(for: service)
            if value.permissions[roomID] != nil {
                value.permissions[roomID] = permission
                try save(value, for: service)
            }
            if target.isDirect {
                _ = try await service.acceptInvitation(roomID)
            } else {
                // Without the right to invite, the agent can still join an open channel by itself.
                if target.canInvite ?? target.isPrivate {
                    try await current.invite(userID: user, roomID: roomID)
                    guard service.agentStoreID == store else { throw changed }
                }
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
