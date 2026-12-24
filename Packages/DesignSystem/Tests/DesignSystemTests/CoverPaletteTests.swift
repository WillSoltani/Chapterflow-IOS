import Foundation
import SwiftUI
import Testing
@testable import DesignSystem

/// The colours a generated cover takes when the server names none.
@Suite("Cover palette")
struct CoverPaletteTests {

    // MARK: - Stable choice

    /// Exact answers, not only equal ones: `Hasher` is seeded per launch, so a
    /// palette built on it would pass any test that asks twice in one process.
    @Test("a book's colour is fixed, on every launch and every device", arguments: [
        ("atomic-habits", "indigo"), ("deep-work", "olive"), ("thinking-fast-and-slow", "ochre"),
        ("antifragile", "umber"), ("seven-powers", "lagoon")
    ])
    func choiceIsPinned(bookId: String, name: String) {
        #expect(CFCoverPalette.tint(forBook: bookId).name == name)
    }

    @Test("a thousand books spread over all ten colours")
    func booksSpreadOverThePalette() {
        var counts: [String: Int] = [:]
        for index in 0..<1_000 { counts[CFCoverPalette.tint(forBook: "book-\(index)").name, default: 0] += 1 }
        #expect(counts.count == CFCoverPalette.tints.count)
        #expect(counts.values.allSatisfy { (60...140).contains($0) }, "\(counts)")
    }

    // MARK: - Which colour wins

    @Test("the server's colour wins; without a usable one the book's own colour is used")
    func serverColourWins() {
        let own = CFCoverPalette.tint(forBook: "deep-work").hex
        #expect(CFCoverPalette.hex(serverHex: "#1b4332", bookId: "deep-work") == "#1b4332")
        #expect(CFCoverPalette.hex(serverHex: "1B4332", bookId: "deep-work") == "#1B4332")
        for unusable in [nil, "", "#", "#FFF", "#GGGGGG", "+12345", "#12345678"] as [String?] {
            #expect(CFCoverPalette.hex(serverHex: unusable, bookId: "deep-work") == own, "\(unusable ?? "nil")")
        }
        #expect(CFCoverPalette.hex(serverHex: nil, bookId: nil) == nil)
        #expect(CFCoverPalette.color(serverHex: nil, bookId: nil) == nil)
        #expect(CFCoverPalette.color(serverHex: nil, bookId: "deep-work") == CFCoverPalette.tint(forBook: "deep-work").color)
    }

    // MARK: - The colours themselves

    /// 3:1 is the WCAG minimum for a shape against what is behind it. Both ends
    /// of the drawn gradient clear it, on the page of their own scheme.
    @Test("every colour stands out from the page in light and dark", arguments: CFCoverPalette.tints)
    func contrastAgainstThePage(tint: CFCoverTint) {
        let end = CFCoverPalette.gradientEndOpacity
        for (rgb, page) in [(tint.light, 1.0), (tint.dark, 0.0)] {
            let faded: [Double] = rgb.map { $0 * end + page * (1 - end) }
            #expect(Self.contrast(rgb, [page, page, page]) >= 3, "\(tint.name)")
            #expect(Self.contrast(faded, [page, page, page]) >= 3, "\(tint.name), faded end")
        }
        // A white placeholder glyph is drawn on the tile in search results.
        #expect(Self.contrast(tint.light, [1, 1, 1]) >= 3)
        #expect(Self.contrast(tint.dark, [1, 1, 1]) >= 3)
    }

    @Test("no two colours look alike, and none is vivid")
    func coloursAreDistinctAndMuted() {
        let tints = CFCoverPalette.tints
        #expect(Set(tints.map(\.name)).count == tints.count)
        for (index, first) in tints.enumerated() {
            for second in tints[(index + 1)...] {
                for (one, other) in [(first.light, second.light), (first.dark, second.dark)] {
                    let squares: [Double] = zip(one, other).map { pow($0 - $1, 2) }
                    let distance = squares.reduce(0, +).squareRoot()
                    #expect(distance >= 0.1, "\(first.name) and \(second.name): \(distance)")
                }
            }
            for rgb in [first.light, first.dark] {
                let spread = (rgb.max() ?? 0) - (rgb.min() ?? 0)
                #expect(spread <= 0.42, "\(first.name) is too vivid: \(spread)")
            }
        }
    }

    private static func contrast(_ one: [Double], _ other: [Double]) -> Double {
        func luminance(_ rgb: [Double]) -> Double {
            let linear: [Double] = rgb.map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (first, second) = (luminance(one), luminance(other))
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}
