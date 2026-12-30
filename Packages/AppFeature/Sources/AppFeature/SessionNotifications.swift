import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Models
import Networking
import NotificationsFeature
import Observation
import Persistence
@preconcurrency import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - SessionNotifications

/// One account's notification graph and its single local-reminder owner.
///
/// It holds the account's APNs registration, Notification Settings and inbox
/// models, and it is the ONLY production path that schedules a local
/// notification (CL-041, invariant 14): `CommitmentRepository` announces changes
/// and adds nothing, and `ReviewNotificationScheduler` schedules nothing.
///
/// **When it reschedules.** On activation and resume; on every foreground
/// (`UIApplication.willEnterForegroundNotification`) and every move to the
/// background (`didEnterBackgroundNotification`), both observed here behind
/// ``SessionNotificationTriggers`` — never through `AppRootView`'s `scenePhase`;
/// after every change of ``NotificationSettingsModel/preferences`` (a toggle, a
/// confirmed save, the onboarding reminder answer that `OnboardingReminderBridge`
/// writes into the same model); and when a commitment changes. The background
/// pass is how a reading or a review session done in this visit reaches the
/// reminders before the app is suspended: it re-reads the streak and the due
/// total, so tonight's streak warning is withdrawn once the server confirms
/// today's reading, without waiting for the next foreground. Each pass derives
/// every kind from the current inputs, so after it the pending `cf.local.*`
/// requests are what `LocalNotificationScheduler` derives from them.
///
/// **While the app stays in the foreground.** A local request that fires then
/// reaches `AppDelegate.userNotificationCenter(_:willPresent:)`, which asks
/// ``NotificationPresentationGate`` first. For the streak warning (and its
/// snoozed copy) this owner re-reads the streak from the server: when the server
/// confirms a reading today, the warning is not shown and a pass withdraws it
/// (``shouldPresent(_:)``). An unknown streak leaves the warning as scheduled.
///
/// **What it reads.** Preferences: the model's presented values (server-confirmed
/// with this device's retained change laid over them; `nil` while unknown, and
/// then nothing is touched). The streak: the account's engagement repository,
/// the source `StreakModel` reads (W0-ENGAGE02), accepted only when the server
/// answered it today, so `readToday` and `confirmedStreak` are the server's
/// (V0-08; its last active day, which a passed chapter quiz moves and reading
/// alone does not), re-read on every pass (a cached answer is not a
/// confirmation). Reviews: the server's total of cards due now
/// (`GET /book/me/reviews?mode=stats`, re-read on every pass); the reminder
/// fires a while after the pass that found cards waiting
/// (`LocalNotificationScheduler.reviewsWaitingDelay`). No deployed
/// producer this package may call names a card's FUTURE due date (the
/// `?mode=all` deck needs a new producer, an owner question). Active commitments:
/// `GET /book/me/commitments`. A source that failed leaves its kind's request
/// untouched: neither cancelled nor scheduled from a guess (invariant 15).
/// Without notification permission the scheduler adds nothing.
///
/// **The process-global ledger and cap.** Scoped out: the session's scheduler
/// is built with no ``CoordinatorGate``, so `NotificationCoordinator.shared`'s
/// recently-notified ledger and daily cap are consulted by no production path,
/// and one account's history can never suppress another's reminders. (The
/// gate's same-day dedup would also suppress every reschedule after the first.)
///
/// **Snooze.** While active, the owner installs its handler on the device's
/// ``NotificationSnoozeResponder`` and records this account's quiet hours there,
/// so a Snooze tap that launches the app in the background (no session running)
/// is still answered. Session end removes the handler and the record.
///
/// **Session end.** `quiesce()` asks the backend to remove this device's row
/// (the only place that may send `POST /book/me/devices/unregister`), clears
/// the settings and inbox state and zeroes the icon badge. `invalidate()` sends
/// nothing: it retains an account-namespaced removal claim for a token the
/// backend has not acknowledged removing, zeroes the badge, and removes every
/// pending and delivered local request this account created — `cf.local.*`
/// (snoozed copies included) and the legacy `commitment_followup_<id>` and
/// `review-due-<epoch>` ids. Guests have no session graph, so they schedule
/// nothing.
@MainActor
final class SessionNotifications {
    let apnsManager: APNSRegistrationManager
    let settingsModel: NotificationSettingsModel
    let inboxModel: NotificationInboxModel

    private let scheduler: LocalNotificationScheduler
    private let sources: SessionReminderSources
    private let environment: SessionNotificationEnvironment
    /// The account's storage namespace: the key of its Snooze record.
    private let account: String
    private let ownerID = UUID()
    /// The foreground-presentation hook this owner installs while active.
    private let presentation: NotificationPresentationGate

