import Testing
import Foundation
import SwiftData
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence
import Networking

private func makeSettingsAccountContext(
    accountID: String = "settings-test-account"
) throws -> AccountContext {
    let identity = try #require(SessionIdentity(
        subject: accountID,
        username: "settings-test-reader",
        email: "settings-reader@example.test",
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
        Issue.record("Expected the static SettingsFeature test configuration to be valid")
        throw SettingsTestSetupError.invalidConfiguration
    }
    return AccountContext(identity: identity, config: validatedConfig)
}

private enum SettingsTestSetupError: Error {
    case invalidConfiguration
}

// MARK: - Module smoke test

@Suite("SettingsFeature")
struct SettingsFeatureTests {

    @Test("module exposes its name")
    func moduleName() {
        #expect(SettingsFeature.moduleName == "SettingsFeature")
    }

    // MARK: - SettingsView init (backwards-compat)

    @Test("SettingsView initializes with default free state")
    @MainActor
    func settingsViewDefaultInit() {
        let view = SettingsView()
        _ = view
    }

    @Test("SettingsView initializes with Pro state")
    @MainActor
    func settingsViewProInit() {
        let periodEnd = Date(timeIntervalSinceNow: 30 * 24 * 3600)
        let view = SettingsView(
            isPro: true,
            currentPeriodEnd: periodEnd,
            cancelAtPeriodEnd: false
        )
        _ = view
    }

    @Test("SettingsView initializes with free state and remaining starts")
    @MainActor
    func settingsViewFreeWithStartsInit() {
        let view = SettingsView(isPro: false, remainingFreeStarts: 3)
        _ = view
    }

    @Test("SettingsView callbacks can be provided and are callable")
    @MainActor
    func settingsViewCallbacksAreCallable() {
        var paywallCalled = false
        var manageCalled = false
        let onShowPaywall: () -> Void = { paywallCalled = true }
        let onManage: () -> Void = { manageCalled = true }

        let view = SettingsView(
            isPro: false,
            onShowPaywall: onShowPaywall,
            onManageSubscription: onManage
        )
        _ = view

        // Verify closures capture state correctly.
        onShowPaywall()
        onManage()
        #expect(paywallCalled)
        #expect(manageCalled)
    }
}

// MARK: - FakeSettingsRepository

@Suite("FakeSettingsRepository")
struct FakeSettingsRepositoryTests {

    @Test("returns stubbed settings")
    func returnsStubbedSettings() async throws {
        let repo = FakeSettingsRepository(
            settings: UserReadingSettings(
                defaultDepth: "hard",
                readingTone: "competitive",
                fontScale: 1.2,
                audioSpeed: 1.5
            )
        )
        let settings = try await repo.getAccountSettings().reading
        #expect(settings?.defaultDepth == "hard")
        #expect(settings?.readingTone == "competitive")
        #expect(settings?.fontScale == 1.2)
        #expect(settings?.audioSpeed == 1.5)
    }

    /// Re-expressed for the changed API (W1-BE-PROFILE-PREFS consumer, invariant
    /// 30): the repository's reading-settings PATCH had no production caller and
    /// is gone — reading settings are written through the durable journal
    /// (`SettingsModelReadingSettingsJournalTests` pins depth and tone there). The
    /// repository's one settings write is now the analytics opt-in, recorded and
    /// echoed by the fake.
    @Test("records patched settings")
    func recordsPatchedSettings() async throws {
        let repo = FakeSettingsRepository()
        let echo = try await repo.patchAnalyticsParticipation(true)
        #expect(repo.patchedAnalyticsParticipation == [true])
        #expect(echo == .recorded(true))
    }

    @Test("returns stubbed export data")
    func returnsStubbedExportData() async throws {
        let expectedData = Data("export content".utf8)
        let repo = FakeSettingsRepository(exportData: expectedData)
        let data = try await repo.exportData()
        #expect(data == expectedData)
    }

    @Test("records deactivate call")
    func recordsDeactivateCall() async throws {
        let repo = FakeSettingsRepository()
        try await repo.deactivateAccount()
        #expect(repo.deactivateCalled)
    }

