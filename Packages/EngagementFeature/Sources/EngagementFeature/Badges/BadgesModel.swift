import Foundation
import Observation
import CoreKit
import Models

// MARK: - BadgesModel

/// View model for the Badges & Achievements screen.
///
/// Fetches `GET /book/me/badges` (earned awards only), names each from
/// ``BadgeCatalog`` (never by raw id), groups them by track, and routes
/// newly-earned badges through the shared ``CelebrationPresenter``. It shows
/// no progress or target numbers: the server sends none.
@Observable
@MainActor
public final class BadgesModel {

    // MARK: - Load state

    public enum LoadState {
        case loading
        case loaded([BadgeItem])
        case error(AppError)
    }

    // MARK: - Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false
    /// How fresh the loaded badges are (CL-111).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded list stays.
    public private(set) var refreshFailure: AppError?

    /// The track currently selected in the filter pill row. `nil` = show all.
    public var selectedTrack: AchievementTrack?

    /// The badge tapped by the user, driving the detail sheet.
    public var selectedBadge: BadgeItem?

    // MARK: - Derived

    /// All badges from the loaded state, filtered by the selected track (if any).
    public var displayedBadges: [BadgeItem] {
        guard case .loaded(let all) = loadState else { return [] }
        guard let track = selectedTrack else { return sorted(all) }
        return sorted(all.filter { AchievementTrack.from(category: $0.category) == track })
    }

    // MARK: - Dependencies

    private let repository: EngagementRepository
    private let presenter: CelebrationPresenter?

    // MARK: - Internal state

    /// Badge IDs that were already earned when this session started — used to
    /// detect genuinely new achievements without persisting across launches.
    private var seenEarnedIds: Set<String> = []
    private var initialLoadComplete = false

    private let loadSlot = TaskSlot()

    // MARK: - Init

    public init(repository: EngagementRepository, presenter: CelebrationPresenter? = nil) {
        self.repository = repository
        self.presenter = presenter
    }
    // MARK: - Intents

    /// Called on appear and by "Try Again". No-op while loaded.
    public func load() {
        if case .loaded = loadState { return }
        loadState = .loading
        beginLoad()
    }

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    // MARK: - Private

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    func performFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.readBadges(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            let badges = read.value
            freshness = read.freshness
            refreshFailure = nil
            if initialLoadComplete {
                detectAndCelebrate(badges)
            } else {
                // On first load, treat all already-earned badges as "seen" so
                // we only fire celebration for badges earned after the app launched.
                seenEarnedIds = Set(badges.filter(\.isEarned).map(\.badgeId))
                initialLoadComplete = true
            }
            loadState = .loaded(badges)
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

    /// Compare the freshly-fetched list against the previously-seen set and
    /// fire a celebration event for each badge that crossed from locked → earned.
    private func detectAndCelebrate(_ badges: [BadgeItem]) {
        guard let presenter else { return }
        let freshEarned = badges.filter(\.isEarned)
        let newlyEarned = freshEarned.filter { !seenEarnedIds.contains($0.badgeId) }
        guard !newlyEarned.isEmpty else { return }
        for badge in newlyEarned {
            presenter.enqueue(.badgeEarned(badge: badge))
            seenEarnedIds.insert(badge.badgeId)
        }
        presenter.present()
    }

    // MARK: - Sort helpers

    /// Earned badges first, most recent first; then any others by name.
    private func sorted(_ badges: [BadgeItem]) -> [BadgeItem] {
        badges.sorted { lhs, rhs in
            if lhs.isEarned != rhs.isEarned { return lhs.isEarned }
            if lhs.isEarned && rhs.isEarned {
                return (lhs.earnedAt ?? "") > (rhs.earnedAt ?? "")
            }
            return lhs.name < rhs.name
        }
    }
}
