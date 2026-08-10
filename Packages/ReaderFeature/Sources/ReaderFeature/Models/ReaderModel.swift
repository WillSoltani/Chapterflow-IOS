import Foundation
import Observation
import Models
import Networking
import Persistence
import CoreKit

// MARK: - Load phase

/// The asynchronous loading lifecycle for a chapter.
///
/// Not `Sendable` — only accessed from `@MainActor` contexts.
public enum ReaderPhase {
    case loading
    case loaded(ReaderControlsModel)
    case failed(String)
}

// MARK: - ReaderModel

/// The primary orchestrator for the reader screen.
///
/// Responsibilities (in addition to those already in `ReaderControlsModel`):
/// - Fetches the chapter from `ReaderRepository` and constructs the controls model.
/// - Saves and restores the exact reading position (block-index anchor) across
///   launches — survives font-size and theme changes by construction.
/// - PATCHes the server cursor forward-only (never claims unlock/completion;
///   gating stays server-truth).
/// - Manages the full reading-session lifecycle (start on load, heartbeat every
///   ~30 s of active reading, end on background/close). Heartbeats are paused
///   when no scroll activity has occurred for more than `inactivityThreshold`.
/// - Exposes `readPercent`, `isAtChapterEnd`, and `showQuizCTA` for the UI,
///   driven by the scroll-position feedback loop through `ReaderControlsModel`.
/// - Tracks two-axis chapter completion: `isKnowledgeComplete` (quiz passed,
///   server truth from `BookProgress`) and `applicationState` (committed/applied,
///   from `BookStateResponse.applicationStates`).
/// - Exposes `onLoopComplete` and `onContinueToNextChapter` for the host to
///   wire the celebration layer and chapter-advance navigation.
/// - Provides injected-closure entry points for "Listen" (P6.2) and
///   "Ask about this" (P6.1) so this package stays free of AI dependencies.
@Observable
@MainActor
public final class ReaderModel {

    // MARK: - Public state

    /// The loading lifecycle — drives what the host view renders.
    public private(set) var phase: ReaderPhase = .loading

    /// Fraction of the chapter read (0…1). Mirrors the controls model's value
    /// once loaded; stays at 0 while loading.
    public private(set) var readPercent: Double = 0

    /// Whether the user has reached the end of the chapter (≥ 95 %).
    /// The view observes this to trigger a haptic tick.
    public private(set) var isAtChapterEnd: Bool = false

    /// Whether the "Take the quiz" CTA should be visible (≥ 85 % read).
    public private(set) var showQuizCTA: Bool = false

    // MARK: - Two-axis completion (server-authoritative; never set client-side)

    /// True when the server has marked this chapter's quiz as passed.
    /// Derived from `BookProgress.completedChapters` returned with the chapter.
    public private(set) var isKnowledgeComplete: Bool = false

    /// The user's application axis for this chapter (none / committed / applied).
    /// Loaded async from `GET /book/me/books/{bookId}/state`. `.none` until resolved.
    public private(set) var applicationState: ChapterApplicationState = .none

    // MARK: - Loop completion

    /// True once `notifyLoopComplete()` has been called (chapter read + quiz passed).
    /// The `ReaderView` uses this to show the completion overlay.
    public private(set) var isLoopComplete: Bool = false

    /// Called when the reading loop completes (chapter read + quiz passed).
    /// The host should wire this to show celebrations and refresh engagement data.
    public var onLoopComplete: (() -> Void)?

    /// Called when the user taps "Continue" on the loop-completion overlay.
    /// The host should wire this to navigate to the next unlocked chapter.
    public var onContinueToNextChapter: (() -> Void)?

    // MARK: - Injected entry points

    /// Called when the user taps "Take the quiz". Set by the host (e.g. AppFeature).
    public var onTakeQuiz: (() -> Void)?

    /// Called when the user taps "Listen". Wired to P6.2 audio by the host.
    public var onListen: (() -> Void)?

    /// Called when the user taps "Ask about this". Wired to P6.1 AI by the host.
    public var onAsk: (() -> Void)?

    /// Called when the user taps "Ask about this" on a specific highlighted passage.
    /// Receives the selected block text as context for the AI query.
    public var onAskAboutSelection: ((String) -> Void)?

