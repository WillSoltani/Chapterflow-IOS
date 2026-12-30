import CoreKit
import Foundation
import Models
import Networking
import Testing
@testable import EngagementFeature

// Carried from wave-0 verification (W2-SURFACES brief, "Carried from wave-0
// verification").
//
// V0-01. RED PROOF (base fcb766b, ~/cf-wt/_scratch/W2-SURFACES/red/V0-01.txt):
// `StreakActivityHook.observe` withdrew with `.saved` whenever the truth was
// not at risk, and `StreakModel.isAtRisk` is also false before 8 pm on a new
// day and at a zero streak. A countdown still live after midnight therefore
// ended "Streak saved!" when nobody had read (probe: ends=[saved]).
//
// V0-02. RED PROOF (red/V0-02.txt): `DailyGoalState.goalFraction` is 0 for an
// unknown day and the ring drew it on the same track as a measured zero.

@MainActor
private final class EndRecordingPresenter: StreakActivityPresenting {
    var areActivitiesPermitted = true
    private(set) var liveClaim: StreakActivityClaim?
    private(set) var ends: [StreakActivityEndReason] = []
    func present(_ claim: StreakActivityClaim) { liveClaim = claim }
    func end(reason: StreakActivityEndReason) { ends.append(reason); liveClaim = nil }
}

private final class StreakBodyClient: APIClientProtocol, Sendable {
    let body: Data
    init(_ body: Data) { self.body = body }
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard endpoint.path == "/book/me/streak" else { throw AppError.notFound }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}

@MainActor
@Suite("Streak countdown says 'saved' only on a confirmed reading (V0-01)")
struct StreakSavedNeedsConfirmedReadingTests {

    private static let evening = Date(timeIntervalSince1970: 1_700_000_000)
    private static let midnight = Date(timeIntervalSince1970: 1_700_010_000)

    private func hook(_ presenter: EndRecordingPresenter) -> StreakActivityHook {
        StreakActivityHook(surface: StreakActivitySurface(presenter: presenter))
    }

    @Test("after midnight with no reading, the countdown is withdrawn neutrally, not as saved")
    func afterMidnightWithoutReadingWithdrawsNeutrally() {
        let presenter = EndRecordingPresenter()
        let sut = hook(presenter)
        sut.observe(.init(streakDays: 12, isAtRisk: true, deadline: Self.midnight), at: Self.evening)

        // A new local day before 8 pm: nothing is at risk, nobody has read.
        sut.observe(
            .init(streakDays: 12, isAtRisk: false, deadline: Self.midnight.addingTimeInterval(86_400), readToday: false),
            at: Self.midnight.addingTimeInterval(60)
        )

        #expect(presenter.ends == [.expired])
        #expect(presenter.liveClaim == nil)
    }

    @Test("a streak that dropped to zero is withdrawn neutrally, not as saved")
    func zeroStreakWithdrawsNeutrally() {
        let presenter = EndRecordingPresenter()
        let sut = hook(presenter)
        sut.observe(.init(streakDays: 12, isAtRisk: true, deadline: Self.midnight), at: Self.evening)

        sut.observe(
            .init(streakDays: 0, isAtRisk: false, deadline: Self.midnight, readToday: true),
            at: Self.evening.addingTimeInterval(60)
        )

        #expect(presenter.ends == [.expired])
    }

    @Test("a confirmed reading after the deadline passed is not 'saved' either")
    func confirmedReadingAfterDeadlineIsNotSaved() {
        let presenter = EndRecordingPresenter()
        let sut = hook(presenter)
        sut.observe(.init(streakDays: 12, isAtRisk: true, deadline: Self.midnight), at: Self.evening)

        sut.observe(
            .init(streakDays: 13, isAtRisk: false, deadline: Self.midnight.addingTimeInterval(86_400), readToday: true),
            at: Self.midnight.addingTimeInterval(600)
        )

        #expect(presenter.ends == [.expired])
    }

    @Test("a reading the server confirmed for today, before the deadline, is saved")
    func confirmedReadingTodayIsSaved() {
        let presenter = EndRecordingPresenter()
        let sut = hook(presenter)
        sut.observe(.init(streakDays: 12, isAtRisk: true, deadline: Self.midnight), at: Self.evening)

        sut.observe(
            .init(streakDays: 12, isAtRisk: false, deadline: Self.midnight, readToday: true),
            at: Self.evening.addingTimeInterval(600)
        )

        #expect(presenter.ends == [.saved])
    }

    // MARK: Through the model: the truth it states

