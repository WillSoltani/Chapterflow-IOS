import Foundation
import Observation
import CoreKit
import Persistence

#if canImport(UIKit)
import UIKit
#endif

/// Drives the Notification Settings screen.
///
/// Preferences are a server-confirmed value (CR1-contract-decode-exhaustive-05):
/// - ``preferences`` is `nil` until `GET /book/me/settings` answers. A load that
///   fails (transport, 4xx/5xx, decode) leaves it `nil` with ``loadState``
///   `.failed`; the screen then renders no editable control and offers Retry, and
///   nothing is sent. No client default ever reaches the screen or the wire.
/// - A change is laid over the confirmed value at once and retained, durably, in
///   this account's namespaced store as a ``NotificationPreferencesPatch`` of the
///   changed server keys only. It is confirmed only when the PATCH response's
///   `settings.notifications` carries every sent value; the response then becomes
///   the confirmed value. Until then ``syncState`` says the change is saved on
///   this device and not yet synced.
/// - A transient failure (offline, timeout, 5xx, 409 `settings_write_conflict`,
///   401) never blocks later saves (CL-042): the retained change is re-sent on
///   ``retry()``, on the next load (including a later launch of the same
///   account) and on ``onForeground()``. A permanent rejection (400
///   `invalid_notification_prefs` / `invalid_settings_key`, 413
///   `payload_too_large`) stops automatic re-sends and is reported as rejected,
///   with ``retry()`` and ``discardPendingChanges()``. The refused keys stay
///   held, shown and unsent beside later edits until then (V5-29 (3)).
/// - ``NotificationPreferences/reviewReminderEnabled`` has no server key; it is
///   stored on this device in the same account-namespaced store.
@Observable
@MainActor
public final class NotificationSettingsModel {

    // MARK: - State types

    /// Why a load or a save did not succeed, in the terms the screen needs.
    public struct Failure: Equatable, Sendable {
        /// The server's error code, or an ``AppError/code`` for a client-side failure.
        public let code: String
        /// A user-facing explanation.
        public let message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public enum LoadState: Equatable, Sendable {
        /// Nothing requested yet (or reset at session end).
        case notLoaded
        /// `GET /book/me/settings` in flight.
        case loading
        /// The server answered; ``NotificationSettingsModel/preferences`` holds its value.
        case loaded
        /// The load failed: preferences are unknown.
        case failed(Failure)
    }

    public enum SyncState: Equatable, Sendable {
        /// Nothing is waiting for the server: what the screen shows is what the server confirmed.
        case synced
        /// A change is saved on this device and a PATCH carrying it is in flight.
        case sending
        /// A change is saved on this device and not yet synced. `failure` is the
        /// last attempt's transient failure, or `nil` before the first attempt.
        /// It is re-sent on Retry, on the next load and on foreground.
        case pendingRetry(Failure?)
        /// The server permanently rejected the retained change. It is no longer
        /// re-sent automatically; Retry sends it again, Discard drops it and
        /// reloads the server's values.
        case rejected(Failure)
        /// The change could not even be stored on this device; it was not applied.
        case notStored(Failure)
    }

    // MARK: - Observable state

    /// What the screen shows: the server-confirmed preferences with this device's
    /// retained changes laid over them. `nil` unless ``loadState`` is `.loaded`.
    public private(set) var preferences: NotificationPreferences?

    /// The server-confirmed preferences (the last GET, or the last confirmed
    /// PATCH response). `nil` until the server has answered.
    public private(set) var confirmedPreferences: NotificationPreferences?

    public private(set) var loadState: LoadState = .notLoaded

    public private(set) var syncState: SyncState = .synced

    /// The current OS authorization status (updated on appear and foreground resume).
    public private(set) var permissionStatus: NotificationPermissionStatus = .notDetermined

    /// Asks iOS for permission through the session's one asking path. `nil`: nothing can ask, so no button shows.
    public var systemPermissionRequest: (@MainActor () async -> Void)?

    /// Whether the screen offers to ask iOS: only after the permission was read and found never asked.
    public var offersPermissionRequest: Bool {
        permissionStatus == .notDetermined && loadState != .notLoaded && systemPermissionRequest != nil
    }

    /// Whether the load is running.
    public var isLoading: Bool { loadState == .loading }

    /// The last save failure, when one is outstanding (transient or rejected).
    public var saveError: Error? {
        switch syncState {
        case .pendingRetry(let failure?): return PreferencesSyncError(failure: failure)
        case .rejected(let failure), .notStored(let failure): return PreferencesSyncError(failure: failure)
        case .synced, .sending, .pendingRetry(nil): return nil
        }
    }

