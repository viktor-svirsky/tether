import CoreGraphics
import Foundation

/// A text's contrast read from its pixels, for the contrast failures the system audit gets wrong
/// (see `TetherUITestCase.audit`). Colours are 0xRRGGBB.
enum ContrastReading {
    /// WCAG's contrast ratio of two colours.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ c: UInt32) -> Double {
            func channel(_ v: UInt32) -> Double {
                let s = Double(v & 0xFF) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(c >> 16) + 0.7152 * channel(c >> 8) + 0.0722 * channel(c)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// A colour this close to the background is a decoration, not text: the dot grid's dots read 1.2:1
    /// on light paper and 1.27:1 on dark, and the card's shadow less.
    static let decorationBelow = 1.3

    /// The weakest contrast between the background and a colour the text is drawn in, or nil when
    /// nothing is. The commonest colour is the background. A colour the text is drawn in fills the
    /// inside of its strokes: at least 3 of its pixels have all four neighbours in that same colour.
    /// The in-between shades along a stroke's edges are one pixel thin, so they never count, however
    /// many there are, and a faint word counts whatever share of the image it covers.
    /// It can't read text whose strokes are under 3 pixels across, 1 point at 3x: a faint word that
    /// thin beside ink reads as the ink. That's ultraLight and thin up to 17 points, light at 13 and
    /// under, regular at 11, and narrow letters like "ill" at 13. Tether's smallest text, the 12 point
    /// monospaced capitals, is thick enough, and its light weight is only in large ink titles.
    static func weakestText(_ px: [UInt32], width w: Int, height h: Int) -> Double? {
        guard w >= 3, h >= 3, px.count == w * h else { return nil }
        var counts: [UInt32: Int] = [:]
        for c in px { counts[c, default: 0] += 1 }
        guard let background = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        var filled: [UInt32: Int] = [:]
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x, c = px[i]
                guard c != background, px[i - 1] == c, px[i + 1] == c, px[i - w] == c, px[i + w] == c else { continue }
                filled[c, default: 0] += 1
            }
        }
        return filled.filter { $0.value >= 3 }.keys
            .map { contrast($0, background) }
            .filter { $0 >= decorationBelow }
            .min()
    }

    /// The image's pixels as 0xRRGGBB in sRGB, row by row.
    static func pixels(_ image: CGImage) -> [UInt32]? {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Void? = bytes.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        guard drawn != nil else { return nil }
        return stride(from: 0, to: bytes.count, by: 4).map {
            UInt32(bytes[$0]) << 16 | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2])
        }
    }
}