    @Test("records delete call")
    func recordsDeleteCall() async throws {
        let repo = FakeSettingsRepository()
        try await repo.deleteAccount()
        #expect(repo.deleteCalled)
    }

    @Test("throws when shouldFail is true")
    func throwsWhenShouldFail() async {
        let repo = FakeSettingsRepository(shouldFail: true)
        await #expect(throws: (any Error).self) {
            try await repo.getAccountSettings()
        }
        await #expect(throws: (any Error).self) {
            try await repo.patchAnalyticsParticipation(false)
        }
        await #expect(throws: (any Error).self) {
            try await repo.exportData()
        }
        await #expect(throws: (any Error).self) {
            try await repo.deactivateAccount()
        }
        await #expect(throws: (any Error).self) {
            try await repo.deleteAccount()
        }
    }
}

// MARK: - SettingsModel

@Suite("SettingsModel")
struct SettingsModelTests {

    @Test("model retains the exact proven account context")
    @MainActor
    func modelRetainsExactAccountContext() throws {
        let context = try makeSettingsAccountContext(accountID: "settings-account-a")
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.context")),
            onSignOut: {},
            accountContext: context
        )

        #expect(model.accountContext == context)
        #expect(model.accountContext.accountID == "settings-account-a")
    }

    @Test(
        "fallback identities cannot reach the SettingsModel constructor",
        arguments: ["", " ", " account-with-padding ", "anon", "ANON", "local", "LOCAL"]
    )
    func fallbackIdentitiesAreRejected(_ accountID: String) {
        #expect(SessionIdentity(
            subject: accountID,
            username: "settings-reader",
            email: nil,
            source: .cognitoUserPool
        ) == nil)
    }

    @Test("load syncs remote depth into AppPreferences")
    @MainActor
    func loadSyncsDepth() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.depth"))
        let repo = FakeSettingsRepository(
            settings: UserReadingSettings(defaultDepth: "hard", readingTone: "competitive")
        )
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext()
        )
        await model.load()
        #expect(prefs.depthVariant == .hard)
        #expect(prefs.readingTone == .competitive)
    }

    @Test("load ignores unknown depth values gracefully")
    @MainActor
    func loadIgnoresUnknownDepth() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.unknown"))
        prefs.depthVariant = .medium
        let repo = FakeSettingsRepository(
            settings: UserReadingSettings(defaultDepth: "unknown_depth_xyz")
        )
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext()
        )
        await model.load()
        // Unknown value must not crash; local pref unchanged.
        #expect(prefs.depthVariant == .medium)
    }

    @Test("load clamps fontScale to valid range")
    @MainActor
    func loadClampsFontScale() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.clamp"))
        let repo = FakeSettingsRepository(
            settings: UserReadingSettings(fontScale: 5.0) // out of range
        )
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext()
        )
        await model.load()
        #expect(prefs.readerFontScale <= 1.8)
    }

    @Test("load is non-fatal when repository throws")
    @MainActor
    func loadIsNonFatalOnError() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.nonfatal"))
        prefs.depthVariant = .easy
        let repo = FakeSettingsRepository(shouldFail: true)
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext()
        )
        await model.load()
        // Should not throw; local prefs unchanged.
        #expect(prefs.depthVariant == .easy)
        #expect(model.error == nil)
    }

    // CR2-…-12 re-expressed these two for the file-based export: the bytes are
    // read back from the shared file (exactly as received), "share sheet shown"
    // is a file to share, and the error is the export failure Settings renders.
    @Test("requestExport populates exportData on success")
    @MainActor
    func requestExportPopulatesData() async throws {
        let expectedData = Data("my data".utf8)
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.export"))
        let repo = FakeSettingsRepository(exportData: expectedData)
        let root = FileManager.default.temporaryDirectory.appending(path: "settings-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext(),
            exportAccountsRoot: root
        )
        await model.requestExport()
        #expect(try Data(contentsOf: try #require(model.exportFile).url) == expectedData)
        #expect(model.exportFile != nil)
    }

    @Test("requestExport sets error on failure")
    @MainActor
    func requestExportSetsErrorOnFailure() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.exportfail"))
        let repo = FakeSettingsRepository(shouldFail: true)
        let root = FileManager.default.temporaryDirectory.appending(path: "settings-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext(),
            exportAccountsRoot: root
        )
        await model.requestExport()
        #expect(model.exportFile == nil)
        #expect(model.exportFailure != nil)
    }

    @Test("confirmDelete calls repository and signs out")
    @MainActor
    func confirmDeleteCallsRepoAndSignsOut() async throws {
        let repo = FakeSettingsRepository()
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.delete"))
        var signedOut = false
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: { signedOut = true },
            accountContext: try makeSettingsAccountContext()
        )
        await model.confirmDelete()
        #expect(repo.deleteCalled)
        #expect(signedOut)
    }

    @Test("confirmDeactivate calls repository and signs out")
    @MainActor
    func confirmDeactivateCallsRepoAndSignsOut() async throws {
        let repo = FakeSettingsRepository()
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.deactivate"))
        var signedOut = false
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: { signedOut = true },
            accountContext: try makeSettingsAccountContext()
        )
        await model.confirmDeactivate()
        #expect(repo.deactivateCalled)
        #expect(signedOut)
    }

    @Test("confirmDelete sets error and does not sign out on failure")
    @MainActor
    func confirmDeleteSetsErrorOnFailure() async throws {
        let repo = FakeSettingsRepository(shouldFail: true)
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.deletefail"))
        var signedOut = false
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: { signedOut = true },
            accountContext: try makeSettingsAccountContext()
        )
        await model.confirmDelete()
        #expect(model.error != nil)
        #expect(!signedOut)
    }

    /// Without a provider nothing was measured: the row says it could not read
    /// the downloads, never "no downloads, 0 bytes" (CL-089). The model has no
    /// delete API to exercise any more — nothing in production called it
    /// (CL-024); deleting is the Downloads screen's.
    @Test("missing account-scoped download provider is unreadable, not an empty zero-byte inventory")
    @MainActor
    func missingDownloadProviderFailsClosed() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.dlall"))
        let repo = FakeSettingsRepository()
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: try makeSettingsAccountContext()
        )

        await model.load()
        #expect(model.downloadsInventory == .unavailable)
        #expect(model.downloadsInventory.totalBytes == nil)
    }
}

