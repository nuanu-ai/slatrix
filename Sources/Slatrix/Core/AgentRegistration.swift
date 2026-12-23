import Foundation

struct AgentForm: Codable, Equatable {
    var homeserver, username, displayName: String

    var validUsername: Bool {
        (username.first?.isLetter == true || username.first?.isNumber == true)
            && username.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || "-._".contains($0)) }
    }

    @MainActor func server() throws -> URL {
        let address = try MatrixService.validatedHomeserver(homeserver)
        guard let url = URL(string: address), url.path.isEmpty else { throw MatrixServiceError.invalidHomeserver }
        return url
    }
}

struct SavedAgent: Codable, Equatable, Identifiable {
    enum Phase: String, Codable { case unconfirmed, approval, registered, configured }
    let id: UUID
    var slot = UUID().uuidString
    let form: AgentForm
    let password: String
    var userID: String
    var phase: Phase
    /// Brings the account's encryption identity to its next device. Nil until the server has what it opens.
    var recoveryKey: String?
    /// Whether it has been in iCloud, so that forgetting it on another Mac isn't undone from here.
    var shared: Bool?

    // Registration can be delegated to a host outside the account's Matrix domain.
    var registrationAddress: String {
        switch phase {
        case .unconfirmed, .approval: "\(form.username) on \(form.homeserver)"
        case .registered, .configured: userID
        }
    }

    var approvalRequest: String {
        "Please approve \(registrationAddress)."
    }

    func accepts(_ id: String) -> Bool {
        // With approval or a lost reply, the server hasn't told us its canonical domain yet.
        switch phase {
        case .unconfirmed, .approval: MatrixID.isUser(id) && MatrixID.localpart(id) == form.username
        case .registered, .configured: userID == id
        }
    }
}

enum AgentRegistration {
    enum Result: Equatable, Sendable {
        case registered(String)
        case awaitingApproval
        case rejected(String)
    }

    static func register(homeserver: URL, username: String, password: String) async throws -> Result {
        let endpoint = homeserver.appendingPathComponent("_matrix/client/v3/register")
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var authSession: String?
        for attempt in 0..<2 {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("Slatrix/macOS", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try encoder.encode(
                RegisterBody(username: username, password: password, auth: .init(session: authSession))
            )

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: RedirectBlocker.shared)
            } catch let error as URLError where unsent.contains(error.code) {
                return .rejected("Can’t reach the server. Check its address and your connection.")
            }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let body = try? decoder.decode(ServerBody.self, from: data)

            switch http.statusCode {
            case 200:
                guard let userID = body?.userId,
                    MatrixID.isUser(userID)
                else {
                    throw URLError(.badServerResponse)
                }
                return .registered(userID)
            case 401 where body?.flows?.contains { $0.stages == ["m.login.dummy"] } == false:
                return .rejected("Register on the server first, then choose Add Account.")
            case 401 where attempt == 0 && body?.session?.isEmpty == false:
                authSession = body?.session
            // Whatever the reason, a server that answers with a refusal has made no account.
            case 300..<500:
                switch body?.errcode {
                case "ORG.MATRIX.MSC3866_USER_AWAITING_APPROVAL" where http.statusCode == 403:
                    return .awaitingApproval
                case "M_USER_IN_USE": return .rejected("That username is already in use.")
                case "M_FORBIDDEN": return .rejected("Registration is not allowed on this homeserver.")
                case "M_LIMIT_EXCEEDED": return .rejected("Too many attempts. Try again later.")
                case "M_INVALID_USERNAME": return .rejected("That username is not valid.")
                default: return .rejected("This server didn’t accept the registration. Check its address.")
                }
            default:
                throw URLError(.badServerResponse)
            }
        }
        throw URLError(.badServerResponse)
    }

    /// Failures that come before the request leaves, so the server can't have made the account.
    private static let unsent: Set<URLError.Code> = [
        .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet, .secureConnectionFailed,
        .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot,
    ]

    private struct RegisterBody: Encodable {
        struct Auth: Encodable {
            let type = "m.login.dummy"
            let session: String?
        }
        let username, password: String
        let inhibitLogin = true
        let auth: Auth
    }

    private struct ServerBody: Decodable {
        struct Flow: Decodable { let stages: [String] }
        let userId, session, errcode: String?
        let flows: [Flow]?
    }

    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static let shared = RedirectBlocker()
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}
