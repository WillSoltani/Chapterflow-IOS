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
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tap(primaryTabControl("Library"), "the Library tab", file: file, line: line)
        waitUntil("the Library catalog to populate", file: file, line: line) {
            self.bookCard(titled: title).exists
        }

        let search = activatedCatalogSearchField(file: file, line: line)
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

    /// The catalog's search field, opening it first where this size class keeps
    /// it closed.
    ///
    /// `.searchable` is not one control: on iPhone the field is inline and
    /// already typeable, while at regular width — measured on iPad Pro 11-inch
    /// (M5) / iOS 26.5 — it is a **Search button in the navigation bar** and no
    /// field exists until that button is tapped. A journey that typed straight
    /// into `app.searchFields.firstMatch` was therefore waiting on a field the
    /// iPad had not been asked to show.
    ///
    /// The collapsed control is looked up inside the navigation bar rather than
    /// app-wide, so it cannot resolve to some other element that happens to be
    /// called Search.
    private func activatedCatalogSearchField(
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let field = app.searchFields.firstMatch
        if field.exists, field.isHittable { return field }
        let collapsed = app.navigationBars.buttons["Search"]
        if collapsed.exists {
            tap(collapsed, "the catalog's collapsed search control", file: file, line: line)
        }
        return app.searchFields.firstMatch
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
