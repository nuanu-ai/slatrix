import Foundation
import MatrixRustSDK

/// What a message shows of a link in it: the page's title, a few words and its picture. The sender's app makes it, and
/// it comes in the message, so a row never grows for it later and no server learns who reads what.
struct LinkCard: Hashable, Sendable {
    let link: URL
    let title: String
    var detail: String? = nil
    /// An `mxc:` address.
    var image: String? = nil

    /// The site the link leads to, whatever the card's sender says of it.
    var site: String {
        let host = link.host() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Nil when there is no title to show.
    init?(link: URL, title: String?, detail: String?, image: String?) {
        // A page can say any amount, and all of it would count toward the size a message may have.
        func words(_ text: String?) -> String? {
            let start = text.map { String($0.unicodeScalars.prefix(500)) }
            let line = start?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line?.isEmpty == false ? line : nil
        }
        guard let title = words(title) else { return nil }
        self.link = link
        self.title = title
        self.detail = words(detail).flatMap { $0 == title ? nil : $0 }
        self.image = image.flatMap { $0.hasPrefix("mxc://") ? $0 : nil }
    }

    /// From the OpenGraph values a homeserver found at the link.
    init?(link: URL, openGraph json: String) {
        guard let values = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return nil
        }
        self.init(
            link: link, title: values["og:title"] as? String, detail: values["og:description"] as? String,
            image: values["og:image"] as? String)
    }

    /// The one to show of those a message came with.
    init?(_ previews: [UrlPreview], in message: RenderedMessageBody) {
        let links = Set(Self.links(in: message))
        let cards = previews.lazy.compactMap { preview in
            MessageBodyRenderer.safeLink(preview.matchedUrl).flatMap { link in
                links.contains(link)
                    ? LinkCard(
                        link: link, title: preview.title, detail: preview.description, image: preview.imageUrl) : nil
            }
        }
        guard let card = cards.first else { return nil }
        self = card
    }

    /// As an encrypted conversation shows it, whoever sent it: the picture isn't encrypted, so the server would see who
    /// looks at which.
    var withoutImage: LinkCard {
        var card = self
        card.image = nil
        return card
    }

    var preview: UrlPreview {
        UrlPreview(matchedUrl: link.absoluteString, title: title, description: detail, imageUrl: image)
    }

    /// The links a card can be of: the web's, not those that open in the app, nor what is code or hidden.
    static func links(in message: RenderedMessageBody) -> [URL] {
        guard !message.containsSpoilers else { return [] }
        return message.runs.compactMap { run in
            guard let link = run.link, run.mention == nil, !run.style.contains(.code), !run.block.code,
                ["http", "https"].contains(link.scheme?.lowercased()), link.host()?.lowercased() != "matrix.to"
            else { return nil }
            return link
        }
    }
}

/// The card of the link being written, which goes with the message.
@MainActor @Observable
final class LinkCardDraft {
    private(set) var card: LinkCard?
    /// The link the sender may ask for a card of, where it isn't made unasked.
    private(set) var offer: URL?
    /// The link the card is or would be of.
    @ObservationIgnored private var link: URL?
    /// Links that go without one: the sender took it off, or the message being edited has none.
    @ObservationIgnored private var bare: Set<URL> = []
    @ObservationIgnored private var making: Task<LinkCard?, Never>?
    @ObservationIgnored private let asks: @MainActor () -> Bool
    @ObservationIgnored private let make: @MainActor (_ link: URL, _ asked: Bool) async -> LinkCard?

    /// `asks` in an encrypted conversation, where making a card tells the sender's server the address. `make` learns
    /// whether the sender asked for this one.
    init(
        asks: @autoclosure @escaping @MainActor () -> Bool, editing message: ChatMessage? = nil,
        make: @escaping @MainActor (_ link: URL, _ asked: Bool) async -> LinkCard?
    ) {
        self.asks = asks
        self.make = make
        guard let message else { return }
        card = message.linkCard
        link = card?.link
        bare = Set(
            LinkCard.links(
                in: MessageBodyRenderer.shared.render(body: message.body, formattedBody: message.formattedBody)))
        if let link { bare.remove(link) }
    }

    /// Takes up what the composer has now.
    func follow(_ draft: String) {
        let links = draft.contains(".") ? Self.links(in: draft) : []
        // A card stays while its link does, whatever other links come before it.
        if let link, links.contains(link) { return }
        let next = links.first.flatMap { bare.contains($0) ? nil : $0 }
        guard next != link else { return }
        set(next)
        guard let next else { return }
        if asks() { offer = next } else { start(next, asked: false) }
    }

    /// Makes the card offered, if `draft` still has its link.
    func accept(in draft: String) {
        let shown = offer
        follow(draft)
        guard let offer, offer == shown else { return }
        self.offer = nil
        start(offer, asked: true)
    }

    func remove() {
        if let link { bare.insert(link) }
        set(nil)
    }

    /// The card to send with `draft`. One still being made holds the message up for `patience` at most.
    func card(for draft: String, patience: Duration = .seconds(1)) async -> LinkCard? {
        follow(draft)
        guard card == nil, let making else { return card }
        let (first, found) = AsyncStream.makeStream(of: LinkCard?.self)
        Task { found.yield(await making.value) }
        let limit = Task {
            try? await Task.sleep(for: patience)
            found.yield(nil)
        }
        defer { limit.cancel() }
        for await card in first { return card }
        return nil
    }

    /// The next message starts anew.
    func sent() {
        bare = []
        set(nil)
    }

    private func set(_ next: URL?) {
        link = next
        card = nil
        offer = nil
        making = nil
    }

    private func start(_ link: URL, asked: Bool) {
        let task = Task { await make(link, asked) }
        making = task
        Task {
            let made = await task.value
            guard self.link == link, making == task else { return }
            making = nil
            card = made
        }
    }

    private static func links(in draft: String) -> [URL] {
        let message = ComposerFormat.message(draft: draft)
        return LinkCard.links(
            in: MessageBodyRenderer.shared.render(body: message.body, formattedBody: message.html))
    }
}