    /// Whether this device holds a change the server has not confirmed.
    public var hasUnsyncedChanges: Bool { pendingChange() != nil }

    /// What the quiet-hours footer may state (invariant 18), or `nil` when the
    /// shown quiet hours are not in force.
    public struct QuietHoursNotice: Equatable, Sendable {
        public let start: String
        public let end: String
        /// The server holds this same window in force (its confirmed value), so
        /// it does not send a push inside it (W1-BE-INFRA-IAP invariant 7). A
        /// window this device has not synced, or the server rejected, claims
        /// nothing about server pushes.
        public let serverSuppressesPushes: Bool

        /// The footer, sentence by sentence, as the screen draws it: what this
        /// device does with the window, then, only for a window the server
        /// confirmed, what the server does. The screen adds no copy of its own.
        public var footer: [String] {
            var lines = [String(localized: "Reminders this device schedules between \(start) and \(end) are moved to \(end).")]
            if serverSuppressesPushes {
                lines.append(String(localized: "ChapterFlow's server doesn't send pushes between \(start) and \(end)."))
            }
            return lines
        }
    }

    /// The device moves its own reminders out of the SHOWN window (a retained
    /// change counts: reminders are this device's behaviour); the server
    /// suppresses pushes only in the window it CONFIRMED. A window whose start
    /// equals its end is empty on the device and on the server, so it claims
    /// nothing (V5-29 (1)).
    public var quietHoursNotice: QuietHoursNotice? {
        guard let prefs = preferences, prefs.quietHoursInForce,
              let start = prefs.quietHoursStart, let end = prefs.quietHoursEnd, start != end else { return nil }
        let server = confirmedPreferences
        let serverHoldsIt = server?.quietHoursInForce == true
            && server?.quietHoursStart == start && server?.quietHoursEnd == end
        return QuietHoursNotice(start: start, end: end, serverSuppressesPushes: serverHoldsIt)
    }

    // MARK: - Dependencies

    private let repository: any NotificationPreferencesRepository
    private let authorizer: any NotificationAuthorizerProtocol
    private let pendingStore: KeyValueStore
    private let deviceTimeZone: @Sendable () -> String
    private let log = AppLog(category: .notifications)
    private var lifecycleGeneration = 0
    private var saveTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?

    /// The retained, not-yet-confirmed change (``PendingPreferenceChange``), in the
    /// account-namespaced store.
    static let pendingChangeKey = "notifications.pending-preference-change"
    /// The device-local review-reminder choice, in the account-namespaced store.
    static let reviewReminderKey = "notifications.review-reminder-enabled"

    // MARK: - Init

    /// - Parameters:
    ///   - pendingStore: the signed-in account's namespaced store. Only this
    ///     account's scope ever reads, re-sends or clears what it retains.
    ///   - deviceTimeZone: the device's IANA zone, sent as `reminderTimezone`
    ///     with a reminder-time or quiet-hours change.
    public init(
        repository: any NotificationPreferencesRepository,
        authorizer: any NotificationAuthorizerProtocol,
        pendingStore: KeyValueStore,
        deviceTimeZone: @escaping @Sendable () -> String = { TimeZone.current.identifier }
    ) {
        self.repository = repository
        self.authorizer = authorizer
        self.pendingStore = pendingStore
        self.deviceTimeZone = deviceTimeZone
    }

    // MARK: - Lifecycle

    /// Call from `.task` in the settings view. Loads once; after a failed load it
    /// tries again.
    public func onAppear() async {
        let generation = lifecycleGeneration
        await refreshPermissionStatus(generation: generation)
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        await load(generation: generation)
    }

    /// Call when the app returns to the foreground: refreshes the OS permission
    /// and re-sends a retained change that is not rejected.
    public func onForeground() async {
        let generation = lifecycleGeneration
        await refreshPermissionStatus(generation: generation)
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        resendRetainedChangeIfAllowed(generation: generation)
    }

    /// The screen's Turn On Notifications: asks iOS, then shows its answer. When
    /// iOS allows them (now, or already before the tap), the account's push
    /// switch goes on too: the server pushes only while `channels.push` is true
    /// (`push-fanout-core.ts`). Only this tap and the onboarding answer
    /// (``applyReadingReminderAnswer(reminderTimeLocal:enabled:)``) turn it on;
    /// a launch, a refresh or a foreground never does.
    public func requestPermission() async {
        let generation = lifecycleGeneration
        await systemPermissionRequest?()
        await refreshPermissionStatus(generation: generation)
        guard lifecycleGeneration == generation,
              permissionStatus == .authorized || permissionStatus == .provisional else { return }
        if loadState == .loaded, preferences != nil {
            // Shown as on after a refusal, so no change is left to find: the tap sends it again.
            let owed = confirmedPreferences?.channels.push == true ? nil : true
            update({ $0.channels.push = true }, sending: NotificationPreferencesPatch(channelsPush: owed))
        } else {
            retainUntilLoaded(NotificationPreferencesPatch(channelsPush: true))
            await load(generation: generation)
        }
    }

