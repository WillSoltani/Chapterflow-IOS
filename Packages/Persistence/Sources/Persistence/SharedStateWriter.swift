import Foundation
import SwiftData

#if canImport(WidgetKit)
import WidgetKit
#endif

// MARK: - UserDefaults keys

/// Shared key namespace used by both ``SharedStateWriter`` and ``SharedStateReader``.
public enum SharedStateKeys {
    public static let streakDays          = "shared.streakDays"
    public static let longestStreak       = "shared.longestStreak"
    public static let streakShieldsHeld   = "shared.streakShieldsHeld"
    public static let streakAtRisk        = "shared.streakAtRisk"
    public static let dueReviewCount      = "shared.dueReviewCount"
    public static let dailyGoalMinutes    = "shared.dailyGoalMinutes"
    public static let goalProgressMinutes = "shared.goalProgressMinutes"
    public static let continueBookId          = "shared.continueBookId"
    public static let continueBookTitle       = "shared.continueBookTitle"
    public static let continueBookCoverEmoji  = "shared.continueBookCoverEmoji"
    public static let continueBookCoverColor  = "shared.continueBookCoverColor"
    public static let continueBookArtworkFingerprint = "shared.continueBookArtworkFingerprint"
    public static let continueChapterNumber   = "shared.continueChapterNumber"
    public static let continueProgress        = "shared.continueProgress"
    public static let lastUpdated             = "shared.lastUpdated"
    /// Commits the continue-reading card. Written last, so a reader that
    /// arrives mid-write finds it disagreeing with the fields around it — see
    /// ``SharedAppStateSnapshot/continueIdentityStamp``.
    public static let continueIdentityStamp   = "shared.continueIdentityStamp"
    /// The fields the last publish could not vouch for — see ``SharedAppStateUnknownField``.
    public static let unknownFields           = "shared.unknownFields"

    /// Every key ``SharedStateWriter`` can write.
    ///
    /// An account erasure removes this list, so it has to BE the list: a
    /// `shared.` key declared above and left out here would survive a deletion
    /// that told the user the device was cleared, and the widget that reads it
    /// would go on rendering the deleted account's data.
    /// `AppGroupSurfaceGuardTests` fails when the two disagree.
    public static let all: [String] = [
        streakDays,
        longestStreak,
        streakShieldsHeld,
        streakAtRisk,
        dueReviewCount,
        dailyGoalMinutes,
        goalProgressMinutes,
        continueBookId,
        continueBookTitle,
        continueBookCoverEmoji,
        continueBookCoverColor,
        continueChapterNumber,
        continueProgress,
        continueBookArtworkFingerprint,
        lastUpdated,
        continueIdentityStamp,
        unknownFields,
    ]
}

// MARK: - SharedStateWriter

