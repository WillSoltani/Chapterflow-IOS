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
    private let debounceInterval: TimeInterval

    private var pendingSnapshot: SharedAppStateSnapshot = SharedAppStateSnapshot()
    private var debounceTask: Task<Void, Never>?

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
    public init(
        suiteName: String? = nil,
        debounceInterval: TimeInterval = 0.5,
        artworkStore: WidgetArtworkStore? = nil
    ) {
        self.defaults = UserDefaults(suiteName: suiteName ?? AppGroup.identifier) ?? .standard
        self.debounceInterval = debounceInterval
        self.artworkStore = artworkStore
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
    /// This writer does not stage either: no production code does yet
    /// (WP-COVER-03 — see ``WidgetArtworkStore``). What the attached store buys
    /// today is the prune in ``flush()`` and the reclaim in
    /// ``eraseSharedState()``, both of which are correct against an empty slot
    /// and stay correct against a full one.
    public func configure(artworkStore: WidgetArtworkStore?) {
        self.artworkStore = artworkStore
    }

    // MARK: - Publish API

    /// Schedules a debounced write of `snapshot` to the App Group stores.
    ///
    /// Rapid successive calls within ``debounceInterval`` are coalesced into a
    /// single flush.
    public func publish(_ snapshot: SharedAppStateSnapshot) {
        guard !isSealed else { return }
        pendingSnapshot = snapshot
        scheduleDebouncedFlush()
    }

    /// Updates only the goal and today's reading progress fields, preserving
    /// all other fields from the last-published snapshot, then flushes immediately.
    ///
    /// Call from `DailyGoalModel.setGoal(_:)` when the goal changes without
    /// triggering a full dashboard refresh. Uses an immediate flush (no debounce)
    /// because goal changes are infrequent and must be reflected in widgets at once.
    public func updateGoalState(goalMinutes: Int, progressMinutes: Int) async {
        guard !isSealed else { return }
        let snapped = DailyGoalStore.tiers.min(by: { abs($0 - goalMinutes) < abs($1 - goalMinutes) })
            ?? DailyGoalStore.defaultGoalMinutes
        pendingSnapshot.dailyGoalMinutes = snapped
        pendingSnapshot.goalProgressMinutes = max(0, progressMinutes)
        pendingSnapshot.lastUpdated = Date()
        debounceTask?.cancel()
        debounceTask = nil
        await flush()
    }

    /// Bypasses the debounce and writes immediately.
    ///
    /// Use for app-resign-active or background-task deadlines where you must
    /// persist before the process is suspended.
    public func publishImmediately(_ snapshot: SharedAppStateSnapshot) async {
        guard !isSealed else { return }
        pendingSnapshot = snapshot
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

    private func flush() async {
        let snapshot = pendingSnapshot
        // Before the identity that would pair with it is published: a cover
        // staged for the book the reader has LEFT is an image of something they
        // are no longer reading, and the widget must never be able to read it
        // under the new title.
        //
        // `continueArtworkIdentity` is nil in every shipping build, because
        // nothing stages a cover yet (WP-COVER-03), so today this reclaims an
        // always-empty slot. The ordering — prune BEFORE the keys, commit the
        // stamp LAST — is what has to be right on the day a producer lands, and
        // it is what the artwork-policy suite drives.
        artworkStore?.retain(snapshot.continueArtworkIdentity)
        writeToUserDefaults(snapshot)
        writeToSwiftData(snapshot)
        triggerWidgetReload()
    }

    // MARK: - UserDefaults write

    private func writeToUserDefaults(_ snapshot: SharedAppStateSnapshot) {
        defaults.set(snapshot.streakDays, forKey: SharedStateKeys.streakDays)
        defaults.set(snapshot.longestStreak, forKey: SharedStateKeys.longestStreak)
        defaults.set(snapshot.streakShieldsHeld, forKey: SharedStateKeys.streakShieldsHeld)
        defaults.set(snapshot.streakAtRisk, forKey: SharedStateKeys.streakAtRisk)
        defaults.set(snapshot.dueReviewCount, forKey: SharedStateKeys.dueReviewCount)
        defaults.set(snapshot.dailyGoalMinutes, forKey: SharedStateKeys.dailyGoalMinutes)
        defaults.set(snapshot.goalProgressMinutes, forKey: SharedStateKeys.goalProgressMinutes)
        defaults.set(snapshot.continueBookId, forKey: SharedStateKeys.continueBookId)
        defaults.set(snapshot.continueBookTitle, forKey: SharedStateKeys.continueBookTitle)
        defaults.set(snapshot.continueBookCoverEmoji, forKey: SharedStateKeys.continueBookCoverEmoji)
        defaults.set(snapshot.continueBookCoverColor, forKey: SharedStateKeys.continueBookCoverColor)
        defaults.set(
            snapshot.continueBookArtworkFingerprint,
            forKey: SharedStateKeys.continueBookArtworkFingerprint
        )
        if let chapter = snapshot.continueChapterNumber {
            defaults.set(chapter, forKey: SharedStateKeys.continueChapterNumber)
        } else {
            defaults.removeObject(forKey: SharedStateKeys.continueChapterNumber)
        }
        if let progress = snapshot.continueProgress {
            defaults.set(progress, forKey: SharedStateKeys.continueProgress)
        } else {
            defaults.removeObject(forKey: SharedStateKeys.continueProgress)
        }
        defaults.set(snapshot.lastUpdated.timeIntervalSince1970, forKey: SharedStateKeys.lastUpdated)
        // LAST, always — this is the commit. Every write above is visible to
        // the widget process the instant it lands, so until this agrees with
        // them the card they form is one the reader refuses.
        if let stamp = snapshot.continueIdentityStamp {
            defaults.set(stamp, forKey: SharedStateKeys.continueIdentityStamp)
        } else {
            defaults.removeObject(forKey: SharedStateKeys.continueIdentityStamp)
        }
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
