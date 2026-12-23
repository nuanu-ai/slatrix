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
        for bad in [
            ["--after", "$sent"], ["#dev", "ops", "--thread", "$root"], ["#dev", "--timeout", "0"],
            ["#dev", "--timeout"], ["#dev", "--limit", "3"],
        ] {
            #expect(throws: (any Error).self) { try AgentCommand(wait + bad) }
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
