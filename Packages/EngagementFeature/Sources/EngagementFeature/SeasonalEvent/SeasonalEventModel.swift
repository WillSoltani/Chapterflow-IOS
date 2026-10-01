import Foundation
import Observation
import CoreKit
import Models
import Persistence

// MARK: - SeasonalEventModel

/// View model for the seasonal-events screen.
///
/// Loads the active event from ``SeasonalEventRepository`` (its `participation`
/// is the user's server-recorded progress), drives the join flow, maintains a
/// live countdown to the event end, and routes the completion moment through
/// ``CelebrationPresenter`` once per account and event.
///
/// Progress is server-derived (OD-07): nothing here posts a chapter. Reading a
/// chapter changes progress on the server; this model shows it on the next load.
///
/// ### Countdown
/// The countdown anchors to **server time** using the offset captured by the
/// repository from the HTTP `Date` response header, not device time. An event
/// whose end date is absent or unparseable has no countdown (`nil`), never one
/// counted from 1970.
@Observable
@MainActor
public final class SeasonalEventModel {

    // MARK: Nested types

    public enum LoadState: Sendable {
        case loading
        case loaded(event: SeasonalEvent?, progress: EventProgress?)
        case error(AppError)
    }

    // MARK: Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isJoining = false
    public private(set) var isRefreshing = false
    /// The last join refusal or failure; the loaded event stays on screen.
    public private(set) var joinError: AppError?

    /// Remaining seconds until the event ends, based on server time; `nil` when
    /// no event is loaded or its end date is unknown (no countdown is drawn).
    public private(set) var secondsRemaining: TimeInterval?

    /// The event the server says is running, once loaded; `nil` while
    /// loading, after a failure, or when none is running.
    public var activeEvent: SeasonalEvent? {
        if case .loaded(let event?, _) = loadState { return event }
        return nil
    }

    /// `true` only once the server has said no event is running — never while
    /// that is still unknown (loading, or a failed read).
    public var isKnownToHaveNoActiveEvent: Bool {
        if case .loaded(nil, _) = loadState { return true }
        return false
    }

    // MARK: Dependencies

    private let repository: SeasonalEventRepository
    private let celebrationPresenter: CelebrationPresenter
    private let celebrationStore: KeyValueStore?
    private let accountKey: String?

    /// Cached copy of ``SeasonalEventRepository/serverTimeOffset`` — updated
    /// each time we successfully fetch the active event. Stored here to avoid
    /// actor-hopping on every countdown tick.
    private var serverTimeOffset: TimeInterval = 0

    // MARK: Tasks

    private let loadSlot = TaskSlot()
    private let countdownSlot = TaskSlot()

    /// The key a celebrated event completion is stored under, in the account's store.
    static func celebratedEventKey(account: String, eventId: String) -> String {
        "engagement.event.celebrated.\(account).\(eventId)"
    }

    // MARK: Init

    /// - Parameters:
    ///   - celebrationStore: this account's key-value store. Without one (and an
    ///     `accountKey`) no completion is celebrated: there is no honest
    ///     "already celebrated" record to check against.
    ///   - accountKey: the signed-in account's identifier.
    public init(
        repository: SeasonalEventRepository,
        celebrationPresenter: CelebrationPresenter,
        celebrationStore: KeyValueStore? = nil,
        accountKey: String? = nil
    ) {
        self.repository = repository
        self.celebrationPresenter = celebrationPresenter
        self.celebrationStore = celebrationStore
        self.accountKey = accountKey
    }

    // MARK: - Intents

    /// Begin loading — call from `.task {}` in the view.
    public func load() {
        guard case .loading = loadState else { return }
        beginLoad()
    }

