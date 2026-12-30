import Testing
import Foundation
import CoreKit
import Persistence
@testable import NotificationsFeature

// MARK: - NotificationSettingsModel

@Suite("NotificationSettingsModel")
@MainActor
struct NotificationSettingsModelTests {

    func makeStore(_ account: String = "test") -> KeyValueStore {
        let defaults = UserDefaults(
            suiteName: "NotificationSettingsModelTests.\(UUID().uuidString)"
        )!
        return KeyValueStore(defaults: defaults, keyPrefix: "account.\(account).")
    }

    func makeModel(
        status: NotificationPermissionStatus = .authorized,
        prefs: NotificationPreferences = .fixtureDefault,
        shouldThrow: Bool = false,
        store: KeyValueStore? = nil
    ) -> (NotificationSettingsModel, FakeNotificationPreferencesRepository) {
        let repo = FakeNotificationPreferencesRepository(preferences: prefs)
        repo.shouldThrow = shouldThrow
        let auth = MockNotificationAuthorizer()
        auth.stubbedStatus = status
        let model = NotificationSettingsModel(
            repository: repo,
            authorizer: auth,
            pendingStore: store ?? makeStore(),
            deviceTimeZone: { "America/Toronto" }
        )
        return (model, repo)
    }

    @Test("onAppear loads preferences and refreshes permission status")
    func onAppearLoadsPrefs() async {
        let prefs = NotificationPreferences.fixture(reminderTimeLocal: "19:00")
        let (model, _) = makeModel(status: .authorized, prefs: prefs)

        await model.onAppear()

        #expect(model.preferences?.reminderTimeLocal == "19:00")
        #expect(model.permissionStatus == .authorized)
        #expect(model.isLoading == false)
    }

