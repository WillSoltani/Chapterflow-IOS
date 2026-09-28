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

    /// Produces the App Group snapshot the home-screen widgets read.
    ///
    /// `fetchDashboardSnapshot` is the ONLY thing that writes that snapshot, so
    /// this call is the production producer. `forceRefresh` is false on purpose:
    /// inside the repository's TTLs it resolves from memory and asks the network
    /// for nothing, and offline it resolves from the durable cache — the last
    /// server-confirmed values, republished with their own stamps rather than
    /// anything invented.
    ///
    /// ### Why the session owner calls this when the app LEAVES the foreground
    ///
    /// Publishing ends in `WidgetCenter.reloadAllTimelines()`. Measured on the
    /// simulator (WP-ENGAGE-02, by bisection against
    /// `ExactResumeJourneyTests.testTheExactReadPositionSurvivesRelaunch`): a
    /// reload leaves the app failing to answer XCUI's animations-complete query
    /// for 60 s at a time — four consecutive stalls, enough to blow a journey's
    /// five-minute allowance. Driving it at launch put that cost on the path the
    /// reader is actually waiting on.
    ///
    /// It also bought nothing. A widget is what somebody looks at when they are
    /// NOT in the app, so the moment its data is worth refreshing is the moment
    /// the app goes away. Publishing while the reader is still inside reloads a
    /// timeline nobody is looking at.
    public func publishSnapshot() {
        beginLoad()
    }

    /// Produces the App Group snapshot inside `window` — the background time
    /// the session owner holds for it — and returns once the write has
    /// committed, or once nothing more can be written because `window` closed
    /// (W0-ENGAGE02, invariant 9).
    public func publishSnapshot(within window: SessionWorkPermit) async {
        loadSlot.cancel()
        await performFetch(forceRefresh: false, window: window)
    }

    // MARK: - Internal

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool, window: SessionWorkPermit? = nil) async {
        do {
            let snapshot = try await repository.fetchDashboardSnapshot(
                forceRefresh: forceRefresh, publishWithin: window
            )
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
