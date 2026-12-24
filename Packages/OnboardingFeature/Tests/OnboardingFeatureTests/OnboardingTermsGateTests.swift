import Foundation
import Testing
import CoreKit
import Networking
import Persistence
@testable import OnboardingFeature

// MARK: - The first-run Terms and Conduct gate (NL-app-store-submission-09, V5-23)

/// Red-team targets B to H: every new account accepts the Terms of Service and
/// the Code of Conduct, recorded by `POST /book/me/terms`, before any answering
/// step, Skip, resumed run or onboarding write; unknown is never "not required".
@Suite("Onboarding terms gate")
@MainActor
struct OnboardingTermsGateTests {
    private typealias Fixture = TermsStatusFixture

    private func body(_ version: String, _ documents: [TermsDocument]) throws -> TermsAcceptanceBody {
        try #require(TermsAcceptanceBody(version: version, documents: documents))
    }

    private func expectNothingWritten(_ repo: MockOnboardingRepository, _ account: OnboardingTestAccount) async {
        #expect(await repo.savedProgressBodies.isEmpty, "no progress PATCH before acceptance")
        #expect(await repo.completeBodies.isEmpty, "no completion POST before acceptance")
        #expect(account.preferences.onboardingCompleted == false)
        #expect(account.draftStore.hasConfirmedTermsAcceptance == false)
    }

    // MARK: B

