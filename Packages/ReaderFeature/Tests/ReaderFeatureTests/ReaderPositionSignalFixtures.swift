import SwiftUI
import Testing
import Foundation
import Models
import Persistence
@testable import ReaderFeature

// MARK: - Fixtures for the position-signal suites

/// The chapters, geometries and reflection walk ``ReaderPositionSignalTests``
/// and ``ReaderColumnObservationTests`` are both built on.
///
/// Extracted from `ReaderPositionSignalTests.swift` when the column-observation
/// guard was added: that file was 596 lines against a strict 600 ceiling, and
/// the ceiling is extracted against rather than raised. Nothing here changed
/// except the members losing `private`, which is what lets a second file in the
/// same test module reach them.
extension ReaderPositionSignalTests {

    // MARK: - Fixtures

    /// The reader's pager on an iPhone 17 Pro, in the window: full width, below
    /// the progress bar and the navigation bar.
    static let pager = CGRect(x: 0, y: 141.3, width: 402, height: 732.7)

    /// The `n`th page of that pager, laid out contiguously beside it. `0` is the
    /// page on screen, `1` the page still to the right, `-1` the page behind.
    static func page(_ index: CGFloat) -> CGRect {
        pager.offsetBy(dx: index * pager.width, dy: 0)
    }

    /// Three heading-delimited sections: 2, 3 and 3 blocks.
    static var sectionedBlocks: [ReaderBlock] {
        [
            .heading("Chapter", isChapterTitle: true),
            .paragraph("Opening paragraph."),
            .heading("Key Takeaways"),
            .bullet("One."),
            .bullet("Two."),
            .heading("Recap"),
            .paragraph("Recap paragraph."),
            .paragraph("Closing paragraph."),
        ]
    }

    @MainActor
    static func makeModel(_ name: String) throws -> ReaderControlsModel {
        let key = "test.readerposition.\(name)"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.removePersistentDomain(forName: key)
        let model = ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "b-atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults)
        )
        #expect(model.blocks.count > 1, "the fixture must have blocks to move between")
        return model
    }

    /// A reader that has finished loading its chapter, for reading the view tree
    /// the screen actually builds. Same construction as `ReaderViewMountingTests`.
    @MainActor
    static func loadedReader(_ suite: String) async -> ReaderModel {
        let model = ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            isConnected: { true }
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }
        // The model is being inspected, not lived in: stop the poll so nothing
        // moves under the tree being read.
        model.stopConnectivityWatch()
        return model
    }

    /// The first view of type `T` in `value`'s reflected tree, if any.
    ///
    /// Same walk as `ReaderViewMountingTests`: SwiftUI containers store the
    /// views they were built with, so a view that stops being mounted stops
    /// being findable.
    static func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        firstValue(type, in: value, depth: depth)
    }

    /// The first value of type `T` anywhere in `value`'s reflected tree.
    ///
    /// Not only views: a `.onChange(of:)` modifier stores the value it observes,
    /// so a distinctly-typed observed value is findable exactly when the screen
    /// is really observing it. The depth bound keeps a pathological structure
    /// from turning a failed search into a hang — the reader's tree is wide but
    /// shallow, and a modifier chain adds one level per modifier.
    static func firstValue<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 64 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstValue(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }
}
