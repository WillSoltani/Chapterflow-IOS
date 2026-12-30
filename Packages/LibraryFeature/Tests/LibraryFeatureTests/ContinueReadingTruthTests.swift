import Foundation
import Testing
import CoreKit
import Models
import Networking
import SwiftUI
@testable import LibraryFeature

/// Continue Reading keeps every book the server reports and never draws a
/// chapter total nobody measured (CR1-thin-feature-correctness-12).
@Suite("Continue Reading — every row, and no made-up totals")
@MainActor
struct ContinueReadingTruthTests {

    /// One row of the deployed `GET /book/me/progress` body, copied from
    /// `~/cf-wt/backend-ref/app/app/api/book/me/progress/route.ts:40-53`
    /// (`{ summary, books: [{ bookId, pinnedBookVersion, currentChapterNumber,
    /// unlockedThroughChapterNumber, completedChapters, bestScoreByChapter,
    /// lastOpenedAt, lastActiveAt, updatedAt }] }`). There is no `totalChapters`.
    static let deployedProgressJSON = Data("""
    {
      "summary": {"booksStarted": 2, "chaptersCompleted": 1},
      "books": [
        {
          "bookId": "b-unlisted",
          "pinnedBookVersion": 3,
          "currentChapterNumber": 3,
          "unlockedThroughChapterNumber": 3,
          "completedChapters": [1, 2],
          "bestScoreByChapter": {"1": 90, "2": 80},
          "lastOpenedAt": "2026-09-20T10:00:00.000Z",
          "lastActiveAt": "2026-09-20T10:05:00.000Z",
          "updatedAt": "2026-09-20T10:05:00.000Z"
        },
        {
          "bookId": "b-listed",
          "pinnedBookVersion": 1,
          "currentChapterNumber": 1,
          "unlockedThroughChapterNumber": 1,
          "completedChapters": [],
          "bestScoreByChapter": {},
          "lastOpenedAt": "2026-09-18T10:00:00.000Z",
          "lastActiveAt": "2026-09-18T10:00:00.000Z",
          "updatedAt": "2026-09-18T10:00:00.000Z"
        }
      ]
    }
    """.utf8)

    static func deployedProgress() throws -> ProgressOverviewResponse {
        try JSONCoding.decoder.decode(ProgressOverviewResponse.self, from: deployedProgressJSON)
    }

    static let listedBook = BookCatalogItem(
        bookId: "b-listed", title: "Listed Book", author: "A. Author",
        categories: ["Focus"], tags: [], cover: nil, variantFamily: .emh
    )

    // MARK: - M. Unmatched rows are kept

    @Test("a progress row with no catalog match still yields a Continue Reading item that opens its bookId")
    func unmatchedRowIsKept() async throws {
        let repo = FakeLibraryRepository(catalog: [Self.listedBook], progress: try Self.deployedProgress())
        let model = HomeModel(repository: repo)

        await model.fetch()

        let ids = model.continueReadingBooks.map(\.book.bookId)
        #expect(ids == ["b-unlisted", "b-listed"], "every server row appears, most recent first: \(ids)")
        let unlisted = try #require(model.continueReadingBooks.first { $0.book.bookId == "b-unlisted" })
        #expect(unlisted.book.isUntitled, "a book the catalog does not list gets no invented title")
        #expect(unlisted.book.author.isEmpty)
        #expect(unlisted.progress.currentChapterNumber == 3)
        #expect(model.orderedSections.first == .today)

        // The card opens that book: its tap hands back the row's own bookId.
        var opened: [String] = []
        let card = ContinueReadingCard(book: unlisted.book, progress: unlisted.progress) {
            opened.append(unlisted.book.bookId)
        }
        card.onTap()
        #expect(opened == ["b-unlisted"])
        #expect(card.accessibilityLabel == "Book in progress, chapter 3")
    }

    @Test("an untitled Continue Reading card draws the neutral label, never an empty title")
    func untitledCardDrawsNeutralTitle() throws {
        let row = try #require(try Self.deployedProgress().progress.first)
        let untitled = BookCatalogItem.progressOnly(bookId: row.bookId)
        #expect(untitled.isUntitled)

        let card = ContinueReadingCard(book: untitled, progress: row, onTap: {})
        // The visible title is the localized neutral label, the same key the
        // VoiceOver title resolves; the raw (empty) catalog title is never drawn.
        #expect(card.titleText == Text("Book in progress"))
        #expect(card.titleText != Text(untitled.title), "the empty catalog title must not be drawn")

        // A listed book still draws its own title.
        let listed = ContinueReadingCard(book: Self.listedBook, progress: row, onTap: {})
        #expect(listed.titleText == Text(Self.listedBook.title))
    }

