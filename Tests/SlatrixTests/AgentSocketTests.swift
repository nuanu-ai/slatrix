import Darwin
import Foundation
import Testing

@testable import Slatrix

private final class PrivateSocketDir {
    let url: URL

    init(permissions: Int = 0o700) throws {
        let name = "slx-\(UUID().uuidString.prefix(8))"
        url = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: permissions])
        // Ensure exact requested mode regardless of process umask.
        guard chmod(url.path, mode_t(permissions)) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func socket(_ name: String = "agent.sock") -> URL {
        url.appendingPathComponent(name, isDirectory: false)
    }
}

struct AgentSocketTests {
    // capability: agents.cli
    @Test("Roundtrips raw CLI arguments and JSON response over a private Unix socket")
    func roundtripsArgumentsAndJSONResponse() throws {
        let dir = try PrivateSocketDir()
        let socketURL = dir.socket()
        let received = Recorder<[String]>()
        let server = AgentSocket(url: socketURL)
        try server.start { arguments, _ in
            received.append(arguments)
            return #"{"ok":true,"count":\#(arguments.count)}"#
        }
        defer { server.stop() }

        let args = ["send", "--room", "!abc:example.org", "hello \"world\" 🚀", ""]
        let response = try AgentSocket.request(args, url: socketURL)

        #expect(response == #"{"ok":true,"count":5}"#)
        #expect(received.all == [args])
        #expect(try posixPermissions(socketURL) == 0o600)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketURL.path))
    }

    // capability: agents.wait
    @Test("An answer counts as heard only when whoever ran the command was there to get it")
    @MainActor func goneClient() async throws {
        let dir = try PrivateSocketDir()
        let socketURL = dir.socket()
        let (leaving, heard) = (Gate(), Recorder<String>())
        leaving.arm()
        let server = AgentSocket(url: socketURL)
        try server.start { arguments, delivery in
            if arguments == ["leave"] { await leaving.wait() }
            await MainActor.run { delivery.confirm = { heard.append(arguments[0]) } }
            return "done"
        }
        defer { server.stop() }
        func stay() async throws {
            #expect(try await Task.detached { try AgentSocket.request(["stay"], url: socketURL) }.value == "done")
        }

        let client = Process()
        client.executableURL = URL(filePath: "/usr/bin/nc")
        client.arguments = ["-U", socketURL.path]
        let input = Pipe()
        client.standardInput = input
        client.standardOutput = Pipe()
        try client.run()
        try input.fileHandleForWriting.write(contentsOf: Data(#"["leave"]"#.utf8))
        try input.fileHandleForWriting.close()
        #expect(await eventually { leaving.isWaiting })
        client.terminate()
        client.waitUntilExit()
        leaving.release()
        // The answer nobody took is dealt with by the time later ones are.
        for _ in 1...3 { try await stay() }
        #expect(heard.all == ["stay", "stay", "stay"])
    }
}
