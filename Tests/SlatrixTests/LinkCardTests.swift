import Foundation
import MatrixRustSDK
import Testing

@testable import Slatrix

@MainActor
struct LinkCardTests {
    struct Spec: Decodable { var cases: [Case] }
    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Card: Decodable { var link: String, title: String }
        var name: String
        var body: String
        var html: String?
        var makes: String?
        var cards: [Card]?
        var shows: Int?
        var testDescription: String { name }
    }

    // capability: message.link-cards
    @Test(
        "A message's links get the cards every shared case says",
        arguments: try SharedSpec.decode("spec/link-cards.json", as: Spec.self).cases)
    func shared(spec: Case) {
        let message = MessageBodyRenderer.shared.render(body: spec.body, formattedBody: spec.html)
        #expect(LinkCard.links(in: message).first?.absoluteString == spec.makes)
        let cards = (spec.cards ?? []).map {
            UrlPreview(matchedUrl: $0.link, title: $0.title, description: nil, imageUrl: nil)
        }
        #expect(LinkCard(cards, in: message)?.title == spec.shows.flatMap { cards[$0].title })
    }

    @Test("A card says where its link leads, in the page's own words on one line each")
    func openGraph() throws {
        let link = try #require(URL(string: "https://www.example.org/rollouts"))
        let card = try #require(
            LinkCard(
                link: link,
                openGraph:
                    #"{"og:title":" Rollouts\n without surprises ","og:description":"Split traffic,\nthen watch.","og:image":"mxc://example.org/pic","og:url":"https://example.com"}"#
            ))
        #expect(card.site == "example.org")
        #expect(card.title == "Rollouts without surprises")
        #expect(card.detail == "Split traffic, then watch.")
        #expect(card.image == "mxc://example.org/pic")
        #expect(LinkCard(link: link, openGraph: "{}") == nil)
        #expect(LinkCard(link: link, openGraph: "not json") == nil)
        #expect(
            LinkCard(link: link, openGraph: #"{"og:title":"A","og:image":"https://example.com/a.png"}"#)?.image == nil)
    }

    private static let page = URL(string: "https://example.org/a")!
    private static func card(_ link: URL, _ title: String = "A page") -> LinkCard {
        LinkCard(link: link, title: title, detail: nil, image: nil)!
    }

    // capability: message.link-cards
    @Test("Writing a link makes its card, and taking the link out takes the card with it")
    func followsTheDraft() async {
        let links = LinkCardDraft(asks: false) { link, _ in Self.card(link) }
        links.follow("Look at https://example.org/a")
        #expect(await eventually { links.card?.link == Self.page })
        links.follow("Look at https://example.org/a today")
        #expect(links.card != nil)
        links.follow("Look at it")
        #expect(links.card == nil)
    }

    @Test("A card that comes after the link changed is not shown for the new one")
    func lateCard() async throws {
        let first = Gate()
        first.arm()
        let links = LinkCardDraft(asks: false) { link, _ in
            if link == Self.page { await first.wait() }
            return Self.card(link, link.lastPathComponent)
        }
        links.follow("https://example.org/a")
        links.follow("https://example.org/b")
        #expect(await eventually { links.card?.title == "b" })
        first.release()
        await drainMainActor()
        #expect(links.card?.title == "b")
    }

    @Test("A card taken off stays off while the link is there")
    func removed() async {
        let links = LinkCardDraft(asks: false) { link, _ in Self.card(link) }
        links.follow("https://example.org/a")
        #expect(await eventually { links.card != nil })
        links.remove()
        links.follow("https://example.org/a, see")
        #expect(await links.card(for: "https://example.org/a, see it") == nil)
        links.sent()
        #expect(await links.card(for: "https://example.org/a") != nil)
    }

    // capability: message.link-cards
    @Test("In an encrypted conversation the server learns the address only when the sender asks for a card")
    func asksFirst() async {
        var asked: [URL] = []
        let links = LinkCardDraft(asks: true) { link, clicked in
            if clicked { asked.append(link) }
            return Self.card(link)
        }
        links.follow("https://example.org/a")
        #expect(links.offer == Self.page)
        #expect(await links.card(for: "https://example.org/a") == nil)
        #expect(asked.isEmpty)
        // The address was replaced, and the button still stands for the old one.
        links.accept(in: "https://example.org/b")
        #expect(links.offer?.lastPathComponent == "b")
        #expect(asked.isEmpty)
        links.accept(in: "https://example.org/b")
        #expect(await eventually { links.card != nil })
        #expect(asked.map(\.lastPathComponent) == ["b"])
        #expect(links.offer == nil)
    }

    @Test("A message sent right after its link was pasted waits for the card, but not for long")
    func sendsWithTheCard() async {
        let page = Gate()
        page.arm()
        let links = LinkCardDraft(asks: false) { link, _ in
            await page.wait()
            return Self.card(link)
        }
        #expect(await links.card(for: "https://example.org/a", patience: .zero) == nil)
        async let sent = links.card(for: "https://example.org/a", patience: .seconds(30))
        page.release()
        #expect(await sent?.link == Self.page)
    }

    // capability: message.link-cards
    @Test("Editing keeps the message's card, and gives none to links that had none")
    func editing() async {
        var message = ChatMessage(
            id: "$a", roomID: "!r", senderID: "@me:example.org", senderName: "Me", body: "https://example.org/a",
            timestamp: .now)
        var made: [URL] = []
        func draft() -> LinkCardDraft {
            LinkCardDraft(asks: false, editing: message) { link, _ in
                made.append(link)
                return Self.card(link)
            }
        }
        #expect(await draft().card(for: "https://example.org/a, fixed") == nil)
        message.linkCard = Self.card(Self.page, "As sent")
        #expect(await draft().card(for: "https://example.org/a, fixed")?.title == "As sent")
        message.body = "https://example.org/z then https://example.org/a"
        #expect(await draft().card(for: "https://example.org/z and https://example.org/a")?.title == "As sent")
        #expect(made.isEmpty)
        #expect(await draft().card(for: "https://example.org/b")?.link.lastPathComponent == "b")
    }

    // capability: message.link-cards
    @Test("A card taken off stays off after a visit to another conversation, and is back once the draft is sent")
    func keptWithTheDraft() async {
        let drafts = ComposerDrafts()
        func links(_ room: String) -> LinkCardDraft {
            drafts.linkCard(room) { LinkCardDraft(asks: false) { link, _ in Self.card(link) } }
        }
        #expect(await links("!a").card(for: "https://example.org/a") != nil)
        links("!a").remove()
        #expect(await links("!b").card(for: "https://example.org/a") != nil)
        #expect(await links("!a").card(for: "https://example.org/a") == nil)
        links("!a").sent()
        #expect(await links("!a").card(for: "https://example.org/a") != nil)
    }

    @Test("A page that says a lot leaves its message room to be sent and edited")
    func longPage() throws {
        let card = try #require(
            LinkCard(
                link: Self.page, title: String(repeating: "Tide tables ", count: 9_000),
                detail: String(repeating: "🌊", count: 90_000), image: nil))
        // An edit carries its card twice, in an event of at most 65,535 bytes.
        #expect(card.title.hasPrefix("Tide tables Tide"))
        #expect((card.title + (card.detail ?? "")).utf8.count < 8_000)
    }

    // capability: message.link-cards
    @Test("A message whose card can't be read still shows, new or edited, and only the card is missing")
    func unreadableCard() async throws {
        let broken: [[String: Any]] = [["matched_url": Self.page.absoluteString, "og:title": 7]]
        func message(_ id: String, _ time: Int, _ content: [String: Any]) -> [String: Any] {
            [
                "type": "m.room.message", "event_id": id, "sender": "@alice:localhost", "origin_server_ts": time,
                "content": content,
            ]
        }
        func text(_ body: String) -> [String: Any] {
            ["msgtype": "m.text", "body": body, "com.beeper.linkpreviews": broken]
        }
        let server = try await FakeHomeserver(
            room: "!room:localhost",
            messages: [
                message(
                    "$edit", 3,
                    text("* Fixed").merging([
                        "m.new_content": text("Fixed"),
                        "m.relates_to": ["rel_type": "m.replace", "event_id": "$second"],
                    ]) { $1 }),
                message("$second", 2, ["msgtype": "m.text", "body": "Fxied"]),
                message("$first", 1, text("Read https://example.org/a")),
                // A correction that came with the message it corrects.
                message("$old", 0, ["msgtype": "m.text", "body": "Odl"]).merging([
                    "unsigned": [
                        "m.relations": [
                            "m.replace": message(
                                "$oldEdit", 4,
                                text("* Old").merging([
                                    "m.new_content": text("Old"),
                                    "m.relates_to": ["rel_type": "m.replace", "event_id": "$old"],
                                ]) { $1 })
                        ]
                    ]
                ]) { $1 },
            ])
        let scratch = try TemporaryDirectory()
        let reader = try await signIn("reader", to: server, in: scratch)
        let received = DeliveryTimeline(roomID: server.room)
        let timeline = try await reader.joinRoomById(roomId: server.room).timeline()
        let handle = await timeline.addListener(listener: received)
        defer { handle.cancel() }
        _ = try await timeline.paginateBackwards(numEvents: 20)
        #expect(await eventually { received.messages.map(\.body) == ["Old", "Read https://example.org/a", "Fixed"] })
        #expect(received.messages.allSatisfy { $0.linkCard == nil })
    }

    private static let found: [String: [String: String]] = [
        page.absoluteString: ["og:title": "Rollouts", "og:description": "Split it.", "og:image": "mxc://localhost/pic"]
    ]

    // capability: message.link-cards
    @Test("The real SDK takes a card in a message to the server, and the reader has it with the message")
    func delivered() async throws {
        let server = try await FakeHomeserver(room: "!room:localhost", messages: [], pages: Self.found)
        let scratch = try TemporaryDirectory()
        let sender = try await signIn("me", to: server, in: scratch)
        let timeline = try await sender.joinRoomById(roomId: server.room).timeline()
        let app = MatrixService.scratch()
        app.configureMessageActionsForChecks(
            client: sender, main: timeline, thread: nil, rootID: nil, sessionID: UUID(), selectionID: UUID(),
            threadID: UUID())
        app.selectedRoomID = server.room
        let made = await app.linkCard(for: Self.page, roomID: server.room, asked: false)
        let card = try #require(made)
        #expect(card == LinkCard(link: Self.page, title: "Rollouts", detail: "Split it.", image: "mxc://localhost/pic"))
        try await app.sendMessage("Read https://example.org/a", card: { card }, roomID: server.room)
        try #require(await eventually(timeout: .seconds(15)) { !server.contents.isEmpty })

        let reader = try await signIn("reader", to: server, in: scratch)
        let received = DeliveryTimeline(roomID: server.room)
        let shown = try await reader.joinRoomById(roomId: server.room).timeline()
        let handle = await shown.addListener(listener: received)
        defer { handle.cancel() }
        _ = try await shown.paginateBackwards(numEvents: 20)
        try #require(await eventually { !received.messages.isEmpty })
        #expect(received.messages.first?.linkCard == card)
        #expect(server.pagesRead == [Self.page.absoluteString])
    }

    // capability: message.link-cards
    @Test("An encrypted room's server is told the address only when asked, and the card has no picture for it to see")
    func encryptedRoom() async throws {
        let server = try await FakeHomeserver(
            room: "!room:localhost", messages: [], encrypted: true, pages: Self.found)
        let scratch = try TemporaryDirectory()
        let client = try await signIn("me", to: server, in: scratch)
        _ = try await client.joinRoomById(roomId: server.room)
        let app = MatrixService.scratch()
        app.configureRoomOpenForChecks(
            client: client, roomList: FakeRoomListService(), user: ChatUser(id: "@me:localhost", name: "Me"))
        #expect(await app.linkCard(for: Self.page, roomID: server.room, asked: false) == nil)
        #expect(server.pagesRead.isEmpty)
        let card = await app.linkCard(for: Self.page, roomID: server.room, asked: true)
        #expect(card == LinkCard(link: Self.page, title: "Rollouts", detail: "Split it.", image: nil))
    }
}