    private var isActive = false
    private var generation = 0
    private var watchers: [Task<Void, Never>] = []
    private var runner: Task<Void, Never>?
    private var owed: SessionReminderWork?
    private var inputs = SessionReminderInputs()

    /// Reschedule passes that ran to the scheduler. For tests.
    private(set) var completedPasses = 0

    init(
        apnsManager: APNSRegistrationManager,
        settingsModel: NotificationSettingsModel,
        inboxModel: NotificationInboxModel,
        sources: SessionReminderSources,
        environment: SessionNotificationEnvironment,
        account: String
    ) {
        self.account = account
        self.apnsManager = apnsManager
        self.settingsModel = settingsModel
        // One asking path: the manager that registers the device is the one that asks iOS.
        settingsModel.systemPermissionRequest = { [weak apnsManager] in await apnsManager?.requestPermission() }
        self.inboxModel = inboxModel
        self.sources = sources
        self.environment = environment
        presentation = environment.presentation
        // No gate: see "The process-global ledger and cap" above.
        scheduler = LocalNotificationScheduler(
            center: environment.center,
            clock: environment.clock,
            coordinator: nil
        )
    }

    // MARK: - Session lifecycle (called by `SessionPrivateGraph`)

    func activate() {
        apnsManager.start()
        start()
    }

    func quiesce() async {
        await stop()
        environment.snooze.forget(account: account)
        _ = await apnsManager.handleSignOut()
        await settingsModel.cancelAndReset()
        await inboxModel.endSession()
    }

    func resume() {
        apnsManager.resume()
        start()
    }

    /// Sends no network request (invariant 11a).
    func invalidate() async {
        await stop()
        environment.snooze.forget(account: account)
        apnsManager.retainRemovalClaimForTeardown()
        apnsManager.stopAndReset()
        await settingsModel.cancelAndReset()
        await inboxModel.endSession()
        await scheduler.removeAllForSessionEnd()
    }

    // MARK: - Snooze

    /// What a Snooze tap does while this session is active: one `cf.local.snooze.`
    /// copy at `NotificationCoordinator.snoozeFireDate(from:)`, moved out of the
    /// account's quiet hours. Returns once the add has settled.
    func snooze(_ content: UNNotificationContent, originalIdentifier: String) async {
        guard isActive else { return }
        await scheduler.snooze(content, originalIdentifier: originalIdentifier, prefs: settingsModel.preferences)
    }

    // MARK: - Foreground presentation

    /// Whether a local notification firing while the app is in the foreground
    /// may be shown. A streak warning (or its snoozed copy) whose claim the server
    /// has since contradicted, by confirming a reading today, is not shown, and a
    /// pass withdraws it. Anything else, an inactive session, or a streak the
    /// server did not confirm on this read leaves the notification shown.
    func shouldPresent(_ identifier: String) async -> Bool {
        let streakWarnings = [
            LocalNotificationID.streakAtRisk,
            NotificationSnoozePolicy.identifier(snoozing: LocalNotificationID.streakAtRisk),
        ]
        // A check cancelled at the gate's bound acts on nothing, whatever its source answered (V5-29 (5)).
        guard isActive, streakWarnings.contains(identifier),
              let read = try? await sources.streak(),
              let streak = ConfirmedStreak(read, now: environment.clock.now),
              streak.readToday, isActive, !Task.isCancelled else { return true }
        inputs.streak = streak
        request([])
        return false
    }

    // MARK: - Triggers

    private func start() {
        guard !isActive else { return }
        isActive = true
        let generation = self.generation
        environment.snooze.install(owner: ownerID) { [weak self] content, identifier in
            await self?.snooze(content, originalIdentifier: identifier)
        }
        presentation.install(owner: ownerID) { [weak self] identifier in
            await self?.shouldPresent(identifier) ?? true
        }
        environment.snooze.record(account: account, preferences: settingsModel.preferences)
        let foreground = environment.triggers.foreground()
        let background = environment.triggers.background()
        let commitmentsChanged = environment.triggers.commitmentsChanged()
        watchers = [
            Task { [weak self] in
                for await _ in foreground { self?.request([.foreground, .inputs]) }
            },
            Task { [weak self] in
                for await _ in background { self?.request([.inputs]) }
            },
            Task { [weak self] in
                for await _ in commitmentsChanged { self?.request([.inputs]) }
            },
        ]
        observePreferences(generation: generation)
        request([.legacyCleanup, .preferences, .inputs])
    }

