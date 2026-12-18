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
/// ### The server's answer is recorded, never inferred
///
/// This repository used to learn what happened by DIFFING the journal around a
/// hand-off: note what was owed, ask for a pass, treat every row that had left
/// the pending set as applied. That reading was wrong in two directions and
/// expensive in a third.
///
/// - A row also leaves the pending set when it is **quarantined** — refused,
///   never sent, terminal. Diffing wrote that down as "the server has it".
/// - The diff only exists for a pass this repository itself triggered. When
///   `SyncEngine` drained on its own reachability trigger, nothing recorded the
///   acknowledgement and the card was answered — and applied — a second time.
/// - And to have a diff at all, every deck read had to take a pass, which spends
///   one of the engine's eight terminal attempts on every queued row for the
///   account: the reader's notes and reading cursors included.
///
/// So the acknowledgement is now written down by the party that receives it. The
/// dispatcher records each settled outcome in the shared
/// ``MutationOutcomeLedger`` in the same save that removes or holds the row, and
/// this repository reads it (``ReviewGradeJournal/acknowledgedCardIDs()``). A
/// quarantine can no longer read as an acknowledgement, a drain nobody watched
/// leaves the same record as one that was watched, and a deck read learns what
/// happened without draining anything.
///
/// ### What a hand-off is for, and when one happens
///
/// A pass is not free: it spends one of the engine's eight terminal attempts on
/// every queued row for the account, and a row that reaches eight is quarantined
/// terminally, since nothing in the repo un-quarantines one. So the only thing
/// that starts a pass here is the reader making a grade, and only then:
///
/// 1. **Never while the device has no path.** The NET-02 probe (`isConnected`)
///    is checked first; offline, the grade is journaled and that is all.
///    `SyncEngine`'s own path monitor starts the drain on reconnect.
/// 2. **A grade never waits for the pass.** ``gradeCard(_:grade:now:)`` journals,
///    hands off, and returns `pendingSync` immediately, so a tap costs a disk
///    write rather than a full outbox drain — which offline took ~1.5 s per
///    queued row and grew with every card in the deck.
/// 3. **A pass that could not clear the queue latches**, so a burst of taps
///    against an unreachable server costs one pass rather than one each. A deck
///    read clears the latch — it is a deliberate act by the reader — but takes
///    no pass of its own.
///
/// Draining the queue otherwise belongs to `SyncEngine`, which already does it on
/// reconnect, on foreground, on background refresh, and at sign-in.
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

    // MARK: In-memory cache

    private struct MemEntry {
        var cards: [FsrsCard]
        var dueCount: Int
        /// What the read that produced `dueCount` proved about it. A local
        /// recount (``replaceInCache(_:)``) keeps this as it is: it can lower a
        /// floor, never turn one into the whole figure.
        let dueCompleteness: ReviewsDueCompleteness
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
    /// Reading the deck costs the outbox nothing. It does not drain, because it
    /// no longer has to: the dispatcher already recorded what the server said
    /// about every grade, whoever triggered the pass that carried it. A pass here
    /// would claim every queued row for the account and spend one of eight
    /// terminal attempts on each — so merely opening Reviews would push the
    /// reader's notes and reading cursors towards quarantine.
    ///
    /// What a deck read does do is clear the hand-off stall latch: it is a
    /// deliberate act by the reader, so the next grade she makes is allowed to
    /// hand the queue over again.
    public func fetchDueCards(forceRefresh: Bool = false) async throws -> ReviewsDeck {
        let ticket = try workPermit.begin()
        handOffStalled = false

        let unsettled = unsettledCardIDs()
        if !forceRefresh, let entry = memCache, !entry.isStale(ttl: cacheTTL),
           entry.unsettledCardIDs == unsettled {
            return deck(entry)
        }

        // Captured BEFORE the request goes out. A deck the server computed at
        // time T can only answer for grades it already knew about at time T —
        // the actor releases isolation across the `await` below, so a grade can
        // be made, acknowledged and recorded while this request is on the wire.
        // Consuming every record on the response would drop that one and
        // re-offer a card the server has already recorded an answer for.
        let answeredByThisResponse = acknowledgedCardIDs()

        do {
            let resp: ReviewsResponse = try await apiClient.send(Endpoints.getReviews())
            // One page, so its count is the whole figure only when the read
            // proves nothing follows it (`ReviewsDueCompleteness.of`).
            let completeness = ReviewsDueCompleteness.of(
                hasMore: resp.hasMore,
                cardsReturned: max(resp.cards.count, resp.dueCount)
            )
            let entry = MemEntry(
                cards: resp.cards, dueCount: resp.dueCount, dueCompleteness: completeness,
                storedAt: Date(), isFromCache: false, unsettledCardIDs: []
            )
            try workPermit.commit(ticket) {
                // The server has told us the real schedule of every card it knew
                // about, so those acknowledgements have been read back and are
                // spent. Anything acknowledged since is still unaccounted for.
                journal.consumeAcknowledgements(cardIDs: answeredByThisResponse)
                var stored = entry
                stored.unsettledCardIDs = unsettledCardIDs()
                memCache = stored
                cacheStore.saveDeck(cards: resp.cards, dueCount: resp.dueCount, dueCompleteness: completeness)
            }
            return deck(entry)
        } catch AppError.offline {
            try workPermit.validate(ticket)
            if let cached = cacheStore.loadDeck() {
                let entry = MemEntry(
                    cards: cached.cards, dueCount: cached.dueCount,
                    dueCompleteness: cached.dueCompleteness,
                    storedAt: Date(), isFromCache: true, unsettledCardIDs: unsettled
                )
                try workPermit.commit(ticket) { memCache = entry }
                return deck(entry)
            }
            if var entry = memCache {
                entry.isFromCache = true
                return deck(entry)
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

        // Already queued: one grade per card in flight. A repeat tap must not
        // mint a second row that would apply the card's schedule twice. The
        // server has not scheduled the card yet, so no card is carried.
        if journalPendingCardIDs().contains(card.cardId) {
            return ReviewGradeReceipt(card: nil, durability: .pendingSync)
        }

        // The server has this grade: the dispatcher said so when it received the
        // answer. Without that record the journal would look empty — the row is
        // deleted on acknowledgement — and a repeat tap would grade the card a
        // second time. The new schedule is not known here, so no card is carried.
        if acknowledgedCardIDs().contains(card.cardId) {
            return ReviewGradeReceipt(card: nil, durability: .confirmed)
        }

        // The server has already scheduled this card forward and nothing local
        // is outstanding for it. A repeat tap is a no-op, not another POST.
        if let cached = cachedCard(card.cardId), !cached.isDue(now: now) {
            return ReviewGradeReceipt(card: cached, durability: .confirmed)
        }

        guard journal.isAvailable else {
            return try await gradeWithoutDurableStore(card, grade: grade, ticket: ticket)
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
        // be gated on an outbox drain, and the row is hers either way. The new
        // schedule is the server's to compute, so none is carried here.
        startHandOff()
        return ReviewGradeReceipt(card: nil, durability: .pendingSync)
    }

    /// Previews and tests run with no durable store. A grade made there can be
    /// sent but not retained, so a failure is reported as exactly that rather
    /// than dressed up as a queued write that will never drain.
    ///
    /// A cancelled send is not a failure: it is rethrown as it arrived
    /// (`CancellationError`, `URLError(.cancelled)` or the bridged `NSError`),
    /// and the one caller, `ReviewsModel.grade`, recognises every shape (V4-02).
    private func gradeWithoutDurableStore(
        _ card: FsrsCard,
        grade: FSRSGrade,
        ticket: UInt64
    ) async throws -> ReviewGradeReceipt {
        do {
            let confirmed = try await submit(cardID: card.cardId, rating: grade.rawValue, mutationID: nil)
            try workPermit.commit(ticket) { replaceInCache(confirmed) }
            return ReviewGradeReceipt(card: confirmed, durability: .confirmed)
        } catch where error.isCancellation {
            throw error
        } catch {
            log.warning("A review grade could not be saved: no durable account-scoped store.")
            return ReviewGradeReceipt(card: nil, durability: .notDurable)
        }
    }

    private func submit(cardID: String, rating: Int, mutationID: String?) async throws -> FsrsCard {
        let endpoint = try Endpoints.gradeReviewCard(cardId: cardID, rating: rating)
        let resp: ReviewCardResponse = try await apiClient.send(endpoint, idempotencyKey: mutationID)
        return resp.card
    }

    // MARK: - Hand journaled grades to the dispatcher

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

    /// One pass: hand the queue over, then note whether it is still owed.
    ///
    /// Nothing about the outcome is worked out here. Which rows the server took,
    /// which it refused, and which are still owed is the dispatcher's knowledge,
    /// and the dispatcher writes it down as it receives it. Deducing it from what
    /// the journal looks like afterwards is exactly the mistake this replaced: a
    /// row that vanished may have been accepted OR quarantined, and a pass that
    /// happened elsewhere leaves nothing to deduce from at all.
    ///
    /// The one thing this needs from the pass is whether the queue emptied, which
    /// decides only whether later taps keep starting passes.
    private func runHandOffPass() async {
        guard let dispatchGrades else { return }
        guard !journal.pendingRows().isEmpty else {
            handOffStalled = false
            return
        }
        // Re-validated per pass, not once at the tap: the account may have signed
        // out since, and A's grade must never be posted under B.
        guard let ticket = try? workPermit.begin() else { return }

        await dispatchGrades()

        guard (try? workPermit.validate(ticket)) != nil else { return }
        handOffStalled = !journal.pendingRows().isEmpty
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
        journalPendingCardIDs().union(acknowledgedCardIDs())
    }

    // MARK: - Acknowledged-but-unread schedules

    /// Cards the server has applied a grade for, whose new schedule this device
    /// has not read back yet.
    ///
    /// Durable and dispatcher-written, so it answers across a relaunch and across
    /// a drain this repository never saw. Both matter: a reader who grades a card
    /// and swipes the app away, or whose queue was drained by the engine's own
    /// reconnect trigger, must not be asked that card again — one intended
    /// review, one FSRS advance.
    private func acknowledgedCardIDs() -> Set<String> {
        journal.acknowledgedCardIDs()
    }

    // MARK: - Deck assembly

    private func deck(_ entry: MemEntry) -> ReviewsDeck {
        ReviewsDeck(
            cards: entry.cards,
            dueCount: entry.dueCount,
            dueCompleteness: entry.dueCompleteness,
            pendingCardIDs: journalPendingCardIDs(),
            heldCardIDs: Set(journal.heldRows().map(\.cardID)),
            awaitingScheduleCardIDs: acknowledgedCardIDs(),
            legacyHeldGradeCount: journal.legacyUnattributedCount(),
            isFromCache: entry.isFromCache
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
    /// The recount covers only the cards this page holds, so it never upgrades
    /// the figure's completeness: a floor of 20 with one card answered is a
    /// floor of 19, not "19 due" — the cards after the page are still due.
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
        cacheStore.saveDeck(
            cards: entry.cards, dueCount: entry.dueCount, dueCompleteness: entry.dueCompleteness
        )
    }

    // MARK: - Cache invalidation

    public func invalidate() {
        memCache = nil
    }
}
