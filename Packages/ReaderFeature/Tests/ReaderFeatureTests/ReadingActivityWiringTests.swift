import CoreKit
import Foundation
import Models
import Persistence
import Testing
@testable import ReaderFeature

// WP-LIVEACTIVITY-01 — the wiring half.
//
// The policy suite proves the hook decides correctly. This one proves the hook
// is actually CONNECTED: that a real `ReaderModel` driving a real
// `ReadingSessionController` puts exactly one claim on the lock screen, that
// every exit the reader has takes it away again, and that the reading-time
// accounting the controller owns is untouched by any of it.
//
// RED at base `e833198`: nothing in `ReaderFeature` had a lock-screen seam at
// all, so a reading session started and no Activity — and no claim of any kind
// — existed.

@MainActor
private final class WiringPresenter: ReadingActivityPresenting {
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

@Suite("Reading session drives the lock screen", .serialized)
@MainActor
struct ReadingActivityWiringTests {

    private func makeSurface(
        presenter: WiringPresenter,
        canNameBook: Bool = true
    ) -> ReadingActivitySurface {
        ReadingActivitySurface(
            presenter: presenter,
            bookIdentity: { bookId in
                canNameBook
                    ? ReadingActivityBookIdentity(
                        title: "Atomic Habits (\(bookId))", emoji: "⚛️", color: "#3A86FF"
                    )
                    : nil
            },
            streakAtRisk: { false }
        )
    }

    /// A loaded reader whose lock-screen surface is the test's own.
    ///
    /// Never `ReadingActivitySurface.shared`: a suite that installed into the
    /// process surface would be asserting on state another test could change.
    private func makeLoadedModel(
        repo: FakeReaderRepository,
        clock: TestClock,
        surface: ReadingActivitySurface,
        permit: SessionWorkPermit = SessionWorkPermit()
    ) async -> ReaderModel {
        let suite = "ReadingActivityWiringTests.\(UUID().uuidString)"
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repo,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            workPermit: permit
        )
        model.readingClock = clock.read
        model.scrollSaveDelay = .zero
        // No periodic tick: every observation below is caused by an explicit
        // event, so an extra one would be a second trigger and not a timing
        // artefact.
        model.readingTimeReportInterval = .seconds(600)
        model.session.activitySurface = surface
        model.load()
        await waitUntil(timeout: .seconds(5)) { !repo.startSessionCalls.isEmpty }
        return model
    }

    // MARK: - Exactly one claim per reading session

