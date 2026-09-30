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
///
/// `failed` carries a ``UserFacingError`` rather than a raw message: the reader
/// renders approved copy for a reviewed category (offline, signed out, content
/// gone …) and never puts a transport description, backend message, or URL on
/// screen (WP-NET-02 taxonomy, DESIGN_LANGUAGE_SPEC §State treatments).
public enum ReaderPhase {
    case loading
    case loaded(ReaderControlsModel)
    case failed(UserFacingError)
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
/// - Delegates reading-time accounting (accrue while the reader is active, report
///   periodically, report once more on close) to ``ReadingSessionController``,
///   which is the sole owner of that state.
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

    // MARK: - Offline treatment (the cached-and-readable half)

    /// Whether the device currently has no usable network path.
    ///
    /// The reader is cache-first: a chapter already on the device opens, reads,
    /// and scrolls perfectly with the network gone, and the failure treatment
    /// (`ReaderPhase.failed`) never runs on that path. Without this the reader
    /// simply said nothing while serving cached content — the one state the
    /// design language requires a screen to admit to (DESIGN_LANGUAGE_SPEC
    /// §State treatments, AGENTS §13: cached data is not represented as freshly
    /// synchronized).
    public internal(set) var isOffline = false

    /// Durable writes queued for this account and not yet accepted by the server.
    ///
    /// The reader queues its own cursor advance and its annotations through the
    /// SYNC-03 outbox when the write cannot land, which is the honest behaviour —
    /// but a queued write that nothing shows is indistinguishable from a lost
    /// one. This is what the offline treatment counts (AGENTS §13: the UI
    /// distinguishes queued from synchronized).
    ///
    /// `0` means "no queued write is known", which is why it is rendered as an
    /// absence of the count rather than as a claim that everything synced.
    public internal(set) var queuedWriteCount = 0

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
    //
    // Members reached from `ReaderModel+Progress.swift` and
    // `ReaderModel+Lifecycle.swift` are package-internal rather than `private`;
    // nothing below is part of the public surface.

    @ObservationIgnored let repository: any ReaderRepository
    @ObservationIgnored private let annotationRepository: (any AnnotationRepository)?
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let store: KeyValueStore
    // Internal (not private) so the same-module extensions this type is split
    // across can guard their own async work with the same account-scope ticket.
    @ObservationIgnored let workPermit: SessionWorkPermit
    @ObservationIgnored private let analytics: any AnalyticsClient

    /// Point-in-time connectivity check. Production binds this to the shared
    /// ``ReachabilityService``; tests bind it to a literal so both branches are
    /// selectable without a real network path. Mirrors `LiveLibraryRepository` /
    /// `LiveReaderRepository`.
    @ObservationIgnored let isConnected: @Sendable () -> Bool

    /// The chapter number of the last successful cursor PATCH sent to the server.
    /// Used to enforce forward-only semantics.
    @ObservationIgnored var lastPatchedChapterNumber: Int = 0

    /// The server's reported cursor chapter number at load time.
    /// Initialised from `BookProgress.currentChapterNumber`.
    @ObservationIgnored private var serverCursorChapterNumber: Int = 0

    /// Sole owner of reading-time accounting for this screen.
    @ObservationIgnored let session: ReadingSessionController

    /// The in-flight cursor PATCH, if any. Repeated chapter-end scrolls coalesce
    /// onto it instead of fanning out into duplicate requests.
    @ObservationIgnored var cursorPatchTask: Task<Void, Never>?

    /// Set when a cursor PATCH was requested while one was already in flight, so
    /// the request is honoured once rather than dropped on the floor.
    @ObservationIgnored var cursorPatchRequested = false

    /// The most recent scroll position not yet written through to the repository.
    /// Flushed synchronously whenever the reader closes or reloads, so a position
    /// is never lost inside the debounce window.
    @ObservationIgnored var pendingScrollBlockIndex: Int?

    @ObservationIgnored var loadTask: Task<Void, Never>?
    @ObservationIgnored var bookStateTask: Task<Void, Never>?
    @ObservationIgnored var recommendationTask: Task<Void, Never>?
    @ObservationIgnored var navTask: Task<Void, Never>?
    /// Debounce token for `saveScrollPosition` — cancelled and replaced on every scroll event.
    @ObservationIgnored var scrollSaveTask: Task<Void, Never>?
    /// Polls the connectivity probe and the outbox while a chapter is on screen.
    @ObservationIgnored var connectivityTask: Task<Void, Never>?

    /// readPercent threshold above which chapter-end state triggers.
    public static let chapterEndThreshold: Double = 0.95

