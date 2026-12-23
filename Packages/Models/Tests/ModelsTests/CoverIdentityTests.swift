import Foundation
import Testing
@testable import Models

/// A cover knows its book, so a generated cover can be drawn in the same colour
/// wherever the book appears. The server never sends this inside `cover`.
@Suite("Cover identity")
struct CoverIdentityTests {

    @Test("a catalog item, a manifest, a search entry and a journey entry all name their cover's book")
    func everyCarrierNamesItsBook() throws {
        let decoder = JSONDecoder.chapterFlow
        // The deployed catalog shape: an emoji `icon`, no cover object, no colour.
        let item = try decoder.decode(BookCatalogItem.self, from: Data(#"{"id":"deep-work","title":"Deep Work","icon":"🎯"}"#.utf8))
        #expect(item.cover == Cover(emoji: "🎯", color: nil, bookId: "deep-work"))

        let manifest = try decoder.decode(
            BookManifest.self,
            from: Data(#"{"book":{"id":"deep-work","title":"Deep Work","icon":"🎯","chapters":[]}}"#.utf8)
        )
        #expect(manifest.cover == item.cover)

        let entry = SearchIndexBook(
            bookId: "deep-work", title: "Deep Work", author: "", categories: [], tags: [],
            cover: Cover(emoji: "🎯", color: nil), chapters: []
        )
        #expect(entry.cover == item.cover)

        let journey = JourneyBookEntry(
            bookId: "deep-work", title: nil, author: nil, cover: Cover(emoji: "🎯", color: nil), reason: nil, order: 1
        )
        #expect(journey.cover == item.cover)

        let decodedJourney = try decoder.decode(
            JourneyBookEntry.self,
            from: Data(#"{"bookId":"deep-work","order":1,"cover":{"emoji":"🎯"}}"#.utf8)
        )
        #expect(decodedJourney.cover == item.cover)
    }

    @Test("the identity is never written, and a cached item gets it back")
    func identityIsNotOnTheWire() throws {
        let cover = Cover(emoji: "🎯", color: "#1B4332", bookId: "deep-work")
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cover)) as? [String: String]
        #expect(object == ["emoji": "🎯", "color": "#1B4332"])

        let item = BookCatalogItem(
            bookId: "deep-work", title: "Deep Work", author: "", categories: [], tags: [],
            cover: Cover(emoji: "🎯", color: nil), variantFamily: .emh
        )
        let cached = try JSONDecoder.chapterFlow.decode(BookCatalogItem.self, from: JSONEncoder().encode(item))
        #expect(cached.cover?.bookId == "deep-work")
        #expect(cached == item)
    }
}
