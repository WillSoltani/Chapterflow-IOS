import Testing
import Foundation
@testable import Models

// MARK: - GET /book/search-index: the deployed document array
//
// The deployed route (`app/app/api/book/search-index/route.ts:13-48`) streams the
// stored index verbatim: a BARE ARRAY of `SearchDocument`
// (`lib/search-types.ts:2-14`). The publish step writes it in
// `app/app/api/book/admin/books/[bookId]/versions/[version]/publish/search-index-builder.ts:58-168`:
// per book one `type:"book"` document (:62-71), then per chapter one
// `type:"chapter"` document (:118-129) carrying `chapterNumber` and
// `chapterTitle` but NO `chapterId`, followed by that chapter's
// `type:"takeaway"` (:138-149) and `type:"example"` (:158-169) documents.
//
// `Resources/prod_search_index_documents.json` is built from those lines: two
// books, each with a book document, two chapter documents, and takeaway/example
// documents interleaved exactly as the builder emits them (ids included, since
// `takeaway:`/`example:` ids use the running `documents.length`).
//
// `RealContractTests` keeps pinning the committed prod capture, which holds only
// `book` documents; this suite pins the chapter-bearing shape the builder writes.

private func documentsFixture() throws -> Data {
    guard let url = Bundle.module.url(
        forResource: "prod_search_index_documents", withExtension: "json", subdirectory: "Resources")
    else {
        throw NSError(
            domain: "SearchIndexDocumentGroupingTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Missing prod_search_index_documents.json"])
    }
    return try Data(contentsOf: url)
}

private func rawDocuments(_ data: Data) throws -> [[String: Any]] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
}

private func decode(_ data: Data) throws -> SearchIndexResponse {
    try JSONDecoder.chapterFlow.decode(SearchIndexResponse.self, from: data)
}

@Suite("GET /book/search-index — the deployed document array groups by book")
struct SearchIndexDocumentGroupingTests {

    @Test("one SearchIndexBook per distinct bookId, in first-seen order")
    func oneRowPerBook() throws {
        let data = try documentsFixture()
        let raw = try rawDocuments(data)
        let distinctBookIds = NSOrderedSet(array: raw.compactMap { $0["bookId"] as? String })
        #expect(raw.count == 11, "the fixture is the builder's interleaved document list")

        let response = try decode(data)

        #expect(response.books.map(\.bookId) == distinctBookIds.array as? [String])
        #expect(response.books.map(\.bookId) == ["atomic-habits", "deep-work"])
        let atomic = try #require(response.books.first)
        #expect(atomic.title == "Atomic Habits")
        #expect(atomic.author == "James Clear")
        #expect(atomic.tags == ["habits"])
        #expect(atomic.categories == ["Productivity"])
    }

    @Test("chapter documents fold into chapters: number = chapterNumber, title = chapterTitle")
    func chapterDocumentsFold() throws {
        let response = try decode(try documentsFixture())
        let atomic = try #require(response.books.first { $0.bookId == "atomic-habits" })
        #expect(atomic.chapters.map(\.number) == [1, 2])
        #expect(atomic.chapters.map(\.title) == [
            "The Surprising Power of Atomic Habits",
            "How Your Habits Shape Your Identity",
        ])
        let deep = try #require(response.books.first { $0.bookId == "deep-work" })
        #expect(deep.chapters.map(\.number) == [1, 2])
        #expect(deep.chapters.map(\.title) == ["Deep Work Is Valuable", "Deep Work Is Rare"])
    }

    @Test("chapters are ordered by number whatever order the documents arrive in")
    func chaptersOrderedByNumber() throws {
        let raw = try rawDocuments(try documentsFixture())
        let reversed = try JSONSerialization.data(withJSONObject: Array(raw.reversed()))

        let response = try decode(reversed)

        #expect(Set(response.books.map(\.bookId)) == ["atomic-habits", "deep-work"])
        #expect(response.books.count == 2)
        for book in response.books {
            #expect(book.chapters.map(\.number) == [1, 2], "\(book.bookId) chapters out of order")
        }
    }

    @Test("takeaway and example documents never create a book row or a chapter")
    func takeawaysAndExamplesCreateNothing() throws {
        let raw = try rawDocuments(try documentsFixture())
        let extrasOnly = raw.filter { ($0["type"] as? String).map { ["takeaway", "example"].contains($0) } ?? false }
        #expect(extrasOnly.count == 5)

        let onlyExtras = try decode(try JSONSerialization.data(withJSONObject: extrasOnly))
        #expect(onlyExtras.books.isEmpty, "a takeaway/example document created a book row")

        let full = try decode(try documentsFixture())
        #expect(full.books.flatMap(\.chapters).count == 4, "a takeaway/example document became a chapter")
    }

    @Test("a document of an unknown type is ignored without failing the decode")
    func unknownTypeIgnored() throws {
        var raw = try rawDocuments(try documentsFixture())
        raw.insert([
            "id": "quote:atomic-habits:1:0", "type": "quote", "bookId": "a-new-book",
            "bookTitle": "Not A Row", "author": "Nobody", "text": "…", "tags": [], "categories": [],
        ], at: 3)
        raw.append(["type": 42, "bookId": ["not", "a", "string"]])

        let response = try decode(try JSONSerialization.data(withJSONObject: raw))

        #expect(response.books.map(\.bookId) == ["atomic-habits", "deep-work"])
        #expect(response.books.flatMap(\.chapters).count == 4)
    }

    @Test("chapter ids are unique across books although the documents carry no chapterId")
    func chapterIdsUniqueAcrossBooks() throws {
        let raw = try rawDocuments(try documentsFixture())
        #expect(raw.allSatisfy { $0["chapterId"] == nil }, "the builder never sets chapterId")

        let response = try decode(try documentsFixture())
        let ids = response.books.flatMap(\.chapters).map(\.chapterId)
        #expect(ids.count == 4)
        #expect(Set(ids).count == ids.count, "chapter ids collide across books: \(ids)")
        for book in response.books {
            for chapter in book.chapters {
                #expect(chapter.chapterId.contains(book.bookId), "\(chapter.chapterId) omits its bookId")
            }
        }
    }

    @Test("the grouped result round-trips through the canonical {books:[…]} envelope")
    func canonicalRoundTrip() throws {
        let grouped = try decode(try documentsFixture())

        let encoded = try JSONEncoder().encode(grouped)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["books"] is [Any], "encoding is not the canonical envelope")

        let again = try decode(encoded)
        #expect(again.books.map(\.bookId) == grouped.books.map(\.bookId))
        #expect(again.books.map(\.title) == grouped.books.map(\.title))
        #expect(again.books.map { $0.chapters.map(\.chapterId) } == grouped.books.map { $0.chapters.map(\.chapterId) })
        #expect(again.books.map { $0.chapters.map(\.number) } == grouped.books.map { $0.chapters.map(\.number) })
        #expect(again.books.map { $0.chapters.map(\.title) } == grouped.books.map { $0.chapters.map(\.title) })
    }

    @Test("a chapter-title search over the decoded index finds the chapter and names its book and number")
    func chapterTitleIsSearchable() throws {
        let response = try decode(try documentsFixture())
        let hits = response.books.flatMap { book in
            book.chapters
                .filter { $0.title.localizedCaseInsensitiveContains("identity") }
                .map { (book.bookId, $0.number) }
        }
        #expect(hits.count == 1)
        #expect(hits.first?.0 == "atomic-habits")
        #expect(hits.first?.1 == 2)
    }
}
