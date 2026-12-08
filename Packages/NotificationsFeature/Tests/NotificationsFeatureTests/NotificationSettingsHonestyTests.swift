import CoreKit
import Foundation
import os
import Persistence
import Testing
@testable import NotificationsFeature

// MARK: - Notification settings honesty (V5-29 parts 1 and 3)

/// Carried from wave 5 (W5-NOTIFY-PUSH report §6/§8). Part 1: a quiet-hours
/// window whose start equals its end is empty on the device and on the server
/// (`QuietHoursWindow`, `push-fanout-core.ts:102-112`), so the footer claims
/// nothing about it. Part 3: a change the server permanently rejected is not
/// re-sent by every later edit; only the keys the user edits again go out. The
/// refused keys are never dropped either: they stay shown and held for Send
/// Again or Discard (the doctrine: a claimed unit of user work is never
/// silently dropped).
@Suite("Notification settings honesty")
@MainActor
struct NotificationSettingsHonestyTests {

    private func makeStore() -> KeyValueStore {
        let defaults = UserDefaults(suiteName: "NotificationSettingsHonestyTests.\(UUID().uuidString)")!
        return KeyValueStore(defaults: defaults, keyPrefix: "account.honesty.")
    }

    private func makeModel(
        repository: any NotificationPreferencesRepository,
        store: KeyValueStore? = nil
    ) -> NotificationSettingsModel {
        NotificationSettingsModel(
            repository: repository,
            authorizer: MockNotificationAuthorizer(),
            pendingStore: store ?? makeStore(),
            deviceTimeZone: { "America/Toronto" }
        )
    }

    // MARK: - Part 1: an equal window