    /// The screen's Retry: reloads after a failed load, otherwise sends the
    /// retained change again (also after a rejection).
    public func retry() async {
        let generation = lifecycleGeneration
        switch loadState {
        case .notLoaded, .failed:
            await load(generation: generation)
        case .loading:
            await loadTask?.value
        case .loaded:
            guard var change = pendingChange() else { return }
            if case .rejected = syncState, let held = change.held { // Send Again: the refused keys go with any later edit.
                (change.patch, change.held, change.rejection) = (held.merging(change.patch), nil, nil)
                guard store(change) else { return }
            }
            startSaveWorkerIfNeeded(generation: generation)
            await saveTask?.value
        }
    }

    /// Discard: drops the change the server refused and reloads the server's values. A retained change
    /// it did not refuse is kept and re-sent. Nothing the server refused is dropped without this call.
    public func discardPendingChanges() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        let task = saveTask
        task?.cancel()
        await task?.value
        saveTask = nil
        if var kept = pendingChange(), !kept.patch.isEmpty {
            (kept.held, kept.rejection) = (nil, nil)
            _ = store(kept)
        } else {
            pendingStore.removeValue(forKey: Self.pendingChangeKey)
        }
        preferences = nil
        confirmedPreferences = nil
        loadState = .notLoaded
        syncState = .synced
        await load(generation: generation)
    }

    // MARK: - Load

