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
        try server.start { arguments in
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
}
