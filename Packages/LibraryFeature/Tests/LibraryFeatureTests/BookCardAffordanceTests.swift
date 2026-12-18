import Fixtures
import Models
import Testing
@testable import LibraryFeature

/// A book card has two controls, and each does exactly its own thing.
///
/// The card itself opens the book (a plain tap anywhere but the bookmark,
/// VoiceOver activation, and the menu's Open Book all go through
/// ``BookCardView/openBook()``). The bookmark saves or unsaves
/// (``BookCardView/bookmarkAction``) and never opens the book. The catalog-tap
/// fix widened the card's hit area to its whole row, so this is the guard that
/// the widening did not swallow the bookmark or turn it into a second way in.
///
/// What this suite does NOT prove, and what does: that a finger landing on the
/// bookmark reaches the bookmark rather than the card is gesture routing, which
/// a package test cannot drive. `IPadContextJourneyTests.testTappingACatalogCardOpensBookDetail`
/// taps the rendered bookmark and requires Book Detail NOT to appear, then taps
/// the card and requires it to appear.
@MainActor
@Suite("Book card — the bookmark saves, the card opens")
struct BookCardAffordanceTests {

    /// Counts what each closure the card was given actually received.
    @MainActor
    final class Spy {
        var saves = 0
        var opens = 0
    }

    private func card(_ spy: Spy, offersSave: Bool = true) throws -> BookCardView {
        let book = try #require(Fixtures.books.first, "the fixture catalog must not be empty")
        return BookCardView(
            book: book,
            isSaved: false,
            onSave: offersSave ? { spy.saves += 1 } : nil,
            onTap: { spy.opens += 1 }
        )
    }

    @Test("tapping the bookmark saves once and does not open the book")
    func bookmarkSavesWithoutOpening() throws {
        let spy = Spy()
        let view = try card(spy)

        let bookmark = try #require(view.bookmarkAction, "a card offered a save shows a bookmark")
        bookmark()

        #expect(spy.saves == 1)
        #expect(spy.opens == 0, "the bookmark must never push Book Detail")
    }

    @Test("the card's own action opens the book and does not save")
    func cardOpensWithoutSaving() throws {
        let spy = Spy()
        let view = try card(spy)

        view.openBook()

        #expect(spy.opens == 1)
        #expect(spy.saves == 0, "opening a book must not flip its saved state")
    }

    @Test("with no save offered there is no bookmark, rather than one that does nothing")
    func noSaveMeansNoBookmark() throws {
        let spy = Spy()
        let view = try card(spy, offersSave: false)

        #expect(view.bookmarkAction == nil)
        view.openBook()
        #expect(spy.opens == 1, "the card still opens the book without a bookmark")
        #expect(spy.saves == 0)
    }
}
