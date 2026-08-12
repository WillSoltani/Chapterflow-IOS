import XCTest

/// Discover → Book Detail: the surface a journey crosses before it can read.
///
/// Split out of ``JourneyRobot`` so the reading surface and this one can grow
/// independently; the waiting and budget vocabulary they both use lives in
/// `JourneyRobot.swift`.
extension JourneyRobot {

    /// Filters the catalog down to one known title and opens it.
    ///
    /// Filtering rather than indexing is deliberate: it proves the tapped row is
    /// the requested book without depending on catalog order, and the negative
    /// assertion proves the filter actually ran.
    func openBookFromCatalog(
        titled title: String = JourneyRobot.bookTitle,
        excluding excluded: String = JourneyRobot.otherBookTitle,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        tap(app.tabBars.buttons["Library"], "the Library tab", file: file, line: line)
        waitUntil("the Library catalog to populate", file: file, line: line) {
            self.bookCard(titled: title).exists
        }

        let search = app.searchFields.firstMatch
        tap(search, "the catalog search field", file: file, line: line)
        search.typeText(String(title.prefix(6)))

        waitUntil("the catalog to filter down to \(title)", file: file, line: line) {
            self.bookCard(titled: title).exists && !self.bookCard(titled: excluded).exists
        }

        tap(bookCard(titled: title), "the \(title) card", file: file, line: line)
        waitUntil("Book Detail for \(title) to appear", file: file, line: line) {
            self.app.navigationBars[title].exists
        }
    }

    func bookCard(titled title: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", title)
        ).firstMatch
    }

    var detailPrimaryAction: XCUIElement {
        app.buttons["book-detail-primary-action"]
    }
}