    /// 00:30 local on a day after `lastActiveDate`, and 21:00 local on it.
    private static func localInstant(daysFromToday: Int, hour: Int, minute: Int = 0) -> Date {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let day = calendar.date(byAdding: .day, value: daysFromToday, to: start) ?? start
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    private func loadedModel(streak: Int, lastActive: Date, at instant: Date) async -> StreakModel {
        let body = #"""
        {"currentStreak":\#(streak),"longestStreak":30,"lastActiveDate":"\#(StreakModel.iso8601String(from: lastActive))",
         "shieldsHeld":0,"consistencyScore":40,"nextMilestone":null,"milestonesReached":[]}
        """#
        let model = StreakModel(
            repository: EngagementRepository(apiClient: StreakBodyClient(Data(body.utf8)), modelContainer: nil),
            celebrationPresenter: CelebrationPresenter(),
            userDefaults: UserDefaults(suiteName: "StreakSavedTruth.\(UUID().uuidString)") ?? .standard
        )
        model.now = { instant }
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        return model
    }

    @Test("the model's truth after midnight, with yesterday's reading, does not confirm today")
    func modelAfterMidnightDoesNotConfirmToday() async throws {
        let afterMidnight = Self.localInstant(daysFromToday: 1, hour: 0, minute: 30)
        let model = await loadedModel(streak: 12, lastActive: Self.localInstant(daysFromToday: 0, hour: 12), at: afterMidnight)
        let truth = try #require(model.streakActivityTruth)
        #expect(!truth.isAtRisk)
        #expect(!truth.readToday)

        let presenter = EndRecordingPresenter()
        let sut = hook(presenter)
        let lastNight = Self.localInstant(daysFromToday: 0, hour: 21)
        sut.observe(
            .init(streakDays: 12, isAtRisk: true, deadline: StreakModel.nextMidnight(after: lastNight)),
            at: lastNight
        )
        sut.observe(truth, at: afterMidnight)
        #expect(presenter.ends == [.expired])
    }

    @Test("the model's truth at a zero streak never confirms a reading")
    func modelZeroStreakDoesNotConfirm() async throws {
        let instant = Self.localInstant(daysFromToday: 0, hour: 21)
        let model = await loadedModel(streak: 0, lastActive: instant, at: instant)
        let truth = try #require(model.streakActivityTruth)
        #expect(!truth.readToday)
    }

    @Test("the model's truth confirms today only when lastActiveDate is today")
    func modelConfirmsTodayFromLastActiveDate() async throws {
        let instant = Self.localInstant(daysFromToday: 0, hour: 21)
        let model = await loadedModel(streak: 12, lastActive: instant, at: instant)
        let truth = try #require(model.streakActivityTruth)
        #expect(truth.readToday)
    }
}

@Suite("Daily Goal ring draws unknown as unknown (V0-02)")
struct DailyGoalUnknownRingTests {

    @Test("an unknown today draws the unknown ring and says 'Not available', never a 0% ring")
    func unknownTodayDrawsUnknownRingNotZero() {
        let unknown = DailyGoalState(goalMinutes: 20, todayMinutes: nil, weekActivity: [])
        let zero = DailyGoalState(goalMinutes: 20, todayMinutes: 0, weekActivity: [])

        #expect(unknown.ringStyle == .unknown)
        #expect(zero.ringStyle == .progress(0))
        #expect(unknown.ringStyle != zero.ringStyle)
        #expect(unknown.ringAccessibilityValue == "Not available")
        #expect(zero.ringAccessibilityValue == nil)
    }

    @Test("a measured day draws its own fraction")
    func measuredDayDrawsItsFraction() {
        let half = DailyGoalState(goalMinutes: 20, todayMinutes: 10, weekActivity: [])
        #expect(half.ringStyle == .progress(0.5))
    }

    @Test("the ring is drawn from ringStyle, never straight from goalFraction")
    func ringIsDrawnFromRingStyle() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/EngagementFeature/DailyGoal/DailyGoalView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(!source.contains("CFProgressRing(progress: state.goalFraction"))
        #expect(source.contains("switch state.ringStyle"))
        #expect(source.contains(".accessibilityValue(state.ringAccessibilityValue"))
    }
}

/// The server moves a streak only when a chapter quiz is passed
/// (`updateStreakOnLoopComplete`), and it sells shields for points. No text may
/// say that reading alone keeps the streak, or that shields come by themselves.
@Suite("Streak copy follows what the server does")
struct StreakCopyTruthTests {

    private func text(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the at-risk banner, its label and the widgets ask for a passed quiz", arguments: [
        ("Packages/EngagementFeature/Sources/EngagementFeature/Streak/StreakView.swift", [
            #"Text("Pass a chapter quiz today to keep your \(streak.currentStreak)-day streak.")"#,
            #"accessibilityLabel("Streak at risk. Pass a chapter quiz today to keep your \(streak.currentStreak)-day streak.")"#,
        ]),
        ("ChapterFlow/Localizable.xcstrings", [
            #""Pass a chapter quiz today to keep your %lld-day streak." :"#,
            #""Streak at risk. Pass a chapter quiz today to keep your %lld-day streak." :"#,
            #""Pass a chapter quiz today to keep your streak alive." :"#,
        ]),
        ("ChapterflowWidgets/StreakWidget.swift", [
            #"Label("Pass a quiz!""#, #"Label("Pass a quiz today to keep your streak!""#,
        ]),
        ("ChapterflowWidgets/Localizable.xcstrings", [
            #""Pass a quiz!" :"#, #""Pass a quiz today to keep your streak!" :"#,
        ]),
    ])
    func surfacesAskForAPassedQuiz(path: String, required: [String]) throws {
        let source = try text(path)
        // Read into a Bool first: a failure then prints the sentence, not the file.
        for sentence in required {
            let says = source.contains(sentence)
            #expect(says, "\(path): \(sentence)")
        }
        for claim in ["Read something today", "Read today"] {
            let claims = source.contains(claim)
            #expect(!claims, "\(path) still says '\(claim)'")
        }
    }

    @Test("the shields paragraph does not say that shields are earned by reading")
    func shieldsAreNotPromised() throws {
        let kept = "Missing a day consumes one shield automatically — your streak stays alive."
        for path in ["Packages/EngagementFeature/Sources/EngagementFeature/Streak/StreakView.swift", "ChapterFlow/Localizable.xcstrings"] {
            let source = try text(path)
            let endsAfterWhatIsTrue = source.contains(kept + "\"")
            let promisesEarning = source.contains("Shields are earned")
            #expect(endsAfterWhatIsTrue, "\(path)")
            #expect(!promisesEarning, "\(path)")
        }
    }
}