/// Publishes compact app-state snapshots to the App Group so widgets, Live
/// Activities, and the watch app can read current state offline.
///
/// ### Storage
/// Every flush writes to two backing stores:
/// 1. **App-Group `UserDefaults`** — fast, synchronous key/value for every primitive field.
/// 2. **App-Group SwiftData snapshot store** — one ``AppGroupContinueRecord`` row
///    for the richer continue-reading context (accessible to widget extensions).
///
/// ### Debouncing
/// ``publish(_:)`` coalesces rapid changes (e.g. streak + goal updating in the same
/// call-site) into a single disk write and a single `WidgetCenter.reloadAllTimelines()`
/// call. The default debounce window is 0.5 seconds. ``publishImmediately(_:)``
/// bypasses it for app-background or scene-resign-active deadlines.
///
/// ### RF4 compliance
/// This actor runs **only** in the main app process and is the sole producer of the
/// App Group snapshot. Extensions read via ``SharedStateReader`` or the SwiftData
/// ``AppGroupSnapshotContainer`` — they never open the main `ChapterFlow.store`.
///
/// ### Configuration
/// Call ``configure(snapshotContainer:)`` once at app startup:
/// ```swift
/// let container = try AppGroupSnapshotContainer.make()
/// await SharedStateWriter.shared.configure(snapshotContainer: container)
/// ```
public actor SharedStateWriter {

    // MARK: Shared instance

    public static let shared = SharedStateWriter()

    // MARK: State

    private let defaults: UserDefaults
    private var snapshotContainer: ModelContainer?
    private var artworkStore: WidgetArtworkStore?
    private var coverProducer: (any WidgetCoverProducing)?
    /// Which session attached ``coverProducer``, so that session — and only
    /// that session — can take it away again. See ``configure(coverProducer:owner:)``.
    private var coverProducerOwner: UUID?
    private let debounceInterval: TimeInterval

    /// How long a publish will wait for a cover before publishing without one.
    ///
    /// The producer reads local caches, so this is not a network budget — it is
    /// the promise that artwork can never hold up the values the widget is
    /// actually about. An overrun publishes the card with no fingerprint and
    /// stages nothing: the reader sees a generated cover, which is true, rather
    /// than a card delayed behind a decode.
    ///
    /// The wait really does end here, whether or not the producer stops:
    /// ``boundedCover(for:from:)`` ABANDONS a producer that overruns rather
    /// than awaiting it (see ``firstAnswer(within:of:)`` for why a task-group
    /// race could not keep this promise). The abandoned call is cancelled, and
    /// a cooperative producer stops; an uncooperative one runs to completion
    /// with nobody reading its answer, having already lost the publish.
    static let artworkDeadline: Duration = .seconds(2)

    private var pendingSnapshot: SharedAppStateSnapshot = SharedAppStateSnapshot()
    /// What ``pendingSnapshot`` commits under, checked at FLUSH time; `nil` = unscoped.
    private var pendingSeal: (any SharedStateWriteSeal)?
    private var debounceTask: Task<Void, Never>?

    /// The flush currently running or queued, so the next one waits for it.
    ///
    /// Before WP-COVER-03 a flush had no suspension point in it: an actor
    /// method that never awaits runs to completion without another call getting
    /// in, so ordering came for free. Producing a cover is an `await`, which
    /// opens this actor to reentrancy — two flushes could suspend together and
    /// resume in the other order, leaving the App Group holding the OLDER
    /// card. Chaining restores the ordering the writes always had.
    private var flushChain: Task<Void, Never>?

    /// Set by ``eraseSharedState()`` and cleared by ``resumePublishing()``.
    /// While it is set this writer publishes nothing — see ``eraseSharedState()``.
    private var isSealed = false

    // MARK: Init

    /// Creates a writer backed by the given `UserDefaults` suite name.
    ///
    /// - Parameters:
    ///   - suiteName: Override for tests/previews; uses the App Group suite by default.
    ///   - debounceInterval: Seconds to wait before flushing. Default 0.5 s.
    ///   - artworkStore: Where staged widget cover assets live. `nil` — the
    ///     default — stages no artwork at all, which is the honest state for a
    ///     process that has not been pointed at an App Group container: the
    ///     widget draws its generated cover instead of an image nobody wrote.
    ///   - coverProducer: Where the cover bytes come from. `nil` — the default
    ///     — is the same honest state from the other end: nothing to stage, so
    ///     no fingerprint is published and the widget draws its generated
    ///     cover.
    public init(
        suiteName: String? = nil,
        debounceInterval: TimeInterval = 0.5,
        artworkStore: WidgetArtworkStore? = nil,
        coverProducer: (any WidgetCoverProducing)? = nil
    ) {
        self.defaults = UserDefaults(suiteName: suiteName ?? AppGroup.identifier) ?? .standard
        self.debounceInterval = debounceInterval
        self.artworkStore = artworkStore
        self.coverProducer = coverProducer
    }

    // MARK: - Configuration

    /// Attaches the App Group snapshot `ModelContainer`.
    ///
    /// Call once at app startup before the first `publish` call.
    /// Passing `nil` disables SwiftData writes (UserDefaults still updates).
    public func configure(snapshotContainer: ModelContainer?) {
        self.snapshotContainer = snapshotContainer
    }

    /// Attaches the staged-artwork slot the widgets read.
    ///
    /// Call once at app startup with ``WidgetArtworkStore/production()``. Until
    /// it is called nothing stages artwork, and nothing PRUNES it either — so a
    /// process that publishes without this cannot leave a stale cover behind,
    /// because it never wrote one.
    ///
    /// This is one of the two halves staging needs: the slot to write into, and
    /// — via ``configure(coverProducer:)`` — something that can say what to
    /// write. With only this half attached, every publish prunes and reclaims
    /// and stages nothing.
    public func configure(artworkStore: WidgetArtworkStore?) {
        self.artworkStore = artworkStore
    }

    /// Attaches — or takes away — the source of the cover bytes this writer
    /// stages (WP-COVER-03).
    ///
    /// Call from session composition with `LibraryFeature`'s
    /// `WidgetCoverProducer`, built on that session's library repository: the
    /// producer resolves a book against the CACHED catalog, so it must be the
    /// catalog this session can read, and it holds that session's container and
    /// client for as long as it stays attached.
    ///
    /// So the session that attaches one must also take it away when it ends —
    /// `SessionPrivateGraph.invalidate()` does, passing `nil` with the same
    /// `owner`. A `nil` whose `owner` is not the one currently attached changes
    /// nothing: an outgoing session that tears down after the next one has
    /// already attached its own producer must not detach that one instead.
    /// Attaching is not owner-checked — a new session always takes the seam.
    ///
    /// Detaching stops staging. It does not empty the slot; the next publish
    /// does that, because the identity it publishes will no longer match what
    /// is staged.
    ///
    /// What is deliberately NOT here: any way for the caller to name the asset.
    /// The producer hands over bytes and a fingerprint of those bytes, and this
    /// writer pairs them with the book it is publishing. So the fingerprint the
    /// widget reads always names bytes this process proved it wrote.
    ///
    /// - Parameter owner: the session attaching or detaching. `nil` is the
    ///   ownerless attachment a test or a preview makes directly; a session's
    ///   detach cannot clear it, and it cannot clear a session's.
    public func configure(coverProducer: (any WidgetCoverProducing)?, owner: UUID? = nil) {
        guard let coverProducer else {
            guard coverProducerOwner == owner else { return }
            self.coverProducer = nil
            self.coverProducerOwner = nil
            return
        }
        self.coverProducer = coverProducer
        self.coverProducerOwner = owner
    }

    // MARK: - Publish API

    /// Schedules a debounced write of `snapshot` to the App Group stores.
    ///
    /// Rapid successive calls within ``debounceInterval`` are coalesced into a
    /// single flush. With a `seal`, the flush writes only if that session is
    /// still open WHEN IT WRITES (``SharedStateWriteSeal``).
    public func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)? = nil) {
        guard !isSealed else { return }
        pendingSnapshot = snapshot
        pendingSeal = seal
        scheduleDebouncedFlush()
    }

    /// Writes the goal — and today's progress only when it was measured — and
    /// NOTHING else, immediately. It never flushes ``pendingSnapshot``, which is
    /// the all-defaults snapshot on a fresh launch and can be the previous
    /// account's after a sign-out; a publish still waiting on its debounce is
    /// updated in place instead. `lastUpdated` stays: a goal is not a snapshot.
    public func updateGoalState(
        goalMinutes: Int,
        progressMinutes: Int?,
        seal: (any SharedStateWriteSeal)? = nil
    ) async {
        guard !isSealed else { return }
        let snapped = DailyGoalStore.tiers.min(by: { abs($0 - goalMinutes) < abs($1 - goalMinutes) })
            ?? DailyGoalStore.defaultGoalMinutes
        let progress = progressMinutes.map { max(0, $0) }
        pendingSnapshot.dailyGoalMinutes = snapped
        if let progress {
            pendingSnapshot.goalProgressMinutes = progress
            pendingSnapshot.unknownFields.remove(.goalProgressMinutes)
        }
        await enqueue { await $0.performGoalWrite(goal: snapped, progress: progress, seal: seal) }
    }

    /// Bypasses the debounce and writes immediately.
    ///
    /// Use for app-resign-active or background-task deadlines where you must
    /// persist before the process is suspended. With a `seal`, the write
    /// commits under it or not at all, as in ``publish(_:seal:)``.
    public func publishImmediately(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)? = nil) async {
        guard !isSealed else { return }
        pendingSnapshot = snapshot
        pendingSeal = seal
        debounceTask?.cancel()
        debounceTask = nil
        await flush()
    }

    // MARK: - Account erasure

    /// Removes every value this writer publishes, and stops it publishing them
    /// again until a new session begins.
    ///
    /// Called by the App Group half of an account erasure. Removing the keys is
    /// not enough on its own: `publish(_:)` holds the last snapshot in memory
    /// behind a half-second debounce, and `EngagementRepository` hands a fresh
    /// snapshot to an unstructured `Task` the moment a dashboard fetch
    /// succeeds. Either one landing after the sweep would put the deleted
    /// account's book, streak and goal straight back into the App Group the
    /// purge had just reported clear. So this cancels the pending flush, drops
    /// the snapshot it was holding, and seals the writer.
    ///
    /// The seal is lifted by ``resumePublishing()``, which session composition
    /// calls when it builds the models for a new account — so the account after
    /// this one publishes normally.
    ///
    /// Returns whether a RE-READ found the values gone, not whether the removal
    /// loop ran.
    public func eraseSharedState() -> Bool {
        debounceTask?.cancel()
        debounceTask = nil
        pendingSnapshot = SharedAppStateSnapshot()
        pendingSeal = nil
        isSealed = true
        for key in SharedStateKeys.all {
            defaults.removeObject(forKey: key)
        }
        let recordsCleared = eraseContinueRecords()
        // The cover art too. It is a picture of what this account was reading;
        // a store with no artwork slot attached staged none through this
        // instance, and the DIRECTORY is removed by ``AppGroupAccountPurge``,
        // which reaches the container without needing one.
        let artworkCleared = artworkStore.map { $0.reclaim() } ?? true
        let keysCleared = SharedStateKeys.all.allSatisfy {
            defaults.object(forKey: $0) == nil
        }
        return keysCleared && recordsCleared && artworkCleared
    }

    /// Lets this writer publish again, for a session that is not the erased
    /// account's.
    public func resumePublishing() {
        isSealed = false
    }

    /// Deletes the continue-reading rows this writer wrote, and re-reads.
    ///
    /// A writer with no configured container wrote no rows through this
    /// instance; the store FILE is removed by ``AppGroupAccountPurge``, which
    /// does not need the container to be configured to reach it.
    private func eraseContinueRecords() -> Bool {
        guard let container = snapshotContainer else { return true }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard let existing = try? context.fetch(
            FetchDescriptor<AppGroupContinueRecord>()
        ) else {
            return false
        }
        for record in existing {
            context.delete(record)
        }
        guard (try? context.save()) != nil else { return false }
        let remaining = try? context.fetch(FetchDescriptor<AppGroupContinueRecord>())
        return remaining?.isEmpty ?? false
    }

    // MARK: - Private

    private func scheduleDebouncedFlush() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(debounceInterval))
            guard !Task.isCancelled else { return }
            await flush()
        }
    }

    /// Runs `performFlush()` after every flush already queued, and returns once
    /// this one has been written.
    ///
    /// A caller that awaits this — `publishImmediately(_:)` on a background
    /// deadline, `updateGoalState` — is told the App Group holds its values, or
    /// newer ones, not that a write was scheduled.
    private func flush() async {
        await enqueue { await $0.performFlush() }
    }

    /// Runs `work` after every write already queued, and returns once it ran.
    private func enqueue(_ work: @escaping @Sendable (SharedStateWriter) async -> Void) async {
        let previous = flushChain
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
        flushChain = task
        await task.value
    }

    private func performGoalWrite(goal: Int, progress: Int?, seal: (any SharedStateWriteSeal)?) {
        guard !isSealed else { return }
        let wrote = commitSharedStateWrite(under: seal) {
            defaults.set(goal, forKey: SharedStateKeys.dailyGoalMinutes)
            guard let progress else { return }
            SharedAppStateSnapshot.writeMeasuredGoalProgress(progress, to: defaults)
        }
        if wrote { triggerWidgetReload() }
    }

    private func performFlush() async {
        // The erasure may have sealed this writer while this flush waited its
        // turn. Republishing here would put a deleted account's card back into
        // the group the purge just reported clear.
        guard !isSealed else { return }
        var snapshot = pendingSnapshot
        let seal = pendingSeal
        guard seal?.isOpen() ?? true else { return }   // its session is over
        // An unknown card is no card plus its marker, and stages no cover.
        if snapshot.unknownFields.contains(.continueReading) { snapshot.dropContinueIdentity() }
        // The fingerprint is NOT the caller's to supply. Whatever the snapshot
        // arrived holding, what gets published is what THIS publish actually
        // put in the slot and read back out — nil when it staged nothing. A
        // card can therefore never claim a cover the widget will not find.
        snapshot.continueBookArtworkFingerprint = await stageContinueCover(
            for: snapshot.continueBookId
        )
        // Then prune, before the identity that pairs with it is published: a
        // cover staged for the book the reader has LEFT is an image of
        // something they are no longer reading, and the widget must never be
        // able to read it under the new title. Staging above already replaced
        // the slot when there was something to replace it with; this empties it
        // when there was not.
        //
        // The ordering — stage, prune, then the keys, with the stamp LAST — is
        // what the artwork-policy suite drives.
        //
        // And the seal again, because producing a cover is the one place this
        // flush gave up the actor: an erasure that landed during it has already
        // swept the group, so anything staged just now is a deleted account's
        // book and goes with it.
        guard !isSealed else {
            artworkStore?.reclaim()
            return
        }
        // The permit check and the write are ONE step: a session that ended
        // while this flush waited writes nothing (W0-ENGAGE02, invariant 7).
        let committed = commitSharedStateWrite(under: seal) {
            artworkStore?.retain(snapshot.continueArtworkIdentity)
            writeToUserDefaults(snapshot)
            writeToSwiftData(snapshot)
        }
        guard committed else {
            artworkStore?.reclaim()
            return
        }
        triggerWidgetReload()
    }

    // MARK: - Staging (WP-COVER-03)

    /// Stages the continue book's cached cover and returns the fingerprint of
    /// what landed in the slot, or `nil` when nothing did.
    ///
    /// Every `nil` here is an honest miss, not a failure worth reporting: no
    /// slot attached, no producer attached, no continue book, no cached cover
    /// for it, a fingerprint that will not survive the file's framing, or a
    /// write whose re-read did not agree. All of them mean the same thing to
    /// the widget — draw the generated cover.
    private func stageContinueCover(for bookId: String?) async -> String? {
        guard !isSealed else { return nil }
        guard let artworkStore, let coverProducer, let bookId, !bookId.isEmpty else { return nil }
        guard let cover = await boundedCover(for: bookId, from: coverProducer) else { return nil }
        guard let identity = WidgetArtworkIdentity(
            bookId: bookId,
            fingerprint: cover.fingerprint
        ) else { return nil }
        // Already there, byte for byte, verified by a read on THIS attempt —
        // not a memo from a previous one. Re-writing an identical file would
        // buy nothing and cost a full-size write on every debounce tick.
        if artworkStore.artwork(for: identity) == cover.data { return cover.fingerprint }
        guard artworkStore.stage(cover.data, for: identity) else { return nil }
        return cover.fingerprint
    }

    /// Asks `producer` for a cover, and gives up after ``artworkDeadline``.
    ///
    /// Giving up means giving up: on an overrun this returns without waiting
    /// for the producer, which is the only way the deadline binds a producer
    /// that does not check for cancellation — and the production one cannot
    /// check inside a SwiftData fetch or an ImageIO decode. A producer that
    /// answers late does not get to stage late either: the cover it eventually
    /// found belongs to a card that may already have been written, or replaced.
    /// Losing the race is simply no cover for this publish, and the next
    /// publish asks again.
    private func boundedCover(
        for bookId: String,
        from producer: any WidgetCoverProducing
    ) async -> StagedWidgetCover? {
        let budget = WidgetArtworkStore.byteCapacity
        return await firstAnswer(within: Self.artworkDeadline) {
            await producer.stagedCover(for: bookId, byteBudget: budget)
        }
    }

    // MARK: - UserDefaults write

    private func writeToUserDefaults(_ snapshot: SharedAppStateSnapshot) {
        snapshot.write(to: defaults)
    }

    // MARK: - SwiftData write

    private func writeToSwiftData(_ snapshot: SharedAppStateSnapshot) {
        guard let container = snapshotContainer else { return }
        let context = ModelContext(container)
        context.autosaveEnabled = false

        let existing = (try? context.fetch(FetchDescriptor<AppGroupContinueRecord>())) ?? []

        if let bookId = snapshot.continueBookId,
           let title = snapshot.continueBookTitle,
           let chapter = snapshot.continueChapterNumber {
            let progress = snapshot.continueProgress ?? 0.0
            if let record = existing.first {
                record.bookId = bookId
                record.bookTitle = title
                record.coverEmoji = snapshot.continueBookCoverEmoji
                record.coverColor = snapshot.continueBookCoverColor
                record.chapterNumber = chapter
                record.progress = progress
                record.updatedAt = snapshot.lastUpdated
                for extra in existing.dropFirst() { context.delete(extra) }
            } else {
                context.insert(AppGroupContinueRecord(
                    bookId: bookId,
                    bookTitle: title,
                    coverEmoji: snapshot.continueBookCoverEmoji,
                    coverColor: snapshot.continueBookCoverColor,
                    chapterNumber: chapter,
                    progress: progress,
                    updatedAt: snapshot.lastUpdated
                ))
            }
        } else {
            for record in existing { context.delete(record) }
        }

        try? context.save()
    }

    // MARK: - Widget reload

    private func triggerWidgetReload() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}

