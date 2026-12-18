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
    /// `true` while `startBook`, or the reading-state re-read that follows a
    /// confirmed start, is in flight.
    public private(set) var isStarting = false
    /// `true` once the server answered a start with `2xx`. From then on the
    /// primary action is Continue, never a second Start, even while the reading
    /// state that would name the chapter is not readable yet.
    public private(set) var isStartConfirmed = false
    /// The chapter the start reply named (`progress.currentChapterNumber`), the
    /// fallback when the state re-read names none.
    private var startReplyChapterNumber: Int?
    /// Non-nil when a start action failed.
    public private(set) var startError: UserFacingError?
    /// `true` when `startError` describes a gate this composition cannot route
    /// (no paywall / sign-in destination) rather than a failure a retry could fix.
    public private(set) var isPrimaryActionRouteUnavailable = false

    // MARK: - Saved ("save for later") lane

    /// The single shared owner of the account's saved set — the same object the
    /// Home / Library / Discover shelves read. `nil` when this composition has no
    /// private saved-books authority (guest browse, previews), in which case the
    /// save control is absent rather than unwired.
    let savedBooks: SavedBooksStore?
    /// What this screen knows about the shared lane (the value itself lives in
    /// ``SavedBooksStore``, never here).
    var savedLaneStatus: SavedLaneStatus = .loading
    /// Non-nil when a save write failed and the toggle was rolled back.
    public internal(set) var saveError: UserFacingError?
    /// Non-nil when a saved-state *refresh* failed while a server-confirmed value
    /// is still on screen. The confirmed value and its control stay put; this only
    /// records that it was not re-confirmed just now (AGENTS §15).
    public internal(set) var savedRefreshError: UserFacingError?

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
    /// Called when the user taps Start but has no access and no book-titled
    /// route is set — show the paywall.
    public var onShowPaywall: (() -> Void)?
    /// The book-titled paywall (CL-169), from the shell's environment; when set
    /// it is the gate, raised with this book's manifest title.
    @ObservationIgnored public var bookPaywall: BookPaywallAction?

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
    /// Cancellation-safe holder for the progress OBSERVER (never the transfer
    /// itself — the download outlives this screen).
    let downloadObserver = TaskSlot()
    var downloadManager: DownloadManager?
    private var fetchGeneration = 0
    // Per-lane generation tokens. `internal` so the per-lane retries in
    // ``BookDetailModel+Lanes`` share exactly these counters.
    var metadataGeneration = 0
    var privateStateGeneration = 0
    var entitlementGeneration = 0
    private var savedGeneration = 0
    /// Immutable account authority for private download state. `nil` means the
    /// model has no private download capability (guest/preview/public catalog).
    let accountID: String?

    // MARK: - Init

    public init(
        bookId: String,
        repository: any BookDetailRepository,
        savedBooks: SavedBooksStore? = nil,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        entitlementLease: BookDetailEntitlementLease = .systemClock
    ) {
        self.bookId = bookId
        self.repository = repository
        self.savedBooks = savedBooks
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
            return isAwaitingReread ? .reread : .continueReading
        case .notStarted where isStartConfirmed,
             .unavailable where isStartConfirmed,
             .compatibilityUnknown where isStartConfirmed:
            // The server confirmed the start; its reading state has not caught up.
            return .continueReading
        case .notStarted:
            switch entitlementState {
            case .available(let entitlement), .leased(let entitlement, _):
                // Authority in force — freshly verified, or the last verified copy
                // honored inside the ENT-02 window (which never grants more than
                // the server did). This is the ONLY state in which the screen may
                // claim the user is unentitled and offer to sell them the book.
                return evaluator.canStart(bookId: bookId, entitlement: entitlement)
                    ? .startReading
                    : .showPaywall
            case .unavailable:
                // The entitlement could not be established at all (never verified,
                // or the lease lapsed). "You must buy this" is a claim about the
                // account that nothing here can support — an entitled user would
                // be told to pay again. Fail CLOSED instead: no access is granted,
                // the action is disabled, and the lane's retry notice is the
                // designed way back (see `privateLaneNotice`).
                return .disabled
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

    /// `true` when the reader finished the book AND has not begun again: the
    /// server's resume target is still parked at the end (or was never named).
    ///
    /// Completion is monotonic on the server, so it can never signal "offer a
    /// re-read" on its own — that would pin the screen to chapter 1 forever. The
    /// re-read offer is a ONE-SHOT: as soon as the reader starts again, the
    /// server's position moves off the end and the action goes back to resuming
    /// that live position.
    public var isAwaitingReread: Bool {
        guard isBookComplete, let lastChapter = manifest?.chapters.last else { return false }
        guard let resume = serverResumeChapterNumber else { return true }
        return resume >= lastChapter.number
    }

    /// The chapter the server says the reader is on, or `nil` when it named none
    /// that this manifest contains.
    var serverResumeChapterNumber: Int? {
        guard let bookState else { return nil }
        let targetId = bookState.currentChapterId ?? bookState.lastReadChapterId
        guard let chapterId = targetId,
              let chapter = manifest?.chapters.first(where: { $0.chapterId == chapterId })
        else { return nil }
        return chapter.number
    }

    /// The chapter number the reader should open at (1-based).
    public var currentChapterNumber: Int { serverResumeChapterNumber ?? 1 }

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
        if isGuest || savedBooks == nil {
            savedLaneStatus = .unsupported
        } else if savedBooks?.hasConfirmedSet == true {
            savedLaneStatus = .confirmed
        } else {
            savedLaneStatus = .loading
        }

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
        isPrimaryActionRouteUnavailable = false
        switch primaryAction {
        case .signInRequired:
            // Guest mode: delegate to AppFeature to show the auth gate.
            guard let onSignInRequired else { return routeUnavailable() }
            performIfSessionActive {
                onSignInRequired(bookId, manifest?.variantFamily ?? .emh)
            }

        case .showPaywall:
            raisePaywall()

        case .continueReading, .reread:
            if hasAuthoritativeStartedState {
                openReader(at: primaryActionChapterNumber)
            } else {
                // Confirmed start whose reading state was not readable: re-read it.
                guard !isStarting, let ticket = try? workPermit.begin() else { return }
                isStarting = true
                startError = nil
                await openConfirmedStart(ticket: ticket)
            }

        case .startReading:
            guard !isStarting else { return }
            guard let ticket = try? workPermit.begin() else { return }
            isStarting = true
            startError = nil
            privateStateGeneration &+= 1
            let generation = privateStateGeneration
            do {
                // A 2xx is the confirmation; the reply carries no reading state.
                let reply = try await repository.startBook(id: bookId)
                guard !Task.isCancelled, generation == privateStateGeneration else { return }
                try workPermit.commit(ticket) {
                    isStartConfirmed = true
                    startReplyChapterNumber = reply.currentChapterNumber
                    analytics.track(.bookStarted(bookId: bookId))
                }
                await openConfirmedStart(ticket: ticket)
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

    /// Re-reads the reading state after a server-confirmed start and opens the
    /// reader at the chapter the SERVER named: the state's `currentChapterId`
    /// (resolved against the manifest), else the start reply's chapter. With
    /// neither it does not navigate; the lane's own notice (a failed re-read) or
    /// the designed retryable notice says so, and the action stays Continue.
    /// `.started` only ever comes from the re-read, via `applyPrivateState`.
    private func openConfirmedStart(ticket: UInt64) async {
        privateStateGeneration &+= 1
        let generation = privateStateGeneration
        let outcome = await fetchPrivateStateOutcome()
        try? workPermit.commit(ticket) {
            isStarting = false
            if case .cancelled = outcome { return }
            guard !Task.isCancelled else { return }
            // A newer lane result, if one landed meanwhile, wins over this one.
            if generation == privateStateGeneration { applyPrivateState(outcome) }
            var chapterNumber = startReplyChapterNumber
            if case .started(let state, _) = privateState, let chapterId = state.currentChapterId,
               let chapter = manifest?.chapters.first(where: { $0.chapterId == chapterId }) {
                chapterNumber = chapter.number
            }
            if let chapterNumber {
                onOpenReader?(bookId, chapterNumber, manifest?.variantFamily ?? .emh)
            } else if privateStateRefreshError == nil, hasAuthoritativeProgress {
                startError = UserFacingError(category: .unexpectedResponse)
            }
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
    ///
    /// This is not a transient failure a retry could clear, so the notice must
    /// not offer one — `isPrimaryActionRouteUnavailable` tells the view to render
    /// the way back out instead of a Try Again button the copy would be promising
    /// and the screen would not be showing.
    private func routeUnavailable() {
        isPrimaryActionRouteUnavailable = true
        startError = UserFacingError(category: .serviceUnavailable, recovery: .none)
    }

    /// The gate a locked book raises: the shell's book-titled paywall with the
    /// manifest title (CL-169) — never a title-less gate when no title is loaded.
    private func raisePaywall() {
        if let bookPaywall {
            guard let title = manifest?.title, !title.isEmpty else { return routeUnavailable() }
            return performIfSessionActive { bookPaywall(bookTitle: title) }
        }
        guard let onShowPaywall else { return routeUnavailable() }
        performIfSessionActive { onShowPaywall() }
    }

    func performIfSessionActive(_ operation: () -> Void) {
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket, operation)
    }

}