    /// readPercent threshold above which the quiz CTA appears.
    public static let quizCTAThreshold: Double = 0.85

    /// Seconds of scroll inactivity after which reading time stops accruing.
    /// Avoids counting idle time (e.g. user walked away with reader open).
    static let inactivityThreshold: TimeInterval = ReadingSessionController.inactivityThreshold

    // MARK: - Perf tuning

    /// How long to wait after a scroll event before flushing the position to UserDefaults.
    ///
    /// A non-zero delay prevents UserDefaults thrash during fast scrolling on ProMotion
    /// displays (up to 120 events/s). The position is only written once the user pauses.
    /// Override to `.zero` in unit tests so position saves are observable synchronously.
    public var scrollSaveDelay: Duration = .milliseconds(500)

    /// How long the reader waits between reading-time reports.
    ///
    /// Production value is 30 s. Tests shorten it so accounting behaviour
    /// (account invalidation, teardown) is observable without a 30-second wait.
    public var readingTimeReportInterval: Duration {
        get { session.reportInterval }
        set { session.reportInterval = newValue }
    }

    /// Test seam for the wall clock reading-time accrual reads.
    ///
    /// Production leaves this at `Date.init`. Tests replace it before `load()` so
    /// "idle time is not reading time" and "this many milliseconds were reported"
    /// are deterministic rather than dependent on how fast the machine ran.
    var readingClock: @Sendable () -> Date {
        get { session.now }
        set { session.now = newValue }
    }

    /// Fires one reading-time heartbeat pass and waits for it to settle.
    ///
    /// The same call the 30-second tick makes, on the same serialized queue.
    /// Exposed so the accounting is provable without waiting out a real
    /// interval; it adds no second producer of reading-time posts.
    func sendReadingIncrement() async {
        guard let ticket = try? workPermit.begin() else { return }
        await session.reportNow(ticket: ticket)
    }

    /// Measured reading time still awaiting server acceptance, in milliseconds.
    /// Exposed for tests and diagnostics; never presented as recorded time.
    var unconfirmedReadingMs: Int { session.unconfirmedMs }

    /// The identity every reading-session write of this screen is made under.
    /// Client-minted — the deployed route issues none.
    var readingSessionIdentity: String { session.sessionIdentity }

    /// How often the reader re-reads connectivity and the outbox while a chapter
    /// is on screen. Production is 5 s — a reader who is not scrolling still finds
    /// out the connection dropped. Tests shorten it.
    public var connectivityPollInterval: Duration = .seconds(5)

    // MARK: - Init