    @Test("required acceptance holds the flow before the first answering step")
    func requiredAcceptanceHoldsTheFlow() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired)
        let model = makeOnboardingModel(account, repository: repo)

        await model.advance()

        #expect(model.currentStep == .welcome, "Get Started must not reach interests")
        #expect(model.termsGate == .awaitingAgreement(try body("shown-version", [.terms, .conduct])))
        #expect(model.termsGate.holdsFlow)
        #expect(await repo.acceptedTermsRequests.isEmpty, "nothing is accepted on the reader's behalf")
        await expectNothingWritten(repo, account)
        #expect(account.draftStore.load()?.step != .interests)
    }

    /// A run that finished on this device with its completion write still owed.
    private func queuedCompletionDraft() -> OnboardingDraft {
        OnboardingDraft(
            step: .completed, interestIds: ["psychology"], chapterOrder: .summaryFirst,
            readingTone: "direct", dailyGoalMinutes: 20, reminderHour: 20, reminderMinute: 0,
            completionPending: true
        )
    }

    @Test("Retry on a failed completion cannot write before acceptance is confirmed")
    func retryCompletionWaitsForAcceptance() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let model = makeOnboardingModel(account, repository: repo)
        model.currentStep = .notifications
        model.completionState = .failed(UserFacingError(category: .serviceUnavailable))

        await model.retryCompletion()

        #expect(model.termsGate == .awaitingAgreement(try body("shown-version", [.terms, .conduct])))
        await expectNothingWritten(repo, account)

        // The tap that records acceptance continues the held Retry.
        await model.agreeToTerms()
        #expect(model.termsGate == .confirmed)
        #expect(await repo.completeBodies.count == 1, "the held Retry sends its completion once")
        #expect(account.preferences.onboardingCompleted)
    }

    @Test("a resumed queued completion is not replayed before acceptance, and is kept")
    func queuedCompletionIsNotReplayedBeforeAcceptance() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        account.draftStore.save(queuedCompletionDraft())
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let model = makeOnboardingModel(account, repository: repo)

        await model.loadProgress()

        #expect(model.termsGate == .awaitingAgreement(try body("shown-version", [.terms, .conduct])))
        await expectNothingWritten(repo, account)
        #expect(model.hasQueuedCompletion, "the owed completion is kept, never dropped")
        #expect(account.draftStore.load()?.completionPending == true)

        // Once acceptance is confirmed, the next reconcile replays it.
        await model.agreeToTerms()
        #expect(model.termsGate == .confirmed)
        await model.loadProgress()
        #expect(await repo.completeBodies.count == 1)
        #expect(account.preferences.onboardingCompleted)
    }

    @Test("Continue with a queued completion waits for acceptance")
    func continueWithQueuedCompletionWaitsForAcceptance() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        account.draftStore.save(queuedCompletionDraft())
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired)
        let model = makeOnboardingModel(account, repository: repo)
        #expect(model.hasQueuedCompletion)

        await model.continueWithQueuedCompletion()

        #expect(account.preferences.onboardingCompleted == false, "the flow closed before acceptance")
        #expect(model.completionState == .queued)
        #expect(await repo.completeBodies.isEmpty)

        // With acceptance on record (a relaunch after agreeing), Continue closes the flow.
        account.draftStore.recordConfirmedTermsAcceptance(version: "shown-version")
        let relaunched = makeOnboardingModel(account, repository: repo)
        await relaunched.continueWithQueuedCompletion()
        #expect(account.preferences.onboardingCompleted)
    }

    @Test("a first federated sign-in meets the first-run gate like a sign-up")
    func federatedFirstSignInMeetsTheGate() async throws {
        // A first Apple or Google sign-in leaves exactly this: an account with no
        // draft, no acceptance on record and no server completion. The gate reads
        // the server status and the onboarding state, never the sign-in path.
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("federated-first")
        let repo = MockOnboardingRepository(stubbedProgress: nil, stubbedCompleted: false)
        await repo.setTermsStatus(Fixture.bothRequired)
        let model = makeOnboardingModel(account, repository: repo)

        await model.loadProgress()
        #expect(model.termsGate == .idle, "the welcome sequence shows first")
        await model.skip()
        await model.advance()

        #expect(model.currentStep == .welcome)
        #expect(model.termsGate.holdsFlow)
        await expectNothingWritten(repo, account)
    }

    // MARK: C

    @Test("Skip setup cannot complete onboarding before acceptance is confirmed")
    func skipCannotCompleteBeforeAcceptance() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let model = makeOnboardingModel(account, repository: repo)

        await model.skip()

        #expect(model.completionState == .idle)
        #expect(model.hasQueuedCompletion == false)
        await expectNothingWritten(repo, account)

        // The tap that records acceptance continues the action that led here.
        await model.agreeToTerms()
        #expect(await repo.acceptedTermsRequests == [try body("shown-version", [.terms, .conduct])])
        #expect(await repo.completeBodies.count == 1)
        #expect(account.preferences.onboardingCompleted)
    }

    // MARK: D

    @Test("I Agree sends the on-screen version and exactly the required documents, once")
    func agreeSendsTheShownVersionOnce() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        // Terms were accepted on the web at this version; only Conduct is owed.
        let repo = HeldAcceptanceRepository(status: Fixture.status(version: "v-on-screen", terms: false, conduct: true))
        let model = OnboardingModel(
            preferences: account.preferences, repository: repo, goalStore: account.goalStore,
            draftStore: account.draftStore, workPermit: SessionWorkPermit()
        )
        await model.advance()
        let shown = try body("v-on-screen", [.conduct])
        #expect(model.termsGate == .awaitingAgreement(shown))

        let firstTap = Task { await model.agreeToTerms() }
        try await repo.waitForAcceptance(count: 1)
        #expect(model.termsGate == .recording(shown))
        // Two more taps while the POST is in flight. They run in their own task
        // and the POST is always released below, so a tap that wrongly sends
        // (and waits on the held POST) fails this test instead of hanging it.
        let lateTaps = TapProbe()
        let tapping = Task {
            await model.agreeToTerms()
            await model.agreeToTerms()
            lateTaps.returned = true
        }
        for _ in 0..<2_000 where !lateTaps.returned {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(lateTaps.returned, "a tap while the POST is in flight must return at once, sending nothing")
        #expect(await repo.accepted == [shown], "taps while the POST is in flight send nothing")

        await repo.release()
        await tapping.value
        await firstTap.value
        #expect(await repo.accepted == [shown])
        #expect(model.termsGate == .confirmed)
        #expect(model.currentStep == .interests, "Get Started continues after the confirmed acceptance")
    }

    // MARK: E

    @Test(
        "a failed or still-requiring acceptance never opens the flow",
        arguments: [
            AcceptanceFailure.error(AppError.offline),
            .error(AppError.unauthenticated),
            .error(AppError.forbidden),
            .error(AppError.server(code: "internal_error", message: "", requestId: "r")),
            .error(AppError.decoding(CocoaError(.coderReadCorrupt))),
            .stillRequiring(TermsStatusFixture.status(terms: false, conduct: true)),
            .stillRequiring(TermsStatusFixture.status(terms: nil, conduct: false)),
        ]
    )
    func failedAcceptanceNeverOpensTheFlow(_ failure: AcceptanceFailure) async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        switch failure {
        case .error(let error): await repo.setTermsStatus(Fixture.bothRequired, acceptError: error)
        case .stillRequiring(let status): await repo.setTermsStatus(Fixture.bothRequired, acceptance: status)
        }
        let model = makeOnboardingModel(account, repository: repo)
        await model.advance()
        await model.agreeToTerms()

        guard case .failed = model.termsGate else {
            Issue.record("expected the agreement to keep the screen with an error, got \(model.termsGate)")
            return
        }
        #expect(model.currentStep == .welcome)
        await expectNothingWritten(repo, account)

        // Retry re-checks; a confirmed status resumes the held Get Started.
        await repo.setTermsStatus(Fixture.accepted)
        await model.retryTermsCheck()
        #expect(model.termsGate == .confirmed)
        #expect(model.currentStep == .interests)
    }

    // MARK: F

    @Test("a stale version re-fetches and needs a new tap")
    func staleVersionRefetchesAndWaits() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.status(version: "v1", terms: true, conduct: true))
        let model = makeOnboardingModel(account, repository: repo)
        await model.advance()

        // The server moved to v2 while the screen showed v1.
        await repo.setTermsStatus(
            Fixture.status(version: "v2", terms: true, conduct: true),
            acceptError: AppError.server(code: "terms_version_mismatch", message: "updated", requestId: "r")
        )
        await model.agreeToTerms()

        #expect(await repo.acceptedTermsRequests == [try body("v1", [.terms, .conduct])])
        #expect(model.termsGate == .awaitingAgreement(try body("v2", [.terms, .conduct])), "the new version is shown")
        #expect(model.currentStep == .welcome, "a 409 never continues by itself")
        await expectNothingWritten(repo, account)

        await repo.setTermsStatus(Fixture.status(version: "v2", terms: true, conduct: true), acceptance: Fixture.accepted)
        await model.agreeToTerms()
        #expect(await repo.acceptedTermsRequests.map(\.version) == ["v1", "v2"])
        #expect(model.currentStep == .interests)
    }

    // MARK: G

    @Test(
        "an unknown status holds the gate with a retryable error",
        arguments: [
            UnknownStatus.fetchError(AppError.offline),
            .fetchError(AppError.notFound),
            .fetchError(AppError.server(code: "internal_error", message: "", requestId: nil)),
            .fetchError(AppError.decoding(CocoaError(.coderReadCorrupt))),
            .status(TermsStatusFixture.status(terms: false, conduct: nil)),
            .status(TermsStatusFixture.status(terms: nil, conduct: nil)),
            .status(TermsStatusFixture.status(version: nil, terms: true, conduct: true)),
        ]
    )
    func unknownStatusHoldsTheGate(_ unknown: UnknownStatus) async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        switch unknown {
        case .fetchError(let error): await repo.setTermsStatus(Fixture.accepted, fetchError: error)
        case .status(let status): await repo.setTermsStatus(status)
        }
        let model = makeOnboardingModel(account, repository: repo)

        await model.advance()
        await model.skip()

        guard case .failed = model.termsGate else {
            Issue.record("unknown must hold the gate with Retry, got \(model.termsGate)")
            return
        }
        #expect(model.currentStep == .welcome)
        #expect(await repo.acceptedTermsRequests.isEmpty)
        await expectNothingWritten(repo, account)
    }

    // MARK: H

    @Test("a confirmed acceptance survives relaunch and is not asked again")
    func confirmedAcceptanceSurvivesRelaunch() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let first = makeOnboardingModel(account, repository: repo)
        await first.advance()
        await first.agreeToTerms()
        #expect(first.currentStep == .interests)
        #expect(account.draftStore.hasConfirmedTermsAcceptance)

        // Relaunch offline: the gate is not asked again, and the run resumes.
        let offline = MockOnboardingRepository()
        await offline.setFetchShouldThrow(AppError.offline)
        await offline.setTermsStatus(Fixture.bothRequired, fetchError: AppError.offline)
        let relaunched = makeOnboardingModel(account, repository: offline)
        #expect(relaunched.termsGate == .confirmed)
        await relaunched.loadProgress()
        #expect(relaunched.currentStep == .interests)
        #expect(!relaunched.termsGate.holdsFlow)
        #expect(await offline.termsStatusRequestCount == 0)
    }

    @Test("account B and guest state never inherit A's acceptance")
    func acceptanceIsAccountScoped() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let accountA = env.account("a")
        let repoA = MockOnboardingRepository()
        await repoA.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let modelA = makeOnboardingModel(accountA, repository: repoA)
        await modelA.advance()
        await modelA.agreeToTerms()
        #expect(accountA.draftStore.hasConfirmedTermsAcceptance)

        for other in [env.account("b"), env.guest()] {
            #expect(other.draftStore.hasConfirmedTermsAcceptance == false)
            let repo = MockOnboardingRepository()
            await repo.setTermsStatus(Fixture.bothRequired)
            let model = makeOnboardingModel(other, repository: repo)
            #expect(model.termsGate == .idle)
            await model.advance()
            #expect(model.currentStep == .welcome)
            #expect(model.termsGate.holdsFlow)
        }
    }

    @Test("an acceptance that lands after the session's permit is invalidated is not recorded")
    func acceptanceAfterInvalidationIsNotRecorded() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = HeldAcceptanceRepository(status: Fixture.bothRequired)
        let permit = SessionWorkPermit()
        let model = OnboardingModel(
            preferences: account.preferences, repository: repo, goalStore: account.goalStore,
            draftStore: account.draftStore, workPermit: permit
        )
        await model.advance()
        let tap = Task { await model.agreeToTerms() }
        try await repo.waitForAcceptance(count: 1)

        permit.invalidate()
        await repo.release()
        await tap.value

        #expect(account.draftStore.hasConfirmedTermsAcceptance == false)
        #expect(model.termsGate != .confirmed)
        #expect(model.currentStep == .welcome)
    }

    // MARK: Resumed runs and server-proven completion (invariants 2 and 6)

    @Test("a resumed run is held at the agreement and writes nothing until acceptance")
    func resumedRunIsHeld() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        account.draftStore.save(OnboardingDraft(
            step: .readingPrefs, interestIds: ["psychology"], chapterOrder: .summaryFirst,
            readingTone: "direct", dailyGoalMinutes: 20, reminderHour: 20, reminderMinute: 0
        ))
        let repo = MockOnboardingRepository()
        await repo.setTermsStatus(Fixture.bothRequired, acceptance: Fixture.accepted)
        let model = makeOnboardingModel(account, repository: repo)

        await model.loadProgress()
        #expect(model.termsGate == .awaitingAgreement(try body("shown-version", [.terms, .conduct])))
        await model.advance()
        #expect(model.currentStep == .readingPrefs)
        await expectNothingWritten(repo, account)

        await model.agreeToTerms()
        #expect(model.termsGate == .confirmed)
        #expect(model.currentStep == .dailyGoal, "the held Continue resumes after the agreement")
        #expect(await repo.savedProgressBodies.count == 1)
    }

    @Test("server-proven completion still closes the flow without asking")
    func serverProvenCompletionClosesTheFlow() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        account.draftStore.save(OnboardingDraft(
            step: .interests, interestIds: [], chapterOrder: .summaryFirst,
            readingTone: "direct", dailyGoalMinutes: 20, reminderHour: 20, reminderMinute: 0
        ))
        let repo = MockOnboardingRepository(stubbedCompleted: true)
        await repo.setTermsStatus(Fixture.bothRequired)
        let model = makeOnboardingModel(account, repository: repo)

        await model.loadProgress()

        #expect(account.preferences.onboardingCompleted)
        #expect(await repo.termsStatusRequestCount == 0)
        #expect(await repo.acceptedTermsRequests.isEmpty)
    }

    // MARK: Invariant 8

    @Test("progress and completion bodies carry no terms fields")
    func onboardingBodiesCarryNoTermsFields() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        let model = makeOnboardingModel(account, repository: repo)
        model.currentStep = .interests
        model.selectedInterestIds = ["psychology"]
        await model.advance()
        await model.skip()

        let progress = try #require(await repo.savedProgressBodies.first)
        let complete = try #require(await repo.completeBodies.first)
        for encoded in [try JSONCoding.encoder.encode(progress), try JSONCoding.encoder.encode(complete)] {
            let keys = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any]).keys
            #expect(keys.allSatisfy { !$0.lowercased().contains("terms") && !$0.lowercased().contains("conduct") })
            #expect(!keys.contains("version") && !keys.contains("documents"))
        }
        #expect(await repo.acceptedTermsRequests.isEmpty, "a confirming GET records nothing")
    }
}