    @Test("a reading session puts exactly one claim on the lock screen")
    func sessionMakesOneClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface
        )

        #expect(presenter.claims.count == 1)
        let claim = presenter.claims.first
        #expect(claim?.bookId == "atomic-habits")
        #expect(claim?.bookTitle == "Atomic Habits (atomic-habits)")
        #expect(claim?.chapterNumber == 1)
        #expect(claim?.chapterTitle.isEmpty == false)
        // The claim speaks for THIS session and says so.
        #expect(claim?.sessionIdentity == model.readingSessionIdentity)

        model.onDisappear()
        await model.session.settle()
    }

    @Test("re-entering the foreground does not open a second claim")
    func foregroundRoundTripKeepsOneClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let clock = TestClock()
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: clock, surface: surface
        )

        // Backgrounding commits the reader's writes and closes the accrual
        // window; it is NOT the end of the sitting, and the lock screen is
        // exactly where a backgrounded reading session belongs.
        model.onEnterBackground()
        await model.session.settle()
        #expect(presenter.ends.isEmpty)

        clock.advance(30)
        model.onEnterForeground()

        #expect(presenter.claims.count == 1)
        #expect(presenter.ends.isEmpty)

        model.onDisappear()
        await model.session.settle()
    }

    @Test("a book the account has not published is claimed once the reader's manifest names it")
    func manifestNamesTheBookNothingElseCould() async {
        let presenter = WiringPresenter()
        // Nothing published: the App Group card names a different book, or none
        // at all, which is the ordinary case for any book that is not the one
        // the reader was last continuing.
        let surface = makeSurface(presenter: presenter, canNameBook: false)
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface
        )

        // Opening the chapter cannot name the book. The manifest is the
        // reader's own answer, and the claim waits for it rather than being
        // made with an empty or borrowed title. (That a nameless subject is
        // refused outright is asserted directly in the policy suite — here the
        // fake repository answers too fast for the gap to be observable.)
        await waitUntil(timeout: .seconds(5)) { model.navModel != nil }
        #expect(presenter.claims.count == 1)
        #expect(presenter.claims.first?.bookTitle == "Atomic Habits")
        #expect(presenter.claims.first?.bookEmoji == "⚛️")
        #expect(presenter.claims.first?.bookColor == "#1a1a2e")

        model.onDisappear()
        await model.session.settle()
        #expect(presenter.claims.count == 1)
    }

    @Test("the reader's own manifest does not open a second claim over the published one")
    func manifestDoesNotDuplicateAnExistingClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface
        )
        #expect(presenter.claims.count == 1)

        await waitUntil(timeout: .seconds(5)) { model.navModel != nil }

        // ActivityKit attributes are fixed at request time, so a better title
        // arriving later cannot edit the claim — and must not start a second one.
        #expect(presenter.claims.count == 1)
        #expect(presenter.claims.first?.bookTitle == "Atomic Habits (atomic-habits)")

        model.onDisappear()
        await model.session.settle()
    }

    // MARK: - Ends with the session

    @Test("closing the reader withdraws the claim")
    func closingReaderWithdrawsClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface
        )

        model.onDisappear()
        await model.session.settle()

        #expect(presenter.ends.count == 1)
        #expect(presenter.ends.first?.reason == .sessionEnded)
        #expect(presenter.ends.first?.identity == model.readingSessionIdentity)
    }

    @Test("signing out withdraws the claim rather than leaving a book title on the lock screen")
    func signOutWithdrawsClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let permit = SessionWorkPermit()
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface, permit: permit
        )
        #expect(presenter.claims.count == 1)

        // Sign-out: the scope stops issuing tickets, and the reader is popped.
        permit.invalidate()
        model.onDisappear()
        await model.session.settle()

        #expect(presenter.ends.map(\.reason) == [.scopeEnded])
    }

    @Test("account deletion withdraws the claim — WP-ACCOUNT-02's last surface")
    func accountDeletionWithdrawsClaim() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let permit = SessionWorkPermit()
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: TestClock(), surface: surface, permit: permit
        )
        let deletedAccountTitle = presenter.claims.first?.bookTitle
        #expect(deletedAccountTitle != nil)

        // Account deletion invalidates the scope exactly as sign-out does; what
        // makes it different is that the account's data is then erased, so
        // anything still DRAWING that title is drawing a deleted account.
        permit.invalidate()
        model.onEnterBackground()
        await model.session.settle()

        #expect(presenter.ends.map(\.reason) == [.scopeEnded])
        // Nothing may be published for it afterwards.
        let publishedAfterDeletion = presenter.updates.count
        model.onDisappear()
        await model.session.settle()
        #expect(presenter.updates.count == publishedAfterDeletion)
        #expect(presenter.ends.count == 1)
    }

    @Test("a manifest that lands after sign-out does not open a claim for the gone account")
    func lateManifestDoesNotClaimForADeadScope() async {
        let presenter = WiringPresenter()
        // Nothing published, so the ONLY thing that could name this book — and
        // therefore open a claim — is the manifest still in flight.
        let surface = makeSurface(presenter: presenter, canNameBook: false)
        let permit = SessionWorkPermit()
        let repo = FakeReaderRepository()
        let manifestGate = AsyncGate()
        repo.manifestBarrier = { await manifestGate.wait() }
        let model = await makeLoadedModel(
            repo: repo, clock: TestClock(), surface: surface, permit: permit
        )
        #expect(presenter.claims.isEmpty)

        // Sign out while the manifest is still on the wire, then let it land.
        permit.invalidate()
        manifestGate.open()
        await waitUntil(timeout: .seconds(5)) { repo.manifestCalls > 0 }
        await model.session.settle()

        #expect(presenter.claims.isEmpty)
        #expect(model.navModel == nil)
    }

    // MARK: - Unknown is not stale-forever

    @Test("a session that never confirms progress ends at the staleness bound")
    func staleSessionEndsRatherThanLying() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let clock = TestClock()
        let model = await makeLoadedModel(
            repo: FakeReaderRepository(), clock: clock, surface: surface
        )
        #expect(presenter.claims.count == 1)

        // The app was suspended, or the reader put the phone down. Nothing
        // confirms the session for longer than the bound; the next time this
        // process runs, the claim must be gone rather than still stating a
        // sitting that may no longer exist.
        clock.advance(ReadingActivityHook.defaultStalenessBound + 60)
        await model.sendReadingIncrement()

        #expect(presenter.ends.map(\.reason) == [.stale])

        model.onDisappear()
        await model.session.settle()
        // Withdrawn once, and not re-claimed by the teardown that follows.
        #expect(presenter.ends.count == 1)
        #expect(presenter.claims.count == 1)
    }

    @Test("measured reading — not wall clock — is what the claim states")
    func claimStatesMeasuredReading() async {
        let presenter = WiringPresenter()
        let surface = makeSurface(presenter: presenter)
        let clock = TestClock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock, surface: surface)

        // 30 s of observed reading, then 10 minutes of nothing. The accrual
        // credits the 30 s plus the 60 s inactivity grace and not a second more,
        // so the lock screen may state 90 s — never the 10½ minutes that passed.
        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        clock.advance(600)
        await model.sendReadingIncrement()

        #expect(presenter.updates.last?.elapsedSeconds == 90)
        #expect(repo.totalReportedMs == 90_000)

        model.onDisappear()
        await model.session.settle()
    }

    // MARK: - Consent

    @Test("no claim is made when Live Activities are switched off in Settings")
    func consentRefusedMakesNoClaim() async {
        let presenter = WiringPresenter()
        presenter.areActivitiesPermitted = false
        let surface = makeSurface(presenter: presenter)
        let clock = TestClock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock, surface: surface)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        await model.sendReadingIncrement()
        model.onDisappear()
        await model.session.settle()

        #expect(presenter.claims.isEmpty)
        #expect(presenter.updates.isEmpty)
        #expect(presenter.ends.isEmpty)
        // Consent governs the lock screen and nothing else: the reading itself
        // is still measured and still reported.
        #expect(repo.totalReportedMs == 30_000)
    }

    @Test("a reader with no lock-screen surface installed claims nothing and reads normally")
    func absentSurfaceIsInert() async {
        let clock = TestClock()
        let repo = FakeReaderRepository()
        // The default surface has no presenter — the state of the process before
        // the app target installs one, and the state of every unit test that
        // says nothing about Live Activities.
        let model = await makeLoadedModel(
            repo: repo, clock: clock, surface: ReadingActivitySurface()
        )

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        await model.sendReadingIncrement()
        model.onDisappear()
        await model.session.settle()

        #expect(repo.postedDeltasMs == [30_000])
        #expect(model.unconfirmedReadingMs == 0)
    }
}
