import Foundation
import Testing

@testable import Slatrix

// capability: agents.cli
struct AgentCommandTests {
    @Test("The copied prompt works with any application path and username")
    func copyPrompt() {
        let prompt = AgentCommand.prompt(name: "claude;agent", executable: "/Sam's Apps/Slatrix")
        #expect(prompt.contains(#"'/Sam'\''s Apps/Slatrix' --cli rooms --as 'claude;agent'"#))
    }

    @Test("CLI messages require an explicit sender and preserve literal message text, in a thread too")
    func explicitSender() throws {
        #expect(throws: (any Error).self) { try AgentCommand(["send", "#dev", "guess who"]) }
        let send = ["send", "--as", "bot", "#dev"]
        #expect(
            try AgentCommand(send + ["--as someone else"])
                == .send("bot", "#dev", thread: nil, notice: false, "--as someone else"))
        #expect(
            try AgentCommand(send + ["--thread", "$root", "--thread"])
                == .send("bot", "#dev", thread: "$root", notice: false, "--thread"))
        #expect(
            try AgentCommand(send + ["--notice", "--thread", "$root", "--notice"])
                == .send("bot", "#dev", thread: "$root", notice: true, "--notice"))
        // An unquoted message must not turn into a reply to something else.
        #expect(throws: (any Error).self) { try AgentCommand(send + ["see", "you", "there"]) }
        #expect(throws: (any Error).self) { try AgentCommand(send + ["--thread", "root", "hello"]) }
    }

    @Test("History requests accept a bounded page size, a thread and a message to read on from, in any order")
    func history() throws {
        let read = ["read", "--as", "bot", "#dev"]
        #expect(try AgentCommand(read + ["--limit", "7"]) == .read("bot", "#dev", thread: nil, after: nil, limit: 7))
        for options in [
            ["--limit", "7", "--thread", "$root", "--after", "$seen"],
            ["--after", "$seen", "--thread", "$root", "--limit", "7"],
        ] {
            #expect(try AgentCommand(read + options) == .read("bot", "#dev", thread: "$root", after: "$seen", limit: 7))
        }
        for options in [["--limit", "0"], ["--since", "7"], ["--thread", "root"], ["--after", "seen"]] {
            #expect(throws: (any Error).self) { try AgentCommand(read + options) }
        }
    }

    // capability: agents.cli
    @Test("A dash reads the message from standard input, where the shell can't change it")
    func standardInput() throws {
        let text = "`$HOME` isn't \"quoted\"\n\n- one"
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data((text + "\n").utf8))
        try input.fileHandleForWriting.close()
        let args = ["send", "--as", "bot", "#dev", "-"]
        #expect(try AgentCommand.reading(input.fileHandleForReading, for: args) == args.dropLast() + [text])
        // Only a message is ever read.
        #expect(try AgentCommand.reading(.nullDevice, for: ["read", "-"]) == ["read", "-"])
    }

    // capability: agents.files
    @Test("Files go through a private folder that is gone after, and a download never replaces anything")
    func files() throws {
        let scratch = try TemporaryDirectory()
        let (report, link) = (scratch.path("report.txt"), scratch.path("latest.txt"))
        try Data("p95".utf8).write(to: report)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: report)
        var folder: URL?
        _ = try AgentCommand.run(["upload", "--as", "bot", "#dev", link.path, "--caption", "--now"]) { args throws in
            let copy = URL(filePath: args[4])
            folder = copy.deletingLastPathComponent()
            #expect(copy.lastPathComponent == "latest.txt" && copy != link)
            #expect(try String(contentsOf: copy, encoding: .utf8) == "p95")
            #expect(Array(args[5...]) == ["--caption", "--now"])
            return ""
        }
        let used = try #require(folder)
        #expect(!FileManager.default.fileExists(atPath: used.path))
        #expect(throws: (any Error).self) {
            try AgentCommand.run(["upload", "--as", "bot", "#dev", scratch.url.path]) { _ in "" }
        }

        let saved = scratch.path("saved.txt")
        let download = ["download", "--as", "bot", "#dev", "$file", saved.path]
        func app(_ args: [String]) throws -> String {
            let file = URL(filePath: args[5]).appendingPathComponent("theirs.txt")
            try Data("new".utf8).write(to: file)
            return String(decoding: try JSONEncoder().encode(["path": file.path]), as: UTF8.self)
        }
        _ = try AgentCommand.run(download, send: app)
        #expect(try String(contentsOf: saved, encoding: .utf8) == "new")
        try Data("mine".utf8).write(to: saved)
        #expect(throws: (any Error).self) { try AgentCommand.run(download, send: app) }
        #expect(try String(contentsOf: saved, encoding: .utf8) == "mine")
    }

    // capability: agents.search
    @Test("Search takes its words as one argument, then channels")
    func search() throws {
        let search = ["search", "--as", "bot", "--limit launch"]
        #expect(try AgentCommand(search) == .search("bot", "--limit launch", [], limit: 20))
        #expect(
            try AgentCommand(search + ["#dev", "ops", "--limit", "3"])
                == .search("bot", "--limit launch", ["#dev", "ops"], limit: 3))
        #expect(throws: (any Error).self) { try AgentCommand(search + ["--limit", "0"]) }
    }

    // capability: agents.wait
    @Test("Waiting takes any number of channels, and a message to go on from only in one")
    func wait() throws {
        let wait = ["wait", "--as", "bot"]
        #expect(
            try AgentCommand(wait) == .wait("bot", [], thread: nil, after: nil, mentionsOnly: false, seconds: 300))
        #expect(
            try AgentCommand(wait + ["#dev", "ops", "--mentions", "--timeout", "900"])
                == .wait("bot", ["#dev", "ops"], thread: nil, after: nil, mentionsOnly: true, seconds: 900))
        #expect(
            try AgentCommand(wait + ["#dev", "--after", "$sent", "--thread", "$root"])
                == .wait("bot", ["#dev"], thread: "$root", after: "$sent", mentionsOnly: false, seconds: 300))
        #expect(
            try AgentCommand(wait + ["--timeout", "0"])
                == .wait("bot", [], thread: nil, after: nil, mentionsOnly: false, seconds: 0))
        for bad in [
            ["--after", "$sent"], ["#dev", "ops", "--thread", "$root"], ["#dev", "--timeout", "-1"],
            ["#dev", "--timeout"], ["#dev", "--limit", "3"],
        ] {
            #expect(throws: (any Error).self) { try AgentCommand(wait + bad) }
        }
    }

    // capability: agents.direct.start
    @Test("Starting a direct message takes the person's ID and nothing more")
    func direct() throws {
        let direct = ["dm", "--as", "bot", "@anna:example.org"]
        #expect(try AgentCommand(direct) == .direct("bot", "@anna:example.org"))
        for bad in [Array(direct.dropLast()), direct + ["hi"], ["dm", "--as", "bot", "Anna"]] {
            #expect(throws: (any Error).self) { try AgentCommand(bad) }
        }
    }

    @Test("slatrix appears among the person's commands, and only a broken link of its own is ever replaced")
    func link() throws {
        let folder = try TemporaryDirectory()
        let files = FileManager.default
        let (bin, link) = (folder.path("bin"), folder.path("bin/slatrix"))
        let app = folder.path("New/Slatrix")
        try files.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: app)
        // Without the folder nothing would find the command, so none is made.
        AgentCommand.link(app, in: bin)
        #expect(!files.fileExists(atPath: bin.path))

        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let old = folder.path("Old/Slatrix.app/Contents/MacOS/Slatrix")
        try files.createSymbolicLink(at: link, withDestinationURL: old)
        AgentCommand.link(app, in: bin)
        #expect(link.resolvingSymlinksInPath() == app.resolvingSymlinksInPath())

        try files.removeItem(at: link)
        try Data("mine".utf8).write(to: link)
        AgentCommand.link(app, in: bin)
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: folder.path("unmounted/Slatrix"))
        AgentCommand.link(app, in: bin)
        #expect(try files.destinationOfSymbolicLink(atPath: link.path).hasSuffix("unmounted/Slatrix"))
    }
}
