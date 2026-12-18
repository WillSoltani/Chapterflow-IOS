import Foundation
import Observation
import CoreKit
import Models
import Persistence

// MARK: - JourneyDetailModel

/// View model for the journey detail screen.
///
/// Loads the journey's detail (books with titles) and the user's nested
/// progress, and starts the journey. "Not started" is the server's answer (no
/// `progress`), not an error; a 404 means the journey does not exist. Fires a
/// ``CelebrationEvent/journeyComplete(title:)`` once per account the first time
/// the server reports the journey completed (`completedAt`).
@Observable
@MainActor
public final class JourneyDetailModel {

    // MARK: Nested types

    public enum LoadState {
        case loading
        /// The server's answer; `journey.isStarted == false` means not started.
        case loaded(UserJourney)
        case error(AppError)
    }

    // MARK: Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false
    public private(set) var isStarting = false
    /// How fresh the loaded journey is (invariant 15).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded journey stays.
    public private(set) var refreshFailure: AppError?
    /// The last start refusal or failure, shown next to the Start button.
    public private(set) var startError: String?

    /// The catalog journey data (passed in at init, always available).
    public let journey: JourneyCatalogItem

    /// Shared celebration presenter — mount `.celebrationOverlay(model.celebrationPresenter)` in the view.
    public let celebrationPresenter: CelebrationPresenter

    // MARK: Dependencies

    private let repository: JourneysRepository
    private let celebrationStore: KeyValueStore?
    private let accountKey: String?
    private let loadSlot = TaskSlot()

    /// The key a celebrated journey completion is stored under, in the account's store.
    static func celebrationKey(account: String, journeyId: String) -> String {
        "engagement.journey.celebrated.\(account).\(journeyId)"
    }

    // MARK: Init

    public init(
        journey: JourneyCatalogItem,
        repository: JourneysRepository,
        celebrationPresenter: CelebrationPresenter,
        celebrationStore: KeyValueStore? = nil,
        accountKey: String? = nil
    ) {
        self.journey = journey
        self.repository = repository
        self.celebrationPresenter = celebrationPresenter
        self.celebrationStore = celebrationStore
        self.accountKey = accountKey
    }

    // MARK: - Intents

    /// Called on appear and by "Try Again". No-op while loaded or while a load
    /// is in flight; after a failure it starts a new load (the model is reused
    /// for the whole session scope, so a failed load must not stick).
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

    /// Enroll in the journey (server-authoritative — never granted locally).
    public func start() async {
        guard !isStarting else { return }
        isStarting = true
        startError = nil
        defer { isStarting = false }
        do {
            let userJourney = try await repository.startJourney(id: journey.journeyId)
            loadState = .loaded(userJourney)
            freshness = EngagementFreshness(fetchedAt: Date(), isFromCache: false)
            refreshFailure = nil
            checkAndFireCompletion(userJourney)
        } catch let refusal as JourneyStartRefusal {
            startError = refusal.message
        } catch let appErr as AppError {
            startError = appErr.errorDescription ?? "Couldn't start the journey."
        } catch {
            startError = "Couldn't start the journey."
        }
    }

    // MARK: - Derived state

    /// The loaded journey, when the server has answered.
    private var loaded: UserJourney? {
        guard case .loaded(let userJourney) = loadState else { return nil }
        return userJourney
    }

    /// 0-based index of the book the user is currently working on, or nil if not started.
    public var currentBookIndex: Int? { loaded?.currentBookIndex }

    /// The books to list: the detail route's (with titles) once loaded.
    public var displayBooks: [JourneyBookEntry] {
        let books = loaded?.books.isEmpty == false ? (loaded?.books ?? []) : journey.books
        return books.sorted { $0.order < $1.order }
    }

    /// The active book entry (the one to open when tapping Continue).
    public var activeBook: JourneyBookEntry? {
        guard let idx = currentBookIndex else { return nil }
        let sorted = displayBooks
        guard idx < sorted.count else { return sorted.last }
        return sorted[idx]
    }

    /// Whether the server says the user has started this journey.
    public var isEnrolled: Bool { loaded?.isStarted ?? false }

    /// Whether the server says the journey is complete (`completedAt`).
    public var isCompleted: Bool { loaded?.isCompleted ?? false }

    /// Progress fraction 0–1 from the server's completed book ids.
    public var progressFraction: Double {
        guard let loaded, loaded.isStarted else { return 0 }
        let total = displayBooks.count
        guard total > 0 else { return 0 }
        return min(1.0, Double(loaded.completedBookIds.count) / Double(total))
    }

    /// Book IDs the user has completed, or empty if not started.
    public var completedBookIds: [String] { loaded?.completedBookIds ?? [] }

    // MARK: - Private

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.fetchUserJourney(
                id: journey.journeyId,
                forceRefresh: forceRefresh
            )
            guard !Task.isCancelled else { return }
            loadState = .loaded(read.value)
            freshness = read.freshness
            refreshFailure = nil
            checkAndFireCompletion(read.value)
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

    private func checkAndFireCompletion(_ userJourney: UserJourney) {
        guard userJourney.isCompleted, let celebrationStore, let accountKey else { return }
        let key = Self.celebrationKey(account: accountKey, journeyId: journey.journeyId)
        guard celebrationStore.value(Bool.self, forKey: key) != true else { return }
        try? celebrationStore.set(true, forKey: key)
        celebrationPresenter.enqueue(.journeyComplete(title: journey.title))
        celebrationPresenter.present()
    }
}