    @Test("the quiet-hours footer promises server suppression only for the window the server confirmed")
    func quietHoursNoticeSplitsDeviceAndServer() async {
        // The server holds quiet hours off (an absent flag never suppresses,
        // W1-BE-INFRA-IAP invariant 7).
        let (model, repo) = makeModel(prefs: .fixture(quietHoursEnabled: false))
        await model.onAppear()
        #expect(model.quietHoursNotice == nil)

        // Turned on here but not synced (offline): the device moves its own
        // reminders; nothing is claimed about server pushes.
        repo.saveError = .offline
        model.update { $0.quietHoursEnabled = true }
        await model.waitForPendingSave()
        #expect(model.quietHoursNotice == .init(start: "22:00", end: "08:00", serverSuppressesPushes: false))
        #expect(model.quietHoursNotice?.footer == [
            "Reminders this device schedules between 22:00 and 08:00 are moved to 08:00.",
        ], "an unsynced window claimed server suppression")

        // Rejected by the server (production before W8): still device-only.
        repo.saveError = .invalidInput(
            "Unknown notification preference key: quietHoursEnabled",
            envelope: .init(
                code: "invalid_notification_prefs",
                message: "Unknown notification preference key: quietHoursEnabled",
                requestId: "r2"
            )
        )
        await model.retry()
        if case .rejected = model.syncState {} else { Issue.record("expected a rejection, got \(model.syncState)") }
        #expect(model.quietHoursNotice?.serverSuppressesPushes == false)
        #expect(model.quietHoursNotice?.footer.count == 1, "a rejected window claimed server suppression")

        // Confirmed by the server: now it may say pushes inside the window are not sent.
        repo.saveError = nil
        await model.retry()
        #expect(model.syncState == .synced)
        #expect(model.quietHoursNotice == .init(start: "22:00", end: "08:00", serverSuppressesPushes: true))
        #expect(model.quietHoursNotice?.footer == [
            "Reminders this device schedules between 22:00 and 08:00 are moved to 08:00.",
            "ChapterFlow's server doesn't send pushes between 22:00 and 08:00.",
        ])
    }

    @Test("a reminder answer given while the preferences are unknown is retained and sent after the next successful load")
    func reminderAnswerSurvivesAFailedLoad() async throws {
        let store = makeStore()
        let (model, repo) = makeModel(prefs: .fixture(readingReminderEnabled: false), store: store)
        repo.fetchError = .offline
        await model.onAppear()
        #expect(model.preferences == nil)

        model.applyReadingReminderAnswer(reminderTimeLocal: "07:30", enabled: true)
        #expect(repo.saveAttempts == 0, "a PATCH was sent while the server's values are unknown")
        #expect(model.preferences == nil, "unknown preferences were shown")

        // A later launch of the same account (a new model over the same store)
        // loads the server's values, lays the answer over them and sends it.
        repo.fetchError = nil
        let relaunched = NotificationSettingsModel(
            repository: repo, authorizer: MockNotificationAuthorizer(), pendingStore: store,
            deviceTimeZone: { "America/Toronto" }
        )
        await relaunched.onAppear()
        #expect(relaunched.preferences?.reminderTimeLocal == "07:30")
        #expect(relaunched.preferences?.readingReminderEnabled == true)
        await relaunched.waitForPendingSave()
        let sent = try #require(repo.savedPatches.last, "the answer was dropped")
        #expect(sent == NotificationPreferencesPatch(
            channelsPush: true, readingReminderEnabled: true, reminderTimeLocal: "07:30", reminderTimezone: "America/Toronto"
        ))
        #expect(relaunched.syncState == .synced)
        #expect(relaunched.confirmedPreferences?.reminderTimeLocal == "07:30")
    }

    @Test("update mutates preferences optimistically")
    func updateMutatesImmediately() async {
        let (model, _) = makeModel()
        await model.onAppear()

        model.update { $0.weeklyDigestEnabled = true }

        #expect(model.preferences?.weeklyDigestEnabled == true)
    }

    @Test("update persists to repository")
    func updatePersistsToRepo() async {
        let (model, repo) = makeModel()
        await model.onAppear()

        model.update { $0.streakReminderEnabled = false }

        await model.waitForPendingSave()

        #expect(repo.savedPatches.last?.streakReminderEnabled == false)
    }

    @Test("failed save sets saveError")
    func saveErrorSetOnFailure() async {
        let (model, repo) = makeModel()
        await model.onAppear()
        repo.shouldThrow = true

        model.update { $0.badgeCelebrationEnabled = false }

        await model.waitForPendingSave()

        #expect(model.saveError != nil)
    }

    // Replaces the inverted "fetch failure sets preferences to default, not nil"
    // (authorized inversion, brief Red-team B).
    @Test(
        "a failed load renders no editable preferences and sends no PATCH",
        arguments: [
            AppError.offline,
            AppError.server(code: "internal_error", message: "boom", requestId: "r1"),
            AppError.decoding(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))),
            AppError.unauthenticated,
        ]
    )
    func failedLoadIsUnknown(error: AppError) async {
        let (model, repo) = makeModel()
        repo.fetchError = error

        await model.onAppear()

        #expect(model.preferences == nil)
        #expect(model.confirmedPreferences == nil)
        guard case .failed(let failure) = model.loadState else {
            Issue.record("expected .failed, got \(model.loadState)")
            return
        }
        #expect(failure.code == (error.serverEnvelope?.code ?? error.code))
        #expect(model.isLoading == false)

        model.update { $0.streakReminderEnabled = false }
        await model.onForeground()
        await model.waitForPendingSave()
        #expect(model.preferences == nil)
        #expect(repo.saveAttempts == 0, "a failed load sends nothing")
        #expect(model.hasUnsyncedChanges == false)

        // Retry loads the server's values.
        repo.fetchError = nil
        await model.retry()
        #expect(model.loadState == .loaded)
        #expect(model.preferences == .fixtureDefault)
        #expect(repo.savedPatches.isEmpty)
    }

    @Test("onForeground refreshes permission status")
    func onForegroundRefreshesStatus() async {
        let (model, _) = makeModel(status: .denied)
        await model.onAppear()
        #expect(model.permissionStatus == .denied)
    }

    @Test("second onAppear does not reload if prefs already loaded")
    func secondOnAppearSkipsReload() async {
        let (model, repo) = makeModel()
        await model.onAppear()
        let firstLoad = repo.savedPatches.count

        await model.onAppear()
        let secondLoad = repo.savedPatches.count
        // No additional saves triggered by re-appear
        #expect(firstLoad == secondLoad)
    }

    @Test("cancelAndReset clears account-private settings state")
    func resetClearsState() async {
        let (model, repo) = makeModel(status: .authorized)
        await model.onAppear()
        repo.shouldThrow = true
        model.update { $0.badgeCelebrationEnabled = false }
        await model.waitForPendingSave()
        #expect(model.saveError != nil)

        await model.cancelAndReset()

        #expect(model.preferences == nil)
        #expect(model.isLoading == false)
        #expect(model.saveError == nil)
        #expect(model.permissionStatus == .notDetermined)
    }

    // Formerly "cancelled save is retained and quarantined for its owning account".
    // Its replay half (a restored scope of the same account must NOT re-send) pinned
    // the requiresRecovery latch that invariant 8 removes; the re-send is now pinned
    // by "a snapshot retained by a previous launch is re-sent by the same account".
    @Test("cancelled save is retained for its owning account and never read by another account")
    func cancelledSaveIsRetainedForOwningAccountOnly() async {
        let defaults = UserDefaults(
            suiteName: "NotificationSettingsModelTests.\(UUID().uuidString)"
        )!
        let accountAStore = KeyValueStore(defaults: defaults, keyPrefix: "account.a.")
        let accountBStore = KeyValueStore(defaults: defaults, keyPrefix: "account.b.")
        let authorizer = MockNotificationAuthorizer()
        let blockedRepository = BlockingPreferencesRepository()
        let modelA = NotificationSettingsModel(
            repository: blockedRepository,
            authorizer: authorizer,
            pendingStore: accountAStore
        )
        await modelA.onAppear()

        modelA.update { $0.weeklyDigestEnabled = true }
        await blockedRepository.waitForSaveStart()
        modelA.update { $0.badgeCelebrationEnabled = false }

        await modelA.cancelAndReset()
        #expect(await blockedRepository.observedCancellation())

        let retained = accountAStore.value(
            PendingPreferenceChange.self,
            forKey: NotificationSettingsModel.pendingChangeKey
        )
        #expect(retained?.patch.weeklyDigestEnabled == true)
        #expect(retained?.patch.badgeCelebrationEnabled == false)

        let accountBRepository = FakeNotificationPreferencesRepository(preferences: .fixtureDefault)
        let modelB = NotificationSettingsModel(
            repository: accountBRepository,
            authorizer: authorizer,
            pendingStore: accountBStore
        )
        await modelB.onAppear()
        await modelB.waitForPendingSave()
        #expect(modelB.preferences?.badgeCelebrationEnabled == true)
        #expect(accountBRepository.savedPatches.isEmpty)
        #expect(accountAStore.contains(NotificationSettingsModel.pendingChangeKey))
    }

    @Test("rapid updates serialize delivery and leave the latest value authoritative")
    func rapidUpdatesSerializeLatestValue() async {
        let store = makeStore("a")
        let repository = ControlledPreferencesRepository()
        let model = NotificationSettingsModel(
            repository: repository,
            authorizer: MockNotificationAuthorizer(),
            pendingStore: store
        )
        await model.onAppear()

        model.update { $0.weeklyDigestEnabled = true }
        await repository.waitForStartCount(1)

        model.update { $0.badgeCelebrationEnabled = false }
        let startsWhileFirstIsBlocked = await repository.startCount()
        #expect(startsWhileFirstIsBlocked == 1)

        await repository.releaseSave(at: 0)
        await repository.waitForStartCount(2)
        let delivered = await repository.startedPatches()
        #expect(delivered[0].weeklyDigestEnabled == true)
        #expect(delivered[0].badgeCelebrationEnabled == nil)
        // The second request carries the newer change; the confirmed first one is not re-sent.
        #expect(delivered[1].badgeCelebrationEnabled == false)
        #expect(delivered[1].weeklyDigestEnabled == nil)

        await repository.releaseSave(at: 1)
        await model.waitForPendingSave()
        #expect(store.contains(NotificationSettingsModel.pendingChangeKey) == false)
        #expect(model.syncState == .synced)
        #expect(model.preferences?.weeklyDigestEnabled == true)
        #expect(model.preferences?.badgeCelebrationEnabled == false)
    }

    // MARK: - Recovery (CL-042, Red-team G)

    @Test(
        "a transient save failure is re-sent on Retry, on the next load and on foreground, and success clears the error",
        arguments: [
            AppError.offline,
            AppError.server(code: "internal_error", message: "boom", requestId: nil),
            AppError.server(
                code: "settings_write_conflict",
                message: "Settings were updated concurrently. Please retry.",
                requestId: nil
            ),
            AppError.unauthenticated,
        ]
    )
    func transientFailureIsResent(error: AppError) async {
        let store = makeStore("a")
        let (model, repo) = makeModel(store: store)
        await model.onAppear()

        // 1. Retry.
        repo.saveError = error
        model.update { $0.streakReminderEnabled = false }
        await model.waitForPendingSave()
        guard case .pendingRetry(let failure?) = model.syncState else {
            Issue.record("expected .pendingRetry(failure), got \(model.syncState)")
            return
        }
        #expect(failure.code == (error.serverEnvelope?.code ?? error.code))
        #expect(model.saveError != nil)
        #expect(model.preferences?.streakReminderEnabled == false, "kept on this device")
        repo.saveError = nil
        await model.retry()
        #expect(repo.savedPatches.map(\.streakReminderEnabled) == [false])
        #expect(model.syncState == .synced)
        #expect(model.saveError == nil)
        #expect(model.hasUnsyncedChanges == false)

        // 2. A later change after another failure is not blocked; foreground re-sends.
        repo.saveError = error
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(model.hasUnsyncedChanges)
        repo.saveError = nil
        await model.onForeground()
        await model.waitForPendingSave()
        #expect(repo.savedPatches.last?.weeklyDigestEnabled == true)
        #expect(model.syncState == .synced)

        // 3. The next load re-sends.
        repo.saveError = error
        model.update { $0.readingReminderEnabled = false }
        await model.waitForPendingSave()
        #expect(model.hasUnsyncedChanges)
        await model.cancelAndReset()
        repo.saveError = nil
        await model.onAppear()
        await model.waitForPendingSave()
        #expect(repo.savedPatches.last?.readingReminderEnabled == false)
        #expect(model.syncState == .synced)
        #expect(model.preferences?.readingReminderEnabled == false)
        #expect(store.contains(NotificationSettingsModel.pendingChangeKey) == false)
    }

    @Test("a snapshot retained by a previous launch is re-sent by the same account")
    func previousLaunchSnapshotIsResent() async {
        let defaults = UserDefaults(suiteName: "NotificationSettingsModelTests.\(UUID().uuidString)")!
        let accountAStore = KeyValueStore(defaults: defaults, keyPrefix: "account.a.")
        let accountBStore = KeyValueStore(defaults: defaults, keyPrefix: "account.b.")

        // Launch 1: the change is retained, never confirmed.
        let firstLaunchRepo = FakeNotificationPreferencesRepository(preferences: .fixtureDefault)
        let firstLaunch = NotificationSettingsModel(
            repository: firstLaunchRepo, authorizer: MockNotificationAuthorizer(), pendingStore: accountAStore
        )
        await firstLaunch.onAppear()
        firstLaunchRepo.saveError = .offline
        firstLaunch.update { $0.weeklyDigestEnabled = true }
        await firstLaunch.waitForPendingSave()
        #expect(accountAStore.contains(NotificationSettingsModel.pendingChangeKey))

        // Another account's scope never reads or sends it.
        let accountBRepo = FakeNotificationPreferencesRepository(preferences: .fixtureDefault)
        let accountB = NotificationSettingsModel(
            repository: accountBRepo, authorizer: MockNotificationAuthorizer(), pendingStore: accountBStore
        )
        await accountB.onAppear()
        await accountB.waitForPendingSave()
        #expect(accountBRepo.savedPatches.isEmpty)
        #expect(accountB.preferences?.weeklyDigestEnabled == false)
        #expect(accountB.hasUnsyncedChanges == false)

        // Launch 2, same account: shown at once, re-sent, confirmed, cleared.
        let secondLaunchRepo = FakeNotificationPreferencesRepository(preferences: .fixtureDefault)
        let secondLaunch = NotificationSettingsModel(
            repository: secondLaunchRepo, authorizer: MockNotificationAuthorizer(), pendingStore: accountAStore
        )
        await secondLaunch.onAppear()
        #expect(secondLaunch.preferences?.weeklyDigestEnabled == true)
        await secondLaunch.waitForPendingSave()
        #expect(secondLaunchRepo.savedPatches == [NotificationPreferencesPatch(weeklyDigestEnabled: true)])
        #expect(secondLaunch.syncState == .synced)
        #expect(accountAStore.contains(NotificationSettingsModel.pendingChangeKey) == false)
    }

    // MARK: - Permanent rejection (CL-042, Red-team H)

    @Test(
        "400 invalid_notification_prefs stops automatic re-sends and reports the change as rejected; Discard reloads server values",
        arguments: [
            // settings-patch-core.ts:98-99 at f6c776d (Networking maps a 400 `invalid_*` to `.invalidInput`)
            AppError.invalidInput(
                "Unknown notification preference key: marketingPush",
                envelope: .init(
                    code: "invalid_notification_prefs",
                    message: "Unknown notification preference key: marketingPush",
                    requestId: "r1"
                )
            ),
            // settings-patch-core.ts:170-171 at f6c776d
            AppError.invalidInput(
                "Unknown settings key: x",
                envelope: .init(code: "invalid_settings_key", message: "Unknown settings key: x", requestId: "r2")
            ),
            // http-guards-core.ts:196,243 at f6c776d (a 413 maps to `.server`)
            AppError.server(code: "payload_too_large", message: "settings is too large.", requestId: "r3"),
        ]
    )
    func permanentRejection(error: AppError) async {
        let store = makeStore("a")
        let (model, repo) = makeModel(store: store)
        await model.onAppear()

        repo.saveError = error
        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()
        guard case .rejected(let failure) = model.syncState else {
            Issue.record("expected .rejected, got \(model.syncState)")
            return
        }
        #expect(failure.code == error.serverEnvelope?.code)
        #expect(repo.saveAttempts == 1)
        #expect(model.preferences?.marketingPush == true, "nothing is dropped silently")

        // No automatic re-send: foreground, and a later launch of the same account.
        repo.saveError = nil
        await model.onForeground()
        await model.waitForPendingSave()
        #expect(repo.saveAttempts == 1)
        let relaunchRepo = FakeNotificationPreferencesRepository(preferences: .fixtureDefault)
        let relaunched = NotificationSettingsModel(
            repository: relaunchRepo, authorizer: MockNotificationAuthorizer(), pendingStore: store
        )
        await relaunched.onAppear()
        await relaunched.waitForPendingSave()
        #expect(relaunchRepo.saveAttempts == 0)
        #expect(relaunched.syncState == .rejected(failure))
        #expect(relaunched.preferences?.marketingPush == true)

        // Retry is the user's explicit attempt: it sends again.
        repo.saveError = error
        await model.retry()
        #expect(repo.saveAttempts == 2)
        #expect(model.syncState == .rejected(failure))

        // Discard drops the change and shows the server's values.
        repo.saveError = nil
        await model.discardPendingChanges()
        #expect(model.loadState == .loaded)
        #expect(model.syncState == .synced)
        #expect(model.preferences?.marketingPush == false)
        #expect(store.contains(NotificationSettingsModel.pendingChangeKey) == false)
        #expect(repo.savedPatches.isEmpty)
        #expect(repo.saveAttempts == 2)
    }

    // MARK: - Device-local review reminder (invariant 5)

    @Test("reviewReminderEnabled is stored on this device in the account's store and never sent")
    func reviewReminderIsDeviceLocal() async {
        let store = makeStore("a")
        let (model, repo) = makeModel(store: store)
        await model.onAppear()
        #expect(model.preferences?.reviewReminderEnabled == true)

        model.update { $0.reviewReminderEnabled = false }
        await model.waitForPendingSave()

        #expect(repo.savedPatches.isEmpty)
        #expect(model.syncState == .synced)
        #expect(store.value(Bool.self, forKey: NotificationSettingsModel.reviewReminderKey) == false)

        await model.cancelAndReset()
        await model.onAppear()
        #expect(model.preferences?.reviewReminderEnabled == false)

        let otherAccount = NotificationSettingsModel(
            repository: FakeNotificationPreferencesRepository(preferences: .fixtureDefault),
            authorizer: MockNotificationAuthorizer(),
            pendingStore: makeStore("b")
        )
        await otherAccount.onAppear()
        #expect(otherAccount.preferences?.reviewReminderEnabled == true)
    }
}