    @Test("with no catalog at all, the reader's books still appear")
    func noCatalogStillShowsRows() async throws {
        let repo = FakeLibraryRepository(catalog: [], progress: try Self.deployedProgress())
        let model = HomeModel(repository: repo)

        await model.fetch()

        #expect(model.continueReadingBooks.map(\.book.bookId) == ["b-unlisted", "b-listed"])
    }

    // MARK: - N. Unknown totals are unknown

    @Test("a deployed progress row (progress/route.ts:40-53) decodes an unknown total, not a 0 total")
    func deployedRowTotalIsUnknown() throws {
        let row = try #require(try Self.deployedProgress().progress.first)

        #expect(row.knownTotalChapters == nil)
        #expect(row.knownTotalChapters(totalChapterHint: nil) == nil)
        #expect(row.knownTotalChapters(totalChapterHint: 0) == nil, "a catalog count of 0 is no total either")
        #expect(row.knownCompletionFraction(totalChapterHint: nil) == nil)
        #expect(row.knownTotalChapters(totalChapterHint: 8) == 8)
        #expect(row.knownCompletionFraction(totalChapterHint: 8) == 0.25)
    }

    @Test("the Continue Reading card over an unknown total: no ring, no 'of 0', no '0%'")
    func continueReadingCardUnknownTotal() throws {
        let row = try #require(try Self.deployedProgress().progress.last)
        let card = ContinueReadingCard(book: Self.listedBook, progress: row, onTap: {})

        #expect(card.ringFraction == nil, "an empty ring would be a measurement nobody made")
        #expect(!card.accessibilityLabel.contains("of 0"))
        #expect(!card.accessibilityLabel.contains("%"))
        #expect(card.accessibilityLabel == "Listed Book, chapter 1")
    }

    @Test("the book card over an unknown total shows the current chapter, not 'of 0'")
    func bookCardUnknownTotal() throws {
        let row = try #require(try Self.deployedProgress().progress.first)
        let card = BookCardView(book: Self.listedBook, progress: row)

        #expect(card.progressCaption(row) == .currentChapter(3))
        #expect(!card.accessibilityLabel.contains("of 0"))
        #expect(!card.accessibilityLabel.contains("0%"))
        #expect(card.accessibilityLabel == "Listed Book, by A. Author, chapter 3")
    }

    @Test("known totals render exactly as before")
    func knownTotalsUnchanged() {
        let row = ProgressOverviewItem(
            bookId: "b-listed", currentChapterNumber: 3, totalChapters: 10,
            completedChapterCount: 2, lastReadAt: nil
        )
        let continueCard = ContinueReadingCard(book: Self.listedBook, progress: row, onTap: {})
        #expect(continueCard.ringFraction == 0.2)
        #expect(continueCard.accessibilityLabel == "Listed Book, chapter 3 of 10, 20% complete")

        let bookCard = BookCardView(book: Self.listedBook, progress: row)
        #expect(bookCard.progressCaption(row) == .completedOfTotal(completed: 2, total: 10, fraction: 0.2))
        #expect(bookCard.accessibilityLabel == "Listed Book, by A. Author, 2 of 10 chapters complete")
    }

    @Test("a listed count below the finished chapters: the current chapter, no ring and no '2 of 1'")
    func disprovenCatalogCountIsNotDrawn() throws {
        let row = try #require(try Self.deployedProgress().progress.first)
        let book = BookCatalogItem(
            bookId: "b-unlisted", title: "New Book", author: "A. Author",
            categories: [], tags: [], cover: nil, variantFamily: .emh, chapterCount: 1
        )

        let card = ContinueReadingCard(book: book, progress: row, onTap: {})
        #expect(card.ringFraction == nil)
        #expect(card.accessibilityLabel == "New Book, chapter 3")
        #expect(BookCardView(book: book, progress: row).progressCaption(row) == .currentChapter(3))
    }

    @Test("a catalog chapterCount is a known total when the progress row has none")
    func catalogCountIsAKnownTotal() throws {
        let row = try #require(try Self.deployedProgress().progress.first)
        let counted = BookCatalogItem(
            bookId: "b-unlisted", title: "Counted", author: "C. Author",
            categories: [], tags: [], cover: nil, variantFamily: .emh, chapterCount: 8
        )
        let card = BookCardView(book: counted, progress: row)
        #expect(card.progressCaption(row) == .completedOfTotal(completed: 2, total: 8, fraction: 0.25))
        #expect(ContinueReadingCard(book: counted, progress: row, onTap: {}).accessibilityLabel
            == "Counted, chapter 3 of 8, 25% complete")
    }
}
