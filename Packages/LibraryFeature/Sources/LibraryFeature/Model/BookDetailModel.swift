import Foundation
import Observation
import Models
import CoreKit
import Persistence

// MARK: - BookDetailModel

/// Observable model driving ``BookDetailView``.
///
/// Fetches the book manifest, per-book reading state, and current entitlement
/// concurrently. Derives chapter lock/complete states from server-authoritative data —
/// nothing is written client-side.
@Observable
@MainActor
public final class BookDetailModel {

    public enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case error(UserFacingError)
    }

    // MARK: - Published state

    public internal(set) var loadState: LoadState = .idle
    public internal(set) var manifest: BookManifest?
    public internal(set) var privateState: BookDetailPrivateState = .loading
    public internal(set) var entitlementState: BookDetailEntitlementState = .loading
    /// Non-nil when a metadata refresh failed while cached metadata is still on
    /// screen. The cached detail stays rendered and this drives a quiet,
    /// non-destructive notice (AGENTS §15).
    public internal(set) var metadataError: UserFacingError?
    /// Non-nil when a reading-state *refresh* failed while a server-confirmed
    /// reading state is still on screen. The confirmed progress (chapter unlock,
    /// completion, scores, resume target) stays put; this only records that it
    /// was not re-confirmed just now (AGENTS §15).
    public internal(set) var privateStateRefreshError: UserFacingError?
    /// `true` while `startBook` is in flight.
    public private(set) var isStarting = false
    /// Non-nil when a start action failed.
    public private(set) var startError: UserFacingError?

    // MARK: - Saved ("save for later") lane

    /// Last server-confirmed saved state for this book.
    public internal(set) var savedState: BookDetailSavedState = .loading
    /// Optimistic display value while a save write is in flight. Cleared once
    /// the server confirms, or rolled back when the write fails.
    var optimisticSaved: Bool?
    /// Non-nil when a save write failed and the toggle was rolled back.
    public internal(set) var saveError: UserFacingError?
    /// Non-nil when a saved-state *refresh* failed while a server-confirmed value
    /// is still on screen. The confirmed value and its control stay put; this only
    /// records that it was not re-confirmed just now (AGENTS §15).
    public internal(set) var savedRefreshError: UserFacingError?
    /// `true` while a saved-state write is in flight.
    public internal(set) var isSavingSaved = false
    var savedGeneration = 0

    /// The server's depth recommendation for this book.
    ///
    /// `nil` until loaded or when `fetchDepthRecommendation` is not wired.
    /// Only show this in the UI when `depthRecommendation?.isConfident == true`.
    public private(set) var depthRecommendation: DepthRecommendation?

    // MARK: - Guest browse mode

    /// When `true`, the model skips the entitlement and book-state fetches so
    /// unauthenticated users can see book metadata and chapter lists. The primary
    /// action becomes `.signInRequired`; tapping it calls `onSignInRequired`.
    public var isGuest: Bool = false

    /// Called when `isGuest == true` and the user taps the primary action
    /// ("Sign in to Read"). Arguments: (bookId, variantFamily). Injected from
    /// AppFeature so LibraryFeature stays decoupled from the auth stack.
    public var onSignInRequired: ((String, VariantFamily) -> Void)?

    // MARK: - Navigation callbacks (injected from AppFeature)

    /// Called when the user taps Start/Continue and the book can be opened.
    /// Arguments: (bookId, chapterNumber, variantFamily).
    public var onOpenReader: ((String, Int, VariantFamily) -> Void)?
    /// Called when the user taps Start but has no access — show the paywall.
    public var onShowPaywall: (() -> Void)?

    /// Async closure that fetches a depth recommendation for `bookId`.
    ///
    /// Wired by the host (`BookDetailView`) using the `AIRepository`. Failures are
    /// silently swallowed — the recommendation is optional UI chrome.
    public var fetchDepthRecommendation: ((String) async throws -> DepthRecommendation)?

    // MARK: - Download state

    /// Current offline-availability state of this book.
    public internal(set) var downloadState: DownloadButtonState = .notDownloaded

    // MARK: - Private

    public let bookId: String
    let repository: any BookDetailRepository
    private let analytics: any AnalyticsClient
    let workPermit: SessionWorkPermit
    private let evaluator = EntitlementEvaluator()
    /// Read-only view of the app's ENT-02 offline entitlement authority.
    let entitlementLease: BookDetailEntitlementLease
    /// The entitlement this screen last verified with the server, and when.
    /// In-memory only: Book Detail is a reader of entitlement authority, never a
    /// second store of it.
    private(set) var verifiedEntitlement: (entitlement: Entitlement, verifiedAt: Date)?
    /// Greatest instant observed while evaluating the lease on this screen.
    var leaseHighWaterMark: Date?
    @MainActor private var recommendationTask: Task<Void, Never>?
    var downloadTask: Task<Void, Never>?
    var downloadManager: DownloadManager?
    private var fetchGeneration = 0
    private var metadataGeneration = 0
    private var privateStateGeneration = 0
    private var entitlementGeneration = 0
    /// Immutable account authority for private download state. `nil` means the
    /// model has no private download capability (guest/preview/public catalog).
    let accountID: String?

    // MARK: - Init

    public init(
        bookId: String,
        repository: any BookDetailRepository,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        entitlementLease: BookDetailEntitlementLease = .systemClock
    ) {
        self.bookId = bookId
        self.repository = repository
        self.downloadManager = downloadManager
        self.accountID = accountID
        self.analytics = analytics
        self.workPermit = workPermit
        self.entitlementLease = entitlementLease
    }

    /// Records a server verification of the account's entitlement. The instant
    /// comes from the injected clock so the lease can be evaluated deterministically.
    func recordVerifiedEntitlement(_ entitlement: Entitlement) {
        let verifiedAt = entitlementLease.now()
        verifiedEntitlement = (entitlement, verifiedAt)
        leaseHighWaterMark = max(leaseHighWaterMark ?? verifiedAt, verifiedAt)
    }

    // MARK: - Derived: overview

    public var bookState: BookUserBookState? {
        guard case .started(let state, _) = privateState else { return nil }
        return state
    }

    public var applicationStates: [String: ChapterApplicationState] {
        guard case .started(_, let states) = privateState else { return [:] }
        return states
    }

    /// The entitlement currently in force: the freshly verified one, or the one
    /// the ENT-02 lease still honors. `nil` when no honored authority exists.
    public var entitlement: Entitlement? {
        switch entitlementState {
        case .available(let entitlement), .leased(let entitlement, _):
            return entitlement
        case .loading, .unavailable, .notRequired:
            return nil
        }
    }

    /// `true` when the entitlement on screen is a leased (offline-honored) copy
    /// rather than one just confirmed by the server.
    public var isEntitlementLeased: Bool {
        if case .leased = entitlementState { return true }
        return false
    }

    public var hasAuthoritativeStartedState: Bool {
        if case .started = privateState { return true }
        return false
    }

    public var hasAuthoritativeProgress: Bool {
        switch privateState {
        case .started, .notStarted:
            return true
        case .loading, .unavailable, .compatibilityUnknown:
            return false
        }
    }

    public var totalChapters: Int { manifest?.chapters.count ?? 0 }

    public var completedChapterCount: Int { bookState?.completedChapterIds.count ?? 0 }

    public var progressFraction: Double {
        guard totalChapters > 0 else { return 0 }
        return Double(completedChapterCount) / Double(totalChapters)
    }

    /// How many free book starts the user has remaining. Zero before entitlement loads.
    public var freeStartsLeft: Int { entitlement?.remainingFreeStarts ?? 0 }

    /// Reading-time sum for the whole book (minutes).
    public var totalReadingMinutes: Int {
        manifest?.chapters.reduce(0) { $0 + $1.readingTimeMinutes } ?? 0
    }

    // MARK: - Derived: primary action

    public var primaryAction: BookDetailPrimaryAction {
        // Guests see the metadata but must sign in before starting.
        if isGuest { return manifest != nil ? .signInRequired : .disabled }
        guard manifest != nil else { return .disabled }

        switch privateState {
        case .started:
            return isBookComplete ? .reread : .continueReading
        case .notStarted:
            switch entitlementState {
            case .available(let entitlement), .leased(let entitlement, _):
                // The leased copy is the last server-verified authority, honored
                // inside the ENT-02 window — it never grants more than the server did.
                return evaluator.canStart(bookId: bookId, entitlement: entitlement)
                    ? .startReading
                    : .showPaywall
            case .unavailable:
                // No honored authority (expired lease, or never verified): fail
                // closed to unentitled. That routes to the paywall — a live route
                // the user can act on — instead of an "Access Unavailable" dead end.
                return .showPaywall
            case .loading, .notRequired:
                return .disabled
            }
        case .loading, .unavailable, .compatibilityUnknown:
            return .disabled
        }
    }

    /// `true` when the server reports every chapter of the current manifest as
    /// complete. Derived only from authoritative started state — never guessed
    /// from a local counter.
    public var isBookComplete: Bool {
        guard let chapters = manifest?.chapters, !chapters.isEmpty,
              let bookState else { return false }
        let completed = Set(bookState.completedChapterIds)
        return chapters.allSatisfy { completed.contains($0.chapterId) }
    }

    /// The chapter number the reader should open at (1-based).
    public var currentChapterNumber: Int {
        guard let bookState else { return 1 }
        let targetId = bookState.currentChapterId ?? bookState.lastReadChapterId
        guard let chapterId = targetId,
              let chapter = manifest?.chapters.first(where: { $0.chapterId == chapterId })
        else { return 1 }
        return chapter.number
    }

    /// The chapter the primary action actually opens. Continuing resumes at the
    /// server's current chapter; re-reading a finished book restarts at the
    /// manifest's first chapter instead of re-opening the last one read.
    public var primaryActionChapterNumber: Int {
        guard primaryAction == .reread else { return currentChapterNumber }
        return manifest?.chapters.first?.number ?? 1
    }

    // MARK: - Derived: per-chapter

    /// Whether the server has granted the user access to this chapter.
    public func isUnlocked(_ chapter: BookManifestChapter) -> Bool {
        bookState?.unlockedChapterIds.contains(chapter.chapterId) ?? false
    }

    public func isCompleted(_ chapter: BookManifestChapter) -> Bool {
        bookState?.completedChapterIds.contains(chapter.chapterId) ?? false
    }

    /// Best quiz score for this chapter (0–100), or `nil` if not yet attempted.
    public func score(_ chapter: BookManifestChapter) -> Int? {
        bookState?.chapterScores[chapter.chapterId]
    }

    /// Application-axis state (committed / applied / none).
    public func applicationState(_ chapter: BookManifestChapter) -> ChapterApplicationState {
        applicationStates[chapter.chapterId] ?? .none
    }

    /// Why a locked chapter is inaccessible. Returns `nil` for unlocked chapters.
    public func lockReason(_ chapter: BookManifestChapter) -> ChapterLockReason? {
        guard hasAuthoritativeStartedState else { return nil }
        guard !isUnlocked(chapter) else { return nil }
        guard let chapters = manifest?.chapters else { return .requiresPro }
        // Chapter 1 should never be locked once the book is started;
        // treat it as Pro-gated to be safe.
        guard chapter.number > 1 else { return .requiresPro }
        // If the prior chapter hasn't been completed, the user needs to finish its quiz.
        if let prior = chapters.first(where: { $0.number == chapter.number - 1 }),
           !isCompleted(prior) {
            return .finishPriorQuiz
        }
        return .requiresPro
    }

    // MARK: - Actions

    /// Loads public metadata independently from private state and entitlement.
    /// When `isGuest == true`, only the public manifest is fetched.
    public func fetch() async {
        fetchGeneration &+= 1
        metadataGeneration &+= 1
        privateStateGeneration &+= 1
        entitlementGeneration &+= 1
        savedGeneration &+= 1
        let fetchID = fetchGeneration
        let metadataID = metadataGeneration
        let stateID = privateStateGeneration
        let entitlementID = entitlementGeneration
        let savedID = savedGeneration

        // Only the not-yet-loaded screen goes back to the skeleton. A refresh
        // over cached content keeps that content on screen (AGENTS §15).
        //
        // `fetch()` is not a once-per-lifetime call: the view's `.task` re-runs
        // whenever the screen re-appears (returning from the reader is the common
        // case) and the error retry calls it too. Every lane below therefore keeps
        // whatever the server already confirmed and re-verifies underneath it —
        // only a lane holding nothing authoritative goes back to the skeleton.
        if manifest == nil { loadState = .loading }
        // Server-confirmed reading state (started or not-started) survives the
        // refresh: blanking it here would drop chapter unlock/completion/score
        // state and disable the primary action on a transient blip.
        if !hasAuthoritativeProgress { privateState = .loading }
        if isGuest {
            entitlementState = .notRequired
        } else if entitlement == nil {
            // Nothing honored to keep (never loaded, or already degraded).
            entitlementState = .loading
        }
        // A confirmed saved value survives the refresh that is about to run: only
        // a lane with nothing confirmed goes back to the skeleton (AGENTS §15).
        if isGuest {
            savedState = .unsupported
        } else if case .known = savedState {
            // keep the confirmed value on screen
        } else {
            savedState = .loading
        }
        optimisticSaved = nil

        if isGuest {
            let outcome = await fetchManifestOutcome()
            guard fetchID == fetchGeneration, metadataID == metadataGeneration,
                  !Task.isCancelled else { return }
            applyManifest(outcome)
            return
        }

        async let manifestOutcome = fetchManifestOutcome()
        async let stateOutcome = fetchPrivateStateOutcome()
        async let entitlementOutcome = fetchEntitlementOutcome()
        async let savedOutcome = fetchSavedOutcome()

        let resolvedManifest = await manifestOutcome
        if fetchID == fetchGeneration, metadataID == metadataGeneration, !Task.isCancelled {
            applyManifest(resolvedManifest)
        }

        let resolvedState = await stateOutcome
        if fetchID == fetchGeneration,
           stateID == privateStateGeneration,
           !Task.isCancelled {
            applyPrivateState(resolvedState)
        }

        let resolvedEntitlement = await entitlementOutcome
        if fetchID == fetchGeneration,
           entitlementID == entitlementGeneration,
           !Task.isCancelled {
            applyEntitlement(resolvedEntitlement)
        }

        let resolvedSaved = await savedOutcome
        if fetchID == fetchGeneration,
           savedID == savedGeneration,
           !Task.isCancelled {
            applySaved(resolvedSaved)
        }
    }

    /// Retries only the public metadata lane. Cached content, private state and
    /// entitlement are left untouched.
    public func retryMetadata() async {
        guard metadataError != nil else { return }
        metadataGeneration &+= 1
        let generation = metadataGeneration

        let outcome = await fetchManifestOutcome()
        guard generation == metadataGeneration, !Task.isCancelled else { return }
        applyManifest(outcome)
    }

    /// Retries only the private book-state request. Public metadata and a valid
    /// entitlement remain untouched.
    ///
    /// Also retries a *stale* lane — one still showing server-confirmed progress
    /// whose last refresh failed — so the staleness notice is recoverable instead
    /// of being a dead label.
    public func retryPrivateState() async {
        guard !isGuest else { return }
        switch privateState {
        case .unavailable, .compatibilityUnknown:
            break
        case .loading, .started, .notStarted:
            guard privateStateRefreshError != nil else { return }
        }

        let previousState = privateState
        let previousRefreshError = privateStateRefreshError
        privateStateGeneration &+= 1
        let generation = privateStateGeneration
        // Confirmed progress stays on screen while it is being re-verified.
        if !hasAuthoritativeProgress { privateState = .loading }

        let outcome = await fetchPrivateStateOutcome()
        guard generation == privateStateGeneration else { return }
        if Task.isCancelled {
            privateState = previousState
            privateStateRefreshError = previousRefreshError
            return
        }
        if case .cancelled = outcome {
            privateState = previousState
            privateStateRefreshError = previousRefreshError
            return
        }
        applyPrivateState(outcome)
    }

    /// Retries only a failed entitlement request. Public metadata and book state
    /// remain untouched.
    public func retryEntitlement() async {
        guard !isGuest else { return }
        switch entitlementState {
        case .unavailable, .leased:
            break
        case .loading, .available, .notRequired:
            return
        }

        let previousState = entitlementState
        entitlementGeneration &+= 1
        let generation = entitlementGeneration
        entitlementState = .loading

        let outcome = await fetchEntitlementOutcome()
        guard generation == entitlementGeneration else { return }
        if Task.isCancelled {
            entitlementState = previousState
            return
        }
        if case .cancelled = outcome {
            entitlementState = previousState
            return
        }
        applyEntitlement(outcome)
    }

    /// Fires a best-effort depth recommendation fetch and stores the result.
    ///
    /// Only stores the recommendation when confidence is sufficient; silently
    /// discards errors and low-confidence responses.
    func loadDepthRecommendation() {
        guard fetchDepthRecommendation != nil else { return }
        recommendationTask?.cancel()
        let bId = bookId
        recommendationTask = Task { [weak self] in
            guard let self else { return }
            guard let fetch = self.fetchDepthRecommendation else { return }
            do {
                let rec = try await fetch(bId)
                guard !Task.isCancelled else { return }
                self.depthRecommendation = rec.isConfident ? rec : nil
            } catch {
                // Best-effort — recommendation failure never affects the main view state.
            }
        }
    }

    /// Executes the primary action: start, continue, paywall, or sign-in gate.
    public func performPrimaryAction() async {
        switch primaryAction {
        case .signInRequired:
            // Guest mode: delegate to AppFeature to show the auth gate.
            guard let onSignInRequired else { return routeUnavailable() }
            performIfSessionActive {
                onSignInRequired(bookId, manifest?.variantFamily ?? .emh)
            }

        case .showPaywall:
            guard let onShowPaywall else { return routeUnavailable() }
            performIfSessionActive { onShowPaywall() }

        case .continueReading, .reread:
            openReader(at: primaryActionChapterNumber)

        case .startReading:
            guard !isStarting else { return }
            guard let ticket = try? workPermit.begin() else { return }
            isStarting = true
            startError = nil
            privateStateGeneration &+= 1
            let generation = privateStateGeneration
            do {
                let stateResponse = try await repository.startBook(id: bookId)
                guard !Task.isCancelled, generation == privateStateGeneration else { return }
                try workPermit.commit(ticket) {
                    privateState = .started(
                        state: stateResponse.state,
                        applicationStates: stateResponse.applicationStates ?? [:]
                    )
                    privateStateRefreshError = nil
                    isStarting = false
                    analytics.track(.bookStarted(bookId: bookId))
                    // Navigate to the first unlocked chapter (typically ch. 1).
                    onOpenReader?(bookId, currentChapterNumber, manifest?.variantFamily ?? .emh)
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == privateStateGeneration else { return }
                try? workPermit.commit(ticket) {
                    isStarting = false
                    startError = UserFacingError.mapping(error)
                }
            }

        case .disabled:
            break
        }
    }

    /// Navigates to an unlocked chapter; no-ops for locked ones.
    public func tapChapter(_ chapter: BookManifestChapter) {
        guard isUnlocked(chapter) else { return }
        openReader(at: chapter.number)
    }

    private func openReader(at chapterNumber: Int) {
        performIfSessionActive {
            onOpenReader?(bookId, chapterNumber, manifest?.variantFamily ?? .emh)
        }
    }

    /// The gate this screen offered (paywall or sign-in) has no route in this
    /// composition. Say so through the designed error surface rather than
    /// swallowing the tap and leaving the user on a dead end.
    private func routeUnavailable() {
        startError = UserFacingError(category: .serviceUnavailable, recovery: .none)
    }

    func performIfSessionActive(_ operation: () -> Void) {
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket, operation)
    }

}
