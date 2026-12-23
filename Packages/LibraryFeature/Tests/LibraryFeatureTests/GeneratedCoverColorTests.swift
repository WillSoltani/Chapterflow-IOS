import SwiftUI
import Testing
@testable import DesignSystem
import Models
@testable import LibraryFeature

/// The colour of a generated cover: the server's when it sends one, otherwise
/// the book's own colour from the palette, never one grey for every book.
@MainActor
@Suite("Generated cover colour")
struct GeneratedCoverColorTests {

    private static func item(_ bookId: String, color: String? = nil) -> BookCatalogItem {
        BookCatalogItem(
            bookId: bookId, title: bookId, author: "", categories: [], tags: [],
            cover: Cover(emoji: "🎯", color: color), variantFamily: .emh
        )
    }

    /// The live catalog shares one emoji between as many as thirteen books, so
    /// the emoji cannot tell them apart; the book can.
    @Test("books that share an emoji still get different colours")
    func sameEmojiDifferentBooks() {
        let ids = ["deep-work", "atomic-habits", "seven-powers", "antifragile", "blink", "grit"]
        let fills = Set(ids.map { BookCoverView.fill(for: Self.item($0).cover) })
        #expect(fills.count >= 4, "\(fills)")
        #expect(!fills.contains(.neutral))
    }

    @Test("a book's shelf cover, detail cover and search tile use one colour")
    func oneColourEverywhere() {
        let id = "deep-work"
        let tint = CFCoverPalette.tint(forBook: id)
        #expect(BookCoverView.fill(for: Self.item(id).cover) == .palette(tint))
        let manifest = BookManifest(
            bookId: id, title: id, author: "", categories: [], tags: [],
            cover: Cover(emoji: "📘", color: nil), variantFamily: .emh, chapters: []
        )
        #expect(BookCoverView.fill(for: manifest.cover) == .palette(tint))
        // The deployed search index sends no cover at all.
        let tile = CoverTilePalette.tile(forCoverHex: nil, bookId: id)
        #expect(tile.fill == tint.color)
        #expect(tile.glyph == .onDarkFill)
    }

    /// ``BookCoverView/fill(for:)`` only decides; this looks at what is painted.
    @Test("a cover without a server colour is painted in the book's own colour", arguments: ["deep-work", "grit", "mindset"])
    func paintedColour(bookId: String) throws {
        let painted = try Self.pixel(ofCover: Self.item(bookId).cover)
        let tint = CFCoverPalette.tint(forBook: bookId).light.map { $0 * 255 }
        for (channel, expected) in zip(painted, tint) {
            #expect(abs(channel - expected) < 14, "painted \(painted), the book's colour is \(tint)")
        }
        let neutral = try Self.pixel(ofCover: nil)
        #expect(zip(painted, neutral).contains { abs($0 - $1) > 40 }, "\(painted) is the neutral grey \(neutral)")
    }

    /// Red, green and blue (0…255) of a pixel at the cover's leading edge, near
    /// the top of the gradient and clear of the emoji, drawn on white.
    private static func pixel(ofCover cover: Cover?) throws -> [Double] {
        let renderer = ImageRenderer(
            content: BookCoverView(cover: cover, size: 100).environment(\.colorScheme, .light)
        )
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            // The image is drawn with its origin at the bottom: 12 pt down, 4 pt in.
            context.draw(image, in: CGRect(x: -4, y: 13 - image.height, width: image.width, height: image.height))
        }
        return rgba.prefix(3).map(Double.init)
    }

    @Test("the server's colour is used as sent; a cover of no known book stays neutral")
    func serverColourAndUnknownBook() {
        #expect(BookCoverView.fill(for: Self.item("deep-work", color: "#1B4332").cover) == .server(Color(hex: "#1B4332")))
        #expect(CoverTilePalette.tile(forCoverHex: "#FFD166", bookId: "deep-work").glyph == .onLightFill)
        #expect(BookCoverView.fill(for: nil) == .neutral)
        #expect(BookCoverView.fill(for: Cover(emoji: nil, color: nil)) == .neutral)
        // Without a book, the emoji is still better than one colour for all.
        #expect(BookCoverView.fill(for: Cover(emoji: "🎯", color: nil)) == .palette(CFCoverPalette.tint(forBook: "🎯")))
    }
}
