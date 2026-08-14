import Foundation
import LibraryFeature
import SwiftUI
import Testing
@testable import AppFeature

/// WP-IPAD-02 — what ⌘F does.
///
/// The shortcut's button has always been labelled "Search" and has always done
/// nothing but select the Library tab; `showGlobalSearch()` now routes to
/// search. These tests pin that routing — the tab, the destination on the
/// stack, and the repeat-press behaviour a hardware-keyboard user produces
/// trivially and a finger does not.
///
/// **They do not prove the key press, and right now there is no key.**
/// `IPadKeyboardShortcutsView` — the only thing that would bind ⌘F to this
/// action — is deliberately mounted nowhere, because mounting it publishes six
/// activatable duplicates of the tabs to VoiceOver on every iOS idiom
/// (docs/ios/IPAD-SUPPORT.md). So `showGlobalSearch()` currently has no
/// production caller, and the XCUI journey written for the key
/// (`IPadContextJourneyTests.testCommandFOpensTheSearchItIsNamedFor`) is
/// unconditionally skipped. What is checked here is the action itself, called
/// directly: the finished half, kept correct for when it can be bound again.
///
/// The destination is asserted by comparing the whole `NavigationPath`, not by
/// counting it: a depth of 1 is satisfied by pushing the notebook, a category
/// or a book detail just as well as by pushing search, and "⌘F opens search"
/// is the claim.
@MainActor
@Suite("Global search shortcut routing")
struct GlobalSearchShortcutTests {

    /// The stack a search press must leave behind: exactly one destination, and
    /// that destination is `LibraryRoute.globalSearch`.
    private var searchPath: NavigationPath {
        var path = NavigationPath()
        path.append(LibraryRoute.globalSearch)
        return path
    }

    @Test("⌘F routes to search rather than only selecting the Library tab")
    func routesToSearch() {
        let model = makeTestAppModel()
        model.selectedTab = .home
        #expect(model.libraryRouter.isAtRoot)

        model.showGlobalSearch()

        #expect(model.selectedTab == .library)
        #expect(model.libraryRouter.depth == 1)
        #expect(model.libraryRouter.path == searchPath)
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
        #expect(model.libraryRouter.path == searchPath)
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
        #expect(model.libraryRouter.path == searchPath)
    }

    /// The guard on the three assertions above: `NavigationPath` equality has
    /// to be able to tell two different one-deep Library stacks apart, or
    /// `path == searchPath` would be a spelling of `depth == 1` and would pass
    /// for a shortcut that opened the notebook.
    @Test("A one-deep stack holding a different route is not the search path")
    func pathEqualityDistinguishesDestinations() {
        let model = makeTestAppModel()
        model.libraryRouter.push(LibraryRoute.notebook)

        #expect(model.libraryRouter.depth == 1)
        #expect(model.libraryRouter.path != searchPath)
    }
}
