import Foundation
import Observation
import CoreKit
import Models
import Persistence

// MARK: - JourneysModel

/// View model for the journeys list screen.
///
/// Loads all available journey paths from ``JourneysRepository`` and owns one
/// ``JourneyDetailModel`` per journey, so opening, closing and reopening a
/// journey reuses the same instance and no view body builds an account-owned
/// model.
@Observable
@MainActor
public final class JourneysModel {

    // MARK: Nested types

    public enum LoadState {
        case loading
        case loaded([JourneyCatalogItem])
        case error(AppError)
    }

    // MARK: Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false
    /// How fresh the loaded catalog is (invariant 15).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded list stays.
    public private(set) var refreshFailure: AppError?

    // MARK: Dependencies

    private let repository: JourneysRepository
    private let celebrationPresenter: CelebrationPresenter
    private let celebrationStore: KeyValueStore?
    private let accountKey: String?
    private let loadSlot = TaskSlot()
    @ObservationIgnored private var detailModels: [String: JourneyDetailModel] = [:]

    // MARK: Init

    /// - Parameters:
    ///   - celebrationPresenter: the session's presenter (journey completion).
    ///   - celebrationStore: this account's key-value store for the
    ///     "already celebrated" record; with none, no completion is celebrated.
    ///   - accountKey: the signed-in account's identifier.
    public init(
        repository: JourneysRepository,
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

    /// Called on appear and by "Try Again". No-op while loaded or while a load
    /// is in flight; after a failure it starts a new load (this model lives for
    /// the whole session scope, so a failed load must not stick).
    public func load() {
        switch loadState {
        case .loaded: return
        case .loading: guard !loadSlot.isLive else { return }
        case .error: loadState = .loading
        }
        beginLoad()
    }

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    /// The listed journey with `journeyId`, once the catalog has loaded. `nil`
    /// while loading, after a failure, or when the server lists no such
    /// journey — a link to it then says so instead of opening a detail.
    public func journey(id journeyId: String) -> JourneyCatalogItem? {
        guard case .loaded(let journeys) = loadState else { return nil }
        return journeys.first { $0.journeyId == journeyId }
    }

    /// The one detail model for `journey` in this session.
    public func detailModel(for journey: JourneyCatalogItem) -> JourneyDetailModel {
        if let existing = detailModels[journey.journeyId] { return existing }
        let model = JourneyDetailModel(
            journey: journey,
            repository: repository,
            celebrationPresenter: celebrationPresenter,
            celebrationStore: celebrationStore,
            accountKey: accountKey
        )
        detailModels[journey.journeyId] = model
        return model
    }

    // MARK: - Private

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.fetchJourneys(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            loadState = .loaded(read.value)
            freshness = read.freshness
            refreshFailure = nil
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
}
