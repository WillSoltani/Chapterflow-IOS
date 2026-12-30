import Foundation
import Testing
@testable import Models

/// The book list answers "1 chapter" for a published book its presentation index
/// does not hold yet (`resolveListChapterCount`, `library-catalog-index-core.ts`
/// at backend e5d7f734): a floor, not a count. An index that is older than the
/// book can also name fewer chapters than the reader has finished.
@Suite("Catalog chapter count — the server's placeholder is not a total")
struct CatalogChapterCountTests {

    private static func catalogBook(chapterCount: String) throws -> BookCatalogItem {
        let json = Data("""
        {"books":[{"id":"b","title":"T","author":"A","icon":"📘","category":"C","categories":["C"],
        "difficulty":"Medium","estimatedMinutes":24,"chapterCount":\(chapterCount),"synopsis":"S","tags":[],
        "variantFamily":"EMH","publishedVersion":1}]}
        """.utf8)
        return try #require(try JSONDecoder.chapterFlow.decode(CatalogResponse.self, from: json).books.first)
    }

    private static func row(completed: Int) -> ProgressOverviewItem {
        ProgressOverviewItem(
            bookId: "b", currentChapterNumber: completed + 1, totalChapters: 0,
            completedChapterCount: completed, lastReadAt: nil
        )
    }

    @Test("a listed count of 1 decodes as unknown, and stays unknown through the cache")
    func placeholderIsUnknown() throws {
        let book = try Self.catalogBook(chapterCount: "1")
        #expect(book.chapterCount == nil)
        let cached = try JSONDecoder.chapterFlow.decode(BookCatalogItem.self, from: JSONEncoder().encode(book))
        #expect(cached.chapterCount == nil)
    }

    @Test("a real count is kept", arguments: [2, 12, 96])
    func realCountIsKept(count: Int) throws {
        #expect(try Self.catalogBook(chapterCount: "\(count)").chapterCount == count)
    }

    @Test("a count below the chapters the reader finished is no total")
    func disprovenCountIsUnknown() {
        #expect(Self.row(completed: 8).knownTotalChapters(totalChapterHint: 6) == nil)
        #expect(Self.row(completed: 8).knownCompletionFraction(totalChapterHint: 6) == nil)
    }

    @Test("a finished book still shows all of its chapters")
    func finishedBookKeepsItsTotal() {
        // After the last chapter the server's cursor is one past the end.
        #expect(Self.row(completed: 6).knownTotalChapters(totalChapterHint: 6) == 6)
        #expect(Self.row(completed: 6).knownCompletionFraction(totalChapterHint: 6) == 1)
    }
}
