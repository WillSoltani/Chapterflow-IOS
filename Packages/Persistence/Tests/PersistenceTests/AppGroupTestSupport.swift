import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - WidgetRefreshSpy

/// Records that the erasure asked the system to re-render the widgets, and —
/// through ``onReload`` — what the App Group looked like at the moment it
/// asked. A reload that happens before the removals would re-render the
/// account's data, so the ORDER is the thing worth proving.
@MainActor
final class WidgetRefreshSpy: WidgetSurfaceRefreshing {
    private(set) var reloadCount = 0
    var onReload: (@MainActor () -> Void)?

    func reloadWidgetSurfaces() {
        reloadCount += 1
        onReload?()
    }
}

/// The account every App Group purge test erases.
///
/// One constant so a test that seeds a staged capture and a test that purges
/// are talking about the same account — which is now load-bearing: the purge
/// narrows the capture outbox to the rows stamped for THIS fingerprint and
/// leaves every other account's alone.
let erasedAccountSubject = "account-a"
let erasedAccountFingerprint = AccountFingerprint.of(accountSubject: erasedAccountSubject)

// MARK: - HermeticAppGroup

/// One App Group that belongs to a single test: its own `UserDefaults` suite,
/// its own container directory and its own publisher.
///
/// Every purge a test runs goes through one of these, so no test can reach the
/// developer's real `group.com.chapterflow` container — and so a test that
/// erases nothing cannot pass by accident, because the content it asserts on is
/// content it put there itself.
@MainActor
final class HermeticAppGroup {
    let suiteName: String
    let suite: UserDefaults
    let containerRoot: URL
    let writer: SharedStateWriter
    let widgets = WidgetRefreshSpy()

    init(_ label: String = #function) throws {
        let id = "\(label.prefix(while: { $0 != "(" }))-\(UUID().uuidString)"
        suiteName = "test.appgroup.\(id)"
        suite = try #require(UserDefaults(suiteName: suiteName))
        containerRoot = FileManager.default.temporaryDirectory
            .appending(path: "cf-appgroup-\(id)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: containerRoot,
            withIntermediateDirectories: true
        )
        writer = SharedStateWriter(
            suiteName: suiteName,
            debounceInterval: 0,
            artworkStore: WidgetArtworkStore(containerRoot: containerRoot)
        )
    }

    var purge: AppGroupAccountPurge {
        AppGroupAccountPurge(
            sharedState: writer,
            staging: suite,
            containerRoot: containerRoot,
            widgets: widgets
        )
    }

    var reader: SharedStateReader { SharedStateReader(suiteName: suiteName) }

    /// The staged-artwork slot this group's publisher writes through.
    var artwork: WidgetArtworkStore { WidgetArtworkStore(containerRoot: containerRoot) }

    var outbox: ExtensionOutbox { ExtensionOutbox(suiteName: suiteName) }

    func url(_ name: String) -> URL { containerRoot.appending(path: name) }

    /// The app-level store, opened the way bootstrap opens it: one live
    /// connection at `ChapterFlow.store` inside this group's container, held
    /// open for as long as the caller holds the returned controller.
    ///
    /// Placeholder bytes cannot catch what this exists for. A purge that
    /// unlinks a file nothing has open looks exactly like a purge that unlinks
    /// the database the app is running on — the difference only shows when a
    /// real connection is still there to keep reading and writing afterwards.
    func openSharedAppStore() throws -> PersistenceController {
        try PersistenceController.makeDefault(
            storage: .privateStore(url(AppGroupContainerPaths.sharedMainStore))
        )
    }

    /// The guest browse cache the way `LiveLibraryRepository` writes it: the
    /// catalog and the search index, keyed by neither account nor namespace.
    func seedGuestBrowseCache(in controller: PersistenceController) throws {
        let context = controller.mainContext
        context.insert(CachedKeyValue(key: "library.catalog.v1", value: "{\"books\":[]}"))
        context.insert(CachedKeyValue(key: "library.searchIndex.v1", value: "{\"entries\":[]}"))
        try context.save()
    }

    /// How many guest browse rows the shared store can still be read for.
    func guestBrowseRowCount(in controller: PersistenceController) throws -> Int {
        try controller.mainContext.fetchCount(
            FetchDescriptor<CachedKeyValue>(
                predicate: #Predicate { $0.key.starts(with: "library.") }
            )
        )
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path(percentEncoded: false))
    }

    func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: containerRoot)
    }
}
