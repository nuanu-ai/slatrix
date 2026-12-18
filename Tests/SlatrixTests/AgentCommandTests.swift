import Testing

@testable import Slatrix

// capability: agents.cli
struct AgentCommandTests {
    @Test("The copied prompt works even with spaces and apostrophes in the application path")
    func copyPrompt() {
        let prompt = AgentCommand.prompt(alias: "claude-agent", executable: "/Sam's Apps/Slatrix")
        #expect(prompt.contains(#"'/Sam'\''s Apps/Slatrix' --cli rooms --as claude-agent"#))
    }

    @Test("CLI messages require an explicit sender and preserve literal message text")
    func explicitSender() throws {
        #expect(throws: (any Error).self) { try AgentCommand(["send", "#dev", "guess who"]) }
        let command = try AgentCommand(["send", "--as", "claude-agent", "#dev", "--as someone else"])
        #expect(command == .send("claude-agent", "#dev", "--as someone else"))
    }

    @Test("History requests accept a bounded page size")
    func history() throws {
        #expect(try AgentCommand(["read", "--as", "bot", "#dev", "--limit", "7"]) == .read("bot", "#dev", 7))
        #expect(throws: (any Error).self) { try AgentCommand(["read", "--as", "bot", "#dev", "--limit", "0"]) }
    }
}