    /// Red-team G.
    @Test("a quiet-hours window whose start equals its end claims nothing; a real window keeps both sentences")
    func equalQuietHoursStartAndEndClaimNothing() async {
        let equal = FakeNotificationPreferencesRepository(
            preferences: .fixture(quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "22:00")
        )
        let model = makeModel(repository: equal)
        await model.onAppear()
        #expect(model.preferences?.quietHoursInForce == true, "the fixture is not an in-force window")
        #expect(model.quietHoursNotice == nil, "the footer claims a 22:00-22:00 window: \(model.quietHoursNotice?.footer ?? [])")

        let real = FakeNotificationPreferencesRepository(
            preferences: .fixture(quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "08:00")
        )
        let confirmed = makeModel(repository: real)
        await confirmed.onAppear()
        #expect(confirmed.quietHoursNotice?.footer == [
            "Reminders this device schedules between 22:00 and 08:00 are moved to 08:00.",
            "ChapterFlow's server doesn't send pushes between 22:00 and 08:00.",
        ])

        // Edited on this device to an equal window: the claim goes at once.
        confirmed.update { $0.quietHoursEnd = "22:00" }
        #expect(confirmed.quietHoursNotice == nil, "an edited equal window still claims a window")
    }

    // MARK: - Part 3: a rejected key is not re-sent by a later edit

    /// Red-team I.
    @Test("after a permanent rejection, a later edit sends only its own keys; a rejected key goes again only when edited")
    func laterEditAfterPermanentRejectionSendsOnlyItsOwnKeys() async throws {
        let store = makeStore()
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository, store: store)
        await model.onAppear()

        // The server does not know this key yet (W1 keys before the W8 deploy).
        repository.rejectNext = true
        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()
        guard case .rejected = model.syncState else {
            Issue.record("expected a rejection, got \(model.syncState)")
            return
        }
        #expect(repository.bodies == [["marketingPush"]])

        // An unrelated edit: only its own key goes out.
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(repository.bodies.count == 2)
        #expect(repository.bodies.last == ["weeklyDigestEnabled"], "the rejected key rode along: \(repository.bodies)")
        // The refused change is held, not dropped: still shown, still rejected.
        guard case .rejected = model.syncState else {
            Issue.record("the rejected change vanished after an unrelated edit: \(model.syncState)")
            return
        }
        #expect(model.preferences?.marketingPush == true)
        #expect(model.preferences?.weeklyDigestEnabled == true)

        // Nothing re-sends it on its own: foreground, and a later launch.
        await model.onForeground()
        await model.waitForPendingSave()
        let relaunched = makeModel(repository: repository, store: store)
        await relaunched.onAppear()
        await relaunched.waitForPendingSave()
        #expect(repository.bodies.count == 2)

        // The user edits the rejected key: now, and only now, it goes.
        model.update { $0.marketingPush = false }
        await model.waitForPendingSave()
        #expect(repository.bodies.last == ["marketingPush"])
        #expect(model.syncState == .synced)
    }

    /// The reviewer's V5-29 (3) finding: an unrelated edit after a permanent
    /// rejection must not throw the refused change away. Send Again still sends
    /// it; Discard drops only it and keeps what the server confirmed.
    @Test("an unrelated edit keeps the rejected change for Send Again and Discard")
    func rejectedChangeSurvivesAnUnrelatedEditUntilSendAgainOrDiscard() async throws {
        let store = makeStore()
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository, store: store)
        await model.onAppear()
        repository.rejectNext = true
        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()
        guard case .rejected(let failure) = model.syncState else {
            Issue.record("expected a rejection, got \(model.syncState)")
            return
        }
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(model.syncState == .rejected(failure))
        #expect(model.preferences?.marketingPush == true, "the refused value was dropped silently")
        #expect(model.hasUnsyncedChanges)

        // A later launch of the same account still shows it as rejected.
        let relaunched = makeModel(repository: repository, store: store)
        await relaunched.onAppear()
        #expect(relaunched.syncState == .rejected(failure))
        #expect(relaunched.preferences?.marketingPush == true)
        #expect(relaunched.preferences?.weeklyDigestEnabled == true)

        // Send Again: the refused key goes, on the user's explicit attempt.
        await model.retry()
        #expect(repository.bodies == [["marketingPush"], ["weeklyDigestEnabled"], ["marketingPush"]])
        #expect(model.syncState == .synced)
        #expect(model.preferences?.marketingPush == true)

        // Discard after an unrelated edit drops only the refused key.
        repository.rejectNext = true
        model.update { $0.streakReminderEnabled = false }
        await model.waitForPendingSave()
        model.update { $0.badgeCelebrationEnabled = false }
        await model.waitForPendingSave()
        await model.discardPendingChanges()
        await model.waitForPendingSave()
        #expect(model.syncState == .synced)
        #expect(model.preferences?.streakReminderEnabled == true, "Discard kept the refused value")
        #expect(model.preferences?.badgeCelebrationEnabled == false, "Discard dropped a confirmed edit")
        #expect(repository.bodies.count == 5)
        #expect(model.hasUnsyncedChanges == false)
    }

    /// An edit made while the refused PATCH was in flight was never sent, so it
    /// was never refused: it is sent next, never swept into the rejection.
    @Test("an edit made while a refused PATCH was in flight is sent, not dropped")
    func editInFlightDuringARejectionIsSentNext() async throws {
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository)
        await model.onAppear()

        repository.rejectNext = true
        repository.holdNext()
        model.update { $0.marketingPush = true }
        await repository.waitForHeldRequest()
        model.update { $0.weeklyDigestEnabled = true }
        repository.releaseHeldRequest()
        await model.waitForPendingSave()

        #expect(repository.bodies == [["marketingPush"], ["weeklyDigestEnabled"]], "the in-flight edit was dropped")
        guard case .rejected = model.syncState else {
            Issue.record("expected the refused key to stay rejected, got \(model.syncState)")
            return
        }
        #expect(model.confirmedPreferences?.weeklyDigestEnabled == true)
        #expect(model.preferences?.marketingPush == true)
        #expect(model.preferences?.weeklyDigestEnabled == true)
    }

    /// S11 item 1 stays: a change that failed transiently is retained and rides
    /// with the next edit (it was never rejected).
    @Test("a transiently failed change still rides with a later edit")
    func nonRejectedRetainedChangeStillRidesWithALaterEdit() async {
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository)
        await model.onAppear()

        repository.failNextTransiently = true
        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()
        guard case .pendingRetry = model.syncState else {
            Issue.record("expected a retained change, got \(model.syncState)")
            return
        }

        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(repository.bodies.last == ["marketingPush", "weeklyDigestEnabled"])
        #expect(model.syncState == .synced)
        #expect(model.preferences?.marketingPush == true)
    }

    /// Round-2 pin (red-team N4a): Discard drops only what the server refused.
    /// A retained edit it never refused (here one whose PATCH failed
    /// transiently) is kept: shown over the reloaded server values and re-sent.
    @Test("Discard keeps a retained edit the server did not refuse: it is still shown and re-sent")
    func discardKeepsARetainedEditTheServerDidNotRefuse() async throws {
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository)
        await model.onAppear()
        repository.rejectNext = true
        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()
        guard case .rejected = model.syncState else {
            Issue.record("expected a rejection, got \(model.syncState)")
            return
        }

        // An unrelated edit whose PATCH fails transiently: retained, never refused.
        repository.failNextTransiently = true
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(repository.bodies == [["marketingPush"], ["weeklyDigestEnabled"]])
        #expect(model.confirmedPreferences?.weeklyDigestEnabled == false, "the fixture confirmed the edit")
        #expect(model.hasUnsyncedChanges)

        await model.discardPendingChanges()
        #expect(model.preferences?.weeklyDigestEnabled == true, "Discard dropped an edit the server never refused")
        #expect(model.preferences?.marketingPush == false, "Discard kept the refused value")
        await model.waitForPendingSave()
        #expect(
            repository.bodies == [["marketingPush"], ["weeklyDigestEnabled"], ["weeklyDigestEnabled"]],
            "Discard did not re-send the unrefused edit, or re-sent the refused key: \(repository.bodies)"
        )
        #expect(model.confirmedPreferences?.weeklyDigestEnabled == true)
        #expect(model.confirmedPreferences?.marketingPush == false)
        #expect(model.syncState == .synced)
        #expect(model.hasUnsyncedChanges == false)
    }

    /// Round-2 pin (red-team N5): a record an earlier build wrote (a rejection
    /// and no `held`, the b6b6408 format) holds its whole patch refused after
    /// the upgrade: shown, never re-sent by a load, foreground or a later
    /// edit, until Send Again sends it or Discard drops it.
    @Test("an older stored record with a rejection and no held keys stays held, shown and unsent until Send Again or Discard")
    func olderRejectedRecordWithoutHeldKeysStaysHeld() async throws {
        let refused = NotificationSettingsModel.Failure(
            code: "invalid_notification_prefs", message: "Unknown notification preference key"
        )
        let older = OlderPendingPreferenceRecord(patch: NotificationPreferencesPatch(marketingPush: true), rejection: refused)

        // Send Again.
        let store = makeStore()
        try store.set(older, forKey: NotificationSettingsModel.pendingChangeKey)
        let repository = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let model = makeModel(repository: repository, store: store)
        await model.onAppear()
        await model.waitForPendingSave()
        #expect(model.syncState == .rejected(refused), "the older record's rejection was lost: \(model.syncState)")
        #expect(model.preferences?.marketingPush == true, "the held value is not shown")
        #expect(model.hasUnsyncedChanges)
        await model.onForeground()
        await model.waitForPendingSave()
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(repository.bodies == [["weeklyDigestEnabled"]], "the refused key went without Send Again: \(repository.bodies)")
        #expect(model.syncState == .rejected(refused))
        #expect(model.preferences?.marketingPush == true)
        await model.retry()
        #expect(repository.bodies == [["weeklyDigestEnabled"], ["marketingPush"]])
        #expect(model.syncState == .synced)
        #expect(model.hasUnsyncedChanges == false)

        // Discard.
        let otherStore = makeStore()
        try otherStore.set(older, forKey: NotificationSettingsModel.pendingChangeKey)
        let discarding = RecordingPreferencesRepository(preferences: .fixtureDefault)
        let discardModel = makeModel(repository: discarding, store: otherStore)
        await discardModel.onAppear()
        await discardModel.waitForPendingSave()
        #expect(discarding.bodies.isEmpty, "a load re-sent the refused key: \(discarding.bodies)")
        #expect(discardModel.preferences?.marketingPush == true)
        await discardModel.discardPendingChanges()
        await discardModel.waitForPendingSave()
        #expect(discarding.bodies.isEmpty, "Discard sent the refused key: \(discarding.bodies)")
        #expect(discardModel.preferences?.marketingPush == false)
        #expect(discardModel.syncState == .synced)
        #expect(discardModel.hasUnsyncedChanges == false)
    }
}

