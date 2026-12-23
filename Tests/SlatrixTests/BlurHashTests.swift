import CoreGraphics
import Foundation
import ImageIO
import MatrixRustSDK
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import Slatrix

struct BlurHashTests {
    /// The color of `image` at a point, as RGB bytes.
    private func color(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let one = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try #require(
            CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel.prefix(3).map(Int.init)
    }

    // The expected colors were worked out apart from this code, from the published algorithm.
    // capability: message.image
    @Test(
        "A hash gives its picture's colors where they were",
        arguments: [
            ("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 0, 0, [0x87, 0xA4, 0xB1]),
            ("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 31, 0, [0x89, 0xA6, 0xB5]),
            ("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 0, 31, [0x88, 0x90, 0x93]),
            ("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 16, 16, [0x9E, 0x7D, 0x6C]),
            ("00TI:j", 9, 9, [0xFF, 0, 0]),
        ])
    func colors(hash: String, x: Int, y: Int, expected: [Int]) throws {
        let image = try #require(BlurHash.image(hash))
        let actual = try color(image, x, y)
        #expect(zip(actual, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(hash) at \(x),\(y) is \(actual)")
    }

    // The sender writes the hash, so anything that isn't exactly one leaves the plain placeholder.
    // capability: message.image
    @Test(
        "Anything but a whole hash is no picture",
        arguments: [
            "", "00TSU", "LEHV6nWB2yk8pyo0adR*.7kCMdn", "LEHV6nWB2yk8pyo0adR*.7kCMdnjj",
            "LEHV6nWB2yk8pyo0adR*.7kCMd\"j", "00~~~~", "100000~~", "~" + String(repeating: "0", count: 43),
            String(repeating: "L", count: 100_000),
        ])
    func refused(hash: String) { #expect(BlurHash.image(hash) == nil) }

    private func file(
        _ width: Int, _ height: Int, _ fills: [(CGRect, CGColor)], noise: Bool = false, in folder: TemporaryDirectory
    ) throws
        -> URL
    {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (rect, color) in fills {
            context.setFillColor(color)
            context.fill(rect)
        }
        if noise, let data = context.data {
            // The upper half, too varied to pack small.
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            var state: UInt32 = 7
            for index in 0..<height / 2 * context.bytesPerRow {
                state = state &* 1_664_525 &+ 1_013_904_223
                bytes[index] = index % 4 == 3 ? 0xFF : UInt8(state >> 24)
            }
        }
        let url = folder.url.appendingPathComponent("\(UUID().uuidString).png")
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        let image = try #require(context.makeImage())
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    // capability: message.image
    @Test("A picture is sent with its blurred colors, for others to see while it loads")
    @MainActor func sent() async throws {
        let folder = try TemporaryDirectory()
        let url = try file(
            600, 400,
            [
                (CGRect(x: 0, y: 0, width: 300, height: 400), CGColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 1)),
                (CGRect(x: 300, y: 0, width: 300, height: 400), CGColor(srgbRed: 0.1, green: 0.1, blue: 0.8, alpha: 1)),
            ], in: folder)
        guard case .image(let info, _) = try await MatrixService.scratch().attachment(at: url).kind else {
            Issue.record("Not sent as a picture")
            return
        }
        let blurred = try #require(info.blurhash.flatMap(BlurHash.image))
        let (left, right) = (try color(blurred, 2, 16), try color(blurred, 29, 16))
        #expect(left[0] > left[2] + 80 && right[2] > right[0] + 80, "Left \(left), right \(right)")
    }

    // Its blurred colors would show as a solid box and then vanish around the shape.
    @Test("A picture one can see through is sent without them, a large one too", arguments: [200, 1_200])
    @MainActor func seeThrough(side: Int) async throws {
        let folder = try TemporaryDirectory()
        let url = try file(
            side, side,
            [(CGRect(x: 50, y: 50, width: 100, height: 100), CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))],
            noise: side > 200, in: folder)
        guard case .image(let info, let thumbnail) = try await MatrixService.scratch().attachment(at: url).kind else {
            Issue.record("Not sent as a picture")
            return
        }
        #expect((thumbnail != nil) == (side > 200))
        #expect(info.blurhash == nil)
    }

    // A video's, as nothing here loads: a picture that can't be loaded says so instead.
    // capability: message.video
    @Test("A box shows its blurred colors until its picture loads")
    @MainActor func waiting() throws {
        let video = MessageAttachment(
            name: "demo.mp4", url: "mxc://example.org/demo", mimeType: "video/mp4", width: 400, height: 300,
            blurhash: "00TI:j")
        let message = ChatMessage(
            id: "$demo", roomID: "!room:example.org", senderID: "@alice:example.org", senderName: "Alice",
            body: "demo.mp4", timestamp: Date(timeIntervalSince1970: 1_800_000_000), kind: "m.video", attachment: video)
        let row = AttachmentView(matrix: .scratch(), message: message, attachment: video)
            .environmentObject(AppearanceStore()).environment(\.metrics, Metrics()).frame(width: 400)
        let image = try #require(ImageRenderer(content: row).cgImage)
        // Clear of the play button in the middle.
        let shown = try color(image, image.width / 4, image.height / 2)
        #expect(shown[0] > 240 && shown[1] < 15 && shown[2] < 15, "It shows \(shown)")
    }
}