    /// Called when the user taps "Book Preferences" in the reader toolbar.
    /// Wired by the host (AppFeature) to present ``BookPreferencesSheet``.
    public var onShowBookPreferences: (() -> Void)?

    /// Called when the user taps "Reflect" in the chapter-end CTA.
    /// Wired by the host (AppFeature or SocialFeature) to open the reflections sheet.
    public var onReflect: (() -> Void)?

    /// Async closure that fetches the depth recommendation for `bookId`.
    ///
    /// Injected by the host (AppFeature) using `LiveAIRepository`. When non-nil, the model
    /// fires this after the chapter loads and sets `recommendedVariant` / `recommendedRationale`
    /// on the controls model if the recommendation is confident and the variant is available.
    ///
    /// Failures are silently swallowed — the recommendation is optional chrome.
    public var fetchDepthRecommendation: ((String) async throws -> DepthRecommendation)?

    // MARK: - Chapter navigation

    /// The table-of-contents / navigation model. Available after a successful
    /// chapter + manifest load. `nil` when the manifest fetch fails or is in progress.
    public private(set) var navModel: ChapterNavModel?

    /// Injected by the host. Propagated to `navModel.onNavigateToChapter` whenever
    /// it is set so the callback stays in sync regardless of load order.
    public var onNavigateToChapter: ((Int) -> Void)? {
        didSet { navModel?.onNavigateToChapter = onNavigateToChapter }
    }

    // MARK: - Annotation

    /// The annotation model for highlights, notes, and bookmarks.
    /// `nil` when no `annotationRepository` was provided at init.
    public private(set) var annotationModel: AnnotationModel?

    // MARK: - Configuration

    public let bookId: String
    public let chapterNumber: Int
    public let variantFamily: VariantFamily

    // MARK: - Internal

    @ObservationIgnored let repository: any ReaderRepository
    @ObservationIgnored private let annotationRepository: (any AnnotationRepository)?
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let store: KeyValueStore
    // Internal (not private) so the same-module extensions this type is split
    // across — `ReaderModel+ReadingTime` in particular — can guard their own
    // async work with the same account-scope ticket.
    @ObservationIgnored let workPermit: SessionWorkPermit
    @ObservationIgnored private let analytics: any AnalyticsClient

    /// The chapter number of the last successful cursor PATCH sent to the server.
    /// Used to enforce forward-only semantics.
    @ObservationIgnored private var lastPatchedChapterNumber: Int = 0

    /// The server's reported cursor chapter number at load time.
    /// Initialised from `BookProgress.currentChapterNumber`.
    @ObservationIgnored private var serverCursorChapterNumber: Int = 0

    /// The active reading-session ID. Client-minted: the deployed
    /// `POST /book/me/reading-sessions` issues none. `nil` until
    /// `startReadingSession` answers, which is why it is never used as an
    /// identity on its own — see ``readingSessionIdentity``.
    @ObservationIgnored var sessionId: String?

    /// Identity of THIS model's reading-time accounting, minted once per
    /// instance and never shared.
    ///
    /// ``accrual`` numbers its intervals from a counter that restarts at 1 for
    /// every reader model, so a durable row keyed on book + chapter + token
    /// repeats across sittings. Anything constant standing in for a missing
    /// `sessionId` therefore mints ONE row id for two different intervals: the
    /// second is treated as already-enqueued, reported durable, and its
    /// measured time is dropped while being counted as recorded. This value
    /// makes that impossible even for the window before `startReadingSession`
    /// answers.
    @ObservationIgnored private let localSessionId = UUID().uuidString

    /// The identity every reading-session call is made under: the server-issued
    /// session when there is one, otherwise this model's own. Never absent, so
    /// the outbox row id is always unique to one accrual's token space.
    var readingSessionIdentity: String { sessionId ?? localSessionId }

    /// Timestamp of the last scroll activity. Heartbeats are skipped when stale.
    @ObservationIgnored var lastActivityDate: Date = Date()

    /// Measured reading time not yet accepted by the server. This is the number
    /// the product reports back as "minutes read", so it only ever holds time
    /// that was actually observed, and only releases time the server confirmed.
    @ObservationIgnored var accrual = ReadingSessionAccrual()

    /// Test seam for the accrual clock. Production uses the real clock.
    @ObservationIgnored var readingClock: @Sendable () -> Date = { Date() }

