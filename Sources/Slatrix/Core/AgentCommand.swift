import Foundation

enum AgentCommand: Equatable {
    case identities
    case rooms(String)
    case read(String, String, thread: String?, after: String?, limit: Int)
    /// No channels means all the account may read.
    case wait(String, [String], thread: String?, after: String?, mentionsOnly: Bool, seconds: Int)
    case send(String, String, thread: String?, notice: Bool, String)
    case members(String, String)
    /// With a person, by their ID.
    case direct(String, String)
    case react(String, String, String, String)
    case upload(String, String, path: String, thread: String?, caption: String?)
    /// Into a folder, under the file's own name.
    case download(String, String, String, folder: String)
    /// No channels means all the account may read.
    case search(String, String, [String], limit: Int)

    static let unknownDelivery = MatrixServiceError.request("Delivery unknown. Check the channel before sending again.")

    /// `command` is how this copy was run, so every line works as printed.
    static func usage(_ command: String) -> String {
        """
        \(command) identities
        \(command) rooms --as NAME
        \(command) read --as NAME CHANNEL [--thread ID] [--after ID] [--limit 1…100]
        \(command) wait --as NAME [CHANNEL…] [--thread ID] [--after ID] [--mentions] [--timeout 0…3600]
        \(command) send --as NAME CHANNEL [--thread ID] [--notice] TEXT
        \(command) upload --as NAME CHANNEL FILE [--thread ID] [--caption TEXT]
        \(command) download --as NAME CHANNEL ID NEWFILE
        \(command) search --as NAME WORDS [CHANNEL…] [--limit 1…100]
        \(command) react --as NAME CHANNEL ID EMOJI
        \(command) members --as NAME CHANNEL
        \(command) dm --as NAME USER

        NAME is an id from identities. CHANNEL is a name or an id from rooms. Put names and ids in single quotes, or the
        shell takes the $ of a message’s id for its own.
        rooms lists direct messages too, with kind dm and the other person’s id in user when there is just one. For a
        direct message CHANNEL is its id, never a name.
        dm prints the id of your direct message with USER, a full id like @anna:example.org. If you have none it
        starts one: the person gets an invitation, and reads what you send once they accept it. A person has to let
        your account start direct messages first.
        read prints the last 20 messages, oldest first, or with --after the ones that came after that message.
        wait prints new messages from others as soon as there are any, or [] after the timeout, 300 seconds by default.
        --timeout 0 only looks. Name one CHANNEL or several, or none to listen to all of yours: one answer has what is
        new in all of them, up to 100 messages. The first wait starts from now, and each one goes on from where the last
        stopped. With --after it starts from that message: to get the answers to yours, pass the eventID send printed.
        --mentions is for messages that mention you, quote you or continue a thread you wrote in, and for every
        message of a direct message.
        TEXT is one argument of Markdown, or - to read it from standard input. To mention someone, write @user:server or
        [Name](https://matrix.to/#/@user:server), with the id members shows. --notice is for a status that notifies nobody.
        To reply in a thread, pass --thread with the message’s thread, or with the message’s id if it has no thread.
        download saves the file of the message ID as NEWFILE, which must not exist yet.
        search finds the 20 best matches with all the WORDS, one argument, in the CHANNELs or in all of yours.

        Only a person can change what is open to you, in the Slatrix window. When they ask how, tell them:
        A channel for an agent: click your avatar at the bottom left, then Accounts & Agents…, the agent, and choose
        Read only or Read & send next to the channel. If the agent isn’t in the channel, Slatrix adds it, as long as you
        may invite people there. The ⋯ menu in a channel’s header has the same for that channel, under Agent Access….
        A direct message for an agent: the same list has Direct messages under Channels, with those the account is in
        or invited to, and choosing Read only or Read & send next to an invitation accepts it. The ⋯ menu of a direct
        message has Agent Access… too. To talk to an agent alone, send it a direct message, then open that to it.
        An agent that writes first: on the agent’s page, turn on Start direct messages. It can then start one with
        anyone, and those it starts are open to it.
        Another agent: in Accounts & Agents, choose Create Agent… and give it a username and a name. If the server wants
        an admin’s approval, Copy Request for Admin gives you the text to send. Then choose its channels, click
        Copy next to Setup prompt and paste that into the new agent. An account you already have needs Agent access
        turned on instead. Each agent needs its own account and prompt: Slatrix can’t tell which agent runs a command.
        Taking access away: choose Off next to the channel, or turn off Agent access above the list to close them all.
        The agent stays a member of the channel. Any change of access works at once, with the same prompt.
        Another Mac: an agent created in Slatrix signs in there by itself if both Macs share an iCloud Keychain. It starts
        with what is open to it then, and after that each Mac keeps its own. Copy the setup prompt there too.
        Slatrix adds no agent to a direct message. Everyone in a channel sees the agent among its members, but not
        what it has read. With a person’s own account the agent writes as that person.
        The commands work only while Slatrix is running.
        """
    }

    static func prompt(name: String, executable: String) -> String {
        let (command, name) = (command(executable), quoted(name))
        return """
            Slatrix is the team chat on this Mac. Your account there is \(name): pass --as \(name) to read and write.
            Run \(command) rooms --as \(name) to see the channels open to you.
            Run \(command) --help for the syntax, and for what to tell people who ask how to open a channel to you or connect another agent.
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

    /// Runs a command through `send`. Its files travel through a temporary folder: macOS would ask the person before
    /// letting the app into the one an agent works in.
    static func run(_ args: [String], send: ([String]) throws -> String) throws -> String {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("slatrix-" + UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        func makeFolder() throws {
            try files.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var args = args
        switch try AgentCommand(args) {
        case .upload(_, _, let path, _, _):
            let file = URL(filePath: path)
            let original = file.resolvingSymlinksInPath()
            guard (try? original.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                throw MatrixServiceError.request("There is no file “\(path)”.")
            }
            let copy = folder.appendingPathComponent(file.lastPathComponent)
            try makeFolder()
            try files.copyItem(at: original, to: copy)
            args[4] = copy.path
            return try send(args)
        case .download(_, _, _, let path):
            guard !files.fileExists(atPath: path) else {
                throw MatrixServiceError.request("“\(path)” already exists. Choose another name.")
            }
            try makeFolder()
            args[5] = folder.path
            let reply = try JSONDecoder().decode([String: String].self, from: Data(try send(args).utf8))
            let target = URL(filePath: path)
            // Fails if something has taken the name since.
            try files.moveItem(at: URL(filePath: reply["path"] ?? ""), to: target)
            return target.path
        default: return try send(args)
        }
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
        case ("dm", 4) where args[3].hasPrefix("@"): self = .direct(name, args[3])
        case ("react", 6) where args[4].hasPrefix("$"): self = .react(name, args[3], args[4], args[5])
        case ("upload", 5...):
            guard let options = Self.options(args[5...], taking: ["--thread", "--caption"]) else { throw invalid }
            self = .upload(
                name, args[3], path: args[4], thread: options["--thread"], caption: options["--caption"])
        case ("download", 6) where args[4].hasPrefix("$"):
            self = .download(name, args[3], args[4], folder: args[5])
        case ("search", 4...):
            let channels = Array(args[4...].prefix { !$0.hasPrefix("--") })
            guard let options = Self.options(args[(4 + channels.count)...], taking: ["--limit"]),
                let limit = Int(options["--limit"] ?? "20"), (1...100).contains(limit)
            else { throw invalid }
            self = .search(name, args[3], channels, limit: limit)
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
                let seconds = Int(options["--timeout"] ?? "300"), (0...3600).contains(seconds),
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
