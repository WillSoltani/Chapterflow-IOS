import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import SettingsFeature

// MARK: - Measured performance budgets (WP-PERF-01)
//
// The storage screens read the download inventory, and ONE inventory pass is
// not cheap: it re-derives every record from disk, which the LibraryFeature
// budget suite measured at ~40 ms for 12 books × 30 segments (two file-system
// probes per stored segment, plus a SwiftData fetch per book and a save).
//
// That cost is legitimate — the screen must not report bytes the device does
// not hold. Paying it TWICE for one screen load is not: the total is exactly
// the sum of the rows already listed, because a row is omitted only when it
// owns no bytes. Two passes also let the list and the total describe two
// different moments in time.
//
// Where that identity is actually PROVED
// --------------------------------------
// Not here. The double below answers both `storedDownloads` and
// `totalUsedBytes` from one in-memory array, so it can count passes but can
// never observe the two live methods disagreeing. The live pair
// (`DownloadManager.storedDownloads` / `DownloadManager.totalUsedBytes`) is
// pinned by `DownloadStorageTotalTests.listedDownloadsAccountForEveryStoredByte`
// in LibraryFeatureTests, which runs both against a real store holding a
// partial transfer and a byte-free failure.
//
// The budget below is a COUNT, not a duration, so it means the same thing on
// every machine and cannot be flaked by load.

@Suite("Performance budgets — settings storage reads")
struct SettingsPerfBudgetTests {

    @MainActor
    @Test("the downloads screen reads the inventory once per load")
    func downloadsScreenReadsInventoryOnce() async throws {
        let provider = CountingDownloadInfoProvider(books: [
            DownloadedBookInfo(bookId: "a", title: "A", totalBytes: 4_000, downloadedAt: .now),
            DownloadedBookInfo(
                bookId: "b", title: "B", totalBytes: 1_500, downloadedAt: nil, isComplete: false
            ),
            DownloadedBookInfo(bookId: "c", title: "C", totalBytes: 0, downloadedAt: nil, isComplete: false)
        ])
        let model = DownloadsSettingsModel(
            downloadInfo: provider,
            preferences: makePerfPreferences(),
            accountContext: try makePerfAccountContext()
        )

        await model.load()

        let passes = await provider.inventoryPassCount
        #expect(
            passes == 1,
            "the downloads screen made \(passes) inventory passes; each pass re-derives every record from disk"
        )
        // "c" holds no bytes, so it is not listed — and contributes nothing to
        // the total either. That is precisely why one pass is enough.
        #expect(model.books.map(\.bookId) == ["a", "b"])
        #expect(model.totalBytes == 5_500)
    }

    @MainActor
    @Test("the settings screen reads the inventory once per load")
    func settingsScreenReadsInventoryOnce() async throws {
        let provider = CountingDownloadInfoProvider(books: [
            DownloadedBookInfo(bookId: "a", title: "A", totalBytes: 4_000, downloadedAt: .now),
            DownloadedBookInfo(
                bookId: "b", title: "B", totalBytes: 1_500, downloadedAt: nil, isComplete: false
            )
        ])
        let model = SettingsModel(
            repository: PerfNoopSettingsRepository(),
            preferences: makePerfPreferences(),
            onSignOut: {},
            downloadInfoProvider: provider,
            accountContext: try makePerfAccountContext()
        )

        await model.load()

        let passes = await provider.inventoryPassCount
        #expect(passes == 1, "the settings screen made \(passes) inventory passes")
        #expect(model.downloadsInventory.rows?.map(\.bookId) == ["a", "b"])
        #expect(model.downloadsInventory.totalBytes == 5_500)
    }

    /// Deleting one download must not turn into a second full re-derivation
    /// either: the rows the screen already holds are the same verified numbers.
    @MainActor
    @Test("deleting one download reads the inventory at most once more")
    func deletingReadsInventoryAtMostOnceMore() async throws {
        let provider = CountingDownloadInfoProvider(books: [
            DownloadedBookInfo(bookId: "a", title: "A", totalBytes: 4_000, downloadedAt: .now),
            DownloadedBookInfo(bookId: "b", title: "B", totalBytes: 1_500, downloadedAt: .now)
        ])
        let model = DownloadsSettingsModel(
            downloadInfo: provider,
            preferences: makePerfPreferences(),
            accountContext: try makePerfAccountContext()
        )

        await model.load()
        await provider.resetCounts()
        await model.deleteBook(
            DownloadedBookInfo(bookId: "a", title: "A", totalBytes: 4_000, downloadedAt: .now)
        )

        let passes = await provider.inventoryPassCount
        #expect(passes <= 1)
        #expect(model.books.map(\.bookId) == ["b"])
    }
}

// MARK: - Doubles

/// Counts how many times a screen asks for a full inventory pass.
///
/// `storedDownloads` and `totalUsedBytes` each cost one complete on-disk
/// re-derivation in the live provider, so both increment the same counter.
///
/// It answers both from one array and therefore cannot detect the live methods
/// diverging — see the note at the top of this file for where that is proved.
private actor CountingDownloadInfoProvider: DownloadInfoProviding {
    private var books: [DownloadedBookInfo]
    private(set) var inventoryPassCount = 0

    init(books: [DownloadedBookInfo]) {
        self.books = books
    }

    func resetCounts() {
        inventoryPassCount = 0
    }

    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] {
        inventoryPassCount += 1
        return books.filter(\.isComplete)
    }

    func storedDownloads(userId: String) async -> [DownloadedBookInfo] {
        inventoryPassCount += 1
        return books.filter { $0.isComplete || $0.totalBytes > 0 }
    }

    func totalUsedBytes(userId: String) async -> Int64 {
        inventoryPassCount += 1
        return books.reduce(0) { $0 + $1.totalBytes }
    }

    func isDownloaded(bookId: String, userId: String) async -> Bool {
        inventoryPassCount += 1
        return books.contains { $0.bookId == bookId && $0.isComplete }
    }

    func deleteBookDownload(bookId: String, userId: String) async throws {
        books.removeAll { $0.bookId == bookId }
    }

    func deleteAllBookDownloads(userId: String) async throws {
        books = []
    }
}

private struct PerfNoopSettingsRepository: SettingsRepository {
    func getReadingSettings() async throws -> UserReadingSettings? { nil }
    func patchReadingSettings(_ patch: UserReadingSettings) async throws {}
    func exportData() async throws -> Data { Data() }
    func deactivateAccount() async throws {}
    func deleteAccount() async throws {}
}

// MARK: - Fixtures

@MainActor
private func makePerfPreferences() -> AppPreferences {
    let defaults = UserDefaults(suiteName: "perf.settings.\(UUID().uuidString)") ?? .standard
    return AppPreferences(defaults: defaults, keyPrefix: "perf.")
}

private func makePerfAccountContext() throws -> AccountContext {
    let identity = try #require(SessionIdentity(
        subject: "settings-perf-account",
        username: "settings-perf-reader",
        email: "settings-perf@example.test",
        source: .hermeticUITest
    ))
    let config = AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_ChapterFlowTests",
        cognitoClientID: "ChapterFlowSettingsTests1234567890",
        cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
    )
    guard case let .valid(validatedConfig) = config.validate() else {
        throw PerfSettingsSetupError.invalidConfiguration
    }
    return AccountContext(identity: identity, config: validatedConfig)
}

private enum PerfSettingsSetupError: Error {
    case invalidConfiguration
}