// MARK: - Deadlines that do not wait for the loser

/// Runs `work` and answers with its result, or answers `nil` once `deadline`
/// has passed — WITHOUT waiting for `work` to finish.
///
/// That last clause is the whole reason this is not `withTaskGroup`. A task
/// group awaits every child before it returns, so racing a slow call against a
/// sleep inside one bounds nothing unless the slow call is cancellation-
/// responsive: `cancelAll()` is a no-op against a child sitting inside a
/// SwiftData fetch or an ImageIO decode, and the group goes on waiting for it.
/// Here the answer is taken from whichever racer arrives first, and the loser
/// is cancelled and abandoned — if it ever produces a value, nobody reads it.
///
/// Cancellation is still requested, so work nobody will read stops as soon as
/// it is able to.
///
/// - Returns: `work`'s value, or `nil` — which means either that `work`
///   answered `nil` or that the deadline came first. A caller that must tell
///   those apart should give `work` a non-optional answer to return.
func firstAnswer<Value: Sendable>(
    within deadline: Duration,
    of work: @escaping @Sendable () async -> Value?
) async -> Value? {
    // Buffering the OLDEST single element makes the first racer to speak the
    // one that is heard; the other's yield is dropped rather than overwriting
    // an answer already given.
    let (answers, delivery) = AsyncStream.makeStream(
        of: Value?.self,
        bufferingPolicy: .bufferingOldest(1)
    )
    let worker = Task { delivery.yield(await work()) }
    // Yields on cancellation too: a caller whose own task was cancelled is told
    // "no answer" at once rather than waiting out the deadline.
    let timer = Task {
        try? await Task.sleep(for: deadline)
        delivery.yield(nil)
    }
    defer {
        timer.cancel()
        worker.cancel()
    }
    for await answer in answers {
        return answer
    }
    return nil
}
