import Foundation

enum AgentCommand: Equatable {
    case identities
    case rooms(String)
    case read(String, String, thread: String?, after: String?, limit: Int)
    /// No channels means all the account may read.
    case wait(String, [String], thread: String?, after: String?, mentionsOnly: Bool, seconds: Int)
    case send(String, String, thread: String?, notice: Bool, String)
    case members(String, String)
    case react(String, String, String, String)

    static let unknownDelivery = MatrixServiceError.request("Delivery unknown. Check the channel before sending again.")

    /// `command` is how this copy was run, so every line works as printed.
    static func usage(_ command: String) -> String {
        """
        \(command) identities
        \(command) rooms --as NAME
        \(command) read --as NAME CHANNEL [--thread ID] [--after ID] [--limit 1…100]
        \(command) wait --as NAME [CHANNEL…] [--thread ID] [--after ID] [--mentions] [--timeout 1…3600]
        \(command) send --as NAME CHANNEL [--thread ID] [--notice] TEXT
        \(command) react --as NAME CHANNEL ID EMOJI
        \(command) members --as NAME CHANNEL

        NAME is an id from identities. CHANNEL is a name or an id from rooms, in single quotes.
        read prints the last 20 messages, oldest first, or with --after the ones that came after that message.
        wait prints new messages from others as soon as there are any, or [] after the timeout, 300 seconds by default.
        It goes on from your last wait, or with --after from that message. To get answers, pass the id send printed.
        Without CHANNEL it listens to all of yours. --mentions is for messages that mention you, quote you or
        continue a thread you wrote in.
        TEXT is one argument of Markdown, or - to read it from standard input. To mention someone, write @user:server or
        [Name](https://matrix.to/#/@user:server), with the id members shows. --notice is for a status that notifies nobody.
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

    /// The arguments with the text of a message in place of `-`.
    static func reading(_ input: FileHandle, for args: [String]) throws -> [String] {
        guard args.first == "send", args.last == "-" else { return args }
        guard let text = String(data: try input.readToEnd() ?? Data(), encoding: .utf8) else {
            throw MatrixServiceError.request("Not sent. The text isn’t UTF-8.")
        }
        return args.dropLast() + [text.trimmingCharacters(in: .newlines)]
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
        case ("members", 4): self = .members(name, args[3])
        case ("react", 6) where args[4].hasPrefix("$"): self = .react(name, args[3], args[4], args[5])
        case ("read", 4...):
            guard let options = Self.options(args[4...], taking: ["--limit", "--thread", "--after"]),
                let limit = Int(options["--limit"] ?? "20"), (1...100).contains(limit)
            else { throw invalid }
            self = .read(name, args[3], thread: options["--thread"], after: options["--after"], limit: limit)
        case ("wait", _):
            let channels = Array(args[3...].prefix { !$0.hasPrefix("--") })
            var rest = Array(args[(3 + channels.count)...])
            let mentionsOnly = rest.firstIndex(of: "--mentions").map { rest.remove(at: $0) } != nil
            guard let options = Self.options(rest[...], taking: ["--thread", "--after", "--timeout"]),
                let seconds = Int(options["--timeout"] ?? "300"), (1...3600).contains(seconds),
                // A message is in one channel.
                channels.count == 1 || options["--thread"] == nil && options["--after"] == nil
            else { throw invalid }
            self = .wait(
                name, channels, thread: options["--thread"], after: options["--after"], mentionsOnly: mentionsOnly,
                seconds: seconds)
        // Only the position marks an option, so any text can be sent, one that starts with -- included.
        case ("send", 5...):
            let text = args[args.count - 1]
            var rest = Array(args[4..<(args.count - 1)])
            let notice = rest.firstIndex(of: "--notice").map { rest.remove(at: $0) } != nil
            guard let options = Self.options(rest[...], taking: ["--thread"]),
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw invalid }
            self = .send(name, args[3], thread: options["--thread"], notice: notice, text)
        default: throw invalid
        }
    }

    /// Options and their values, or nil when one isn't `known`, has no value or needs a message ID and has none.
    private static func options(_ args: ArraySlice<String>, taking known: Set<String>) -> [String: String]? {
        guard args.count.isMultiple(of: 2) else { return nil }
        var options: [String: String] = [:]
        for index in stride(from: args.startIndex, to: args.endIndex, by: 2) {
            let (option, value) = (args[index], args[index + 1])
            guard known.contains(option), !["--thread", "--after"].contains(option) || value.hasPrefix("$") else {
                return nil
            }
            options[option] = value
        }
        return options
    }
}