    private func stop() async {
        environment.snooze.remove(owner: ownerID)
        presentation.remove(owner: ownerID)
        isActive = false
        generation &+= 1
        watchers.forEach { $0.cancel() }
        watchers = []
        owed = nil
        let running = runner
        runner = nil
        running?.cancel()
        // A pass waiting on a settings GET returns at this cancellation (the model stops waiting,
        // V5-29 (4)); any other pass is waited for, so no reschedule lands after session end.
        await running?.value
    }

    /// Re-arms after every change of the presented preferences, for as long as
    /// this activation lasts.
    private func observePreferences(generation: Int) {
        withObservationTracking {
            _ = settingsModel.preferences
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.generation == generation else { return }
                self.request([])
                self.observePreferences(generation: generation)
            }
        }
    }

    private func request(_ work: SessionReminderWork) {
        guard isActive else { return }
        owed = (owed ?? []).union(work)
        guard runner == nil else { return }
        let generation = self.generation
        runner = Task { [weak self] in await self?.drain(generation: generation) }
    }

    private func drain(generation: Int) async {
        while isCurrent(generation), let work = owed {
            owed = nil
            await pass(work, generation: generation)
        }
        if self.generation == generation { runner = nil }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        isActive && self.generation == generation && !Task.isCancelled
    }

    // MARK: - One pass

    private func pass(_ work: SessionReminderWork, generation: Int) async {
        if work.contains(.legacyCleanup) { await removeLegacyCommitmentRequests() }
        if work.contains(.foreground) {
            // The model's own foreground entry point: refreshes permission and
            // re-sends a retained preference change (invariant 8).
            if settingsModel.preferences == nil { await settingsModel.onAppear() }
            await settingsModel.onForeground()
        } else if work.contains(.preferences) {
            await settingsModel.onAppear()
        }
        guard isCurrent(generation) else { return }
        if work.contains(.inputs) {
            let loaded = await SessionReminderInputs.load(from: sources, now: environment.clock.now)
            guard isCurrent(generation) else { return }
            inputs = loaded
        }
        // Unknown preferences: no kind can be derived, so nothing is touched.
        guard let preferences = settingsModel.preferences else { return }
        environment.snooze.record(account: account, preferences: preferences)
        let (input, kinds) = inputs.schedulerInput(preferences: preferences)
        await scheduler.reschedule(input: input, kinds: kinds)
        completedPasses += 1
    }

    /// Removes the pending `commitment_followup_<id>` requests an older build scheduled (V5-29 (2)),
    /// which would fire beside their `cf.local.commitment.<id>` replacements until session end. Runs
    /// at activation and resume, before the pass schedules; touches no other request.
    private func removeLegacyCommitmentRequests() async {
        let legacy = await environment.center.pendingRequests().map(\.identifier)
            .filter { $0.hasPrefix("commitment_followup_") }
        if !legacy.isEmpty { environment.center.removeRequests(withIdentifiers: legacy) }
    }

    // MARK: - Test synchronization

    /// Waits until no pass is owed or running.
    func waitUntilIdle() async {
        while let running = runner {
            await running.value
            await Task.yield()
        }
    }
}

// MARK: - Work

struct SessionReminderWork: OptionSet, Sendable {
    let rawValue: Int
    /// Load the preferences (activation, resume).
    static let preferences = SessionReminderWork(rawValue: 1 << 0)
    /// The app came to the foreground.
    static let foreground = SessionReminderWork(rawValue: 1 << 1)
    /// Re-read the streak, the due-review total and the commitments.
    static let inputs = SessionReminderWork(rawValue: 1 << 2)
    /// Remove an older build's legacy commitment requests (activation, resume).
    static let legacyCleanup = SessionReminderWork(rawValue: 1 << 3)
}

// MARK: - Inputs

/// Where the owner reads its inputs from: this account's sources only.
struct SessionReminderSources: Sendable {
    /// The streak and when the server answered it.
    let streak: @Sendable () async throws -> EngagementRead<StreakState>
    /// The server's total of cards due now, or `nil` when it could not be read.
    let dueReviews: @Sendable () async -> Int?
    /// The commitments the server lists.
    let commitments: @Sendable () async throws -> [Commitment]

    /// The production sources: the account's engagement repository (the streak
    /// `StreakModel` reads and the due total the dashboard reads), and this
    /// account's commitments. Every read asks the server (`forceRefresh`): the
    /// repository serves a value it holds as cached (`EngagementRead.isFromCache`),
    /// which says nothing about a reading or a review done since.
    static func live(
        engagement: EngagementRepository,
        commitments: CommitmentRepository
    ) -> SessionReminderSources {
        SessionReminderSources(
            streak: { try await engagement.readStreak(forceRefresh: true) },
            dueReviews: { await engagement.fetchDueReviewTotal(forceRefresh: true) },
            commitments: { try await commitments.fetchCommitments(forceRefresh: true).value }
        )
    }
}