    /// Designated initializer. Package-internal so tests and previews can drive
    /// both connectivity branches directly; production goes through the
    /// ``ReachabilityService`` overload in `ReaderModel+Connectivity.swift`.
    ///
    /// The probe defaults to "connected" so a fake-backed preview or unit test
    /// that says nothing about the network gets the online treatment rather than
    /// a spurious offline banner.
    init(
        bookId: String,
        chapterNumber: Int,
        variantFamily: VariantFamily,
        repository: any ReaderRepository,
        preferences: AppPreferences,
        store: KeyValueStore = KeyValueStore(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        annotationRepository: (any AnnotationRepository)? = nil,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) {
        self.isConnected = isConnected
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.variantFamily = variantFamily
        self.repository = repository
        self.preferences = preferences
        self.store = store
        self.workPermit = workPermit
        self.annotationRepository = annotationRepository
        self.analytics = analytics
        self.session = ReadingSessionController(
            bookId: bookId,
            repository: repository,
            workPermit: workPermit
        )
    }

    // MARK: - Lifecycle

    /// Fetches the chapter and constructs the controls model.
    /// Always resets to `.loading` — safe for retry on error.
    public func load() {
        guard let ticket = try? workPermit.begin() else {
            // Out of scope (signed out, or A → B). Nothing loads and nothing is
            // transmitted, but the previous window's measured reading is still
            // real: hand it to account A's own outbox rather than leaving it in
            // an accrual that dies with this screen.
            session.end(ticket: nil)
            return
        }
        // Anything the reader has already read is committed before the screen is
        // rebuilt — a reload must never be a way to lose the reader's place.
        flushPendingScrollPosition(ticket: ticket)
        loadTask?.cancel()
        bookStateTask?.cancel()
        recommendationTask?.cancel()
        navTask?.cancel()
        scrollSaveTask?.cancel()
        // Report whatever this screen already accrued, so a rapid re-entry cannot
        // merge two chapters' reading into one report or count either twice.
        session.end(ticket: ticket)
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
        // The offline treatment starts with the screen, not with a successful
        // fetch: a cache-first load can finish without ever touching the network,
        // and that is precisely the case the treatment exists for.
        startConnectivityWatch()
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(ticket: ticket)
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

        // Observed reading. The controller banks the stretch since the previous
        // observation; nothing else in this model measures time.
        session.markActivity()

        let newPercent = min(1.0, Double(blockIndex + 1) / Double(blockCount))
        readPercent = newPercent
        isAtChapterEnd = newPercent >= Self.chapterEndThreshold
        showQuizCTA = newPercent >= Self.quizCTAThreshold

        // Debounce: cancel any in-flight save and reschedule. This avoids UserDefaults
        // writes on every scroll event at 120 Hz — the position is only persisted once
        // the scroll settles. (scrollSaveDelay is .zero in unit tests.)
        //
        // The position is held in `pendingScrollBlockIndex` for the whole debounce
        // window so `onDisappear` / `load` can flush it synchronously; the debounce
        // is a write-coalescing optimisation, never a reason to drop a position.
        pendingScrollBlockIndex = blockIndex
        scrollSaveTask?.cancel()
        let delay = scrollSaveDelay
        guard let ticket = try? workPermit.begin() else { return }
        scrollSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.flushPendingScrollPosition(ticket: ticket)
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
            let opened = try await repository.openChapter(bookId: bookId, n: chapterNumber, mode: nil)
            guard !Task.isCancelled else { return }
            try workPermit.validate(ticket)

            let chapter = opened.chapter
            // Unknown progress (`nil`) adopts nothing: the forward PATCH still goes out.
            if let progress = opened.progress { try adoptServerProgress(progress, ticket: ticket) }

            let controlsModel = ReaderControlsModel(
                chapter: chapter,
                bookId: bookId,
                variantFamily: variantFamily,
                preferences: preferences,
                store: store,
                workPermit: workPermit
            )

            // Restore saved reading position. Clamped to a real block: an empty
            // chapter must not resolve to the -1 anchor `count - 1` would produce.
            if let saved = try workPermit.commit(ticket, {
                repository.loadScrollPosition(bookId: bookId, chapterNumber: chapterNumber)
            }),
               saved > 0,
               !controlsModel.blocks.isEmpty {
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
            }

            // Begin accruing reading time. The controller owns the accounting and
            // guarantees each millisecond is reported at most once.
            let chapterId = chapter.chapterId
            // Say what a lock-screen claim may state BEFORE the session opens,
            // so the one claim this sitting gets is made by the session's own
            // start rather than by a later, second trigger (WP-LIVEACTIVITY-01).
            attachReadingActivity(chapter: controlsModel.resolvedChapter)
            session.start(ticket: ticket, chapterId: chapterId)

            // Fetch book state for the application axis (best-effort, does not block).
            fetchBookState(chapterId: chapterId, ticket: ticket)

            // Fetch depth recommendation (best-effort, does not block loading).
            applyDepthRecommendation(to: controlsModel, ticket: ticket)

            // Fetch manifest for in-reader ToC (best-effort, does not block loading).
            if let progress = opened.progress { fetchNavModel(progress: progress, ticket: ticket) }

            // Online from cache: the open's one chapter GET answers later. Adopt
            // the server's progress unless this load was superseded or torn down.
            if let fresh = await opened.serverProgress?.value, !Task.isCancelled {
                try adoptServerProgress(fresh, ticket: ticket)
                if opened.progress == nil { fetchNavModel(progress: fresh, ticket: ticket) }
            }
        } catch is CancellationError {
            // Cancelled — phase remains loading; the next load() call will retry.
        } catch {
            // Reduce to a reviewed category before it can reach the screen: the
            // reader shows approved copy, never a transport or backend string.
            guard let userFacing = UserFacingError.mapping(error) else { return }
            try? workPermit.commit(ticket) {
                phase = .failed(userFacing)
            }
        }
    }

    /// Adopts server-confirmed progress; never lowers the confirmed forward cursor.
    func adoptServerProgress(_ progress: BookProgress, ticket: UInt64) throws {
        try workPermit.commit(ticket) {
            serverCursorChapterNumber = progress.currentChapterNumber
            lastPatchedChapterNumber = max(lastPatchedChapterNumber, progress.currentChapterNumber)
            // Knowledge-complete comes from server progress (never computed client-side).
            isKnowledgeComplete = progress.completedChapters.contains(chapterNumber)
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
            // The manifest is also where this book's real name comes from.
            self.nameReadingActivityBook(manifest)
        }
    }

}
