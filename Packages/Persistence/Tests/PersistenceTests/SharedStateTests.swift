import Foundation
import Testing
@testable import Persistence

// MARK: - SharedAppStateSnapshot

@Suite("SharedAppStateSnapshot")
struct SharedAppStateSnapshotTests {
    @Test("default initialiser provides safe zero-state")
    func defaultValues() {
        let snapshot = SharedAppStateSnapshot()
        #expect(snapshot.streakDays == 0)
        #expect(snapshot.longestStreak == 0)
        #expect(snapshot.streakShieldsHeld == 0)
        #expect(snapshot.streakAtRisk == false)
        #expect(snapshot.continueBookId == nil)
        #expect(snapshot.continueBookTitle == nil)
        #expect(snapshot.continueBookCoverEmoji == nil)
        #expect(snapshot.continueBookCoverColor == nil)
        #expect(snapshot.continueChapterNumber == nil)
        #expect(snapshot.continueProgress == nil)
        #expect(snapshot.dueReviewCount == 0)
        #expect(snapshot.dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
        #expect(snapshot.goalProgressMinutes == 0)
        #expect(snapshot.lastUpdated == .distantPast)
    }

    @Test("goalFraction is capped at 1.0 when over goal")
    func goalFractionCapped() {
        let snapshot = SharedAppStateSnapshot(dailyGoalMinutes: 10, goalProgressMinutes: 999)
        #expect(snapshot.goalFraction == 1.0)
        #expect(snapshot.isDailyGoalMet == true)
    }

    @Test("goalFraction is accurate at half progress")
    func goalFractionHalf() {
        let snapshot = SharedAppStateSnapshot(dailyGoalMinutes: 20, goalProgressMinutes: 10)
        #expect(abs(snapshot.goalFraction - 0.5) < 0.001)
        #expect(snapshot.isDailyGoalMet == false)
    }

    @Test("goalFraction returns 0 when goal is zero")
    func goalFractionZeroGoal() {
        let snapshot = SharedAppStateSnapshot(dailyGoalMinutes: 0, goalProgressMinutes: 5)
        #expect(snapshot.goalFraction == 0.0)
    }

    @Test("hasContinueReading reflects bookId presence")
    func hasContinueReading() {
        var snapshot = SharedAppStateSnapshot()
        #expect(snapshot.hasContinueReading == false)
        snapshot.continueBookId = "book-1"
        #expect(snapshot.hasContinueReading == true)
    }

    @Test("round-trips through Codable encoding")
    func codableRoundTrip() throws {
        let original = SharedAppStateSnapshot(
            streakDays: 42,
            streakAtRisk: true,
            continueBookId: "book-abc",
            continueBookTitle: "Thinking, Fast and Slow",
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueChapterNumber: 7,
            continueProgress: 0.65,
            dueReviewCount: 3,
            dailyGoalMinutes: 20,
            goalProgressMinutes: 14,
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SharedAppStateSnapshot.self, from: data)
        #expect(decoded == original)
    }

