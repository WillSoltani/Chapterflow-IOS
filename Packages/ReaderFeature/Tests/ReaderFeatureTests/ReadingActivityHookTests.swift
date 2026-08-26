import Foundation
import Testing
@testable import ReaderFeature

// WP-LIVEACTIVITY-01 — the policy half.
//
// RED PROOF (recorded at base `e833198`): `ReadingSessionActivityManager` and
// both Activity definitions shipped fully built with ZERO callers anywhere in
// the repository, and neither `ReaderFeature` nor `EngagementFeature` so much
// as mentioned ActivityKit. A reading session started and no Activity existed.
//
// A Live Activity is a CLAIM on the lock screen: a statement, made in the
// user's absence, about what they are doing right now. Every test below is one
// way that claim could become a lie.

/// A lock screen that records what it was asked to say.
@MainActor
private final class RecordingPresenter: ReadingActivityPresenting {
    var areActivitiesPermitted = true
    private(set) var claims: [ReadingActivityClaim] = []
    private(set) var updates: [ReadingActivityProgress] = []
    private(set) var ends: [(identity: String, reason: ReadingActivityEndReason)] = []

    func present(_ claim: ReadingActivityClaim) { claims.append(claim) }
    func update(_ progress: ReadingActivityProgress) { updates.append(progress) }
    func end(sessionIdentity: String, reason: ReadingActivityEndReason) {
        ends.append((sessionIdentity, reason))
    }
}

@MainActor
@Suite("Reading-session lock-screen claim")
struct ReadingActivityHookTests {

    private static let start = Date(timeIntervalSince1970: 1_700_000_000)
    private static let subject = ReadingActivityHook.Subject(
        bookId: "atomic-habits",
        chapterNumber: 3,
        chapterTitle: "The Third Law"
    )

    private func makeHook(
        presenter: RecordingPresenter,
        canNameBook: Bool = true,
        streakAtRisk: Bool = false
    ) -> ReadingActivityHook {
        let surface = ReadingActivitySurface(
            presenter: presenter,
            bookIdentity: { _ in
                canNameBook
                    ? ReadingActivityBookIdentity(title: "Atomic Habits", emoji: "⚛️", color: "#3A86FF")
                    : nil
            },
            streakAtRisk: { streakAtRisk }
        )
        return ReadingActivityHook(surface: surface)
    }

    private func at(_ minutes: Double) -> Date {
        Self.start.addingTimeInterval(minutes * 60)
    }

    // MARK: - Exactly one claim per session