    /// Measured reading time still awaiting server acceptance, in milliseconds.
    /// Exposed for tests and diagnostics; never presented as recorded time.
    var unconfirmedReadingMs: Int { accrual.unconfirmedMs }

    /// The in-flight durable hand-off of measured reading time.
    ///
    /// Deliberately holds NO reference back to this model: it must finish
    /// enqueuing intervals it has already claimed even when the reader is
    /// popped and this model deallocates the same turn. Kept only so callers
    /// and tests can await the hand-off; it is never cancelled, because
    /// cancelling it would drop claimed reading time.
    @ObservationIgnored var readingTimeHandOffTask: Task<Void, Never>?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var bookStateTask: Task<Void, Never>?
    @ObservationIgnored private var recommendationTask: Task<Void, Never>?
    @ObservationIgnored private var navTask: Task<Void, Never>?
    /// Debounce token for `saveScrollPosition` — cancelled and replaced on every scroll event.
    @ObservationIgnored private var scrollSaveTask: Task<Void, Never>?

    /// readPercent threshold above which chapter-end state triggers.
    public static let chapterEndThreshold: Double = 0.95

    /// readPercent threshold above which the quiz CTA appears.
    public static let quizCTAThreshold: Double = 0.85

    /// Seconds of scroll inactivity after which heartbeats are suppressed.
    /// Avoids counting idle time (e.g. user walked away with reader open).
    static let inactivityThreshold: TimeInterval = 60

    // MARK: - Perf tuning

    /// How long to wait after a scroll event before flushing the position to UserDefaults.
    ///
    /// A non-zero delay prevents UserDefaults thrash during fast scrolling on ProMotion
    /// displays (up to 120 events/s). The position is only written once the user pauses.
    /// Override to `.zero` in unit tests so position saves are observable synchronously.
    public var scrollSaveDelay: Duration = .milliseconds(500)

    // MARK: - Init

    public init(
        bookId: String,
        chapterNumber: Int,
        variantFamily: VariantFamily,
        repository: any ReaderRepository,
        preferences: AppPreferences,
        store: KeyValueStore = KeyValueStore(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        annotationRepository: (any AnnotationRepository)? = nil,
        analytics: any AnalyticsClient = NoopAnalyticsClient()
    ) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.variantFamily = variantFamily
        self.repository = repository
        self.preferences = preferences
        self.store = store
        self.workPermit = workPermit
        self.annotationRepository = annotationRepository
        self.analytics = analytics
    }

    // MARK: - Lifecycle