/// The streak facts a reminder may state: the server's, from today's answer.
struct ConfirmedStreak: Sendable, Equatable {
    let currentStreak: Int
    let readToday: Bool

    /// `nil` when the answer is from an earlier day (it says nothing about
    /// whether there is a streak to lose tonight), or when the server did not
    /// answer this read (a cached copy may predate a reading done since).
    init?(_ read: EngagementRead<StreakState>, now: Date, calendar: Calendar = .current) {
        guard !read.isFromCache, calendar.isDate(read.fetchedAt, inSameDayAs: now) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: now)
        currentStreak = read.value.currentStreak
        // `StreakModel.serverConfirmsReadingToday`: the server's `lastActivityDate`
        // is today's date key, on a live streak.
        readToday = read.value.currentStreak > 0 && read.value.lastActivityDate == today
    }
}

/// The last loaded inputs; `nil` is unknown (the source failed).
struct SessionReminderInputs: Sendable {
    var streak: ConfirmedStreak?
    var dueReviews: Int?
    var commitments: [Commitment]?

    static func load(from sources: SessionReminderSources, now: Date) async -> SessionReminderInputs {
        async let streak = try? sources.streak()
        async let dueReviews = sources.dueReviews()
        async let commitments = try? sources.commitments()
        return SessionReminderInputs(
            streak: await streak.flatMap { ConfirmedStreak($0, now: now) },
            dueReviews: await dueReviews,
            commitments: await commitments
        )
    }

    /// The scheduler input, and the kinds it may touch: the reading reminder
    /// needs only the preferences; every other kind needs its own source.
    func schedulerInput(preferences: NotificationPreferences) -> (LocalSchedulerInput, LocalReminderKinds) {
        var kinds: LocalReminderKinds = [.readingReminder]
        if streak != nil { kinds.insert(.streakAtRisk) }
        if dueReviews != nil { kinds.insert(.reviewDue) }
        if commitments != nil { kinds.insert(.commitmentFollowup) }
        let input = LocalSchedulerInput(
            prefs: preferences,
            cards: [],
            commitments: commitments ?? [],
            readToday: streak?.readToday ?? false,
            confirmedStreak: streak?.currentStreak,
            reviewsDueNow: dueReviews
        )
        return (input, kinds)
    }
}

// MARK: - Platform seams

/// When the owner runs, platform-neutral.
struct SessionNotificationTriggers: Sendable {
    let foreground: @MainActor @Sendable () -> AsyncStream<Void>
    let background: @MainActor @Sendable () -> AsyncStream<Void>
    let commitmentsChanged: @MainActor @Sendable () -> AsyncStream<Void>

    /// `UIApplication.willEnterForegroundNotification` (its raw name off iOS).
    static let foregroundName: Notification.Name = {
        #if canImport(UIKit)
        UIApplication.willEnterForegroundNotification
        #else
        Notification.Name("UIApplicationWillEnterForegroundNotification")
        #endif
    }()

    /// `UIApplication.didEnterBackgroundNotification` (its raw name off iOS).
    static let backgroundName: Notification.Name = {
        #if canImport(UIKit)
        UIApplication.didEnterBackgroundNotification
        #else
        Notification.Name("UIApplicationDidEnterBackgroundNotification")
        #endif
    }()

    /// The app's own notifications on `NotificationCenter.default`.
    static let system = posted(on: .default)

    /// ``foregroundName``, ``backgroundName`` and
    /// `CommitmentRepository.didChangeNotification`, as posted on `center`.
    static func posted(on center: NotificationCenter) -> SessionNotificationTriggers {
        SessionNotificationTriggers(
            foreground: { relay(foregroundName, on: center) },
            background: { relay(backgroundName, on: center) },
            commitmentsChanged: { relay(CommitmentRepository.didChangeNotification, on: center) }
        )
    }

