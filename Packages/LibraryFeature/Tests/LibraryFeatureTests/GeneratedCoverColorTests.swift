import SwiftUI
import Testing
import DesignSystem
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
