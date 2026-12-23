import AppKit
import MatrixRustSDK
import Testing

/// Like the SDK, its unique ID differs from the event ID and survives a local echo becoming remote.
final class FakeTimelineItem: TimelineItem, @unchecked Sendable {
    private let event: EventTimelineItem?
    private let virtual: VirtualTimelineItem?
    private let unique: String
    init(_ event: EventTimelineItem? = nil, virtual: VirtualTimelineItem? = nil, uniqueID: String? = nil) {
        self.event = event
        self.virtual = virtual
        unique = uniqueID ?? "item-" + UUID().uuidString
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func asEvent() -> EventTimelineItem? { event }
    override func asVirtual() -> VirtualTimelineItem? { virtual }
    override func uniqueId() -> TimelineUniqueId { TimelineUniqueId(id: unique) }
}

/// An encrypted file source; `key` stands in for the per-upload encryption key.
func encryptedSource(url: String = "mxc://example.org/media", key: String = "AAAAAAAAAAAAAAAAAAAAAA") throws
    -> MediaSource
{
    try MediaSource.fromJson(
        json: """
            {"file":{"url":"\(url)","key":{"kty":"oct","key_ops":["encrypt","decrypt"],"alg":"A256CTR","k":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","ext":true},"iv":"\(key)","hashes":{"sha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},"v":"v2"}}
            """)
}

func fileEvent(
    _ id: String, source: MediaSource?, sender: String = "@owner:example.org",
    filename: String = "report.txt", mimeType: String = "text/plain"
) -> EventTimelineItem {
    let kind: MsgLikeKind
    if let source {
        let file = FileMessageContent(
            filename: filename, caption: nil, formattedCaption: nil, source: source,
            info: FileInfo(mimetype: mimeType, size: 72, thumbnailInfo: nil, thumbnailSource: nil))
        kind = .message(
            content: MessageContent(msgType: .file(content: file), body: filename, isEdited: false, mentions: nil))
    } else {
        kind = .redacted
    }
    return EventTimelineItem(
        isRemote: true, eventOrTransactionId: .eventId(eventId: id), sender: sender, senderProfile: .unavailable,
        forwarder: nil, forwarderProfile: nil, isOwn: true, isEditable: true,
        content: .msgLike(content: MsgLikeContent(kind: kind, inReplyTo: nil, threadRoot: nil, threadSummary: nil)),
        reactions: [], eventTypeRaw: "m.room.message", timestamp: 1_000, localSendState: nil, editSendState: nil,
        redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil, canBeRepliedTo: true,
        lazyProvider: LazyTimelineItemProvider(noHandle: .init()))
}

/// A remote 2 s, 320×180 video named clip.mov, without a poster.
func videoEvent(_ id: String, source: MediaSource) -> EventTimelineItem {
    let video = VideoMessageContent(
        filename: "clip.mov", caption: nil, formattedCaption: nil, source: source,
        info: VideoInfo(
            duration: 2, height: 180, width: 320, mimetype: "video/quicktime", size: 10_000, thumbnailInfo: nil,
            thumbnailSource: nil, blurhash: nil))
    return EventTimelineItem(
        isRemote: true, eventOrTransactionId: .eventId(eventId: id), sender: "@alice:example.org",
        senderProfile: .unavailable, forwarder: nil, forwarderProfile: nil, isOwn: false, isEditable: false,
        content: .msgLike(
            content: MsgLikeContent(
                kind: .message(
                    content: MessageContent(
                        msgType: .video(content: video), body: "clip.mov", isEdited: false, mentions: nil)),
                inReplyTo: nil, threadRoot: nil, threadSummary: nil)),
        reactions: [], eventTypeRaw: "m.room.message", timestamp: 1_000, localSendState: nil, editSendState: nil,
        redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil, canBeRepliedTo: true,
        lazyProvider: LazyTimelineItemProvider(noHandle: .init()))
}

/// A 160×90 PNG.
func pngData() throws -> Data {
    let image = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 90, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    return try #require(image.representation(using: .png, properties: [:]))
}

/// A remote image, or with `sending` the reader's own local echo of it, whose `id` is then its transaction ID.
func imageEvent(
    _ id: String, width: UInt64?, height: UInt64?, mime: String = "image/png", url: String? = nil,
    sending: Bool = false
) throws -> EventTimelineItem {
    let image = ImageMessageContent(
        filename: "photo.png", caption: nil, formattedCaption: nil,
        source: try MediaSource.fromUrl(url: url ?? "mxc://example.org/\(id.dropFirst())"),
        info: ImageInfo(
            height: height, width: width, mimetype: mime, size: 1_000, thumbnailInfo: nil, thumbnailSource: nil,
            blurhash: nil, isAnimated: nil))
    return EventTimelineItem(
        isRemote: !sending, eventOrTransactionId: sending ? .transactionId(transactionId: id) : .eventId(eventId: id),
        sender: "@alice:example.org", senderProfile: .unavailable, forwarder: nil, forwarderProfile: nil,
        isOwn: sending, isEditable: sending,
        content: .msgLike(
            content: MsgLikeContent(
                kind: .message(
                    content: MessageContent(
                        msgType: .image(content: image), body: "photo.png", isEdited: false, mentions: nil)),
                inReplyTo: nil, threadRoot: nil, threadSummary: nil)),
        reactions: [], eventTypeRaw: "m.room.message", timestamp: 1_000,
        localSendState: sending ? .notSentYet(progress: nil) : nil, editSendState: nil,
        redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil, canBeRepliedTo: true,
        lazyProvider: LazyTimelineItemProvider(noHandle: .init()))
}

/// The message a reply quotes, as the SDK details it.
final class ReplyDetails: InReplyToDetails, @unchecked Sendable {
    let identifier: String
    let details: EmbeddedEventDetails
    let reads = Recorder<Void>()
    init(id: String, details: EmbeddedEventDetails) {
        identifier = id
        self.details = details
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("fake only") }
    override func eventId() -> String { identifier }
    override func event() -> EmbeddedEventDetails {
        reads.append(())
        return details
    }
}

func textEvent(
    _ id: String, body: String, formatted: String? = nil, sender: String = "@alice:example.org", edited: Bool = false,
    redacted: Bool = false, locked: Bool = false, timestamp: UInt64 = 1_000, replyTo: InReplyToDetails? = nil,
    thread: String? = nil
) -> EventTimelineItem {
    let kind: MsgLikeKind =
        redacted
        ? .redacted
        : locked
            ? .unableToDecrypt(msg: .megolmV1AesSha2(sessionId: "s", cause: .unknown))
            : .message(
                content: MessageContent(
                    msgType: .text(
                        content: TextMessageContent(
                            body: body, formatted: formatted.map { FormattedBody(format: .html, body: $0) })),
                    body: body,
                    isEdited: edited,
                    mentions: nil))
    return EventTimelineItem(
        isRemote: true, eventOrTransactionId: .eventId(eventId: id), sender: sender, senderProfile: .unavailable,
        forwarder: nil, forwarderProfile: nil, isOwn: false, isEditable: false,
        content: .msgLike(
            content: MsgLikeContent(kind: kind, inReplyTo: replyTo, threadRoot: thread, threadSummary: nil)),
        reactions: [], eventTypeRaw: "m.room.message", timestamp: timestamp, localSendState: nil, editSendState: nil,
        redactionSendState: nil, localCreatedAt: nil, readReceipts: [:], origin: nil, canBeRepliedTo: true,
        lazyProvider: LazyTimelineItemProvider(noHandle: .init()))
}