// MARK: - Arguments and doubles

enum AcceptanceFailure: Sendable, CustomTestStringConvertible {
    case error(AppError)
    case stillRequiring(TermsAcceptanceStatus)

    var testDescription: String {
        switch self {
        case .error(let error): "POST fails: \(error.code)"
        case .stillRequiring(let status):
            "200 still requiring (terms \(String(describing: status.requiresTermsAcceptance)), "
                + "conduct \(String(describing: status.requiresConductAcceptance)))"
        }
    }
}

enum UnknownStatus: Sendable, CustomTestStringConvertible {
    case fetchError(AppError)
    case status(TermsAcceptanceStatus)

    var testDescription: String {
        switch self {
        case .fetchError(let error): "GET fails: \(error.code)"
        case .status(let status):
            "200 with version \(String(describing: status.currentTermsVersion)), "
                + "terms \(String(describing: status.requiresTermsAcceptance)), "
                + "conduct \(String(describing: status.requiresConductAcceptance))"
        }
    }
}

/// Records, on the main actor, that a task of late taps returned.
@MainActor
final class TapProbe {
    var returned = false
}

/// A repository whose `POST /book/me/terms` stays in flight until released, so
/// a test can tap again, or end the session, while it is pending.
actor HeldAcceptanceRepository: OnboardingRepository {
    private let status: TermsAcceptanceStatus
    private(set) var accepted: [TermsAcceptanceBody] = []
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(status: TermsAcceptanceStatus) {
        self.status = status
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    /// Yields until `count` POSTs have started; fails rather than hangs.
    /// Polls on the main actor, which the package's tests share: a sibling that
    /// holds it then costs one check, not the whole budget.
    @MainActor func waitForAcceptance(count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<2_000 {
            if await accepted.count >= count { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await accepted.count >= count, "the POST never started", sourceLocation: sourceLocation)
    }

    func fetchRemoteState() async throws -> OnboardingRemoteState { .unknown }
    func saveProgress(_ body: OnboardingProgressBody) async throws {}
    func complete(_ body: OnboardingCompleteBody) async throws {}
    func fetchTermsStatus() async throws -> TermsAcceptanceStatus { status }

    func acceptTerms(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceStatus {
        accepted.append(request)
        if !released {
            await withCheckedContinuation { waiters.append($0) }
        }
        return TermsStatusFixture.accepted
    }
}
