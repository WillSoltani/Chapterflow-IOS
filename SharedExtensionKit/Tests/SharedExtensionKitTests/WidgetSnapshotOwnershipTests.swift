import Foundation
import Testing
@testable import SharedExtensionKit

/// WP-ID-01B (CL-043, CL-007): the owner rule the home-screen widgets read the
/// App Group through, executed from the file the widget target compiles.
///
/// Every test writes a REAL, uniquely named `UserDefaults` suite the way the
/// app writes it: the producing account's fingerprint under `shared.ownerStamp`
/// and the signed-in account's under `capture.accountFingerprint`.
@Suite("Widget snapshot ownership")
struct WidgetSnapshotOwnershipTests {

    /// Two fingerprints of the shape `AccountFingerprint.of` produces.
    static let accountA = String(repeating: "a1", count: 32)
    static let accountB = String(repeating: "b2", count: 32)

    private struct AppGroupSuite {
        let name = "test.sharedkit.ownership.\(UUID().uuidString)"
        var defaults: UserDefaults { UserDefaults(suiteName: name)! }

        /// A snapshot `owner` wrote, read while `signedIn` is published.
        func seed(owner: String?, signedIn: String?, due: Int? = 4, unknown: [String]? = nil) {
            let suite = defaults
            if let owner { suite.set(owner, forKey: WidgetSnapshotOwnership.ownerStampKey) }
            if let signedIn { suite.set(signedIn, forKey: WidgetSnapshotOwnership.publishedIdentityKey) }
            if let due { suite.set(due, forKey: "shared.dueReviewCount") }
            suite.set(11, forKey: "shared.goalProgressMinutes")
            suite.set(unknown, forKey: WidgetSnapshotOwnership.unknownFieldsKey)
        }

        func tearDown() { UserDefaults().removePersistentDomain(forName: name) }
    }

    // MARK: - B. The stamp must name the published account