// MARK: - UserReadingSettings

@Suite("UserReadingSettings")
struct UserReadingSettingsTests {

    @Test("equatable comparison")
    func equatableComparison() {
        let a = UserReadingSettings(defaultDepth: "medium", readingTone: "direct")
        let b = UserReadingSettings(defaultDepth: "medium", readingTone: "direct")
        let c = UserReadingSettings(defaultDepth: "hard", readingTone: "direct")
        #expect(a == b)
        #expect(a != c)
    }

    @Test("nil fields are tolerated")
    func nilFieldsAreTolerated() {
        let s = UserReadingSettings()
        #expect(s.defaultDepth == nil)
        #expect(s.readingTone == nil)
        #expect(s.fontScale == nil)
        #expect(s.audioSpeed == nil)
    }
}

// MARK: - Reading-settings durable journal (WP-WIRE-01, CF2-026)

/// Records enqueued reading-settings writes so the test can prove `SettingsModel`
/// routes preference changes into the durable outbox instead of the fire-and-forget
/// repository PATCH whose failure was silently discarded.
private actor SpyReadingSettingsJournal: ReadingSettingsJournaling {
    private(set) var enqueued: [(settings: UserReadingSettings, userId: String)] = []

    func enqueueReadingSettings(_ settings: UserReadingSettings, userId: String) async {
        enqueued.append((settings, userId))
    }

    var count: Int { enqueued.count }
    var last: (settings: UserReadingSettings, userId: String)? { enqueued.last }
}

@Suite("SettingsModel reading-settings journal")
struct SettingsModelReadingSettingsJournalTests {