/// The retained-change record exactly as b6b6408 stored it: a patch and a
/// rejection, with no `held` key.
private struct OlderPendingPreferenceRecord: Encodable {
    let patch: NotificationPreferencesPatch
    let rejection: NotificationSettingsModel.Failure
}

// MARK: - A repository that records every PATCH body

/// Records the `notifications` keys of every PATCH body it is asked to send
/// (accepted, rejected or failed), encoded exactly as the wire body is
/// (``NotificationSettingsUpdate``). It can refuse the next PATCH permanently
/// (400 `invalid_notification_prefs`), fail it transiently (offline), or hold
/// the next PATCH unanswered until the test releases it.
final class RecordingPreferencesRepository: NotificationPreferencesRepository, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var server: NotificationPreferences
    private var recorded: [[String]] = []
    var rejectNext = false
    var failNextTransiently = false
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?
    private let arrivals: AsyncStream<Void>
    private let arrived: AsyncStream<Void>.Continuation

    init(preferences: NotificationPreferences) {
        server = preferences
        (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
    }

    /// The next PATCH is recorded, then waits for ``releaseHeldRequest()``.
    func holdNext() { lock.withLock { holding = true } }

    /// Returns once the held PATCH has arrived.
    func waitForHeldRequest() async {
        for await _ in arrivals { return }
    }

    func releaseHeldRequest() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { held = nil }
            return held
        }?.resume()
    }

    /// The sorted `notifications` keys of each body, in order.
    var bodies: [[String]] { lock.withLock { recorded } }

    func fetchPreferences() async throws -> NotificationPreferences {
        lock.withLock { server }
    }

    func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        let data = try JSONEncoder().encode(NotificationSettingsUpdate(patch: patch))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let keys = ((object?["notifications"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
        lock.withLock { recorded.append(keys) }
        if lock.withLock({ () -> Bool in defer { holding = false }; return holding }) {
            await withCheckedContinuation { continuation in
                lock.withLock { held = continuation }
                arrived.yield()
            }
        }
        if rejectNext {
            rejectNext = false
            throw AppError.invalidInput(
                "Unknown notification preference key",
                envelope: .init(code: "invalid_notification_prefs", message: "Unknown notification preference key", requestId: "r1")
            )
        }
        if failNextTransiently {
            failNextTransiently = false
            throw AppError.offline
        }
        return lock.withLock {
            server = patch.applied(to: server)
            return server
        }
    }
}
