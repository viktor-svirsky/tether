import UIKit
import XCTest

/// `ContrastReading` on text drawn here as the screen draws it: SF at 3x on paper, over the dot grid.
/// No app is launched. The cases are the ones a reading by colour share got wrong.
final class ContrastReadingTests: XCTestCase {
    private static let paper: UInt32 = 0xFAFAF7, dot: UInt32 = 0xE6E5DF, ink: UInt32 = 0x141413

    private func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// The weakest text contrast in a row `width` points wide holding `runs`, each a text in a size and colour.
    private func reading(width: CGFloat = 200, background: UInt32 = paper, dots: UInt32? = dot,
                         _ runs: [(String, CGFloat, UInt32)]) throws -> Double? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.preferredRange = .standard
        let size = CGSize(width: width, height: 44)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color(background).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            if let dots {
                color(dots).setFill()
                for x in stride(from: CGFloat(8), to: width, by: 16) {
                    for y in stride(from: CGFloat(8), to: 44, by: 16) { context.cgContext.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)) }
                }
            }
            let text = NSMutableAttributedString()
            for (words, points, hex) in runs {
                text.append(NSAttributedString(string: words, attributes: [.font: UIFont.systemFont(ofSize: points), .foregroundColor: color(hex)]))
            }
            text.draw(at: CGPoint(x: 8, y: 10))
        }
        let cg = try XCTUnwrap(image.cgImage)
        return ContrastReading.weakestText(try XCTUnwrap(ContrastReading.pixels(cg)), width: cg.width, height: cg.height)
    }

    /// Ink type: its edge shades (one at 2.73:1 on 1.2% of the pixels for TETHER) don't count.
    func testInkTextReadsAsInkWhateverItsEdges() throws {
        for (words, points) in [("TETHER", CGFloat(17)), ("ILL", 17), ("EFTH", 13), ("Rename", 17)] {
            let ratio = try XCTUnwrap(try reading([(words, points, Self.ink)]), words)
            XCTAssertGreaterThan(ratio, 15, words)
        }
    }

    /// Secondary text (5.6:1) passes as itself.
    func testSecondaryTextReadsAsSecondary() throws {
        let ratio = try XCTUnwrap(try reading([("Not connected", 17, 0x676661)]))
        XCTAssertEqual(ratio, ContrastReading.contrast(0x676661, Self.paper), accuracy: 0.01)
    }

    /// A faint word next to ink fails, also one far fainter than 4.5:1 and one that's a small share of a wide row.
    func testAFaintWordFailsNextToInkOrAlone() throws {
        let optional = try XCTUnwrap(try reading([("Step one", 17, Self.ink), (" optional", 17, 0xB0AFA9)]))
        XCTAssertLessThan(optional, 4.5, "2.10:1 beside ink")
        let pale = try XCTUnwrap(try reading([("Done", 17, Self.ink), (" later", 17, 0xD9D8D2)]))
        XCTAssertLessThan(pale, 4.5, "1.37:1 beside ink")
        let alone = try XCTUnwrap(try reading(width: 372, [("off", 17, 0xB0AFA9)]))
        XCTAssertLessThan(alone, 4.5, "three faint letters in a whole row")
    }

    /// Dark mode: light ink on dark paper and its dots.
    func testDarkInkOnDarkPaper() throws {
        let ratio = try XCTUnwrap(try reading(background: 0x0E0E0D, dots: 0x262624, [("Devices", 17, 0xF2F1EC)]))
        XCTAssertGreaterThan(ratio, 15)
    }

    /// The dot grid alone isn't text.
    func testDotsAloneAreNoText() throws {
        XCTAssertNil(try reading([]))
    }
}
