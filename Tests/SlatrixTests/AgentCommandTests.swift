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
            try AgentCommand(send + ["--as someone else"]) == .send("bot", "#dev", thread: nil, "--as someone else"))
        #expect(
            try AgentCommand(send + ["--thread", "$root", "--thread"])
                == .send("bot", "#dev", thread: "$root", "--thread"))
        // An unquoted message must not turn into a reply to something else.
        #expect(throws: (any Error).self) { try AgentCommand(send + ["see", "you", "there"]) }
        #expect(throws: (any Error).self) { try AgentCommand(send + ["--thread", "root", "hello"]) }
    }

    @Test("History requests accept a bounded page size and a thread, in either order")
    func history() throws {
        let read = ["read", "--as", "bot", "#dev"]
        #expect(try AgentCommand(read + ["--limit", "7"]) == .read("bot", "#dev", thread: nil, limit: 7))
        for options in [["--limit", "7", "--thread", "$root"], ["--thread", "$root", "--limit", "7"]] {
            #expect(try AgentCommand(read + options) == .read("bot", "#dev", thread: "$root", limit: 7))
        }
        for options in [["--limit", "0"], ["--since", "7"], ["--thread", "root"]] {
            #expect(throws: (any Error).self) { try AgentCommand(read + options) }
        }
    }
}
