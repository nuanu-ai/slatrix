import Foundation

enum AgentCommand: Equatable {
    case identities
    case rooms(String)
    case read(String, String, thread: String?, limit: Int)
    case send(String, String, thread: String?, String)

    static let unknownDelivery = MatrixServiceError.request("Delivery unknown. Check the channel before sending again.")

    static let usage = """
        slatrix identities
        slatrix rooms --as NAME
        slatrix read --as NAME CHANNEL [--thread ID] [--limit 1…100]
        slatrix send --as NAME CHANNEL [--thread ID] TEXT

        NAME is an id from identities. Quote the channel name ('#dev') or room ID ('!id:server').
        To reply in a thread, pass a message’s thread, or its id to start one. Write @user:server to mention someone.
        """

    static func prompt(name: String, executable: String) -> String {
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        let (path, name) = (quoted(executable), quoted(name))
        return """
            Use Slatrix as \(name). Run \(path) --cli rooms --as \(name) to see your channels.
            Run \(path) --cli --help for syntax. Use --as \(name) for every read and send.
            """
    }

    init(_ args: [String]) throws {
        if args == ["identities"] {
            self = .identities
            return
        }
        let invalid = MatrixServiceError.request(Self.usage)
        guard args.count >= 3, args[1] == "--as", !args[2].isEmpty else { throw invalid }
        let name = args[2]
        switch (args[0], args.count) {
        case ("rooms", 3): self = .rooms(name)
        case ("read", 4), ("read", 6), ("read", 8):
            var options = ["--limit": "20"]
            for index in stride(from: 4, to: args.count, by: 2) { options[args[index]] = args[index + 1] }
            let thread = options["--thread"]
            guard Set(options.keys).isSubset(of: ["--limit", "--thread"]), thread?.hasPrefix("$") != false,
                let limit = options["--limit"].flatMap({ Int($0) }), (1...100).contains(limit)
            else { throw invalid }
            self = .read(name, args[3], thread: thread, limit: limit)
        // Only the position marks an option, so any text can be sent, one that starts with -- included.
        case ("send", 5), ("send", 7):
            let thread = args.count == 7 ? args[5] : nil
            let text = args[args.count - 1]
            guard thread == nil || args[4] == "--thread" && thread?.hasPrefix("$") == true,
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw invalid }
            self = .send(name, args[3], thread: thread, text)
        default: throw invalid
        }
    }
}
