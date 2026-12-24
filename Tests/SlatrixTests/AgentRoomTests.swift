import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

private func fields(_ messages: [AgentMessage]) -> [(String, String, String)] {
    messages.map { ($0.id, $0.sender, $0.body) }
}

private final class SentContent: Room, @unchecked Sendable {
    let sent = Recorder<String>()
    override func sendRaw(eventType: String, content: String) async throws -> String {
        sent.append(content)
        return "$sent"
    }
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

    @Test("A message the server refuses is reported as refused, not as possibly delivered")
    func refusedSend() async {
        final class Refusal: Room, @unchecked Sendable {
            override func sendRaw(eventType: String, content: String) async throws -> String {
                throw ClientError.MatrixApi(kind: .forbidden, code: "M_FORBIDDEN", msg: "No", details: nil)
            }
        }
        await #expect(throws: MatrixServiceError.self) {
            do { _ = try await AgentRoom.send("once", to: Refusal(noHandle: .init())) } catch {
                #expect(!error.localizedDescription.contains("Delivery unknown"))
                throw error
            }
        }
    }

    // capability: agents.cli
    @Test("A reply lands in its thread, reads back there, and notifies only the people it names in full")
    func threadReply() async throws {
        func message(_ id: String, _ time: Int) -> [String: Any] {
            [
                "type": "m.room.message", "event_id": id, "sender": "@alice:localhost", "origin_server_ts": time,
                "content": ["msgtype": "m.text", "body": id],
            ]
        }
        let server = try await FakeHomeserver(
            room: "!agent:localhost", messages: [message("$other", 2_000), message("$root", 1_000)])
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let room = try await client.joinRoomById(roomId: server.room)
        let body = "@alice:localhost done"
        let sent = try await AgentRoom.send(body, thread: "$root", to: room)
        #expect(try await AgentRoom.read(room, thread: "$root", limit: 10).map(\.id) == ["$root", sent])
        // A reply's own ID leads to its thread, and a message from elsewhere to none.
        #expect(try await AgentRoom.read(room, thread: sent, limit: 10).map(\.body) == ["$root", body])
        _ = try await AgentRoom.send("again", thread: sent, to: room)
        await #expect(throws: (any Error).self) { try await AgentRoom.send("lost", thread: "$elsewhere", to: room) }
        #expect(!server.bodies.contains("lost"))
        let content = try #require(server.contents.first { $0["body"] as? String == body })
        #expect(content["body"] as? String == body)
        // Apps without threads show an answer under the message it was given to.
        let again = try #require(server.contents.last?["m.relates_to"] as? [String: Any])
        #expect((again["m.in_reply_to"] as? [String: String])?["event_id"] == sent)
        #expect(again["event_id"] as? String == "$root")
        let relation = try #require(content["m.relates_to"] as? [String: Any])
        #expect(relation["rel_type"] as? String == "m.thread" && relation["event_id"] as? String == "$root")
    }

    // capability: agents.cli
    @Test(
        "Markdown arrives formatted, and a person is notified when a message links them or gives their full ID",
        arguments: [
            (
                "**Done**, [Nikita · Claude](https://matrix.to/#/@nikita:localhost), see `@dan:localhost`\nnext line",
                """
                <p><strong>Done</strong>, <a href="https://matrix.to/#/@nikita:localhost">Nikita · Claude</a>, see \
                <code>@dan:localhost</code><br>next line</p>
                """, ["@nikita:localhost"]
            ),
            (
                "“@carol:localhost”,**@alice:localhost**, not @bob, @room, git@localhost:repo or "
                    + "https://localhost/?users=me,@bob:localhost",
                """
                <p>“<a href="https://matrix.to/#/@carol:localhost">@carol:localhost</a>”,\
                <strong><a href="https://matrix.to/#/@alice:localhost">@alice:localhost</a></strong>, not @bob, @room, \
                git@localhost:repo or \
                <a href="https://localhost/?users=me,@bob:localhost">https://localhost/?users=me,@bob:localhost</a></p>
                """, ["@alice:localhost", "@carol:localhost"]
            ),
            (
                "## Plan\n\n1. one\n   - inner\n2. two\n\n   more\n\n> said\n\n---\n\n5. five",
                """
                <h2>Plan</h2><ol><li>one<ul><li>inner</li></ul></li><li>two<p>more</p></li></ol>\
                <blockquote><p>said</p></blockquote><hr><ol start="5"><li>five</li></ol>
                """, []
            ),
            (
                "```swift\nlet a: [T] = \"<b>\"\n\nlet b = 1\n```\n~~old~~ *new*",
                """
                <pre><code class="language-swift">let a: [T] = &quot;&lt;b&gt;&quot;

                let b = 1
                </code></pre><p><del>old</del> <em>new</em></p>
                """, []
            ),
            (
                "| a | b | c |\n|---|---|---|\n| 1 |  | 3 |",
                "<table><tr><th>a</th><th>b</th><th>c</th></tr><tr><td>1</td><td></td><td>3</td></tr></table>", []
            ),
            (
                "@alice:localhost,@carol:localhost [https://localhost](https://localhost)",
                """
                <p><a href="https://matrix.to/#/@alice:localhost">@alice:localhost</a>,\
                <a href="https://matrix.to/#/@carol:localhost">@carol:localhost</a> \
                <a href="https://localhost">https://localhost</a></p>
                """, ["@alice:localhost", "@carol:localhost"]
            ),
            (
                "[https://localhost](https://localhost)",
                #"<p><a href="https://localhost">https://localhost</a></p>"#, []
            ),
            // HTML typed in the text is text, and a link that isn't one for the web says where it led.
            (
                "Vec<String> is *generic*, [Box](src/Box.swift:12)",
                "<p>Vec&lt;String&gt; is <em>generic</em>, Box (src/Box.swift:12)</p>", []
            ),
        ])
    func markdown(text: String, html: String, people: [String]) async throws {
        let room = SentContent(noHandle: .init())
        _ = try await AgentRoom.send(text, to: room)
        let content = try #require(room.sent.all.first)
        let message = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        #expect(message["body"] as? String == text)
        #expect(message["formatted_body"] as? String == html)
        let mentions = try #require(message["m.mentions"] as? [String: Any])
        #expect(mentions["user_ids"] as? [String] == people && mentions["room"] == nil)
    }

    nonisolated private static func history(_ count: Int, deleted: Int? = nil) -> [[String: Any]] {
        (1...count).reversed().map { number in
            var event: [String: Any] = [
                "type": "m.room.message", "event_id": "$\(number)", "sender": "@alice:localhost",
                "origin_server_ts": number * 1_000, "content": ["msgtype": "m.text", "body": "\(number)"],
            ]
            guard number == deleted else { return event }
            event["content"] = [String: Any]()
            event["unsigned"] = [
                "redacted_because": [
                    "type": "m.room.redaction", "event_id": "$gone", "sender": "@alice:localhost",
                    "origin_server_ts": 50_000, "redacts": "$\(number)", "content": [:],
                ]
            ]
            return event
        }
    }

    // capability: agents.cli
    @Test("read returns as many messages as asked for, from the server and again from the cache")
    func longHistory() async throws {
        let server = try await FakeHomeserver(room: "!agent:localhost", messages: Self.history(45))
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let room = try await client.joinRoomById(roomId: server.room)
        for _ in 1...2 {
            #expect(try await AgentRoom.read(room, limit: 40).map(\.body) == (6...45).map(String.init))
        }
    }

    // capability: agents.cli
    @Test("Reading on from a message gives what came next, oldest first, even when that message is deleted")
    func readOn() async throws {
        let server = try await FakeHomeserver(room: "!agent:localhost", messages: Self.history(45, deleted: 5))
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let room = try await client.joinRoomById(roomId: server.room)
        #expect(try await AgentRoom.read(room, after: "$5", limit: 3).map(\.body) == ["6", "7", "8"])
        #expect(try await AgentRoom.read(room, after: "$43", limit: 20).map(\.body) == ["44", "45"])
        #expect(try await AgentRoom.read(room, after: "$45", limit: 20).isEmpty)
        await #expect(throws: (any Error).self) { try await AgentRoom.read(room, after: "$elsewhere", limit: 3) }
    }

    // capability: agents.cli
    @Test("A status goes out as a notice, which notifies nobody, so it can't mention anyone")
    func notice() async throws {
        let room = SentContent(noHandle: .init())
        _ = try await AgentRoom.send("Building", notice: true, to: room)
        #expect(room.sent.all.first?.contains(#""msgtype":"m.notice""#) == true)
        await #expect(throws: (any Error).self) {
            try await AgentRoom.send("@alice:localhost look", notice: true, to: room)
        }
        #expect(room.sent.all.count == 1)
    }

    // capability: agents.files
    @Test("An upload answers with its own message, and one the server turns down is taken back")
    func upload() async throws {
        func send(_ outcome: EventSendState?) async throws -> (id: String?, timeline: FileTimeline) {
            let timeline = FileTimeline(outcome)
            let id = try? await AgentRoom.upload(
                URL(filePath: "/tmp/report.txt"),
                as: .file(
                    fileInfo: FileInfo(mimetype: "text/plain", size: 3, thumbnailInfo: nil, thumbnailSource: nil)),
                caption: "**p95** for @alice:localhost", thread: "$root", to: FileRoom(timeline))
            return (id, timeline)
        }
        let (id, timeline) = try await send(.sent(eventId: "$new"))
        #expect(id == "$new" && timeline.aborted.all.isEmpty)
        let sent = try #require(timeline.sent.all.first)
        #expect(sent.formattedCaption?.body.contains("<strong>p95</strong>") == true)
        #expect(sent.mentions?.userIds == ["@alice:localhost"])
        #expect(sent.extraContentJson?.contains(#""event_id":"$root""#) == true)

        let refused = try await send(
            .sendingFailed(error: .genericApiError(msg: "media is too large to upload"), isRecoverable: false))
        #expect(refused.id == nil && refused.timeline.aborted.all == [.transactionId(transactionId: "new")])
        // Cancelled in the window, it is gone from the timeline.
        #expect(try await send(nil).id == nil)
    }

    // capability: agents.react
    @Test(
        "A reaction is an emoji or Slack's name for one, on a message of the channel",
        arguments: [
            ("👀", "👀"), (":white_check_mark:", "✅"), ("+1", "👍"), ("👍🏽", "👍🏽"),
            (":+1::skin-tone-4:", "👍🏽"), ("\u{2764}", "❤️"),
        ])
    func react(given: String, key: String) async throws {
        let room = FakeOpenRoom("!dev:example.org", cached: [])
        room.eventTimestamps = ["$hi": 1_000]
        try await AgentRoom.react(given, to: "$hi", in: room)
        let sent = try #require(room.raw.all.first)
        #expect(sent.type == "m.reaction")
        let content = try JSONDecoder().decode([String: [String: String]].self, from: Data(sent.content.utf8))
        #expect(content == ["m.relates_to": ["rel_type": "m.annotation", "event_id": "$hi", "key": key]])
        await #expect(throws: (any Error).self) { try await AgentRoom.react("done", to: "$hi", in: room) }
        await #expect(throws: (any Error).self) { try await AgentRoom.react(given, to: "$elsewhere", in: room) }
        #expect(room.raw.all.count == 1)
    }

    // capability: agents.wait
    @Test("Waiting for mentions brings what is addressed to the account, and for a thread what others say in it")
    func waitFilters() async throws {
        let me = "@me:localhost"
        func message(_ id: String, by sender: String = "@alice:localhost", _ content: [String: Any] = [:]) -> [String:
            Any]
        {
            [
                "type": "m.room.message", "event_id": "$" + id, "sender": sender, "origin_server_ts": 1_000,
                "content": ["msgtype": "m.text", "body": id].merging(content) { $1 },
            ]
        }
        func thread(_ root: String) -> [String: Any] {
            ["m.relates_to": ["rel_type": "m.thread", "event_id": "$" + root]]
        }
        let messages = [
            message("start"), message("mine", by: me), message("theirs"),
            message("mention", ["m.mentions": ["user_ids": [me]]]), message("in mine", thread("mine")),
            message("my answer", by: me, thread("theirs")), message("follow-up", thread("theirs")),
            message("elsewhere", thread("mention")),
            message("quote", ["m.relates_to": ["m.in_reply_to": ["event_id": "$mine"]]]),
        ]
        let server = try await FakeHomeserver(room: "!agent:localhost", messages: messages.reversed())
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        let room = try await client.joinRoomById(roomId: server.room)
        func heard(thread: String? = nil, mentionsOnly: Bool = false) async throws -> [String] {
            try await hear(room, after: "$start", thread: thread, mentionsOnly: mentionsOnly, as: me).bodies
        }
        #expect(try await heard() == ["theirs", "mention", "in mine", "follow-up", "elsewhere", "quote"])
        #expect(try await heard(mentionsOnly: true) == ["mention", "in mine", "follow-up", "quote"])
        #expect(try await heard(thread: "$theirs") == ["follow-up"])
    }

    /// What a wait answers with, and the event it goes on from.
    private func hear(
        _ room: Room, after: String, thread: String? = nil, mentionsOnly: Bool = false,
        for time: Duration = .seconds(60),
        as user: String = "@bot:example.org"
    ) async throws -> (bodies: [String], place: String?) {
        let places = Recorder<String>()
        let news = try await AgentRoom.wait(
            in: [room], root: thread, after: after, mentionsOnly: mentionsOnly, user: user, until: .now + time,
            place: { _ in places.all.last }, move: { places.append($1) })
        return (news.flatMap(\.messages).map(\.body), news.first?.place)
    }

    // capability: agents.wait
    @Test("A message whose key is still on its way is heard once it can be read, and holds up nothing before it")
    func waitForKey() async throws {
        // Dated ahead, it stays new however long a busy machine takes.
        func soon() -> UInt64 { UInt64((Date.now.timeIntervalSince1970 + 9) * 1000) }
        let known = [
            FakeTimelineItem(textEvent("$old", body: "old")), FakeTimelineItem(textEvent("$hi", body: "hi")),
        ]
        func locked() -> TimelineItem { FakeTimelineItem(textEvent("$new", body: "", locked: true, timestamp: soon())) }
        let room = FakeOpenRoom("!dev:example.org", cached: known + [locked()])
        let first = try await hear(room, after: "$old")
        #expect(first.bodies == ["hi"] && first.place == "$hi")

        room.cached = known + [locked()]
        let opened = room.timelines.all.count
        let waiting = Task { try await hear(room, after: "$hi", thread: "$root").bodies }
        // One timeline listens and another reads.
        #expect(await eventually { room.timelines.all.count > opened + 1 })
        let read = FakeTimelineItem(textEvent("$new", body: "secret", timestamp: soon(), thread: "$root"))
        room.cached = known + [read]
        room.timelines.all[opened].emit([.set(index: 2, value: read)])
        #expect(try await waiting.value == ["secret"])
    }

    // capability: agents.wait
    @Test("A message whose key never came is heard too, by those who wait in its thread")
    func waitWithoutKey() async throws {
        let locked = FakeTimelineItem(textEvent("$new", body: "", locked: true))
        let room = FakeOpenRoom("!dev:example.org", cached: [FakeTimelineItem(textEvent("$old", body: "old")), locked])
        room.threadRoots = ["$new": "$root"]
        #expect(try await hear(room, after: "$old", thread: "$root", for: .zero).place == "$new")
        #expect(try await hear(room, after: "$old", thread: "$other", for: .zero).place == nil)
    }

    // capability: agents.wait
    @Test("What came before a wait is heard even when its time runs out on the way")
    func waitOutOfTime() async throws {
        let room = FakeOpenRoom(
            "!dev:example.org",
            cached: ["old", "hi"].map { FakeTimelineItem(textEvent("$" + $0, body: $0)) })
        room.buildGate.arm()
        let waiting = Task { try await hear(room, after: "$old", for: .zero).bodies }
        #expect(await eventually { room.buildGate.isWaiting })
        let late = ContinuousClock.now + .milliseconds(50)
        #expect(await eventually { .now > late })
        room.buildGate.release()
        #expect(try await waiting.value == ["hi"])
    }

    // capability: agents.wait
    @Test("In a thread too long to tell whether the account wrote in it, a new message counts")
    func waitInLongThread() async throws {
        let reply = FakeTimelineItem(textEvent("$reply", body: "and this?", thread: "$root"))
        let room = FakeOpenRoom("!dev:example.org", cached: [FakeTimelineItem(textEvent("$old", body: "old")), reply])
        room.threadItems = [reply]
        #expect(try await hear(room, after: "$old", mentionsOnly: true).bodies == ["and this?"])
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
    @Test("read returns recent messages in order from a real SDK loopback homeserver, files included")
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
                "origin_server_ts": 1_000,
                "content": [
                    "msgtype": "m.emote", "body": "waves first",
                    "m.relates_to": ["rel_type": "m.thread", "event_id": "$root"],
                ],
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
            fields(recent).map(\.0) == ["$old-3", "$img-1", sentID]
                && fields(recent).map(\.1) == ["@bot:localhost", "@alice:localhost", "@me:localhost"]
                && fields(recent).map(\.2) == ["notice three", "photo.png", "fresh reply"])

        let fullReader = try await signIn("reader-all", to: server, in: scratch)
        let fullRoom = try await fullReader.joinRoomById(roomId: server.room)
        let all = try await AgentRoom.read(fullRoom, limit: 10)
        #expect(fields(all).map(\.0) == ["$old-1", "$old-2", "$old-3", "$img-1", sentID])
        #expect(fields(all).map(\.2) == ["waves first", "edited second", "notice three", "photo.png", "fresh reply"])
        #expect(all.map(\.type) == ["m.emote", "m.text", "m.notice", "m.image", "m.text"])
        #expect(all.map(\.thread) == ["$root", nil, nil, nil, nil])
        #expect(all.first?.time == "1970-01-01T00:00:01Z")
    }
}

