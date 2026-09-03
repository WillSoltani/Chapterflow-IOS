import Observation
import CoreKit

/// View state for the progress dashboard screen.
@Observable
@MainActor
public final class DashboardModel {

    // MARK: State

    public enum LoadState {
        case loading
        case loaded(DashboardSnapshot)
        case error(AppError)
    }

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false

    // MARK: Dependencies

    private let repository: EngagementRepository
    private let loadSlot = TaskSlot()

    // MARK: Init

    public init(repository: EngagementRepository) {
        self.repository = repository
    }

    // MARK: - Intent: load on appear

    public func load() {
        guard case .loading = loadState else { return }
        beginLoad()
    }

    // MARK: - Intent: pull-to-refresh

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    /// Re-drives the snapshot on a foreground return, without polling.
    ///
    /// `fetchDashboardSnapshot` is what PRODUCES the App Group snapshot the
    /// home-screen widgets and the streak Live Activity read, so this is the
    /// production producer's heartbeat. `forceRefresh` is false on purpose:
    /// inside the repository's TTLs this resolves from memory and asks the
    /// network for nothing, and offline it resolves from the durable cache —
    /// the last server-confirmed values, republished with their own stamps
    /// rather than anything invented.
    ///
    /// Driven by the session owner (`SessionFeatureModels`) on activation and
    /// on every foreground return.
    public func refreshForForeground() {
        beginLoad()
    }

    // MARK: - Internal

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool) async {
        do {
            let snapshot = try await repository.fetchDashboardSnapshot(forceRefresh: forceRefresh)
            loadState = .loaded(snapshot)
        } catch let appErr as AppError {
            // Keep a stale snapshot visible with an overlay error rather than blanking the screen.
            if case .loaded = loadState { return }
            loadState = .error(appErr)
        } catch {
            if case .loaded = loadState { return }
            loadState = .error(.server(code: "unknown", message: error.localizedDescription, requestId: nil))
        }
    }
}