    @MainActor
    private static func relay(_ name: Notification.Name, on center: NotificationCenter) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                for await _ in center.notifications(named: name) {
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Everything the owner touches outside the account graph.
struct SessionNotificationEnvironment {
    let center: any NotificationSchedulingCenter
    let clock: any NotificationClock
    let badge: any NotificationBadgeSink
    let triggers: SessionNotificationTriggers
    /// The device's Snooze responder (``NotificationSnoozeResponder``).
    let snooze: NotificationSnoozeResponder
    /// The device's foreground-presentation hook (``NotificationPresentationGate``).
    let presentation: NotificationPresentationGate

    /// The system on iOS. A host build (package tests on macOS, which have no
    /// app bundle for `UNUserNotificationCenter`) gets a center that is never
    /// authorized and holds nothing.
    @MainActor
    static var live: SessionNotificationEnvironment {
        #if os(iOS)
        SessionNotificationEnvironment(
            center: SystemNotificationSchedulingCenter(),
            clock: SystemNotificationClock(),
            badge: AppIconBadge.system,
            triggers: .system,
            snooze: .shared,
            presentation: .shared
        )
        #else
        SessionNotificationEnvironment(
            center: HostSchedulingCenter(),
            clock: SystemNotificationClock(),
            badge: AppIconBadge.system,
            triggers: .system,
            snooze: NotificationSnoozeResponder(
                center: HostSchedulingCenter(), clock: SystemNotificationClock(),
                defaults: UserDefaults(suiteName: "com.chapterflow.host-snooze") ?? .standard
            ),
            presentation: NotificationPresentationGate()
        )
        #endif
    }
}

#if !os(iOS)
/// Never authorized, holds nothing.
private struct HostSchedulingCenter: NotificationSchedulingCenter {
    func isAuthorized() async -> Bool { false }
    func addRequest(_ request: UNNotificationRequest) async throws {}
    func removeRequests(withIdentifiers ids: [String]) {}
    func removeAllPendingRequests() {}
    func pendingRequests() async -> [UNNotificationRequest] { [] }
    func deliveredIdentifiers() async -> [String] { [] }
    func removeDeliveredRequests(withIdentifiers ids: [String]) {}
}

private struct SessionHostNotificationAuthorizer: NotificationAuthorizerProtocol {
    func currentStatus() async -> NotificationPermissionStatus { .denied }
    func requestAuthorization() async -> NotificationAuthorizationOutcome { .denied }
    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}
#endif

// MARK: - Composition

extension SessionNotifications {
    /// What `SessionPrivateGraph` hands over to compose the account's
    /// notification graph.
    struct Composition {
        let context: AccountContext
        let session: SessionManager
        let permit: SessionWorkPermit
        /// Outlives `permit` until sign-out work is done: APNs registration and
        /// removal use the client bound to it.
        let teardownPermit: SessionWorkPermit
        let apiClientFactory: LiveAPIClientFactory
        let client: any APIClientProtocol
        let store: KeyValueStore
        let engagement: EngagementRepository
    }

    /// The account's notification graph, as `SessionPrivateGraph` composes it.
    static func make(
        _ graph: Composition,
        environment: SessionNotificationEnvironment = .live
    ) -> SessionNotifications {
        #if os(iOS)
        let authorizer: any NotificationAuthorizerProtocol = NotificationAuthorizer()
        #else
        let authorizer: any NotificationAuthorizerProtocol = SessionHostNotificationAuthorizer()
        #endif
        let teardownTokenProvider = AccountBoundSessionTokenProvider(
            context: graph.context, session: graph.session, permit: graph.teardownPermit
        )
        let teardownClient = SessionScopedAPIClient(
            base: graph.apiClientFactory.make(tokenProvider: teardownTokenProvider),
            context: graph.context, session: graph.session, permit: graph.teardownPermit
        )
        let client = graph.client
        return SessionNotifications(
            apnsManager: APNSRegistrationManager(
                authorizer: authorizer,
                repository: LiveDeviceRegistrationRepository(apiClient: teardownClient),
                storageNamespace: graph.context.storageNamespace
            ),
            settingsModel: NotificationSettingsModel(
                repository: LiveNotificationPreferencesRepository(apiClient: client),
                authorizer: authorizer,
                pendingStore: graph.store
            ),
            inboxModel: NotificationInboxModel(
                repository: LiveNotificationInboxRepository(
                    apiClient: client, storageNamespace: graph.context.storageNamespace, workPermit: graph.permit
                ),
                badgeSink: environment.badge
            ),
            sources: .live(engagement: graph.engagement, commitments: CommitmentRepository(apiClient: client)),
            environment: environment,
            account: graph.context.storageNamespace
        )
    }
}

extension SessionPrivateGraph {
    var apnsManager: APNSRegistrationManager { notifications.apnsManager }
    var notificationSettingsModel: NotificationSettingsModel { notifications.settingsModel }
    var notificationInboxModel: NotificationInboxModel { notifications.inboxModel }
}
