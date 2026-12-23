import CoreGraphics
import Foundation
import ImageIO

/// A picture's blurred colors, which its event carries, shown while it loads: https://blurha.sh.
enum BlurHash {
    /// The side of the square `image` gives, to stretch over the picture's box.
    private static let side = 32
    private static let digits = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~".utf8)

    /// Nil for anything but a whole hash, since the sender wrote it: at most 9 × 9 colors, and exactly as long as they
    /// take.
    static func image(_ hash: String) -> CGImage? {
        let text = Array(hash.utf8.prefix(4 + 2 * 9 * 9 + 1))
        let values = text.compactMap(digits.firstIndex(of:))
        guard text.count >= 6, values.count == text.count else { return nil }
        func number(_ range: Range<Int>) -> Int { values[range].reduce(0) { $0 * 83 + $1 } }
        let columns = values[0] % 9 + 1
        let rows = values[0] / 9 + 1
        guard rows <= 9, values.count == 4 + 2 * columns * rows else { return nil }
        let average = number(2..<6)
        let waves = (1..<columns * rows).map { number(4 + 2 * $0..<6 + 2 * $0) }
        guard average <= 0xFF_FFFF, waves.allSatisfy({ $0 < 19 * 19 * 19 }) else { return nil }
        let strongest = Float(values[1] + 1) / 166
        // Each color as linear red, green and blue: the average, then how far each wave strays from it.
        let colors =
            [[16, 8, 0].map { linear(average >> $0 & 0xFF) }]
            + waves.map { wave in
                [wave / 361, wave / 19 % 19, wave % 19].map {
                    let part = Float($0 - 9) / 9
                    return part * abs(part) * strongest
                }
            }
        let cosines = cosines(waves: 9, over: side)
        var pixels = [UInt8](repeating: 0xFF, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                for channel in 0..<3 {
                    var sum: Float = 0
                    for row in 0..<rows {
                        for column in 0..<columns {
                            sum += colors[row * columns + column][channel] * cosines[column][x] * cosines[row][y]
                        }
                    }
                    pixels[(y * side + x) * 4 + channel] = UInt8(encoded(sum))
                }
            }
        }
        return CGDataProvider(data: Data(pixels) as CFData).flatMap {
            CGImage(
                width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: $0, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// The hash of the picture at `url`; nil when it can't be read, or when one can see through it, since the blurred
    /// colors would fill its box and then vanish around its shape.
    static func of(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
            let picture = MediaImageDecoder.decodeStill(data, maxPixels: side)
        else { return nil }
        let (width, height) = (picture.width, picture.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, stride(from: 3, to: pixels.count, by: 4).allSatisfy({ pixels[$0] == 0xFF }) else { return nil }

        let (columns, rows) = width >= height ? (4, 3) : (3, 4)
        let (across, down) = (cosines(waves: columns, over: width), cosines(waves: rows, over: height))
        var colors: [[Float]] = []
        for row in 0..<rows {
            for column in 0..<columns {
                var sum: [Float] = [0, 0, 0]
                for y in 0..<height {
                    for x in 0..<width {
                        let share = across[column][x] * down[row][y]
                        let pixel = (y * width + x) * 4
                        for channel in 0..<3 { sum[channel] += share * linear(Int(pixels[pixel + channel])) }
                    }
                }
                let scale = (row + column == 0 ? 1 : 2) / Float(width * height)
                colors.append(sum.map { $0 * scale })
            }
        }
        let waves = colors.dropFirst()
        let range = min(82, max(0, Int(waves.joined().map(abs).max()! * 166 - 0.5)))
        let strongest = Float(range + 1) / 166
        func written(_ value: Int, _ length: Int) -> String {
            var (rest, text) = (value, [UInt8]())
            for _ in 0..<length {
                text.insert(digits[rest % 83], at: 0)
                rest /= 83
            }
            return String(decoding: text, as: UTF8.self)
        }
        return written(columns - 1 + (rows - 1) * 9, 1) + written(range, 1)
            + written(colors[0].reduce(0) { $0 << 8 | encoded($1) }, 4)
            + waves.map { wave in
                written(
                    wave.reduce(0) {
                        let part = $1 / strongest
                        let root = abs(part).squareRoot() * (part < 0 ? -1 : 1)
                        return $0 * 19 + min(18, max(0, Int((root * 9 + 9.5).rounded(.down))))
                    }, 2)
            }.joined()
    }

    private static func cosines(waves: Int, over length: Int) -> [[Float]] {
        (0..<waves).map { wave in
            (0..<length).map { Float(cos(Double.pi * Double(wave) * Double($0) / Double(length))) }
        }
    }

    private static func linear(_ value: Int) -> Float {
        let part = Float(value) / 255
        return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ value: Float) -> Int {
        let part = min(1, max(0, value))
        return Int(((part <= 0.0031308 ? part * 12.92 : 1.055 * pow(part, 1 / 2.4) - 0.055) * 255).rounded())
    }
}