    @Test("a stamp for another account renders unavailable")
    func stampForAnotherAccountRendersUnavailable() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: Self.accountA, signedIn: Self.accountB)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .unavailable(.anotherAccountsSnapshot))
    }

    @Test("nobody signed in renders unavailable, though the snapshot is retained")
    func signedOutRendersUnavailable() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: Self.accountA, signedIn: nil)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .unavailable(.noPublishedIdentity))
        // The same account signing back in makes it drawable again.
        suite.defaults.set(Self.accountA, forKey: WidgetSnapshotOwnership.publishedIdentityKey)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .owned(account: Self.accountA))
    }

    // MARK: - C. Legacy, malformed, unreadable

    @Test("an unstamped legacy snapshot stays quarantined")
    func unstampedLegacySnapshotStaysQuarantined() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: nil, signedIn: Self.accountA)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .unavailable(.noOwnerStamp))
    }

    @Test(
        "a malformed stamp or identity renders unavailable",
        arguments: [
            String(repeating: "A1", count: 32),          // uppercase
            String(repeating: "a", count: 63),           // short
            String(repeating: "٣", count: 64),           // non-ASCII digits
            "account-a",                                 // a subject, not a fingerprint
        ]
    )
    func malformedValuesRenderUnavailable(_ value: String) {
        let stamp = AppGroupSuite()
        defer { stamp.tearDown() }
        stamp.seed(owner: value, signedIn: value)
        #expect(WidgetSnapshotOwnership.verdict(in: stamp.defaults) == .unavailable(.malformedOwnerStamp))

        let identity = AppGroupSuite()
        defer { identity.tearDown() }
        identity.seed(owner: Self.accountA, signedIn: value)
        #expect(WidgetSnapshotOwnership.verdict(in: identity.defaults) == .unavailable(.malformedPublishedIdentity))
    }

    @Test("a value that is not a string is malformed, and an unreadable suite is unavailable")
    func nonStringAndUnreadableAreUnavailable() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: nil, signedIn: Self.accountA)
        suite.defaults.set(42, forKey: WidgetSnapshotOwnership.ownerStampKey)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .unavailable(.malformedOwnerStamp))
        #expect(WidgetSnapshotOwnership.verdict(in: nil) == .unavailable(.suiteUnreadable))
    }

    // MARK: - D. The account's own snapshot is drawn

    @Test("a matching stamp renders the account's own values")
    func matchingStampRendersTheAccountsOwnValues() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: Self.accountA, signedIn: Self.accountA, due: 4)
        #expect(WidgetSnapshotOwnership.verdict(in: suite.defaults) == .owned(account: Self.accountA))
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.dueReviewCount", field: .dueReviewCount, in: suite.defaults
        ) == 4)
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.goalProgressMinutes", field: .goalProgressMinutes, in: suite.defaults
        ) == 11)
        #expect(WidgetSnapshotOwnership.unknownFields(in: suite.defaults).isEmpty)
    }

    /// The widget's `load()` is the only thing a timeline provider calls, and the
    /// widget target cannot run under `swift test`. So its route to the rule
    /// above is pinned from its source: `load()` reads the card, and the card
    /// read asks this rule before reading the fields and again after.
    @Test("the widget's load goes through this rule")
    func widgetLoadGoesThroughThisRule() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let reader = try String(
            contentsOf: root.appendingPathComponent("ChapterflowWidgets/WidgetDataReader.swift"),
            encoding: .utf8
        )
        let load = try #require(reader.components(separatedBy: "static func load() -> WidgetSnapshot {")
            .dropFirst().first?.components(separatedBy: "\n    }").first)
        #expect(load.contains("readStagedCard()"))
        #expect(!load.contains("ownerlessQuarantined"))
        #expect(reader.components(separatedBy: "WidgetSnapshotOwnership.verdict(in: defaults)").count == 3)
    }

    // MARK: - K. Unknown is not zero

    @Test("an unknown due count is not rendered as zero")
    func unknownDueCountIsNotRenderedAsZero() {
        let marked = AppGroupSuite()
        defer { marked.tearDown() }
        marked.seed(owner: Self.accountA, signedIn: Self.accountA, due: 0, unknown: ["dueReviewCount"])
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.dueReviewCount", field: .dueReviewCount, in: marked.defaults
        ) == nil)

        // The writer removes an unknown count's key: absence is not zero either.
        let absent = AppGroupSuite()
        defer { absent.tearDown() }
        absent.seed(owner: Self.accountA, signedIn: Self.accountA, due: nil)
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.dueReviewCount", field: .dueReviewCount, in: absent.defaults
        ) == nil)

        // And a confirmed zero IS zero.
        let zero = AppGroupSuite()
        defer { zero.tearDown() }
        zero.seed(owner: Self.accountA, signedIn: Self.accountA, due: 0)
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.dueReviewCount", field: .dueReviewCount, in: zero.defaults
        ) == 0)
    }

    @Test("a negative stored count is stated as zero, never as a negative number")
    func negativeCountIsClampedToZero() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: Self.accountA, signedIn: Self.accountA, due: -3)
        #expect(WidgetSnapshotOwnership.confirmedCount(
            forKey: "shared.dueReviewCount", field: .dueReviewCount, in: suite.defaults
        ) == 0)
    }

    // MARK: - K. The widget target's own use of the unknown rule

    // `ChapterflowWidgets` is not a package, so no test compiles
    // `WidgetDataReader.swift`: the rule above is only as good as the widget's
    // use of it. The two tests below pin that use from source, as
    // `widgetLoadGoesThroughThisRule` pins `load()`. Each compares whole
    // expressions after collapsing whitespace, so any change to what is read,
    // or to what an unknown becomes, fails here rather than drawing a 0.

    static func widgetSource(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("ChapterflowWidgets/\(file)"), encoding: .utf8)
    }

    /// The code between `start` and the first `end` after it, with every
    /// whitespace run collapsed to one space and the ends trimmed.
    static func code(in text: String, from start: String, to end: String) throws -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let from = try #require(flat.range(of: start), "\(start) is gone").upperBound
        let upTo = try #require(flat[from...].range(of: end), "\(end) is gone").lowerBound
        return flat[from..<upTo].trimmingCharacters(in: .whitespaces)
    }

    @Test("the widget reads both counts and the card marker through the unknown rule")
    func widgetReadsEveryUnknowableValueThroughTheRule() throws {
        let reader = try Self.widgetSource("WidgetDataReader.swift")
        let card = try Self.code(in: reader, from: "static func readStagedCard(", to: "static let ownerlessQuarantined")
        #expect(try Self.code(in: card, from: "dueReviewCount: ", to: ", dailyGoalMinutes:")
            == "WidgetSnapshotOwnership.confirmedCount( forKey: Keys.dueReviewCount, field: .dueReviewCount, in: defaults )")
        #expect(try Self.code(in: card, from: "goalProgressMinutes: ", to: ", lastUpdated:")
            == "WidgetSnapshotOwnership.confirmedCount( forKey: Keys.goalProgressMinutes, field: .goalProgressMinutes, in: defaults )")
        #expect(try Self.code(in: card, from: "isContinueReadingKnown: ", to: " ) // Rule 0 again")
            == "!WidgetSnapshotOwnership.unknownFields(in: defaults) .contains(.continueReading)")
        // And nothing else in the widget reads either count's key.
        #expect(reader.components(separatedBy: "Keys.dueReviewCount").count == 2)
        #expect(reader.components(separatedBy: "Keys.goalProgressMinutes").count == 2)
    }

    @Test("a widget states a count, a goal or a card only when it is known and the account's own")
    func unknownNeverBecomesZeroOrNoBookInTheWidget() throws {
        let reader = try Self.widgetSource("WidgetDataReader.swift")
        #expect(try Self.code(in: reader, from: "var dueReviewCount: ", to: " var dailyGoalMinutes") == "Int?")
        #expect(try Self.code(in: reader, from: "var goalProgressMinutes: ", to: " var lastUpdated") == "Int?")
        // V4-05 (target H): judged at the entry's date, through the current-day rule below.
        #expect(try Self.code(
            in: reader, from: "func confirmedGoal(at date: Date, in zone: TimeZone = .current) -> ConfirmedGoalProgress? {",
            to: " /// The due count"
        ) == "guard isAccountDataAvailable, let goalProgressMinutes, "
            + "WidgetSnapshotOwnership.goalMinutesAreCurrent(lastUpdated: lastUpdated, at: date, in: zone) else { return nil } "
            + "return ConfirmedGoalProgress( dailyGoalMinutes: dailyGoalMinutes, goalProgressMinutes: goalProgressMinutes ) }")
        #expect(try Self.code(in: reader, from: "var confirmedReviews: ConfirmedReviewCount? {", to: " // MARK: - Factory")
            == "guard isAccountDataAvailable, let dueReviewCount else { return nil } "
            + "return ConfirmedReviewCount(dueReviewCount: dueReviewCount) }")
        // The marker's one consumer: an unknown card is the unavailable view,
        // not the empty state that says nothing is in progress.
        let continueWidget = try Self.widgetSource("ContinueReadingWidget.swift")
        #expect(try Self.code(in: continueWidget, from: "provider: ContinueProvider()) { entry in", to: " .configurationDisplayName")
            .hasSuffix("if entry.snapshot.isAccountDataAvailable, entry.snapshot.isContinueReadingKnown { "
                + "ContinueMediumView(snapshot: entry.snapshot) } else { WidgetAccountDataUnavailableView() } }"))
    }

    @Test("an unreadable unknown-field marker leaves every field unknown")
    func unreadableMarkerLeavesEveryFieldUnknown() {
        let suite = AppGroupSuite()
        defer { suite.tearDown() }
        suite.seed(owner: Self.accountA, signedIn: Self.accountA)
        suite.defaults.set("garbage", forKey: WidgetSnapshotOwnership.unknownFieldsKey)
        #expect(WidgetSnapshotOwnership.unknownFields(in: suite.defaults)
            == Set(WidgetSnapshotOwnership.UnknownField.allCases))
        // A name a newer writer added widens nothing it can claim.
        suite.defaults.set(["continueReading", "somethingNewer"], forKey: WidgetSnapshotOwnership.unknownFieldsKey)
        #expect(WidgetSnapshotOwnership.unknownFields(in: suite.defaults) == [.continueReading])
        #expect(WidgetSnapshotOwnership.UnknownField.allCases.map(\.rawValue).sorted()
            == ["continueReading", "dueReviewCount", "goalProgressMinutes"])
    }

    // MARK: - V4-05: goal minutes belong to the device day they were published on

    /// A device zone with a 23-hour and a 25-hour day.
    static let newYork = TimeZone(identifier: "America/New_York")!

    static func instant(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test("goal minutes stamped yesterday are unknown")
    func goalMinutesStampedYesterdayAreUnknown() {
        // 23:59 on 26 November in New York, read at 00:01 on the 27th.
        #expect(!WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-11-27T04:59:00Z"), at: Self.instant("2026-11-27T05:01:00Z"), in: Self.newYork
        ))
        // A stamp the device day has not reached (a clock set back) states nothing either.
        #expect(!WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-11-28T06:00:00Z"), at: Self.instant("2026-11-27T18:00:00Z"), in: Self.newYork
        ))
        // A snapshot that never carried a stamp (`.distantPast`).
        #expect(!WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: .distantPast, at: Self.instant("2026-11-27T18:00:00Z"), in: Self.newYork
        ))
    }

    @Test("goal minutes stamped today are stated, on a DST day too")
    func goalMinutesStampedTodayAreStated() {
        #expect(WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-11-27T05:01:00Z"), at: Self.instant("2026-11-28T04:59:00Z"), in: Self.newYork
        ))
        // 8 March 2026 has 23 hours in New York: 00:30 EST to 23:30 EDT is the same day.
        #expect(WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-03-08T05:30:00Z"), at: Self.instant("2026-03-09T03:30:00Z"), in: Self.newYork
        ))
        // 1 November 2026 has 25 hours: 00:10 EDT to 23:50 EST is the same day, 25 h 40 min apart.
        #expect(WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-11-01T04:10:00Z"), at: Self.instant("2026-11-02T04:50:00Z"), in: Self.newYork
        ))
        // And the minute after that day ends, they are unknown.
        #expect(!WidgetSnapshotOwnership.goalMinutesAreCurrent(
            lastUpdated: Self.instant("2026-11-01T04:10:00Z"), at: Self.instant("2026-11-02T05:01:00Z"), in: Self.newYork
        ))
    }

    @Test("the goal timeline adds an entry at the next device start of day")
    func goalTimelineAddsTheNextStartOfDay() throws {
        let noon = Self.instant("2026-11-27T17:00:00Z")
        #expect(WidgetSnapshotOwnership.goalTimelineDates(from: noon, in: Self.newYork)
            == [noon, Self.instant("2026-11-28T05:00:00Z")])
        // On the 23-hour day the next midnight is 04:00Z, not 24 hours after the last one.
        let springNoon = Self.instant("2026-03-08T16:00:00Z")
        #expect(WidgetSnapshotOwnership.goalTimelineDates(from: springNoon, in: Self.newYork)
            == [springNoon, Self.instant("2026-03-09T04:00:00Z")])
        let fallNoon = Self.instant("2026-11-01T17:00:00Z")
        #expect(WidgetSnapshotOwnership.goalTimelineDates(from: fallNoon, in: Self.newYork)
            == [fallNoon, Self.instant("2026-11-02T05:00:00Z")])
        // The midnight entry is judged at its own date: today's stamp is unknown there.
        let dates = WidgetSnapshotOwnership.goalTimelineDates(from: noon, in: Self.newYork)
        #expect(dates.map { WidgetSnapshotOwnership.goalMinutesAreCurrent(lastUpdated: noon, at: $0, in: Self.newYork) }
            == [true, false])
        // The progress widget builds its timeline from these dates and judges each entry at its date.
        let ring = try Self.widgetSource("ProgressRingWidget.swift")
        #expect(ring.contains("WidgetSnapshotOwnership.goalTimelineDates(from: now, in: .current)"))
        #expect(ring.contains("if let goal = entry.snapshot.confirmedGoal(at: entry.date) {"))
    }
}
