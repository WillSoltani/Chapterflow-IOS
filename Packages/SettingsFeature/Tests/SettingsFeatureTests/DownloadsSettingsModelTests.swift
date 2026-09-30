import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import SettingsFeature

// MARK: - Storage screens say only what was measured (CL-024, CL-086, CL-087, CL-088, CL-089)
//
// The double below behaves like `DownloadManager` where it matters: its legacy
// reads collapse an unreadable inventory into "empty" and "0", exactly as the
// manager's do, so a screen that reached for them instead of the measured read
// would render "no downloads, 0 bytes" here too and fail.

@Suite("Downloads settings — measured, confirmed, honest")
@MainActor
struct DownloadsSettingsModelTests {

    private static let bookA = DownloadedBookInfo(bookId: "a", title: "A", totalBytes: 4_000, downloadedAt: .now)
    private static let bookB = DownloadedBookInfo(bookId: "b", title: "B", totalBytes: 1_500, downloadedAt: .now)

    // MARK: P. Delete honesty (CL-024)

    @Test("a delete that throws keeps its row, marks it, and the total is re-read")
    func failedDeleteKeepsRowAndShowsError() async throws {
        let provider = StubDownloadInventory(rows: [Self.bookA, Self.bookB], undeletable: ["a"])
        let model = try makeModel(provider)
        await model.load()

        await model.deleteBook(Self.bookA)

        #expect(model.books.map(\.bookId) == ["a", "b"], "a failed delete removed its row")
        #expect(model.failedDeletes == ["a"], "the failed row carries no error")
        #expect(model.totalBytes == 5_500)

        // A delete that works is confirmed by the re-read, not by editing the list.
        await model.deleteBook(Self.bookB)
        #expect(model.books.map(\.bookId) == ["a"])
        #expect(model.totalBytes == 4_000)
        #expect(await provider.reads == 3, "every delete must be followed by exactly one fresh read")
    }

