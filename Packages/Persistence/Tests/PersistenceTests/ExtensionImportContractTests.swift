import Foundation
import Testing
@testable import Persistence

// MARK: - ExtensionImportContractTests

/// The half of the extension contract that lives in the app: a staged capture
/// is IMPORTED, and only then cleared.
///
/// WP-EXT-01 made the extension's "Saved" truthful — the row is in
/// `extension.outbox` and a re-read found it there. That is where the capture
/// stops today. `AppModel.drainExtensionOutbox()` reads the rows, logs that it
/// is keeping them, and returns; nothing in the app turns a row into anything
/// the reader can open, and nothing removes one. A capture is durable and
/// invisible, which is not the same as saved.
///
/// The guards below are the source-level half of the proof (the app has an
/// importer at all, and the read/remove seam it needs exists); the behavioural
/// half lives in `ExtensionOutboxImportTests` and in AppFeature's
/// `ExtensionCaptureImportTests`.
@Suite("Extension import contract")
struct ExtensionImportContractTests {

    private static let consumer =
        "Packages/AppFeature/Sources/AppFeature/AppModel+Extensions.swift"

    /// The single production consumer of `extension.outbox` must import.
    ///
    /// RED PROOF (WP-EXT-02): at base this fails on the first expectation. The
    /// only consumer holds the rows for attribution and places nothing, so a
    /// capture never reaches a destination.
    @Test("the app's outbox consumer imports rows rather than only holding them")
    func theAppHasAnImporter() throws {
        let source = try AppGroupSurfaceGuardTests.source(at: Self.consumer)
        #expect(
            !source.contains("preserving for account attribution"),
            """
            The only production consumer of extension.outbox still merely holds \
            every staged row. A capture the extension reported saved never \
            reaches a note, a link or an Ask query.
            """
        )
        #expect(
            source.contains("importStagedCaptures"),
            "The app has no call that imports a staged capture."
        )
    }

    /// Clearing is per-row and happens after the import commits.
    ///
    /// RED PROOF (WP-EXT-02): at base `ExtensionOutbox` offers `clear()` only —
    /// all rows at once, with no way to remove the one row whose import
    /// committed and leave the rest. A drain built on it either discards
    /// captures it never imported or keeps re-importing ones it did.
    @Test("the outbox can drop exactly the row whose import committed")
    func theOutboxRemovesOneRowAtATime() throws {
        let seam = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/ExtensionOutbox.swift"
        )
        #expect(
            seam.contains("func removeImported("),
            "ExtensionOutbox can only clear everything; a per-row removal seam is missing."
        )
    }
}