    /// Force-refresh the event and its participation.
    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    /// Join the active event. The joined state shown afterwards is the server's.
    public func join() {
        guard case .loaded(let event, _) = loadState,
              let event, !event.hasJoined, !isJoining else { return }

        isJoining = true
        joinError = nil
        loadSlot.start { [weak self] in
            guard let self else { return }
            do {
                try await self.repository.joinEvent(eventId: event.eventId)
            } catch let appErr as AppError {
                self.joinError = appErr
            } catch {
                self.joinError = .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            }
            // Re-read the feed either way: it is the server's answer to "joined?".
            await self.performFetch(forceRefresh: true)
            self.isJoining = false
        }
    }

    // MARK: - Private load

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool) async {
        do {
            let event = try await repository.fetchActiveEvent(forceRefresh: forceRefresh)
            // Capture the server time offset now that the repository has it.
            serverTimeOffset = await repository.serverTimeOffset
            var progress: EventProgress?
            if let event, event.hasJoined {
                // Seeded from the feed's `participation`; a 404 is "not joined".
                progress = try await repository.fetchEventProgress(eventId: event.eventId)
            }
            loadState = .loaded(event: event, progress: progress)
            updateCountdown(for: event)
            startCountdownLoop(for: event)
            if let event, let progress, progress.isCompleted {
                celebrateCompletionOnce(event: event)
            }
        } catch let appErr as AppError {
            if case .loaded = loadState { return }
            loadState = .error(appErr)
        } catch {
            if case .loaded = loadState { return }
            loadState = .error(.server(code: "unknown", message: error.localizedDescription, requestId: nil))
        }
    }

    // MARK: - Countdown

    private func updateCountdown(for event: SeasonalEvent?) {
        guard let event, event.isActive, let endDate = event.endDate else {
            secondsRemaining = nil
            return
        }
        let serverNow = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate + serverTimeOffset)
        secondsRemaining = max(0, endDate.timeIntervalSince(serverNow))
    }

    private func startCountdownLoop(for event: SeasonalEvent?) {
        guard let event, event.isActive, event.endDate != nil else {
            countdownSlot.cancel()
            return
        }
        countdownSlot.start { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                await self?.tickCountdown(event: event)
            }
        }
    }

    private func tickCountdown(event: SeasonalEvent) {
        updateCountdown(for: event)
    }

    // MARK: - Celebration

    /// Celebrates a server-confirmed completion once per account and event.
    private func celebrateCompletionOnce(event: SeasonalEvent) {
        guard let celebrationStore, let accountKey else { return }
        let key = Self.celebratedEventKey(account: accountKey, eventId: event.eventId)
        guard celebrationStore.value(Bool.self, forKey: key) != true else { return }
        try? celebrationStore.set(true, forKey: key)
        // Milestones (event completion, badge) survive the MilestonePolicy gate
        // in the presenter; the bonus Insight Points enqueue is dropped there. The
        // milestone haptic is owned by the celebration layer (CelebrationView →
        // DesignSystem `Haptics.milestone`), not fired directly here.
        celebrationPresenter.enqueue(.eventComplete(eventTitle: event.title, badge: event.badge))
        if let badge = event.badge {
            celebrationPresenter.enqueue(.badgeEarned(badge: badge))
        }
        if let bonus = event.bonusIp, bonus > 0 {
            celebrationPresenter.enqueue(.flowPointsGained(points: bonus))
        }
        celebrationPresenter.present()
    }
}

// MARK: - Countdown formatting helpers

extension SeasonalEventModel {

    /// Formats `secondsRemaining` as "Xd Xh Xm" or "Xh Xm Xs"; `nil` when
    /// there is no countdown.
    public var countdownText: String? {
        secondsRemaining.map { Self.formatCountdown(seconds: $0) }
    }

    /// Formats a raw seconds value into a human-readable countdown string.
    /// `internal` so unit tests can call it directly without needing to mutate
    /// the `public private(set)` `secondsRemaining` property.
    static func formatCountdown(seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60

        if days > 0 {
            return String(format: "%dd %dh %dm", days, hours, minutes)
        } else if hours > 0 {
            return String(format: "%dh %dm %ds", hours, minutes, secs)
        } else {
            return String(format: "%dm %ds", minutes, secs)
        }
    }
}
