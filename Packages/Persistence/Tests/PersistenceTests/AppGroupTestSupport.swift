import Foundation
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
        writer = SharedStateWriter(suiteName: suiteName, debounceInterval: 0)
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

    var outbox: ExtensionOutbox { ExtensionOutbox(suiteName: suiteName) }

    func url(_ name: String) -> URL { containerRoot.appending(path: name) }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path(percentEncoded: false))
    }

    func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: containerRoot)
    }
}
