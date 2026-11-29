import UIKit
import XCTest

/// `ContrastReading` on text drawn here as the screen draws it: SF at 3x on paper, over the dot grid.
/// No app is launched. The cases are the ones a reading by colour share got wrong.
final class ContrastReadingTests: XCTestCase {
    private static let paper: UInt32 = 0xFAFAF7, dot: UInt32 = 0xE6E5DF, ink: UInt32 = 0x141413

    private func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// A text in its font and colour, with `kern` points between letters.
    private struct Run {
        let words: String, font: UIFont, colour: UInt32
        var kern: CGFloat = 0
    }

    /// The weakest text contrast in a row `width` points wide holding `runs`, each a text in a size and colour.
    private func reading(width: CGFloat = 200, background: UInt32 = paper, dots: UInt32? = dot,
                         _ runs: [(String, CGFloat, UInt32)]) throws -> Double? {
        try reading(width: width, background: background, dots: dots,
                    runs: runs.map { Run(words: $0.0, font: .systemFont(ofSize: $0.1), colour: $0.2) })
    }

    private func reading(width: CGFloat = 200, background: UInt32 = paper, dots: UInt32? = dot, runs: [Run]) throws -> Double? {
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
            for run in runs {
                text.append(NSAttributedString(string: run.words, attributes: [.font: run.font, .foregroundColor: color(run.colour), .kern: run.kern]))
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

    /// Tether's smallest text, `monoCaps`: 12 point monospaced capitals, 2 points apart. In the secondary
    /// colour it passes, and in a faint one beside ink it fails, in light and dark mode.
    func testTheSmallCapitalsReadInTheirOwnColour() throws {
        let caps = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let modes: [(name: String, paper: UInt32, dot: UInt32, ink: UInt32, secondary: UInt32, faint: UInt32)] = [
            ("light", Self.paper, Self.dot, Self.ink, 0x676661, 0xB0AFA9),
            ("dark", 0x0E0E0D, 0x262624, 0xF2F1EC, 0xA3A29C, 0x4A4945),
        ]
        for mode in modes {
            for words in ["STEP 2 OF 4", "PEAK 3.2 MBIT/S", "30 S", "THIS MONTH"] {
                let secondary = try XCTUnwrap(try reading(background: mode.paper, dots: mode.dot,
                                                          runs: [Run(words: words, font: caps, colour: mode.secondary, kern: 2)]))
                XCTAssertEqual(secondary, ContrastReading.contrast(mode.secondary, mode.paper), accuracy: 0.01, "\(words), \(mode.name)")
                let faint = try XCTUnwrap(try reading(width: 300, background: mode.paper, dots: mode.dot,
                                                      runs: [Run(words: "Step one ", font: .systemFont(ofSize: 17), colour: mode.ink),
                                                             Run(words: words, font: caps, colour: mode.faint, kern: 2)]))
                XCTAssertLessThan(faint, 4.5, "\(words) in a faint colour beside ink, \(mode.name)")
            }
        }
    }

    /// The dot grid alone isn't text.
    func testDotsAloneAreNoText() throws {
        XCTAssertNil(try reading([]))
    }
}
