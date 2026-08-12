import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "reviews")

// MARK: - Grade dispatch trigger

/// Hands this account's journaled review grades to the app's single mutation
/// dispatcher and returns when that pass is done.
///
/// Composed at the session root as `SyncEngine.drainPendingWork(userId:)`. `nil`
/// in previews and unit tests that compose no engine: grades are then journaled
/// and reported as pending, never sent — which is honest, because nothing is
/// there to send them.
public typealias ReviewGradeDispatchTrigger = @Sendable () async -> Void

// MARK: - ReviewsRepository

/// Data layer for the FSRS spaced-repetition reviews feature.
///
/// Responsibilities:
/// - Fetch due cards from `GET /book/me/reviews` with local SwiftData caching.
/// - Make a grade **durable before it is sent**, in the shared account-scoped
///   mutation journal, and hand it to the one dispatcher that sends it.
/// - Keep server scheduling truth and unacknowledged local work separable, so
///   nothing ever renders as synchronized before the server agreed.
///
/// ### Why durable-first
///
/// The previous implementation POSTed the grade and only queued it when the
/// error was exactly `AppError.offline`. Every other failure — 5xx, timeout,
/// rate limit, a response that would not decode — threw, queued nothing, and
/// the reader's grade was gone (`ReviewGradeDurabilityTests`, RED 1). And the
/// offline path wrote an optimistic FSRS schedule straight into the cache, so
/// the due count dropped as though the server had agreed (RED 2).
///
/// Now: the grade is journaled first, then sent. A send that fails leaves the
/// durable row exactly where it is, and the card stays in the deck marked
/// pending. Only a server acknowledgement removes the row and moves the card.
///
/// ### One owner of the queue
///
/// This repository does **not** send journaled grades. `PendingMutation` has a
/// single dispatcher — `SyncEngine`, whose `reviewGrade` case POSTs
/// `/book/me/reviews/{cardId}` and whose `SyncStore.fetchPendingMutations`
/// claims *every* non-quarantined row for the account, resetting `inflight` rows
/// back to `pending` as it goes. A drain loop here would race it: a background
/// refresh could have a row on the wire while a pull-to-refresh sent the same
/// row again. The deployed route ignores `Idempotency-Key` and dedupes only
/// inside a 5 s window, so past that window the reader's FSRS schedule advances
/// twice and the review is logged twice — and both drainers would burn the
/// 8-attempt quarantine budget at double rate.
///
/// So the flow is: journal the grade, hand it over
/// (``ReviewGradeDispatchTrigger``), and read the journal back to learn what
/// happened. The row is gone → the server applied it. The row is still there →
/// it is still owed.
///
/// ### The hand-off never runs on the reader's time, and never offline
///
/// Retry accounting is the engine's repo-wide policy: a pass fetches *every*
/// non-quarantined row for the account and spends one attempt on each, and a row
/// that reaches eight attempts is quarantined — terminally, since nothing in the
/// repo un-quarantines a row. So a hand-off pass is not free, and three rules
/// keep an ordinary offline review session from spending the whole budget:
///
/// 1. **Nothing is handed off while the device has no path.** The NET-02 probe
///    (`isConnected`) is checked first; offline, the grade is journaled and that
///    is all. `SyncEngine`'s own path monitor starts the drain on reconnect.
/// 2. **A grade never waits for the pass.** ``gradeCard(_:grade:now:)`` journals,
///    hands off, and returns `pendingSync` immediately, so a tap costs a disk
///    write rather than a full outbox drain — which offline took ~1.5 s per
///    queued row and grew with every card in the deck.
/// 3. **A pass that could not clear the queue latches.** While this account's
///    grades are still owed, further taps do not start further passes; an
///    explicit deck read (pull-to-refresh, opening the hub, finishing a session)
///    clears the latch and takes one. Without this, eight taps against an
///    unreachable server would burn eight attempts on every queued row on the
///    device — the reader's notes and reading progress included.
///
/// A quarantined grade is still held, still counted, still surfaced, and its
/// card is still offered again (``ReviewsDeck/heldCardIDs``), so nothing is lost.
///
/// ### One identity per grade
///
/// The journal row's `mutationId` is also the request's `Idempotency-Key`,
/// reused verbatim on every retry and after every relaunch. The deployed route
/// (`app/app/api/book/me/reviews/[cardId]/route.ts:19-28,73-86`) does not read
/// that header today, so exactly-once rests on there being one dispatcher that
/// deletes a row only on acknowledgement. Honoring the header server-side is the
/// remaining backend work.
///
/// Local review-notification scheduling is intentionally disabled until its
/// requests have an account-scoped owner. ``ReviewNotificationScheduler``
/// remains available for irreversible boundary cleanup only.
///
/// The actor serialises all reads/writes; callers do not need additional locking.
public actor ReviewsRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let workPermit: SessionWorkPermit
    private let journal: ReviewGradeJournal
    private let cacheStore: ReviewsCacheStore
    private let dispatchGrades: ReviewGradeDispatchTrigger?

    /// Point-in-time connectivity check. Production binds this to the shared
    /// ``ReachabilityService``; tests bind it to a literal so both branches are
    /// selectable without a real network path. Mirrors `LiveReaderRepository` /
    /// `LiveQuizRepository`.
    private let isConnected: @Sendable () -> Bool

    // MARK: Grade identity

    /// Identifies this repository instance so two live instances can never mint
    /// the same mutation id. Never a shared literal.
    private let instanceID = UUID().uuidString
    private var gradeSequence: UInt64 = 0

    // MARK: Hand-off coordination

    /// The hand-off pass in flight, if any. At most one runs at a time: a grade
    /// made while a pass is running asks for one more pass afterwards rather than
    /// starting a second, so a burst of taps costs one drain, not one each.
    private var handOffTask: Task<Void, Never>?
    private var handOffRequested = false

    /// The last pass ended with this account's grades still owed. Further taps
    /// stop starting passes until an explicit deck read clears this — see rule 3
    /// on the type.
    private var handOffStalled = false

    // MARK: Confirmed-but-unread schedules

    /// Cards whose grade the dispatcher has applied and whose new schedule has
    /// not been read back from the server yet.
    ///
    /// The dispatcher deletes the journal row the moment the server acknowledges
    /// it and discards the response, so after that the journal can no longer
    /// answer "have I already graded this card?" — and answering "no" twice is a
    /// grade applied twice. This set answers it until a fresh server deck lands,
    /// which is the only thing that can say what the card's schedule now is.
    ///
    /// Durable, and read through ``awaitingIDs()`` rather than directly: it
    /// replaces a journal row that survived relaunch, so it has to survive one
    /// too (``ReviewsCacheStore``).
    private var awaitingScheduleCardIDs: Set<String> = []
    private var didLoadAwaitingSchedule = false

    // MARK: In-memory cache

    private struct MemEntry {
        var cards: [FsrsCard]
        var dueCount: Int
        let storedAt: Date
        var isFromCache: Bool
        /// The cards this deck could not describe when it was stored. When that
        /// set has moved on — a grade was journaled, or the dispatcher applied
        /// one — the deck is out of date whatever its age, and serving it would
        /// re-offer a card the reader has already answered.
        var unsettledCardIDs: Set<String>
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memCache: MemEntry?
    private let cacheTTL: TimeInterval = 5 * 60

    // MARK: Init

    /// - Parameter isConnected: the NET-02 connectivity probe. Production passes
    ///   the shared ``ReachabilityService``; the default answers "reachable",
    ///   which is what a caller with no path monitor at all (previews, unit
    ///   tests) can honestly say. It only decides whether a hand-off is
    ///   *attempted* — nothing is reported as sent because of it.
    public init(
        apiClient: some APIClientProtocol,
        modelContainer: ModelContainer? = nil,
        accountID: String? = nil,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        dispatchGrades: ReviewGradeDispatchTrigger? = nil,
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) {
        self.apiClient = apiClient
        self.workPermit = workPermit
        self.journal = ReviewGradeJournal(container: modelContainer, accountID: accountID)
        self.cacheStore = ReviewsCacheStore(container: modelContainer, accountID: accountID)
        self.dispatchGrades = dispatchGrades
        self.isConnected = isConnected
    }

    // MARK: - Fetch due cards

    /// Returns the user's review deck: server cards and due count, plus the
    /// grades this device is still holding for the server.
    ///
    /// - Online: fetches `GET /book/me/reviews` and caches the result.
    /// - Offline: returns the last cached deck (memory → disk → `AppError.offline`),
    ///   flagged as cached so the UI can say so.
    ///
    /// Before fetching, hands this account's journaled grades to the dispatcher
    /// so the server sees them before it computes a fresh deck.
    public func fetchDueCards(forceRefresh: Bool = false) async throws -> ReviewsDeck {
        let ticket = try workPermit.begin()
        await handOffJournaledGrades(ticket: ticket)
        try workPermit.validate(ticket)

        let unsettled = unsettledCardIDs()
        if !forceRefresh, let entry = memCache, !entry.isStale(ttl: cacheTTL),
           entry.unsettledCardIDs == unsettled {
            return deck(cards: entry.cards, dueCount: entry.dueCount, isFromCache: entry.isFromCache)
        }

        // Captured BEFORE the request goes out. A deck the server computed at
        // time T can only answer for grades it already knew about at time T —
        // the actor releases isolation across the `await` below, so a grade can
        // be made, confirmed and added to the set while this request is on the
        // wire. Clearing the whole set on the response would wipe that marker
        // and re-offer a card the server has already recorded an answer for.
        let answeredByThisResponse = awaitingIDs()

        do {
            let resp: ReviewsResponse = try await apiClient.send(Endpoints.getReviews())
            try workPermit.commit(ticket) {
                // The server has told us the real schedule of every card it knew
                // about; anything confirmed since is still unaccounted for.
                setAwaitingIDs(awaitingScheduleCardIDs.subtracting(answeredByThisResponse))
                memCache = MemEntry(
                    cards: resp.cards, dueCount: resp.dueCount, storedAt: Date(),
                    isFromCache: false, unsettledCardIDs: unsettledCardIDs()
                )
                cacheStore.saveDeck(cards: resp.cards, dueCount: resp.dueCount)
            }
            return deck(cards: resp.cards, dueCount: resp.dueCount, isFromCache: false)
        } catch AppError.offline {
            try workPermit.validate(ticket)
            if let cached = cacheStore.loadDeck() {
                try workPermit.commit(ticket) {
                    memCache = MemEntry(
                        cards: cached.cards, dueCount: cached.dueCount,
                        storedAt: Date(), isFromCache: true, unsettledCardIDs: unsettled
                    )
                }
                return deck(cards: cached.cards, dueCount: cached.dueCount, isFromCache: true)
            }
            if let entry = memCache {
                return deck(cards: entry.cards, dueCount: entry.dueCount, isFromCache: true)
            }
            // Unknown is not empty: no cache means no claim about the deck.
            throw AppError.offline
        }
    }

    // MARK: - Grade a card

    /// Records a review grade for a single card.
    ///
    /// The grade is written to the shared account-scoped journal **before**
    /// anything is sent, so a kill, a crash, or any transport failure leaves the
    /// reader's work on disk. It is then handed to the one dispatcher — without
    /// waiting for it. A reader working through a twenty-card deck taps a grade
    /// every few seconds; making each tap wait for a full outbox drain froze the
    /// session for seconds at a time and grew worse with every card.
    ///
    /// So the receipt this returns describes the *durable* state at the moment
    /// of the tap: ``ReviewGradeReceipt/Durability/pendingSync`` — recorded here,
    /// not yet acknowledged — which is the honest answer while the pass is still
    /// running. ``ReviewGradeReceipt/Durability/confirmed`` is returned only when
    /// the server is already known to have this grade, and
    /// ``ReviewGradeReceipt/Durability/notDurable`` when nothing could be saved
    /// at all. Never a bare card the caller could mistake for server truth.
    @discardableResult
    public func gradeCard(
        _ card: FsrsCard,
        grade: FSRSGrade,
        now: Date = Date()
    ) async throws -> ReviewGradeReceipt {
        let ticket = try workPermit.begin()
        let projection = projectedCard(card, grade: grade, now: now)

        // Already queued: one grade per card in flight. A repeat tap must not
        // mint a second row that would apply the card's schedule twice.
        if journalPendingCardIDs().contains(card.cardId) {
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        }

        // Already applied by the dispatcher, which deleted the row. Without this
        // the journal would look empty and a repeat tap would grade the card a
        // second time. The new schedule is not known here, so no card is carried.
        if awaitingIDs().contains(card.cardId) {
            return ReviewGradeReceipt(card: nil, durability: .confirmed)
        }

        // The server has already scheduled this card forward and nothing local
        // is outstanding for it. A repeat tap is a no-op, not another POST.
        if let cached = cachedCard(card.cardId), !cached.isDue(now: now) {
            return ReviewGradeReceipt(card: cached, durability: .confirmed)
        }

        guard journal.isAvailable else {
            return try await gradeWithoutDurableStore(card, grade: grade, projection: projection, ticket: ticket)
        }

        gradeSequence &+= 1
        let mutationID = ReviewGradeJournal.mutationID(
            accountID: journal.accountID ?? "",
            cardID: card.cardId,
            instanceID: instanceID,
            sequence: gradeSequence
        )
        try workPermit.commit(ticket) {
            try journal.enqueue(mutationID: mutationID, cardID: card.cardId, rating: grade.rawValue)
        }

        // Durable. Hand it over without waiting: the reader's next card must not
        // be gated on an outbox drain, and the row is hers either way.
        startHandOff()
        return ReviewGradeReceipt(card: projection, durability: .pendingSync)
    }

    /// Previews and tests run with no durable store. A grade made there can be
    /// sent but not retained, so a failure is reported as exactly that rather
    /// than dressed up as a queued write that will never drain.
    private func gradeWithoutDurableStore(
        _ card: FsrsCard,
        grade: FSRSGrade,
        projection: FsrsCard,
        ticket: UInt64
    ) async throws -> ReviewGradeReceipt {
        do {
            let confirmed = try await submit(cardID: card.cardId, rating: grade.rawValue, mutationID: nil)
            try workPermit.commit(ticket) { replaceInCache(confirmed) }
            return ReviewGradeReceipt(card: confirmed, durability: .confirmed)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.warning("A review grade could not be saved: no durable account-scoped store.")
            return ReviewGradeReceipt(card: projection, durability: .notDurable)
        }
    }

    private func submit(cardID: String, rating: Int, mutationID: String?) async throws -> FsrsCard {
        let endpoint = try Endpoints.gradeReviewCard(cardId: cardID, rating: rating)
        let resp: ReviewCardResponse = try await apiClient.send(endpoint, idempotencyKey: mutationID)
        return resp.card
    }

    /// The schedule this grade *would* produce. Shown as a projection only —
    /// it never enters the cached deck or the due count.
    private func projectedCard(_ card: FsrsCard, grade: FSRSGrade, now: Date) -> FsrsCard {
        let result = FSRSScheduler.schedule(input: FSRSScheduleInput(card: card), grade: grade, now: now)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return FsrsCard(
            cardId: card.cardId,
            bookId: card.bookId,
            chapterId: card.chapterId,
            front: card.front,
            back: card.back,
            dueAt: formatter.string(from: result.nextDueDate),
            stability: result.stability,
            difficulty: result.difficulty,
            state: result.newState,
            lastReviewAt: formatter.string(from: now),
            reps: (card.reps ?? 0) + 1,
            lapses: result.lapses,
            elapsedDays: result.elapsedDays,
            scheduledDays: result.scheduledDays,
            retrievability: nil
        )
    }

    // MARK: - Hand journaled grades to the dispatcher

    /// Hands this account's outstanding grades to the single dispatcher and
    /// waits for that pass, so the server has them before it computes a deck.
    ///
    /// Nothing is sent here. Whether a row applies, is retried, or is quarantined
    /// is the dispatcher's decision and the dispatcher's bookkeeping — this
    /// repository only reads the result back out of the journal.
    ///
    /// The wait is taken only when this account actually owes a grade, so opening
    /// Reviews with an empty queue never blocks on an unrelated drain. A deck
    /// read is a deliberate, user-visible act — the hub opening, a pull to
    /// refresh, a finished session — so it also clears the stall latch: this is
    /// the retry affordance for grades that stopped being handed off.
    private func handOffJournaledGrades(ticket: UInt64) async {
        guard canHandOff, !journal.pendingRows().isEmpty else { return }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        handOffStalled = false
        startHandOff()
        await waitForGradeHandOff()
    }

    /// Whether a hand-off could be attempted at all right now.
    ///
    /// Offline the answer is no, and that is the point: a pass spends one of the
    /// engine's eight terminal attempts on every queued row for this account, and
    /// there is no un-quarantine path in the repo, so an offline session that
    /// drained on every tap would permanently strand the reader's own grades —
    /// and the notes and reading cursors queued behind them.
    private var canHandOff: Bool {
        dispatchGrades != nil && journal.isAvailable && isConnected()
    }

    /// Starts a hand-off pass, or asks the running one to take another lap.
    ///
    /// Nothing is lost if this repository is released before or during the pass:
    /// the grade is already in the shared journal, which `SyncEngine` owns and
    /// re-drains on reconnect, foreground and background refresh. What is handed
    /// off here is a *nudge*, never the work itself.
    private func startHandOff() {
        guard canHandOff, !handOffStalled else { return }
        guard handOffTask == nil else {
            handOffRequested = true
            return
        }
        handOffTask = Task { [weak self] in
            await self?.runHandOffPasses()
        }
    }

    private func runHandOffPasses() async {
        repeat {
            handOffRequested = false
            await runHandOffPass()
        } while handOffRequested && !handOffStalled && isConnected()
        handOffTask = nil
    }

    /// One pass: note what is owed, hand it over, then read the journal back to
    /// see what the dispatcher managed to apply.
    ///
    /// A row that was owed and is gone was acknowledged by the server (only an
    /// acknowledgement deletes one), so its card moves into the
    /// confirmed-but-unread set — the only remaining record that the reader has
    /// already answered it.
    private func runHandOffPass() async {
        guard let dispatchGrades else { return }
        let owed = journal.pendingRows()
        guard !owed.isEmpty else {
            handOffStalled = false
            return
        }
        // Re-validated per pass, not once at the tap: the account may have signed
        // out since, and A's grade must never be posted under B.
        guard let ticket = try? workPermit.begin() else { return }

        await dispatchGrades()

        guard (try? workPermit.validate(ticket)) != nil else { return }
        let stillOwed = Set(journal.pendingRows().map(\.mutationID))
        let applied = owed.filter { !stillOwed.contains($0.mutationID) }.map(\.cardID)
        if !applied.isEmpty {
            try? workPermit.commit(ticket) {
                setAwaitingIDs(awaitingIDs().union(applied))
            }
        }
        handOffStalled = !stillOwed.isEmpty
    }

    /// Waits for the hand-off pass this repository has running, if any.
    ///
    /// Bounded by a fixed number of consecutive passes so it can never wait
    /// forever on a queue that keeps refilling — an unbounded wait here would
    /// wedge a deck read behind an endless drain.
    func waitForGradeHandOff(passes: Int = 4) async {
        for _ in 0..<passes {
            guard let handOffTask else { return }
            await handOffTask.value
        }
    }

    // MARK: - Pending / held visibility

    /// Grades this account has made that the server has not acknowledged.
    public func pendingGradeCount() -> Int {
        journal.pendingRows().count
    }

    /// Grades held after the terminal retry ceiling: counted and surfaced,
    /// never deleted and never retried silently.
    public func heldGradeCount() -> Int {
        journal.heldRows().count
    }

    private func journalPendingCardIDs() -> Set<String> {
        Set(journal.pendingRows().map(\.cardID))
    }

    /// Cards a cached deck cannot honestly describe: a grade is still owed for
    /// them, or one was applied and the new schedule has not been read back.
    private func unsettledCardIDs() -> Set<String> {
        journalPendingCardIDs().union(awaitingIDs())
    }

    // MARK: - Confirmed-but-unread schedules

    /// The confirmed-but-unread set, read through disk once per instance.
    ///
    /// A relaunch has to find it: it is the only record that a card was already
    /// answered once the dispatcher deleted its journal row, and a reader who
    /// grades a card and then kills the app would otherwise be asked it again
    /// and graded twice for one intended review.
    private func awaitingIDs() -> Set<String> {
        if !didLoadAwaitingSchedule {
            didLoadAwaitingSchedule = true
            awaitingScheduleCardIDs = cacheStore.loadAwaitingSchedule()
        }
        return awaitingScheduleCardIDs
    }

    private func setAwaitingIDs(_ cardIDs: Set<String>) {
        didLoadAwaitingSchedule = true
        guard cardIDs != awaitingScheduleCardIDs else { return }
        awaitingScheduleCardIDs = cardIDs
        cacheStore.saveAwaitingSchedule(cardIDs)
    }

    // MARK: - Deck assembly

    private func deck(cards: [FsrsCard], dueCount: Int, isFromCache: Bool) -> ReviewsDeck {
        ReviewsDeck(
            cards: cards,
            dueCount: dueCount,
            pendingCardIDs: journalPendingCardIDs(),
            heldCardIDs: Set(journal.heldRows().map(\.cardID)),
            awaitingScheduleCardIDs: awaitingIDs(),
            legacyHeldGradeCount: journal.legacyUnattributedCount(),
            isFromCache: isFromCache
        )
    }

    private func cachedCard(_ cardID: String) -> FsrsCard? {
        memCache?.cards.first { $0.cardId == cardID }
    }

    // MARK: - Cache management

    /// Applies a **server-authoritative** card to the cached deck. The due count
    /// is recomputed only from cards the server has scheduled, so it can never
    /// advance ahead of the server.
    ///
    /// Only the no-durable-store path reaches this: a journaled grade is applied
    /// by the dispatcher, which discards the response, so there is no server card
    /// to write back and the deck is re-read instead.
    private func replaceInCache(_ updated: FsrsCard) {
        guard var entry = memCache else { return }
        if let idx = entry.cards.firstIndex(where: { $0.cardId == updated.cardId }) {
            entry.cards[idx] = updated
        }
        entry.dueCount = entry.cards.filter { $0.isDue() }.count
        memCache = entry
        cacheStore.saveDeck(cards: entry.cards, dueCount: entry.dueCount)
    }

    // MARK: - Cache invalidation

    public func invalidate() {
        memCache = nil
    }
}