    @Test("a session is claimed exactly once, however often it re-opens")
    func claimedExactlyOncePerSession() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        // The chapter opens, is retried, and comes back from a background round
        // trip. All three go through `start`; none of them is a new sitting.
        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(1))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 90, at: at(2))
        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(3))

        #expect(presenter.claims.count == 1)
        #expect(presenter.claims.first?.sessionIdentity == "S1")
        #expect(presenter.claims.first?.bookTitle == "Atomic Habits")
        #expect(presenter.claims.first?.chapterTitle == "The Third Law")
        #expect(presenter.claims.first?.chapterNumber == 3)
        #expect(presenter.ends.isEmpty)
    }

    @Test("a claim that has been withdrawn is not made again for the same session")
    func withdrawnSessionIsNotReclaimed() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidEnd(identity: "S1", reason: .sessionEnded)
        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(1))

        #expect(presenter.claims.count == 1)
        #expect(presenter.ends.count == 1)
    }

    @Test("a new sitting withdraws the previous claim before making its own")
    func newSessionReplacesPrevious() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidStart(identity: "S2", subject: Self.subject, at: at(1))

        #expect(presenter.ends.map(\.identity) == ["S1"])
        #expect(presenter.ends.map(\.reason) == [.sessionEnded])
        #expect(presenter.claims.map(\.sessionIdentity) == ["S1", "S2"])
    }

    // MARK: - Ends with its session

    @Test("the claim ends when the session ends, once")
    func endsWithSession() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidEnd(identity: "S1", reason: .sessionEnded)
        hook.sessionDidEnd(identity: "S1", reason: .sessionEnded)

        #expect(presenter.ends.count == 1)
        #expect(presenter.ends.first?.reason == .sessionEnded)
        #expect(hook.liveIdentity == nil)
    }

    @Test("signing out withdraws the claim")
    func endsOnSignOut() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidEnd(identity: "S1", reason: .scopeEnded)

        #expect(presenter.ends.map(\.reason) == [.scopeEnded])
        #expect(hook.liveIdentity == nil)
    }

    @Test("a withdrawn claim publishes nothing further")
    func nothingPublishesAfterWithdrawal() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidEnd(identity: "S1", reason: .scopeEnded)
        let updatesAtWithdrawal = presenter.updates.count
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 300, at: at(1))
        hook.evaluate(at: at(99))

        #expect(presenter.updates.count == updatesAtWithdrawal)
        #expect(presenter.ends.count == 1)
    }

    // MARK: - Unknown is not stale-forever

    @Test("a session that never confirms progress ends at the staleness bound")
    func staleSessionIsWithdrawn() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)
        let bound = ReadingActivityHook.defaultStalenessBound / 60

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        // One minute short of the bound the claim is still believable.
        hook.evaluate(at: at(bound - 1))
        #expect(presenter.ends.isEmpty)

        hook.evaluate(at: at(bound))
        #expect(presenter.ends.map(\.reason) == [.stale])
        #expect(hook.liveIdentity == nil)
    }

    @Test("a session that keeps measuring keeps its claim")
    func confirmedSessionSurvives() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)
        let bound = ReadingActivityHook.defaultStalenessBound / 60

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        var seconds = 0
        // Read for four staleness bounds, confirming inside every one of them.
        for step in stride(from: bound - 1, through: bound * 4, by: bound - 1) {
            seconds += 60
            hook.sessionDidMeasure(identity: "S1", measuredSeconds: seconds, at: at(step))
        }

        #expect(presenter.ends.isEmpty)
        #expect(hook.liveIdentity == "S1")
        #expect(presenter.updates.last?.elapsedSeconds == seconds)
    }

    @Test("reporting the same measured total does not hold the bound open")
    func repeatedTotalDoesNotConfirm() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)
        let bound = ReadingActivityHook.defaultStalenessBound / 60

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 30, at: at(1))
        // The reader walked away: every later heartbeat reports the SAME total,
        // which is evidence of nothing.
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 30, at: at(bound))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 30, at: at(bound + 1))

        #expect(presenter.ends.map(\.reason) == [.stale])
    }

    @Test("every published state carries a staleness deadline")
    func publishedStatesCarryStaleDate() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)
        let bound = ReadingActivityHook.defaultStalenessBound

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 30, at: at(1))

        #expect(presenter.claims.first?.staleDate == at(0).addingTimeInterval(bound))
        #expect(presenter.updates.first?.staleDate == at(1).addingTimeInterval(bound))
    }

    // MARK: - Consent and nameability

    @Test("no claim is made when Live Activities are switched off")
    func consentRefusedMakesNoClaim() {
        let presenter = RecordingPresenter()
        presenter.areActivitiesPermitted = false
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 60, at: at(1))
        hook.sessionDidEnd(identity: "S1", reason: .sessionEnded)

        #expect(presenter.claims.isEmpty)
        #expect(presenter.updates.isEmpty)
        #expect(presenter.ends.isEmpty)
        #expect(hook.liveIdentity == nil)
    }

    @Test("a book the app cannot name is not claimed at all")
    func unnameableBookMakesNoClaim() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter, canNameBook: false)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))

        #expect(presenter.claims.isEmpty)
        #expect(hook.liveIdentity == nil)
    }

    @Test("streak truth reaches the claim rather than being invented")
    func streakTruthIsCarried() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter, streakAtRisk: true)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 60, at: at(1))

        #expect(presenter.claims.first?.streakAtRisk == true)
        #expect(presenter.updates.first?.streakAtRisk == true)
    }

    // MARK: - Identity discipline (WP-EXT-02 round 4)

    @Test("a hook never publishes into a session that is not its own")
    func foreignIdentityIsRefused() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        // A tick loop, a teardown task, or a heartbeat belonging to the PREVIOUS
        // sitting arrives after the next one has taken the surface.
        hook.sessionDidMeasure(identity: "S0", measuredSeconds: 900, at: at(1))
        hook.sessionDidEnd(identity: "S0", reason: .sessionEnded)

        #expect(presenter.updates.isEmpty)
        #expect(presenter.ends.isEmpty)
        #expect(hook.liveIdentity == "S1")
    }

    // MARK: - Progress is the reader's, not the hook's

    @Test("chapter progress is read from the reader, never computed here")
    func progressComesFromTheReader() {
        let presenter = RecordingPresenter()
        let hook = makeHook(presenter: presenter)
        var reported = 0.25
        hook.chapterProgress = { reported }

        hook.sessionDidStart(identity: "S1", subject: Self.subject, at: at(0))
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 30, at: at(1))
        reported = 0.8
        hook.sessionDidMeasure(identity: "S1", measuredSeconds: 60, at: at(2))

        #expect(presenter.updates.map(\.chapterProgress) == [0.25, 0.8])
    }
}