    private func load(generation: Int) async {
        if let loadTask {
            await Self.waitUnlessCancelled(for: loadTask)
            return
        }
        guard lifecycleGeneration == generation, !Task.isCancelled, preferences == nil else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(generation: generation)
            if self.lifecycleGeneration == generation { self.loadTask = nil }
        }
        loadTask = task
        await Self.waitUnlessCancelled(for: task)
    }

    /// Waits for the shared load, but stops waiting once the waiter is cancelled
    /// (V5-29 (4)): a session pass cancelled at session end must not wait out a
    /// settings GET, which runs in this model's own task. The load carries on
    /// for anyone else waiting; its late answer for an ended scope writes nothing.
    private static func waitUnlessCancelled(for task: Task<Void, Never>) async {
        let (finished, signal) = AsyncStream.makeStream(of: Void.self)
        Task { await task.value; signal.finish() }
        for await _ in finished {}
    }

    private func performLoad(generation: Int) async {
        loadState = .loading
        do {
            let fetched = try await repository.fetchPreferences()
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            confirmedPreferences = fetched
            loadState = .loaded
            let change = pendingChange()
            preferences = presented(confirmed: fetched, patch: change?.shown)
            if let change, !change.patch.isEmpty {
                syncState = .pendingRetry(nil)
                // Re-send on the next load: this covers a change retained by an
                // earlier launch of the same account.
                startSaveWorkerIfNeeded(generation: generation)
            } else {
                syncState = change?.rejection.map(SyncState.rejected) ?? .synced
            }
        } catch {
            guard lifecycleGeneration == generation, !Task.isCancelled, !(error is CancellationError) else {
                if lifecycleGeneration == generation { loadState = .notLoaded }
                return
            }
            log.error("Failed to load notification preferences")
            preferences = nil
            confirmedPreferences = nil
            loadState = .failed(Self.failure(from: error))
        }
    }

    // MARK: - Change

    /// Applies a change to the shown preferences, retains the changed server keys
    /// durably and sends them. A no-op until the server's values have loaded.
    public func update(_ mutation: (inout NotificationPreferences) -> Void) {
        update(mutation, sending: NotificationPreferencesPatch())
    }

    private func update(_ mutation: (inout NotificationPreferences) -> Void, sending owed: NotificationPreferencesPatch) {
        guard loadState == .loaded, let current = preferences else { return }
        var next = current
        mutation(&next)
        Self.completeQuietHours(&next, from: current)

        if next.reviewReminderEnabled != current.reviewReminderEnabled {
            do {
                try pendingStore.set(next.reviewReminderEnabled, forKey: Self.reviewReminderKey)
            } catch {
                log.error("Failed to store the device-local review reminder choice")
                next.reviewReminderEnabled = current.reviewReminderEnabled
            }
        }

        let delta = NotificationPreferencesPatch.changes(
            from: current, to: next, deviceTimeZone: deviceTimeZone()
        ).merging(owed)
        guard !delta.isEmpty else {
            preferences = next
            return
        }
        guard store(retainedChange(adding: delta)) else {
            syncState = .notStored(Failure(
                code: "local_store_unavailable",
                message: String(localized: "This change couldn't be saved on this device.")
            ))
            return
        }
        preferences = delta.applied(to: next)
        if saveTask == nil { syncState = .pendingRetry(nil) }
        startSaveWorkerIfNeeded(generation: lifecycleGeneration)
    }

    /// The onboarding reminder answer (`OnboardingReminderBridge`), a claimed unit
    /// of user work. With the server's values loaded it is an ordinary
    /// ``update(_:)``. While they are unknown (the load failed) it is not dropped:
    /// its keys are retained in this account's store as a change made on this
    /// screen is, and the next successful load lays them over the server's values
    /// and sends them. Nothing is sent before a load succeeds.
    ///
    /// `enabled` is true only when the reader accepted and iOS allowed
    /// notifications, so it turns the account's push switch on as well. `false`
    /// says nothing about the switch and leaves it alone.
    public func applyReadingReminderAnswer(reminderTimeLocal: String, enabled: Bool) {
        if loadState == .loaded, preferences != nil {
            update { prefs in
                prefs.reminderTimeLocal = reminderTimeLocal
                prefs.readingReminderEnabled = enabled
                if enabled { prefs.channels.push = true }
            }
            return
        }
        retainUntilLoaded(NotificationPreferencesPatch(
            channelsPush: enabled ? true : nil, readingReminderEnabled: enabled,
            reminderTimeLocal: reminderTimeLocal, reminderTimezone: deviceTimeZone()
        ))
    }

    /// Retains a change the reader made while the server's values are unknown.
    /// The next successful load lays it over them and sends it.
    private func retainUntilLoaded(_ answer: NotificationPreferencesPatch) {
        guard store(retainedChange(adding: answer)) else {
            log.error("Failed to retain a change made before the preferences loaded")
            syncState = .notStored(Failure(
                code: "local_store_unavailable",
                message: String(localized: "This change couldn't be saved on this device.")
            ))
            return
        }
    }

    /// Turning quiet hours on with no stored times proposes 22:00-08:00, and
    /// those times are sent with the flag: the server enforces quiet hours only
    /// with both times well-formed (`push-fanout-core.ts:102-105`).
    private static func completeQuietHours(_ next: inout NotificationPreferences, from current: NotificationPreferences) {
        guard next.quietHoursEnabled, !current.quietHoursEnabled else { return }
        if next.quietHoursStart.map(NotificationPreferences.isWellFormedTime) != true {
            next.quietHoursStart = "22:00"
        }
        if next.quietHoursEnd.map(NotificationPreferences.isWellFormedTime) != true {
            next.quietHoursEnd = "08:00"
        }
    }

    /// The record after a user's edit `delta` (V5-29 (3)). A retained change the server has not refused
    /// rides along (S11 item 1). Keys it refused stay held: shown, unsent, never dropped, until Send Again
    /// or Discard; a refused key goes out again only when this edit carries it (the edit replaces it).
    private func retainedChange(adding delta: NotificationPreferencesPatch) -> PendingPreferenceChange {
        var change = pendingChange() ?? PendingPreferenceChange(patch: NotificationPreferencesPatch())
        change.patch = change.patch.merging(delta)
        change.held = change.held.map { $0.merging(delta).removingConfirmed(delta) } // without delta's keys
        if change.held?.isEmpty != false { (change.held, change.rejection) = (nil, nil) }
        return change
    }

    // MARK: - Save

    private func resendRetainedChangeIfAllowed(generation: Int) {
        guard loadState == .loaded, pendingChange()?.patch.isEmpty == false else { return }
        startSaveWorkerIfNeeded(generation: generation)
    }

    private func startSaveWorkerIfNeeded(generation: Int) {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            guard let self else { return }
            await self.drainPendingChange(generation: generation)
        }
    }

    /// Sends one retained change at a time. A change made while a request is in
    /// flight is merged into the retained change and sent after it, so an older
    /// write never overwrites a newer one.
    private func drainPendingChange(generation: Int) async {
        defer {
            if lifecycleGeneration == generation { saveTask = nil }
        }
        while lifecycleGeneration == generation, !Task.isCancelled,
              let change = pendingChange(), !change.patch.isEmpty {
            let sent = change.patch
            syncState = .sending
            let server: NotificationPreferences
            do {
                server = try await repository.savePreferences(sent)
            } catch {
                guard lifecycleGeneration == generation, !Task.isCancelled, !(error is CancellationError) else { return }
                let failure = Self.failure(from: error)
                guard Self.isPermanentRejection(error) else {
                    log.error("Failed to save notification preferences")
                    syncState = .pendingRetry(failure)
                    return
                }
                log.error("Notification preference change rejected by the server")
                // Only what was sent is refused and held (V5-29 (3)); an edit made while it was in flight is sent next.
                var current = pendingChange() ?? change
                let unsent = current.patch.removingConfirmed(sent)
                let refused = sent.merging(unsent).removingConfirmed(unsent) // `sent` without the keys edited since
                (current.patch, current.rejection) = (unsent, failure)
                current.held = (current.held ?? NotificationPreferencesPatch()).merging(refused)
                syncState = .rejected(failure)
                guard store(current), !unsent.isEmpty else { return }
                continue
            }
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }

            guard sent.isConfirmed(by: server) else {
                // A 200 that does not carry the sent values confirms nothing.
                log.error("Notification preference save not confirmed by the response")
                syncState = .pendingRetry(Failure(
                    code: "not_confirmed",
                    message: String(localized: "The server didn't confirm this change.")
                ))
                return
            }
            confirmedPreferences = server
            var current = pendingChange() ?? PendingPreferenceChange(patch: NotificationPreferencesPatch())
            current.patch = current.patch.removingConfirmed(sent)
            if current.patch.isEmpty, current.held == nil {
                pendingStore.removeValue(forKey: Self.pendingChangeKey)
            } else {
                _ = store(current)
            }
            preferences = presented(confirmed: server, patch: current.shown)
            if current.patch.isEmpty { syncState = current.rejection.map(SyncState.rejected) ?? .synced }
        }
    }

    /// Cancels local transport and clears account-private presentation state.
    /// The retained change stays in this account's store: the same account's
    /// next scope re-sends it; no other account's scope can read it.
    public func cancelAndReset() async {
        lifecycleGeneration &+= 1
        let saving = saveTask
        let loading = loadTask
        saving?.cancel()
        loading?.cancel()
        preferences = nil
        confirmedPreferences = nil
        loadState = .notLoaded
        syncState = .synced
        permissionStatus = .notDetermined
        // Bounded (V5-29 (4)): a request that never answers cannot hold session
        // end. A late answer writes nothing: every write after an await checks
        // the generation bumped above.
        _ = await BoundedSettlement.run(within: Self.teardownBound) {
            await saving?.value
            await loading?.value
        }
        saveTask = nil
        loadTask = nil
    }

    /// How long ``cancelAndReset()`` waits for a cancelled load or save to settle.
    static let teardownBound: Duration = .seconds(1)

    func waitForPendingSave() async {
        let task = saveTask
        await task?.value
    }

    // MARK: - Storage

    func pendingChange() -> PendingPreferenceChange? {
        guard var change = pendingStore.value(PendingPreferenceChange.self, forKey: Self.pendingChangeKey) else { return nil }
        if change.rejection != nil, change.held == nil { (change.held, change.patch) = (change.patch, .init()) } // older record
        return change.patch.isEmpty && change.held?.isEmpty != false ? nil : change
    }

    private func store(_ change: PendingPreferenceChange) -> Bool {
        do {
            try pendingStore.set(change, forKey: Self.pendingChangeKey)
            return true
        } catch {
            log.error("Failed to retain pending notification preferences")
            return false
        }
    }

    private func presented(
        confirmed: NotificationPreferences,
        patch: NotificationPreferencesPatch?
    ) -> NotificationPreferences {
        var shown = patch?.applied(to: confirmed) ?? confirmed
        shown.reviewReminderEnabled = pendingStore.value(Bool.self, forKey: Self.reviewReminderKey)
            ?? NotificationPreferences.DeviceLocalDefault.reviewReminderEnabled
        return shown
    }

    // MARK: - Permission status

    private func refreshPermissionStatus(generation: Int) async {
        let status = await authorizer.currentStatus()
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        permissionStatus = status
    }

    // MARK: - OS Settings deep link

    /// Opens the iOS Settings app to the app's notification page.
    public func openSystemNotificationSettings() {
        #if canImport(UIKit)
        guard let url = URL(string: "app-settings:") else { return }
        Task {
            await UIApplication.shared.open(url)
        }
        #endif
    }
}

extension NotificationSettingsModel.Failure: Codable {}

private struct PreferencesSyncError: LocalizedError {
    let failure: NotificationSettingsModel.Failure
    var errorDescription: String? { failure.message }
}
