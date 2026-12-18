import Foundation

enum AgentCommand: Equatable {
    case identities
    case rooms(String)
    case read(String, String, Int)
    case send(String, String, String)

    static let unknownDelivery = MatrixServiceError.request("Delivery unknown. Check the channel before sending again.")

    static let usage = """
        slatrix identities
        slatrix rooms --as NAME
        slatrix read --as NAME CHANNEL [--limit 1…100]
        slatrix send --as NAME CHANNEL TEXT

        Use the identity from Agent Access. Quote the channel name ('#dev') or room ID ('!id:server').
        """

    static func prompt(alias: String, executable: String) -> String {
        let path = executable.replacingOccurrences(of: "'", with: #"'\''"#)
        return """
            Use Slatrix as \(alias). Run '\(path)' --cli rooms --as \(alias) to see your channels.
            Run '\(path)' --cli --help for syntax. Use --as \(alias) for every read and send.
            """
    }

    init(_ args: [String]) throws {
        if args == ["identities"] {
            self = .identities
            return
        }
        let invalid = MatrixServiceError.request(Self.usage)
        guard args.count >= 3, args[1] == "--as", !args[2].isEmpty else { throw invalid }
        let alias = args[2]
        switch (args[0], args.count) {
        case ("rooms", 3): self = .rooms(alias)
        case ("read", 4): self = .read(alias, args[3], 20)
        case ("read", 6):
            guard args[4] == "--limit", let limit = Int(args[5]), (1...100).contains(limit) else { throw invalid }
            self = .read(alias, args[3], limit)
        case ("send", 5):
            guard !args[4].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
            self = .send(alias, args[3], args[4])
        default: throw invalid
        }
    }
}