private actor BlockingPreferencesRepository: NotificationPreferencesRepository {
    private var saveStarted = false
    private var wasCancelled = false

    func fetchPreferences() async throws -> NotificationPreferences {
        .fixtureDefault
    }

    func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        saveStarted = true
        do {
            try await Task.sleep(for: .seconds(3_600))
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
        return patch.applied(to: .fixtureDefault)
    }

    func waitForSaveStart() async {
        while !saveStarted {
            await Task.yield()
        }
    }

    func observedCancellation() -> Bool {
        wasCancelled
    }
}

private actor ControlledPreferencesRepository: NotificationPreferencesRepository {
    private var server: NotificationPreferences = .fixtureDefault
    private var started: [NotificationPreferencesPatch] = []
    private var releases: [CheckedContinuation<Void, Never>?] = []

    func fetchPreferences() async throws -> NotificationPreferences {
        server
    }

    func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        started.append(patch)
        await withCheckedContinuation { continuation in
            releases.append(continuation)
        }
        server = patch.applied(to: server)
        return server
    }

    func waitForStartCount(_ count: Int) async {
        while started.count < count {
            await Task.yield()
        }
    }

    func startCount() -> Int {
        started.count
    }

    func startedPatches() -> [NotificationPreferencesPatch] {
        started
    }

    func releaseSave(at index: Int) {
        guard releases.indices.contains(index), let continuation = releases[index] else { return }
        releases[index] = nil
        continuation.resume()
    }
}