    /// Fetches the chapter and constructs the controls model.
    /// Always resets to `.loading` — safe for retry on error.
    public func load() {
        guard let ticket = try? workPermit.begin() else { return }
        loadTask?.cancel()
        bookStateTask?.cancel()
        recommendationTask?.cancel()
        navTask?.cancel()
        try? workPermit.commit(ticket) {
            phase = .loading
            readPercent = 0
            isAtChapterEnd = false
            showQuizCTA = false
            isLoopComplete = false
            isKnowledgeComplete = false
            applicationState = .none
            navModel = nil
        }
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(ticket: ticket)
        }
    }

    /// Stops heartbeats and fires a best-effort session end + cursor PATCH.
    /// Call from `.onDisappear` on the hosting view.
    public func onDisappear() {
        stopHeartbeats()
        scrollSaveTask?.cancel()
        loadTask?.cancel()
        bookStateTask?.cancel()
        recommendationTask?.cancel()
        navTask?.cancel()
        if case .loaded(let controlsModel) = phase {
            guard let ticket = try? workPermit.begin() else { return }
            let chapterId = controlsModel.resolvedChapter.chapterId
            // Bank whatever was genuinely read, park the clock, and take every
            // remaining interval OUT of the accrual and into a value that
            // answers for it. This model is going away — the reader is being
            // popped — so nothing on the path that answers for a claimed
            // interval may depend on it still being alive.
            //
            // The hand-off does not claim the one interval a heartbeat is still
            // transmitting: the deployed route adds every delivery it receives
            // (book-metrics-repo.ts:111, no Idempotency-Key), so teardown must
            // NOT re-send what is already on the wire. It DOES claim everything
            // measured behind it — that time is on no wire — and the heartbeat
            // now answers for its own interval durably when the post fails,
            // instead of returning it to a bank that dies with this model.
            let handOff = claimReadingTimeHandOff(chapterId: chapterId)
            runReadingTimeHandOff(handOff, ticket: ticket) { await $0.endSessionAndPersist() }
            patchCursorIfNeeded(chapterId: chapterId, ticket: ticket)
        }
    }

    // MARK: - Scroll feedback

    /// Called by the host view when `controlsModel.currentTopBlockIndex` changes.
    ///
    /// Updates progress flags, saves the position, and schedules a cursor PATCH
    /// once the user reaches the chapter end. Also marks reading activity so
    /// heartbeats continue while the user is actively engaged.
    public func didScrollToBlock(_ blockIndex: Int, blockCount: Int, chapterId: String) {
        guard blockCount > 0 else { return }

        let now = readingClock()
        lastActivityDate = now
        // Observed reading: bank the stretch since the previous observation.
        accrual.observeActivity(at: now)

        let newPercent = min(1.0, Double(blockIndex + 1) / Double(blockCount))
        readPercent = newPercent
        isAtChapterEnd = newPercent >= Self.chapterEndThreshold
        showQuizCTA = newPercent >= Self.quizCTAThreshold

        // Debounce: cancel any in-flight save and reschedule. This avoids UserDefaults
        // writes on every scroll event at 120 Hz — the position is only persisted once
        // the scroll settles. (scrollSaveDelay is .zero in unit tests.)
        scrollSaveTask?.cancel()
        let bId = bookId
        let chNum = chapterNumber
        let repo = repository
        let delay = scrollSaveDelay
        guard let ticket = try? workPermit.begin() else { return }
        scrollSaveTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            guard (try? self.workPermit.validate(ticket)) != nil else { return }
            repo.saveScrollPosition(bookId: bId, chapterNumber: chNum, blockIndex: blockIndex)
        }

        if isAtChapterEnd {
            patchCursorIfNeeded(chapterId: chapterId, ticket: ticket)
        }
    }

    // MARK: - Loop completion

    /// Called by the host when the chapter's quiz has been passed.
    ///
    /// Sets `isLoopComplete` (shows the completion overlay in `ReaderView`) and
    /// fires `onLoopComplete` so the host can trigger celebrations and refresh
    /// engagement data from the server.
    public func notifyLoopComplete() {
        isLoopComplete = true
        onLoopComplete?()
    }

    /// Dismisses the loop-completion overlay without navigating away.
    public func dismissLoopComplete() {
        isLoopComplete = false
    }

    // MARK: - Private

    private func performLoad(ticket: UInt64) async {
        do {
            let response = try await repository.getChapter(
                bookId: bookId,
                n: chapterNumber,
                mode: nil
            )
            guard !Task.isCancelled else { return }
            try workPermit.validate(ticket)

            let chapter = response.chapter
            let progress = response.progress

            try workPermit.commit(ticket) {
                serverCursorChapterNumber = progress.currentChapterNumber
                lastPatchedChapterNumber = progress.currentChapterNumber

                // Derive knowledge-complete from server progress (never computed client-side).
                isKnowledgeComplete = progress.completedChapters.contains(chapterNumber)
            }

            let controlsModel = ReaderControlsModel(
                chapter: chapter,
                bookId: bookId,
                variantFamily: variantFamily,
                preferences: preferences,
                store: store,
                workPermit: workPermit
            )

            // Restore saved reading position.
            if let saved = try workPermit.commit(ticket, {
                repository.loadScrollPosition(bookId: bookId, chapterNumber: chapterNumber)
            }),
               saved > 0 {
                controlsModel.pendingScrollAnchor = min(saved, controlsModel.blocks.count - 1)
            }

            // Set up annotation model if a repository was provided.
            if let annotationRepo = annotationRepository {
                let annModel = AnnotationModel(
                    bookId: bookId,
                    chapterId: chapter.chapterId,
                    variantKey: controlsModel.selectedVariant.rawValue,
                    toneKey: controlsModel.selectedTone.rawValue,
                    repository: annotationRepo
                )
                annModel.onAskAboutSelection = { [weak self] text in
                    self?.onAskAboutSelection?(text)
                }
                try workPermit.commit(ticket) {
                    self.annotationModel = annModel
                }
                Task { await annModel.load() }
            }

            try workPermit.commit(ticket) {
                phase = .loaded(controlsModel)
                analytics.track(.chapterOpened(bookId: bookId, chapter: chapterNumber))
                let now = readingClock()
                lastActivityDate = now
                // Start measuring from the moment content is on screen. Any time
                // banked before this point (a previous sitting whose post never
                // landed) is preserved, not reset.
                accrual.resume(at: now)
            }

            // Start session and heartbeats.
            let chapterId = chapter.chapterId
            let bId = bookId
            let repo = repository
            let startedSessionID = await repo.startReadingSession(bookId: bId, chapterId: chapterId)
            try workPermit.commit(ticket) {
                sessionId = startedSessionID
            }
            startHeartbeats()

            // Fetch book state for the application axis (best-effort, does not block).
            fetchBookState(chapterId: chapterId, ticket: ticket)

            // Fetch depth recommendation (best-effort, does not block loading).
            applyDepthRecommendation(to: controlsModel, ticket: ticket)

            // Fetch manifest for in-reader ToC (best-effort, does not block loading).
            fetchNavModel(progress: progress, ticket: ticket)

        } catch is CancellationError {
            // Cancelled — phase remains loading; the next load() call will retry.
        } catch {
            try? workPermit.commit(ticket) {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Async best-effort fetch of `BookStateResponse` to populate `applicationState`.
    private func fetchBookState(chapterId: String, ticket: UInt64) {
        bookStateTask?.cancel()
        let bId = bookId
        let repo = repository
        bookStateTask = Task { [weak self] in
            guard let self else { return }
            guard let stateResponse = try? await repo.getBookState(bookId: bId) else { return }
            guard !Task.isCancelled else { return }
            try? self.workPermit.commit(ticket) {
                self.applicationState = stateResponse.applicationStates?[chapterId] ?? .none
            }
        }
    }

    /// Fires a best-effort depth-recommendation fetch and writes the result onto the
    /// controls model when the recommendation is confident and available.
    ///
    /// Failures are silently swallowed — the recommendation is optional UI chrome.
    private func applyDepthRecommendation(to controlsModel: ReaderControlsModel, ticket: UInt64) {
        guard fetchDepthRecommendation != nil else { return }
        recommendationTask?.cancel()
        let bId = bookId
        let family = variantFamily
        recommendationTask = Task { [weak self] in
            guard let self else { return }
            guard let fetch = self.fetchDepthRecommendation else { return }
            do {
                let rec = try await fetch(bId)
                guard !Task.isCancelled else { return }
                guard rec.isConfident,
                      let depth = rec.recommendedDepth,
                      controlsModel.availableVariants.contains(depth) else { return }
                try self.workPermit.commit(ticket) {
                    controlsModel.recommendedVariant = depth
                    controlsModel.recommendedRationale = rec.rationale(variantFamily: family)
                }
            } catch is CancellationError {
                return
            } catch {
                // Best-effort — silently ignore recommendation failures.
            }
        }
    }

    /// Best-effort fetch of `BookManifest` to populate the in-reader ToC.
    ///
    /// Creates and wires `navModel` when the manifest loads. Failures are
    /// silently swallowed — the ToC is optional chrome; the reader still works.
    private func fetchNavModel(progress: BookProgress, ticket: UInt64) {
        navTask?.cancel()
        let bId = bookId
        let repo = repository
        let chapterNum = chapterNumber
        navTask = Task { [weak self] in
            guard let self else { return }
            guard let manifest = try? await repo.getBookManifest(bookId: bId) else { return }
            guard !Task.isCancelled else { return }
            let model = ChapterNavModel(
                manifest: manifest,
                progress: progress,
                currentChapterNumber: chapterNum
            )
            try? self.workPermit.commit(ticket) {
                model.onNavigateToChapter = self.onNavigateToChapter
                self.navModel = model
            }
        }
    }

    /// PATCHes the server cursor when the current chapter number exceeds
    /// the last patched value. Forward-only; never sends a lower number.
    private func patchCursorIfNeeded(chapterId: String, ticket: UInt64? = nil) {
        guard chapterNumber > lastPatchedChapterNumber else { return }
        guard let ticket = ticket ?? (try? workPermit.begin()) else { return }
        lastPatchedChapterNumber = chapterNumber
        let bId = bookId
        let repo = repository
        Task {
            guard (try? self.workPermit.validate(ticket)) != nil else { return }
            try? await repo.patchBookCursor(bookId: bId, chapterId: chapterId)
        }
    }
}