    @Test("a preference change is recorded as a durable journal write, not a fire-and-forget PATCH")
    @MainActor
    func preferenceChangeEnqueuesDurableJournalWrite() async throws {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.journal.enqueue"))
        prefs.depthVariant = .hard
        prefs.readingTone = .competitive
        prefs.readerFontScale = 1.25
        prefs.audioSpeed = 1.5

        let journal = SpyReadingSettingsJournal()
        // Even a repository that would fail its PATCH must not cause a silent loss:
        // the write is owned by the durable journal, not the repository call.
        let repo = FakeSettingsRepository(shouldFail: true)
        let context = try makeSettingsAccountContext(accountID: "journal-account-a")
        let model = SettingsModel(
            repository: repo,
            preferences: prefs,
            onSignOut: {},
            accountContext: context,
            readingSettingsJournal: journal
        )

        await model.enqueueReadingSettingsWrite()

        #expect(await journal.count == 1)
        let recorded = try #require(await journal.last)
        #expect(recorded.userId == "journal-account-a")
        #expect(recorded.settings.defaultDepth == "hard")
        #expect(recorded.settings.readingTone == "competitive")
        #expect(recorded.settings.fontScale == 1.25)
        #expect(recorded.settings.audioSpeed == 1.5)
        // The failing repository PATCH was never the durability path: the
        // repository recorded no settings write at all.
        #expect(repo.patchedAnalyticsParticipation.isEmpty)
    }

    @Test("the live journal appends a fresh-UUID retryable row per write and triggers a drain")
    @MainActor
    func liveJournalAppendsFreshRowPerWrite() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let drained = DrainSpy()
        let journal = PendingMutationReadingSettingsJournal(
            container: container,
            triggerSync: { userId in await drained.record(userId) }
        )

        await journal.enqueueReadingSettings(
            UserReadingSettings(defaultDepth: "easy", readingTone: "gentle", fontScale: 1.0, audioSpeed: 1.0),
            userId: "live-account"
        )
        await journal.enqueueReadingSettings(
            UserReadingSettings(defaultDepth: "hard", readingTone: "competitive", fontScale: 1.4, audioSpeed: 2.0),
            userId: "live-account"
        )

        let rows = try container.mainContext.fetch(FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == "live-account" },
            sortBy: [SortDescriptor(\.createdAt)]
        ))
        // Fresh-UUID row per write (progressCursor pattern): a distinct durable row
        // for each edit rather than an in-place overwrite that a concurrent drain
        // could race. The `settings` causal stream drains them FIFO, so the newest
        // write wins server-side without destroying an inflight row.
        #expect(rows.count == 2)
        #expect(Set(rows.map(\.mutationId)).count == 2)
        for row in rows {
            #expect(row.kind == .readingSettings)
            #expect(row.status == .pending)
        }
        // Ordered last-write-wins: the newest values are the final row in the stream.
        let latest = try #require(rows.last)
        let payload = try latest.decodePayload(as: ReadingSettingsPayload.self)
        #expect(payload.defaultDepth == "hard")
        #expect(payload.readingTone == "competitive")
        #expect(payload.fontScale == 1.4)
        #expect(payload.audioSpeed == 2.0)
        // The earlier write is retained as its own row (not silently dropped).
        let first = try #require(rows.first)
        let firstPayload = try first.decodePayload(as: ReadingSettingsPayload.self)
        #expect(firstPayload.defaultDepth == "easy")
        #expect(await drained.userIds == ["live-account", "live-account"])
    }
}

private actor DrainSpy {
    private(set) var userIds: [String] = []
    func record(_ userId: String) { userIds.append(userId) }
}

// MARK: - MockAPIClient sendData

@Suite("MockAPIClient.sendData")
struct MockAPIClientSendDataTests {

    @Test("returns stubbed data for path")
    func returnsStubbedData() async throws {
        let mock = MockAPIClient()
        let expected = Data("export".utf8)
        await mock.setStub(.success(expected), for: "/book/me/export")
        let result = try await mock.sendData(Endpoints.getExport())
        #expect(result == expected)
    }

    @Test("throws stubbed error for path")
    func throwsStubbedError() async {
        let mock = MockAPIClient()
        await mock.setStub(.failure(.offline), for: "/book/me/export")
        await #expect(throws: (any Error).self) {
            try await mock.sendData(Endpoints.getExport())
        }
    }

    @Test("records endpoint for sendData call")
    func recordsEndpoint() async throws {
        let mock = MockAPIClient()
        let endpoint = Endpoints.getExport()
        _ = try? await mock.sendData(endpoint)
        let recorded = await mock.recordedEndpoints
        #expect(recorded.contains(endpoint))
    }
}