    @Test("decodes with extra unknown fields (server-evolution tolerance)")
    func decodesWithExtraFields() throws {
        let json = """
        {
          "streakDays": 5,
          "streakAtRisk": false,
          "dueReviewCount": 2,
          "dailyGoalMinutes": 20,
          "goalProgressMinutes": 8,
          "lastUpdated": 0,
          "unknownFutureField": "ignored"
        }
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(SharedAppStateSnapshot.self, from: json)
        #expect(snapshot.streakDays == 5)
        #expect(snapshot.dueReviewCount == 2)
    }
}

// MARK: - SharedStateReader

@Suite("SharedStateReader")
struct SharedStateReaderTests {

    private func makeSuite() -> String {
        "com.chapterflow.tests.sharedstate.\(UUID().uuidString)"
    }

    @Test("returns all-defaults snapshot on a fresh store")
    func freshStoreDefaults() {
        let suite = makeSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let reader = SharedStateReader(suiteName: suite)
        let snapshot = reader.load()
        #expect(snapshot.streakDays == 0)
        #expect(snapshot.streakAtRisk == false)
        #expect(snapshot.continueBookId == nil)
        #expect(snapshot.dueReviewCount == 0)
        #expect(snapshot.dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
        #expect(snapshot.goalProgressMinutes == 0)
        #expect(snapshot.lastUpdated == .distantPast)
    }

    @Test("reads streak days, longestStreak, shields and atRisk flag")
    func readsStreakFields() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(14, forKey: SharedStateKeys.streakDays)
        defaults.set(30, forKey: SharedStateKeys.longestStreak)
        defaults.set(2,  forKey: SharedStateKeys.streakShieldsHeld)
        defaults.set(true, forKey: SharedStateKeys.streakAtRisk)
        let snapshot = SharedStateReader(suiteName: suite).load()
        #expect(snapshot.longestStreak == 30)
        #expect(snapshot.streakShieldsHeld == 2)
        #expect(snapshot.streakDays == 14)
        #expect(snapshot.streakAtRisk == true)
    }

    @Test("reads continue-reading fields")
    func readsContinueReadingFields() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("book-xyz", forKey: SharedStateKeys.continueBookId)
        defaults.set("Atomic Habits", forKey: SharedStateKeys.continueBookTitle)
        defaults.set("⚛️", forKey: SharedStateKeys.continueBookCoverEmoji)
        defaults.set("#FF6B6B", forKey: SharedStateKeys.continueBookCoverColor)
        defaults.set(3, forKey: SharedStateKeys.continueChapterNumber)
        defaults.set(0.42, forKey: SharedStateKeys.continueProgress)
        let snapshot = SharedStateReader(suiteName: suite).load()
        #expect(snapshot.continueBookId == "book-xyz")
        #expect(snapshot.continueBookTitle == "Atomic Habits")
        #expect(snapshot.continueBookCoverEmoji == "⚛️")
        #expect(snapshot.continueBookCoverColor == "#FF6B6B")
        #expect(snapshot.continueChapterNumber == 3)
        #expect(abs((snapshot.continueProgress ?? 0) - 0.42) < 0.001)
    }

    @Test("reads goal and progress fields")
    func readsGoalFields() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(20, forKey: SharedStateKeys.dailyGoalMinutes)
        defaults.set(12, forKey: SharedStateKeys.goalProgressMinutes)
        defaults.set(3, forKey: SharedStateKeys.dueReviewCount)
        let snapshot = SharedStateReader(suiteName: suite).load()
        #expect(snapshot.dailyGoalMinutes == 20)
        #expect(snapshot.goalProgressMinutes == 12)
        #expect(snapshot.dueReviewCount == 3)
    }

    @Test("snaps invalid dailyGoalMinutes to default tier")
    func snapInvalidGoalToDefault() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(99, forKey: SharedStateKeys.dailyGoalMinutes)
        let snapshot = SharedStateReader(suiteName: suite).load()
        #expect(snapshot.dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
    }

    @Test("clamps negative streakDays to zero")
    func clampNegativeStreak() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(-5, forKey: SharedStateKeys.streakDays)
        #expect(SharedStateReader(suiteName: suite).load().streakDays == 0)
    }

    @Test("clamps continueProgress outside 0–1 to valid range")
    func clampProgress() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(3.5, forKey: SharedStateKeys.continueProgress)
        #expect((SharedStateReader(suiteName: suite).load().continueProgress ?? 0) <= 1.0)

        defaults.set(-0.5, forKey: SharedStateKeys.continueProgress)
        #expect((SharedStateReader(suiteName: suite).load().continueProgress ?? 0) >= 0.0)
    }

    @Test("decodes lastUpdated timestamp correctly")
    func lastUpdatedTimestamp() {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let ts: Double = 1_700_000_000
        defaults.set(ts, forKey: SharedStateKeys.lastUpdated)
        let snapshot = SharedStateReader(suiteName: suite).load()
        #expect(abs(snapshot.lastUpdated.timeIntervalSince1970 - ts) < 0.001)
    }
}

// MARK: - SharedStateWriter

@Suite("SharedStateWriter")
struct SharedStateWriterTests {

    private func makeSuite() -> String {
        "com.chapterflow.tests.writer.\(UUID().uuidString)"
    }

    @Test("publishImmediately writes streak to UserDefaults")
    func writesStreakToUserDefaults() async {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)

        let snapshot = SharedAppStateSnapshot(
            streakDays: 21,
            longestStreak: 45,
            streakShieldsHeld: 3,
            streakAtRisk: true,
            dueReviewCount: 5,
            dailyGoalMinutes: 30,
            goalProgressMinutes: 18
        )
        await writer.publishImmediately(snapshot)

        #expect(defaults.integer(forKey: SharedStateKeys.streakDays) == 21)
        #expect(defaults.integer(forKey: SharedStateKeys.longestStreak) == 45)
        #expect(defaults.integer(forKey: SharedStateKeys.streakShieldsHeld) == 3)
        #expect(defaults.bool(forKey: SharedStateKeys.streakAtRisk) == true)
        #expect(defaults.integer(forKey: SharedStateKeys.dueReviewCount) == 5)
        #expect(defaults.integer(forKey: SharedStateKeys.dailyGoalMinutes) == 30)
        #expect(defaults.integer(forKey: SharedStateKeys.goalProgressMinutes) == 18)
    }

    @Test("publishImmediately writes continue-reading to UserDefaults")
    func writesContinueReadingToUserDefaults() async {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)

        let snapshot = SharedAppStateSnapshot(
            continueBookId: "b-1",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "📚",
            continueBookCoverColor: "#123456",
            continueChapterNumber: 4,
            continueProgress: 0.3
        )
        await writer.publishImmediately(snapshot)

        #expect(defaults.string(forKey: SharedStateKeys.continueBookId) == "b-1")
        #expect(defaults.string(forKey: SharedStateKeys.continueBookTitle) == "Deep Work")
        #expect(defaults.string(forKey: SharedStateKeys.continueBookCoverEmoji) == "📚")
        #expect(defaults.string(forKey: SharedStateKeys.continueBookCoverColor) == "#123456")
        #expect(defaults.integer(forKey: SharedStateKeys.continueChapterNumber) == 4)
        #expect(abs((defaults.object(forKey: SharedStateKeys.continueProgress) as? Double ?? 0) - 0.3) < 0.001)
    }

    @Test("publishImmediately removes continueChapterNumber when nil")
    func removesChapterWhenNil() async {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)

        await writer.publishImmediately(SharedAppStateSnapshot(continueChapterNumber: 5))
        #expect(defaults.object(forKey: SharedStateKeys.continueChapterNumber) != nil)

        await writer.publishImmediately(SharedAppStateSnapshot())
        #expect(defaults.object(forKey: SharedStateKeys.continueChapterNumber) == nil)
    }

    @Test("round-trip: writer → reader returns same snapshot")
    func writerReaderRoundTrip() async {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let original = SharedAppStateSnapshot(
            streakDays: 7,
            streakAtRisk: false,
            continueBookId: "bk-99",
            continueBookTitle: "Sapiens",
            continueBookCoverEmoji: "🌍",
            continueBookCoverColor: "#00B4D8",
            continueChapterNumber: 2,
            continueProgress: 0.8,
            dueReviewCount: 1,
            dailyGoalMinutes: 10,
            goalProgressMinutes: 7,
            lastUpdated: ts
        )
        await writer.publishImmediately(original)

        let loaded = SharedStateReader(suiteName: suite).load()
        #expect(loaded.streakDays == original.streakDays)
        #expect(loaded.streakAtRisk == original.streakAtRisk)
        #expect(loaded.continueBookId == original.continueBookId)
        #expect(loaded.continueBookTitle == original.continueBookTitle)
        #expect(loaded.continueBookCoverEmoji == original.continueBookCoverEmoji)
        #expect(loaded.continueBookCoverColor == original.continueBookCoverColor)
        #expect(loaded.continueChapterNumber == original.continueChapterNumber)
        #expect(abs((loaded.continueProgress ?? 0) - 0.8) < 0.001)
        #expect(loaded.dueReviewCount == original.dueReviewCount)
        #expect(loaded.dailyGoalMinutes == original.dailyGoalMinutes)
        #expect(loaded.goalProgressMinutes == original.goalProgressMinutes)
        #expect(abs(loaded.lastUpdated.timeIntervalSince1970 - ts.timeIntervalSince1970) < 0.001)
    }

    @Test("updateGoalState merges into pending snapshot without losing streak")
    func updateGoalStateMerges() async {
        let suite = makeSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)

        await writer.publishImmediately(SharedAppStateSnapshot(streakDays: 30, dueReviewCount: 8, dailyGoalMinutes: 10))
        await writer.updateGoalState(goalMinutes: 20, progressMinutes: 5)

        let loaded = SharedStateReader(suiteName: suite).load()
        #expect(loaded.streakDays == 30)
        #expect(loaded.dueReviewCount == 8)
        #expect(loaded.dailyGoalMinutes == 20)
        #expect(loaded.goalProgressMinutes == 5)
    }

    @Test("updateGoalState snaps invalid goal to nearest tier")
    func updateGoalStateSnaps() async {
        let suite = makeSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)

        await writer.updateGoalState(goalMinutes: 25, progressMinutes: 0)
        #expect(SharedStateReader(suiteName: suite).load().dailyGoalMinutes == 20)
    }

    /// CL-101: the App Group SwiftData snapshot store is gone. A publish puts
    /// its values in the suite and nowhere else — no `AppGroupSnapshot.store`
    /// appears in the container — and the purge still removes a legacy one by
    /// name (`AppGroupAccountErasureTests.legacySnapshotStoreFilesArePurged`).
    @Test("a publish opens and writes no App Group snapshot store")
    func publishWritesNoSnapshotStore() async throws {
        let suite = makeSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-no-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = SharedStateWriter(
            suiteName: suite, debounceInterval: 0, artworkStore: WidgetArtworkStore(containerRoot: root)
        )

        await writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "sd-book", continueBookTitle: "The Lean Startup", continueChapterNumber: 6
        ))

        #expect(SharedStateReader(suiteName: suite).load().continueBookTitle == "The Lean Startup")
        for name in AppGroupContainerPaths.storeFiles(AppGroupContainerPaths.widgetSnapshotStore) {
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: name).path(percentEncoded: false)))
        }
    }
}

// MARK: - Goal-only update, unknown values, the session seal (W0-ENGAGE02)

/// Every test reads the REAL `UserDefaults` suite the writer wrote, not a mock.
@Suite("SharedStateWriter — what a goal change and a sealed publish may write")
struct SharedStateWriterScopeTests {

    private func makeSuite() -> String {
        "com.chapterflow.tests.writer-scope.\(UUID().uuidString)"
    }

    /// What an earlier process published for this account: the state a fresh
    /// launch's writer finds in the group but does not hold in memory.
    private func seedEarlierPublish(suite: String, at stamp: Date) async {
        await SharedStateWriter(suiteName: suite, debounceInterval: 0).publishImmediately(
            SharedAppStateSnapshot(
                streakDays: 12, longestStreak: 30, streakShieldsHeld: 1,
                continueBookId: "deep-work", continueBookTitle: "Deep Work",
                continueChapterNumber: 4, continueProgress: 0.25,
                dueReviewCount: 5, dailyGoalMinutes: 10, goalProgressMinutes: 7,
                lastUpdated: stamp
            )
        )
    }

    @Test("a goal change on a fresh writer never rewrites the streak or the continue card")
    func goalChangeOnAFreshWriterNeverRewritesStreakOrContinue() async throws {
        let suite = makeSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stamp = Date(timeIntervalSince1970: 1_790_000_000)
        await seedEarlierPublish(suite: suite, at: stamp)

        // This launch's writer: nothing published yet, so its pending snapshot
        // is the all-defaults one.
        let fresh = SharedStateWriter(suiteName: suite, debounceInterval: 0)
        await fresh.updateGoalState(goalMinutes: 20, progressMinutes: 3)

        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 12)
        #expect(defaults.object(forKey: SharedStateKeys.longestStreak) as? Int == 30)
        #expect(defaults.object(forKey: SharedStateKeys.streakShieldsHeld) as? Int == 1)
        #expect(defaults.string(forKey: SharedStateKeys.continueBookId) == "deep-work")
        #expect(defaults.string(forKey: SharedStateKeys.continueBookTitle) == "Deep Work")
        #expect(defaults.object(forKey: SharedStateKeys.continueChapterNumber) as? Int == 4)
        #expect(defaults.string(forKey: SharedStateKeys.continueIdentityStamp) != nil)
        #expect(defaults.object(forKey: SharedStateKeys.dueReviewCount) as? Int == 5)
        // A goal change is not a fresh snapshot: the staleness stamp stays.
        #expect(defaults.object(forKey: SharedStateKeys.lastUpdated) as? Double == stamp.timeIntervalSince1970)
        // Only the goal and the measured progress moved.
        #expect(defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int == 20)
        #expect(defaults.object(forKey: SharedStateKeys.goalProgressMinutes) as? Int == 3)
        // And the card still reads back whole.
        #expect(SharedStateReader(suiteName: suite).load().continueBookId == "deep-work")
    }

    @Test("a goal change with no measured progress leaves the stored progress alone")
    func unmeasuredProgressIsNeverWritten() async throws {
        let suite = makeSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        await seedEarlierPublish(suite: suite, at: Date(timeIntervalSince1970: 1_790_000_000))

        await SharedStateWriter(suiteName: suite, debounceInterval: 0)
            .updateGoalState(goalMinutes: 30, progressMinutes: nil)

        #expect(defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int == 30)
        #expect(defaults.object(forKey: SharedStateKeys.goalProgressMinutes) as? Int == 7)
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 12)
    }

    @Test("an unknown value is an absent key plus its name, never a zero")
    func unknownValuesAreAbsentAndNamed() async throws {
        let suite = makeSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0)
        await seedEarlierPublish(suite: suite, at: Date(timeIntervalSince1970: 1_790_000_000))

        await writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 4,
            // A publisher that marks the card unknown cannot smuggle one in.
            continueBookId: "leftover", continueBookTitle: "Leftover", continueChapterNumber: 2,
            unknownFields: [.dueReviewCount, .goalProgressMinutes, .continueReading]
        ))

        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 4)
        #expect(defaults.object(forKey: SharedStateKeys.dueReviewCount) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.goalProgressMinutes) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.continueBookId) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.continueBookTitle) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.continueIdentityStamp) == nil)
        #expect(defaults.stringArray(forKey: SharedStateKeys.unknownFields)
            == ["continueReading", "dueReviewCount", "goalProgressMinutes"])

        // Measuring today's minutes later lifts only that marker.
        await writer.updateGoalState(goalMinutes: 10, progressMinutes: 6)
        #expect(defaults.object(forKey: SharedStateKeys.goalProgressMinutes) as? Int == 6)
        #expect(defaults.stringArray(forKey: SharedStateKeys.unknownFields)
            == ["continueReading", "dueReviewCount"])

        // A fully known publish leaves no marker behind.
        await writer.publishImmediately(SharedAppStateSnapshot(dueReviewCount: 0))
        #expect(defaults.object(forKey: SharedStateKeys.unknownFields) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.dueReviewCount) as? Int == 0)
    }

    @Test("a publish whose seal closes before its flush writes nothing")
    func sealClosedAtFlushWritesNothing() async throws {
        let suite = makeSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0.3)

        let (ended, open) = (ToggleSeal(), ToggleSeal())
        await writer.publish(SharedAppStateSnapshot(streakDays: 9), seal: ended)
        ended.close()   // the scope ends while the publish waits on its debounce
        await writer.updateGoalState(goalMinutes: 20, progressMinutes: 4, seal: ended)
        try await Task.sleep(for: .seconds(1))
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.goalProgressMinutes) == nil)

        // The control: the same publish under an open seal lands.
        await writer.publish(SharedAppStateSnapshot(streakDays: 9), seal: open)
        for _ in 0..<200 where defaults.object(forKey: SharedStateKeys.streakDays) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 9)
    }
}

/// A seal a test can close; locked, as the writer reads it from its own executor.
private final class ToggleSeal: SharedStateWriteSeal, @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    func close() { lock.withLock { closed = true } }
    func isOpen() -> Bool { lock.withLock { !closed } }
    func commitWrite(_ write: () -> Void) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            write()
            return true
        }
    }
}

// MARK: - Widget reload rationing (ENGAGE-02 handoff, WP-ID-01B invariant 14)

/// A reload holds XCUI app-idle for about 60 s on the simulator, and a widget
/// is looked at when the app is NOT in front. So only a background publish
/// asks for one, and a burst of them asks once.
@Suite("SharedStateWriter — widget reload rationing")
@MainActor
struct SharedStateWriterReloadTests {

    private func makeWriter(
        suite: String,
        spy: WidgetRefreshSpy,
        window: Duration = .seconds(60)
    ) -> SharedStateWriter {
        SharedStateWriter(
            suiteName: suite, debounceInterval: 0.05, widgetSurfaces: spy, reloadWindow: window
        )
    }

    @Test("a goal change and a foreground publish request no reload")
    func foregroundGoalChangeRequestsNoReload() async throws {
        let suite = "com.chapterflow.tests.reload.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let spy = WidgetRefreshSpy()
        let writer = makeWriter(suite: suite, spy: spy)

        await writer.publish(SharedAppStateSnapshot(streakDays: 6))
        for _ in 0..<200 where defaults.object(forKey: SharedStateKeys.streakDays) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        for minutes in [10, 20, 30] {
            await writer.updateGoalState(goalMinutes: minutes, progressMinutes: 4)
        }

        // The writes landed — this is not a writer that did nothing.
        #expect(defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int == 30)
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 6)
        #expect(spy.reloadCount == 0)
    }

    @Test("a burst of background publishes requests at most one reload")
    func burstOfPublishesRequestsAtMostOneReload() async throws {
        let suite = "com.chapterflow.tests.reload.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let spy = WidgetRefreshSpy()
        let writer = makeWriter(suite: suite, spy: spy)

        for streak in 1...5 {
            await writer.publishImmediately(SharedAppStateSnapshot(streakDays: streak))
        }

        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 5)
        #expect(spy.reloadCount == 1)
    }

    @Test("a background publish after the window reloads again")
    func aPublishAfterTheWindowReloadsAgain() async throws {
        let suite = "com.chapterflow.tests.reload.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let spy = WidgetRefreshSpy()
        let writer = makeWriter(suite: suite, spy: spy, window: .milliseconds(200))

        await writer.publishImmediately(SharedAppStateSnapshot(streakDays: 1))
        #expect(spy.reloadCount == 1)
        try await Task.sleep(for: .milliseconds(400))
        await writer.publishImmediately(SharedAppStateSnapshot(streakDays: 2))
        #expect(spy.reloadCount == 2)
    }
}
