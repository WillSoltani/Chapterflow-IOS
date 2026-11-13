import Foundation
import Observation
import CoreKit
import Models
import Persistence

// MARK: - TierModel

/// View model for the tier screen.
///
/// Shows exactly what `GET /book/me/tier` sent: the current tier, the
/// per-metric progress toward the next one and the server's ladder. It never
/// shows a tier before the first successful load (or after a failed one), and
/// never an overall-progress fraction the server did not send.
///
/// ### Celebrations (invariant 26)
/// The route carries no promotion flag, so a promotion is derived by comparing
/// the loaded tier against THIS account's last celebrated tier, kept in the
/// account's own ``KeyValueStore`` under an account key — never a process-wide
/// `UserDefaults.standard` key, which let one account's celebration suppress
/// another's. A tier-up goes through the session's ``CelebrationPresenter``.
/// The first tier an account is ever seen at is recorded without a
/// celebration: nothing was measured below it.
@Observable
@MainActor
public final class TierModel {

    // MARK: - Nested types

    public enum LoadState {
        case loading
        case loaded(TierState)
        case error(AppError)
    }

    // MARK: - Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false
    /// How fresh the loaded tier is (CL-111).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded tier stays.
    public private(set) var refreshFailure: AppError?
    /// Controls the tier explainer sheet.
    public var showExplainer = false

    // MARK: - Dependencies

    private let repository: EngagementRepository
    private let celebrationPresenter: CelebrationPresenter
    private let celebrationStore: KeyValueStore?
    private let accountKey: String?

    private let loadSlot = TaskSlot()

    /// The key the last celebrated tier is stored under, inside the account's store.
    static func celebratedTierKey(account: String) -> String {
        "engagement.tier.celebrated.\(account)"
    }

    // MARK: - Init

    /// - Parameters:
    ///   - celebrationStore: this account's key-value store. Without one (and
    ///     an `accountKey`) no tier-up is ever celebrated: there is no honest
    ///     answer to "has THIS account seen this tier?".
    ///   - accountKey: the signed-in account's identifier.
    public init(
        repository: EngagementRepository,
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

    /// Called on appear and by "Try Again". No-op while loaded.
    public func load() {
        if case .loaded = loadState { return }
        loadState = .loading
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    // MARK: - Derived state

    /// The user's tier as the server last stated it, or `nil` before the first
    /// successful load and after a failed one. Never a `.reader` default.
    public var currentTier: TierKey? {
        guard case .loaded(let state) = loadState else { return nil }
        return state.currentTier
    }

    /// The server's per-metric progress toward the next tier, when it sent one.
    public var nextTier: TierNextProgress? {
        guard case .loaded(let state) = loadState else { return nil }
        return state.nextTier
    }

    /// `true` only when the server said the user is at the top tier.
    public var isTopTier: Bool {
        guard case .loaded(let state) = loadState else { return false }
        return state.isTopTier
    }

    /// The server's loops percentage as a 0–1 fraction, or `nil` when unsent.
    public var loopsFraction: Double? { nextTier?.loopsPercent.map(Self.fraction) }

    /// The server's categories percentage as a 0–1 fraction, or `nil` when unsent.
    public var categoriesFraction: Double? { nextTier?.categoriesPercent.map(Self.fraction) }

    private static func fraction(_ percent: Int) -> Double {
        min(1, max(0, Double(percent) / 100))
    }

    // MARK: - Private load

    private func performFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.readTier(forceRefresh: forceRefresh)
            // Superseded-state guard: a re-trigger / account switch cancels this
            // task via `loadSlot`. A cancelled task must not publish stale tier
            // state or fire a stale promotion celebration.
            guard !Task.isCancelled else { return }
            loadState = .loaded(read.value)
            freshness = read.freshness
            refreshFailure = nil
            celebrateIfPromoted(read.value.currentTier)
        } catch where error.isCancellation {
            return
        } catch {
            guard !Task.isCancelled else { return }
            let appError = error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            if case .loaded = loadState {
                refreshFailure = appError
            } else {
                loadState = .error(appError)
            }
        }
    }

    // MARK: - Celebration guard (per account, once per tier)

    private func celebrateIfPromoted(_ tier: TierKey) {
        guard let celebrationStore, let accountKey, tier.rank != Int.max else { return }
        let key = Self.celebratedTierKey(account: accountKey)
        guard let lastRaw = celebrationStore.value(String.self, forKey: key) else {
            // First sight of this account's tier: record it, celebrate nothing.
            try? celebrationStore.set(tier.rawValue, forKey: key)
            return
        }
        let last = TierKey(rawValue: lastRaw)
        guard tier.rank > last.rank || last.rank == Int.max else { return }
        try? celebrationStore.set(tier.rawValue, forKey: key)
        guard last.rank != Int.max else { return }
        // The haptic is owned by the celebration layer (CelebrationView).
        celebrationPresenter.enqueue(.tierUp(newTier: tier.rawValue, previousTier: last.rawValue))
        celebrationPresenter.present()
    }
}