/// Opens `timeline`, whatever is asked for.
private final class FileRoom: Room, @unchecked Sendable {
    private let timeline: FileTimeline
    init(_ timeline: FileTimeline) {
        self.timeline = timeline
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func id() -> String { "!dev:example.org" }
    override func timelineWithConfiguration(configuration: TimelineConfiguration) async throws -> Timeline { timeline }
    override func loadOrFetchEvent(eventId: String) async throws -> TimelineEvent {
        FakeThreadReply(eventID: eventId, root: nil)
    }
}

/// Holds a file of the same name that failed earlier, and queues another as the SDK does: an echo first, then its `outcome`, or
/// nothing when that is nil. A third one, sent from elsewhere, comes with them.
private final class FileTimeline: Timeline, @unchecked Sendable {
    let sent = Recorder<UploadParameters>()
    let aborted = Recorder<EventOrTransactionId>()
    private let outcome: EventSendState?
    private let listeners = Recorder<TimelineListener>()
    init(_ outcome: EventSendState?) {
        self.outcome = outcome
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }

    private func file(_ id: EventOrTransactionId, _ state: EventSendState?) throws -> TimelineItem {
        var event = fileEvent("$old", source: try encryptedSource())
        event.eventOrTransactionId = id
        event.isRemote = state == nil
        event.localSendState = state
        return FakeTimelineItem(event, uniqueID: "\(id)")
    }
    override func addListener(listener: TimelineListener) async -> TaskHandle {
        listeners.append(listener)
        let failed = EventSendState.sendingFailed(error: .missingMediaContent, isRecoverable: false)
        if let old = try? file(.transactionId(transactionId: "old"), failed) {
            listener.onUpdate(diff: [.reset(values: [old])])
        }
        return FakeCancellableHandle(noHandle: .init())
    }
    override func sendAttachment(params: UploadParameters, attachment: AttachmentKind) throws
        -> SendAttachmentJoinHandle
    {
        sent.append(params)
        let id = EventOrTransactionId.transactionId(transactionId: "new")
        let (echo, done) = (try file(id, .notSentYet(progress: nil)), try outcome.map { try file(id, $0) })
        let other = try file(.eventId(eventId: "$other"), nil)
        for listener in listeners.all {
            listener.onUpdate(diff: [
                .insert(index: 1, value: other), .pushBack(value: echo),
                done.map { .set(index: 2, value: $0) } ?? .remove(index: 2),
            ])
        }
        return Queued(noHandle: .init())
    }
    override func abortSend(itemId: EventOrTransactionId, target: SendTarget) async throws -> Bool {
        aborted.append(itemId)
        return true
    }
    private final class Queued: SendAttachmentJoinHandle, @unchecked Sendable {
        override func join() async throws {}
    }
}
