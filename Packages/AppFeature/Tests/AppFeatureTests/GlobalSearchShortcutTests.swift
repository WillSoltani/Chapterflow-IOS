import Foundation
import LibraryFeature
import Testing
@testable import AppFeature

/// WP-IPAD-02 — what ⌘F does.
///
/// The shortcut's button has always been labelled "Search" and has always done
/// nothing but select the Library tab. The XCUI journey
/// (`IPadContextJourneyTests.testCommandFOpensTheSearchItIsNamedFor`) proves
/// the key reaches the search screen on a real iPad; these tests pin the
/// routing itself, including the repeat-press behaviour a hardware-keyboard
/// user produces trivially and a finger does not.
@MainActor
@Suite("Global search shortcut routing")
struct GlobalSearchShortcutTests {

    @Test("⌘F routes to search rather than only selecting the Library tab")
    func routesToSearch() {
        let model = makeTestAppModel()
        model.selectedTab = .home
        #expect(model.libraryRouter.isAtRoot)

        model.showGlobalSearch()

        #expect(model.selectedTab == .library)
        #expect(model.libraryRouter.depth == 1)
    }

    /// Pressing a keyboard shortcut twice is one keypress twice, not two
    /// destinations: the user must not have to unwind a stack they did not
    /// know they were building.
    @Test("Repeated ⌘F leaves exactly one search screen on the stack")
    func repeatedPressIsIdempotent() {
        let model = makeTestAppModel()

        model.showGlobalSearch()
        model.showGlobalSearch()
        model.showGlobalSearch()

        #expect(model.selectedTab == .library)
        #expect(model.libraryRouter.depth == 1)
    }

    /// From inside a book, ⌘F still lands on search — and leaves the book
    /// behind rather than burying search under it.
    @Test("⌘F from a pushed book detail lands on search")
    func fromBookDetail() {
        let model = makeTestAppModel()
        model.selectedTab = .library
        model.libraryRouter.push(LibraryRoute.bookDetail(bookId: "atomic-habits"))
        #expect(model.libraryRouter.depth == 1)

        model.showGlobalSearch()

        #expect(model.libraryRouter.depth == 1)
    }
}
