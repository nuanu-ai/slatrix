import Foundation

enum AgentCommand: Equatable {
    case identities
    case rooms(String)
    case read(String, String, thread: String?, after: String?, limit: Int)
    case send(String, String, thread: String?, String)

    static let unknownDelivery = MatrixServiceError.request("Delivery unknown. Check the channel before sending again.")

    /// `command` is how this copy was run, so every line works as printed.
    static func usage(_ command: String) -> String {
        """
        \(command) identities
        \(command) rooms --as NAME
        \(command) read --as NAME CHANNEL [--thread ID] [--after ID] [--limit 1…100]
        \(command) send --as NAME CHANNEL [--thread ID] TEXT

        NAME is an id from identities. CHANNEL is a name or an id from rooms, in single quotes.
        read prints the last 20 messages, oldest first, or with --after the ones that came after that message.
        TEXT is one argument of Markdown. To mention someone, write @user:server or [Name](https://matrix.to/#/@user:server).
        To reply in a thread, pass a message’s thread, or its id to start one.
        """
    }

    static func prompt(name: String, executable: String) -> String {
        let (command, name) = (command(executable), quoted(name))
        return """
            Use Slatrix as \(name). Run \(command) rooms --as \(name) to see your channels.
            Run \(command) --help for syntax. Use --as \(name) for every read and send.
            """
    }

    static func command(_ executable: String) -> String { quoted(executable) + " --cli" }

    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Puts `slatrix` among the person's own commands, where agents look for one. It makes no folder, since one that
    /// wasn't there isn't searched, and replaces nothing but its own link to a copy of Slatrix that is gone.
    static func link(_ executable: URL, in folder: URL) {
        let files = FileManager.default
        let link = folder.appendingPathComponent("slatrix")
        guard !files.fileExists(atPath: link.path) else { return }
        if let target = try? files.destinationOfSymbolicLink(atPath: link.path) {
            guard target.hasSuffix(".app/Contents/MacOS/Slatrix") else { return }
            try? files.removeItem(at: link)
        }
        try? files.createSymbolicLink(at: link, withDestinationURL: executable)
    }

    init(_ args: [String]) throws {
        if args == ["identities"] {
            self = .identities
            return
        }
        let invalid = MatrixServiceError.request("Slatrix doesn’t know this command.")
        guard args.count >= 3, args[1] == "--as", !args[2].isEmpty else { throw invalid }
        let name = args[2]
        switch (args[0], args.count) {
        case ("rooms", 3): self = .rooms(name)
        case ("read", 4), ("read", 6), ("read", 8), ("read", 10):
            var options = ["--limit": "20"]
            for index in stride(from: 4, to: args.count, by: 2) { options[args[index]] = args[index + 1] }
            let (thread, after) = (options["--thread"], options["--after"])
            guard Set(options.keys).isSubset(of: ["--limit", "--thread", "--after"]),
                thread?.hasPrefix("$") != false, after?.hasPrefix("$") != false,
                let limit = options["--limit"].flatMap({ Int($0) }), (1...100).contains(limit)
            else { throw invalid }
            self = .read(name, args[3], thread: thread, after: after, limit: limit)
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
