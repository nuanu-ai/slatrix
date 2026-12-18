import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

private func fields(_ messages: [AgentMessage]) -> [(String, String, String)] {
    messages.map { ($0.id, $0.sender, $0.body) }
}

@MainActor
struct AgentRoomTests {
    @Test("History distinguishes reaching the start of an empty channel from exhausting a page budget")
    func truncatedHistory() async throws {
        let room = FakeOpenRoom("!dev:example.org", cached: [])
        await #expect(throws: (any Error).self) { try await AgentRoom.read(room, limit: 3) }
    }

    @Test("Losing the response after the send starts never suggests an automatic retry")
    func lostAcknowledgment() async {
        final class LostReply: Room, @unchecked Sendable {
            override func sendRaw(eventType: String, content: String) async throws -> String {
                throw URLError(.timedOut)
            }
        }
        let room = LostReply(noHandle: .init())
        do {
            _ = try await AgentRoom.send("once", to: room)
            Issue.record("The message was never confirmed")
        } catch {
            #expect(error.localizedDescription.contains("Delivery unknown"))
        }
    }

    // capability: agents.cli
    @Test("send posts a plain text m.room.message through the real SDK and returns its server event ID")
    func sendPlainTextLoopback() async throws {
        let server = try await FakeHomeserver(room: "!agent:localhost", messages: [])
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let room = try await client.joinRoomById(roomId: server.room)

        let body = "Line 1\n\"quoted\" /path \\ end"
        let eventID = try await AgentRoom.send(body, to: room)

        #expect(eventID == "$message-1")
        #expect(server.bodies == [body])
        let content = try #require(server.contents.first)
        #expect(content["msgtype"] as? String == "m.text")
        #expect(content["body"] as? String == body)
        #expect(content["format"] == nil)
        #expect(content["formatted_body"] == nil)
    }

    // capability: agents.cli
    @Test("read returns chronological recent remote text messages from a real SDK loopback homeserver")
    func sendAndReadLoopback() async throws {
        let initial: [[String: Any]] = [
            // Newest first, as Matrix backward pagination returns.
            [
                "type": "m.room.message", "event_id": "$edit-1", "sender": "@alice:localhost",
                "origin_server_ts": 5_000,
                "content": [
                    "msgtype": "m.text", "body": "* edited second",
                    "m.new_content": ["msgtype": "m.text", "body": "edited second"],
                    "m.relates_to": ["rel_type": "m.replace", "event_id": "$old-2"],
                ],
            ],
            [
                "type": "m.room.message", "event_id": "$img-1", "sender": "@alice:localhost",
                "origin_server_ts": 4_000,
                "content": ["msgtype": "m.image", "body": "photo.png", "url": "mxc://localhost/photo"],
            ],
            [
                "type": "m.room.message", "event_id": "$redacted-1", "sender": "@bob:localhost",
                "origin_server_ts": 3_500, "content": [:],
                "unsigned": [
                    "redacted_because": [
                        "type": "m.room.redaction", "event_id": "$r-1", "sender": "@bob:localhost",
                        "origin_server_ts": 3_600, "redacts": "$redacted-1", "content": [:],
                    ]
                ],
            ],
            [
                "type": "m.room.message", "event_id": "$old-3", "sender": "@bot:localhost",
                "origin_server_ts": 3_000, "content": ["msgtype": "m.notice", "body": "notice three"],
            ],
            [
                "type": "m.room.message", "event_id": "$old-2", "sender": "@alice:localhost",
                "origin_server_ts": 2_000, "content": ["msgtype": "m.text", "body": "original second"],
            ],
            [
                "type": "m.room.message", "event_id": "$old-1", "sender": "@bob:localhost",
                "origin_server_ts": 1_000, "content": ["msgtype": "m.emote", "body": "waves first"],
            ],
        ]
        let server = try await FakeHomeserver(room: "!agent:localhost", messages: initial)
        let scratch = try TemporaryDirectory()

        let senderClient = try await signIn("me", to: server, in: scratch)
        let senderRoom = try await senderClient.joinRoomById(roomId: server.room)
        let sentID = try await AgentRoom.send("fresh reply", to: senderRoom)

        let readerClient = try await signIn("reader", to: server, in: scratch)
        let readerRoom = try await readerClient.joinRoomById(roomId: server.room)

        let recent = try await AgentRoom.read(readerRoom, limit: 3)
        #expect(
            fields(recent).map(\.0) == ["$old-2", "$old-3", sentID]
                && fields(recent).map(\.1) == ["@alice:localhost", "@bot:localhost", "@me:localhost"]
                && fields(recent).map(\.2) == ["edited second", "notice three", "fresh reply"])

        let fullReader = try await signIn("reader-all", to: server, in: scratch)
        let fullRoom = try await fullReader.joinRoomById(roomId: server.room)
        let all = try await AgentRoom.read(fullRoom, limit: 10)
        #expect(fields(all).map(\.0) == ["$old-1", "$old-2", "$old-3", sentID])
        #expect(fields(all).map(\.2) == ["waves first", "edited second", "notice three", "fresh reply"])
    }
}