    @Test("after Delete All the list and total come from a fresh read, never from assumption")
    func deleteAllRereadsMeasuredTotals() async throws {
        // One book cannot be deleted: the delete throws and its bytes remain.
        let stuck = try makeModel(StubDownloadInventory(rows: [Self.bookA, Self.bookB], undeletable: ["b"]))
        await stuck.load()
        stuck.requestDeleteAll()
        await stuck.confirmDeleteAll(try #require(stuck.pendingDeleteAll))

        #expect(stuck.books.map(\.bookId) == ["b"])
        #expect(stuck.totalBytes == 1_500, "the screen reported bytes freed that are still on the device")
        #expect(stuck.failedDeletes == ["b"])
        #expect(stuck.outcome == .deleteAllIncomplete(remaining: 1))

        // Everything deleted: "0" is shown because a read measured zero.
        let clean = try makeModel(StubDownloadInventory(rows: [Self.bookA, Self.bookB]))
        await clean.load()
        clean.requestDeleteAll()
        await clean.confirmDeleteAll(try #require(clean.pendingDeleteAll))
        #expect(clean.inventory == .measured([]))
        #expect(clean.totalBytes == 0)
        #expect(clean.outcome == .deletedAll(bookCount: 2, freedBytes: 5_500))

        // The delete ran but the read afterwards failed: nothing is claimed.
        let unreadable = StubDownloadInventory(rows: [Self.bookA, Self.bookB], unreadableAfterDelete: true)
        let blind = try makeModel(unreadable)
        await blind.load()
        blind.requestDeleteAll()
        await blind.confirmDeleteAll(try #require(blind.pendingDeleteAll))
        #expect(blind.inventory == .unavailable)
        #expect(blind.totalBytes == nil)
        #expect(blind.outcome == .deleteUnconfirmed)
    }

    // MARK: Q. Delete All asks first (CL-086)

    @Test("Delete All deletes nothing until confirmed, and names the measured count and size")
    func deleteAllRequiresConfirmation() async throws {
        let provider = StubDownloadInventory(rows: [Self.bookA, Self.bookB])
        let model = try makeModel(provider)
        await model.load()

        model.requestDeleteAll()
        #expect(await provider.deleteAllCalls == 0, "Delete All ran on the first tap")
        #expect(model.pendingDeleteAll == DeleteAllRequest(bookCount: 2, totalBytes: 5_500))
        #expect(model.isConfirmingDeleteAll)

        model.cancelDeleteAll()
        #expect(model.pendingDeleteAll == nil)
        #expect(await provider.deleteAllCalls == 0, "Cancel deleted")
        #expect(model.books.count == 2)

        // Dismissing the dialog any other way is also a cancel.
        model.requestDeleteAll()
        model.isConfirmingDeleteAll = false
        #expect(await provider.deleteAllCalls == 0)

        model.requestDeleteAll()
        await model.confirmDeleteAll(try #require(model.pendingDeleteAll))
        #expect(await provider.deleteAllCalls == 1)
        #expect(model.books.isEmpty)
    }

    // MARK: R. Changing the limit enforces it now (CL-087, CL-088)

    @Test("lowering the limit reclaims at once, re-reads, and names what it removed")
    func loweringLimitReclaimsImmediately() async throws {
        let provider = StubDownloadInventory(rows: [Self.bookA, Self.bookB], evictOnLimitChange: ["a"])
        let model = try makeModel(provider)
        await model.load()

        model.storageLimitGB = 1
        await model.limitChange?.value

        #expect(await provider.limitChecks == 1, "the new limit was not enforced")
        #expect(model.books.map(\.bookId) == ["b"], "the screen did not re-read after the eviction")
        #expect(model.totalBytes == 1_500)
        #expect(model.outcome == .limitEvicted(["A"]))
    }

    // MARK: T. Unreadable is never "no downloads, 0 bytes" (CL-089)

    @Test("an unreadable inventory is shown as unreadable, in one pass, on both screens")
    func unavailableInventoryNeverShowsZeroBytes() async throws {
        let provider = StubDownloadInventory(rows: [Self.bookA], readable: false)
        let model = try makeModel(provider)
        await model.load()

        #expect(model.inventory == .unavailable)
        #expect(model.totalBytes == nil, "an unread inventory was given a byte figure")
        #expect(model.books.isEmpty)
        #expect(await provider.reads == 1, "P-3: one inventory pass per screen load")

        // No provider at all measured nothing either.
        let orphan = DownloadsSettingsModel(
            downloadInfo: nil, preferences: makePreferences(), accountContext: try makeAccountContext()
        )
        await orphan.load()
        #expect(orphan.inventory == .unavailable)

        // The Settings row: unreadable, and "Try Again" reads again.
        let settings = SettingsModel(
            repository: DownloadsNoopSettingsRepository(),
            preferences: makePreferences(),
            onSignOut: {},
            downloadInfoProvider: provider,
            accountContext: try makeAccountContext()
        )
        await settings.load()
        #expect(settings.downloadsInventory == .unavailable)
        #expect(settings.downloadsInventory.totalBytes == nil)
        await provider.setReadable(true)
        await settings.reloadDownloads()
        #expect(settings.downloadsInventory.totalBytes == 4_000)
    }

    // MARK: - Fixtures

    private func makeModel(_ provider: StubDownloadInventory) throws -> DownloadsSettingsModel {
        DownloadsSettingsModel(
            downloadInfo: provider,
            preferences: makePreferences(),
            accountContext: try makeAccountContext()
        )
    }
}

// MARK: - Doubles

private enum StubDeleteError: Error {
    case stuck
}

/// An inventory with the manager's failure modes: deletes that throw, reads
/// that fail, and a limit that evicts.
private actor StubDownloadInventory: DownloadInfoProviding {
    private var rows: [DownloadedBookInfo]
    private var readable: Bool
    private let undeletable: Set<String>
    private let evictOnLimitChange: Set<String>
    private let unreadableAfterDelete: Bool
    private(set) var reads = 0
    private(set) var deleteAllCalls = 0
    private(set) var limitChecks = 0

    init(
        rows: [DownloadedBookInfo],
        readable: Bool = true,
        undeletable: Set<String> = [],
        evictOnLimitChange: Set<String> = [],
        unreadableAfterDelete: Bool = false
    ) {
        self.rows = rows
        self.readable = readable
        self.undeletable = undeletable
        self.evictOnLimitChange = evictOnLimitChange
        self.unreadableAfterDelete = unreadableAfterDelete
    }

    func setReadable(_ value: Bool) {
        readable = value
    }

    func readStoredDownloads(userId: String) async -> DownloadInventoryReading {
        reads += 1
        return readable ? .measured(rows) : .unavailable
    }

    // The legacy reads collapse "could not read" into empty and zero, as the
    // manager's do.
    func storedDownloads(userId: String) async -> [DownloadedBookInfo] {
        reads += 1
        return readable ? rows : []
    }

    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] {
        readable ? rows.filter(\.isComplete) : []
    }

    func totalUsedBytes(userId: String) async -> Int64 {
        readable ? rows.reduce(0) { $0 + $1.totalBytes } : 0
    }

    func isDownloaded(bookId: String, userId: String) async -> Bool {
        readable && rows.contains { $0.bookId == bookId }
    }

    func deleteBookDownload(bookId: String, userId: String) async throws {
        if unreadableAfterDelete { readable = false }
        guard !undeletable.contains(bookId) else { throw StubDeleteError.stuck }
        rows.removeAll { $0.bookId == bookId }
    }

    func deleteAllBookDownloads(userId: String) async throws {
        deleteAllCalls += 1
        if unreadableAfterDelete { readable = false }
        rows.removeAll { !undeletable.contains($0.bookId) }
        if !rows.isEmpty { throw StubDeleteError.stuck }
    }

    func storageLimitDidChange(userId: String) async -> StorageCapOutcome {
        limitChecks += 1
        guard readable else { return .unmeasured }
        let removed = rows.filter { evictOnLimitChange.contains($0.bookId) }
        rows.removeAll { evictOnLimitChange.contains($0.bookId) }
        return removed.isEmpty ? .withinLimit : .evicted(removed)
    }
}

private struct DownloadsNoopSettingsRepository: SettingsRepository {
    func getReadingSettings() async throws -> UserReadingSettings? { nil }
    func patchReadingSettings(_ patch: UserReadingSettings) async throws {}
    func exportData() async throws -> Data { Data() }
    func deactivateAccount() async throws {}
    func deleteAccount() async throws {}
}

@MainActor
private func makePreferences() -> AppPreferences {
    let defaults = UserDefaults(suiteName: "downloads.settings.\(UUID().uuidString)") ?? .standard
    return AppPreferences(defaults: defaults, keyPrefix: "downloads.")
}

private func makeAccountContext() throws -> AccountContext {
    let identity = try #require(SessionIdentity(
        subject: "downloads-settings-account",
        username: "downloads-settings-reader",
        email: "downloads-settings@example.test",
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
        throw DownloadsSettingsSetupError.invalidConfiguration
    }
    return AccountContext(identity: identity, config: validatedConfig)
}

private enum DownloadsSettingsSetupError: Error {
    case invalidConfiguration
}
