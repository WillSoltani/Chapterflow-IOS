import Testing
import Foundation
import CoreKit
import Models
import DesignSystem
@testable import SocialFeature

// MARK: - Fixtures

private func giftFixture(
    code: String = "GIFT-1",
    senderUserId: String? = "sender-9",
    senderDisplayName: String? = "Mallory"
) -> Gift {
    Gift(
        code: code,
        giftType: "pro_week",
        senderDisplayName: senderDisplayName,
        senderUserId: senderUserId,
        status: .pending,
        createdAt: nil,
        expiresAt: nil
    )
}

/// The strip exactly as ``GiftClaimView/safetyStrip`` builds it — same inputs,
/// same two retries. Reading it is reading what the screen renders, which is the
/// distinction the whole of `SafetyErrorSurfaceTests` was written to hold: an
/// assertion on `model.safetyError` alone passed straight over a dead surface.
@MainActor
private func giftStrip(_ model: GiftModel) -> SafetySurfaceStrip {
    SafetySurfaceStrip(
        error: model.safetyError,
        errorTitle: model.safetyFailureTitle,
        reportState: model.lastReportState,
        onRetryAction: { Task { await model.retryFailedSafetyAction() } },
        onRetryReport: { Task { await model.retryLastReport() } }
    )
}

/// The strip as ``AcceptInviteView/safetyStrip`` builds it. No action retry:
/// that screen's failable actions are filed from sheets that stay open with
/// their own controls, so it offers none rather than a button that guesses.
@MainActor
private func inviteStrip(_ model: PairsModel) -> SafetySurfaceStrip {
    SafetySurfaceStrip(
        error: model.safetyError,
        reportState: model.lastReportState,
        onRetryReport: { Task { await model.retryLastReport() } }
    )
}

// MARK: - A refused unblock is visible where the user acted

/// `GiftClaimView` rendered `model.safetyError` in exactly two places, both
/// inside sheets. Unblock is a menu item — it opens no sheet — so a refused one
/// set the message, stopped the spinner, left the person hidden, and showed the
/// user nothing at all. The same hole swallowed any failure that surfaced after
/// a sheet had closed, including a sheet swiped away without its Cancel handler
/// running.
@Suite("WP-SAFE-03 a refused gift-screen unblock reaches the screen")
@MainActor
struct RefusedUnblockVisibilityTests {

    private func blockedSenderModel() async -> (GiftModel, FakeSocialRepository) {
        let sent = giftFixture()
        let repo = FakeSocialRepository(
            gifts: [sent.code: sent],
            blockedUserIds: ["sender-9"],
            safetyError: .offline
        )
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)
        return (model, repo)
    }

    @Test("a refused unblock with no sheet open is rendered in content")
    func refusedUnblockOutsideASheetIsRendered() async throws {
        let (model, _) = await blockedSenderModel()
        #expect(model.isSenderBlocked)

        #expect(await model.unblockSender() == false)

        // The condition that used to make this invisible: no sheet is up, so
        // the two sheet-bound renderings of `safetyError` are not on screen.
        #expect(!model.isPresentingBlock)
        #expect(!model.isPresentingReport)
        #expect(model.safetyError != nil)

        let strip = giftStrip(model)
        #expect(!strip.isEmpty, "the refused unblock reached no surface")
        let state = try #require(strip.errorState, "the refused unblock reached no surface")
        #expect(state.kind == .error)
        #expect(state.message == model.safetyError)
        // The framing names the tap that did not take, rather than dropping a
        // bare transport message into the middle of a gift screen.
        #expect(state.title == GiftSafetyAction.unblock.failureTitle)
        #expect(state.title != model.safetyError)
        #expect(
            strip.showsErrorRetry,
            "the failure was shown with no way to run the work again"
        )
    }

    /// The retry re-runs the work. A refusal here wrote nothing to the journal,
    /// so there is no held row whose verdict a re-read could change — a "Try
    /// Again" that only cleared the message would be a control that appears to
    /// do something and does not.
    @Test("the retry re-runs the unblock, it does not re-read a verdict")
    func theRetryReRunsTheUnblock() async {
        let (model, repo) = await blockedSenderModel()
        #expect(await model.unblockSender() == false)
        #expect(model.failedSafetyAction == .unblock)
        #expect(await repo.attemptedSafetyWrites == ["unblock:sender-9"])

        await model.retryFailedSafetyAction()

        #expect(
            await repo.attemptedSafetyWrites == ["unblock:sender-9", "unblock:sender-9"],
            "the retry did not run the unblock again"
        )
        // Still refused, so the failure and its retry are still on screen.
        #expect(model.safetyError != nil)
        #expect(giftStrip(model).showsErrorRetry)
    }

    @Test("a refused block records the work its retry has to re-run")
    func refusedBlockCarriesItsAction() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(gifts: [sent.code: sent], safetyError: .offline)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.blockSender() == false)
        #expect(model.failedSafetyAction == .block)
        #expect(giftStrip(model).errorState != nil)

        await model.retryFailedSafetyAction()
        #expect(await repo.attemptedSafetyWrites == ["block:sender-9", "block:sender-9"])
    }

    /// The reason and the details travel with the failure. The sheet the user
    /// typed them into is gone by the time they reach the strip's retry, and
    /// re-filing a report under a reason they did not choose would be worse than
    /// offering no retry.
    @Test("a refused report is retried with the reason and details it was given")
    func refusedReportKeepsItsReason() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(gifts: [sent.code: sent], safetyError: .offline)
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.reportGift(reason: .harassment, details: "unwanted") == false)
        #expect(model.failedSafetyAction == .report(reason: .harassment, details: "unwanted"))

        await model.retryFailedSafetyAction()
        #expect(await repo.attemptedSafetyWrites == ["report:sender-9", "report:sender-9"])
    }

    @Test("dismissing the failure retires its retry with it")
    func dismissingRetiresTheRetry() async {
        let (model, repo) = await blockedSenderModel()
        #expect(await model.unblockSender() == false)

        model.dismissSafetyError()

        #expect(model.safetyError == nil)
        #expect(model.failedSafetyAction == nil)
        #expect(giftStrip(model).isEmpty, "a dismissed failure was still on screen")

        await model.retryFailedSafetyAction()
        #expect(
            await repo.attemptedSafetyWrites == ["unblock:sender-9"],
            "a retired retry still ran work"
        )
    }

    @Test("work that succeeded claims no failure")
    func successLeavesNothingBehind() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(gifts: [sent.code: sent])
        let model = GiftModel(repository: repo)
        await model.previewGift(code: sent.code)

        #expect(await model.blockSender())

        #expect(model.safetyError == nil)
        #expect(model.failedSafetyAction == nil)
        #expect(giftStrip(model).errorState == nil)
    }

    @Test("starting over on a new code clears the failure and its retry")
    func resettingClearsTheFailure() async {
        let (model, _) = await blockedSenderModel()
        #expect(await model.unblockSender() == false)

        model.resetClaim()

        #expect(model.safetyError == nil)
        #expect(model.failedSafetyAction == nil)
    }
}

// MARK: - The report outcome, in every phase of the gift screen

/// The SAFE-02 rule, stated at `PublicProfileView.swift`: reporting someone does
/// not hide them, so the outcome of the report has to be visible ON THE SURFACE
/// IT WAS FILED FROM. There the banner sits in content unconditionally. Here it
/// sat inside the `.preview` branch of the claim state machine — visible for
/// exactly as long as the user stayed on the preview, which is the one phase
/// they have no reason to stay in. Claiming the gift, entering a different code,
/// or hitting an expired one all took the answer away.
@Suite("WP-SAFE-03 the gift report's outcome outlives the phase it was filed in")
@MainActor
struct GiftReportOutcomeAcrossPhasesTests {

    /// Walks the claim state machine through every phase it can come to rest in
    /// with a report outstanding, asserting the outcome is still on screen at
    /// each one.
    ///
    /// `.loadingPreview` and `.claiming` are in-flight phases — the model passes
    /// through them inside a single `await` and there is no rest state a test can
    /// hold it in — so they are covered by
    /// ``SafetyRenderSiteTests/giftScreenRendersTheStripOutsideEveryPhase``,
    /// which proves the strip is rendered above the switch and inside none of its
    /// six branches. That is the claim: four phases behaviourally, all six
    /// structurally, and no phase left unaccounted for.
    @Test("the outcome survives claiming, starting over, and a later error")
    func outcomeSurvivesEveryRestingPhase() async {
        let sent = giftFixture()
        let repo = FakeSocialRepository(gifts: [sent.code: sent])
        let model = GiftModel(repository: repo)

        await model.previewGift(code: sent.code)
        #expect(await model.reportGift(reason: .spam, details: ""))
        #expect(model.claimPhase == .preview(sent))
        #expect(
            SafetySurfaceStrip.showsReportOutcome(model.lastReportState),
            "the outcome was missing on the phase the report was filed from"
        )
        #expect(!giftStrip(model).isEmpty)

        await model.claimGift(code: sent.code)
        if case .claimed = model.claimPhase {} else {
            Issue.record("expected a claimed phase, got \(model.claimPhase)")
        }
        #expect(
            SafetySurfaceStrip.showsReportOutcome(model.lastReportState),
            "claiming the gift took the report's answer off the screen"
        )
        #expect(!giftStrip(model).isEmpty)

        model.resetClaim()
        #expect(model.claimPhase == .idle)
        #expect(
            SafetySurfaceStrip.showsReportOutcome(model.lastReportState),
            "entering a different code took the report's answer off the screen"
        )
        #expect(!giftStrip(model).isEmpty)

        await model.previewGift(code: "NOPE")
        if case .error = model.claimPhase {} else {
            Issue.record("expected an error phase, got \(model.claimPhase)")
        }
        #expect(
            SafetySurfaceStrip.showsReportOutcome(model.lastReportState),
            "a bad code took the report's answer off the screen"
        )
        #expect(!giftStrip(model).isEmpty)
    }

    /// A screen with no report on it says nothing about one. `unknown` is the
    /// absence of work, not a state to announce.
    @Test("a screen with no report filed shows no outcome")
    func noReportNoOutcome() async {
        let sent = giftFixture()
        let model = GiftModel(repository: FakeSocialRepository(gifts: [sent.code: sent]))
        await model.previewGift(code: sent.code)

        #expect(model.lastReportState == .unknown)
        #expect(!SafetySurfaceStrip.showsReportOutcome(.unknown))
        #expect(giftStrip(model).isEmpty)
    }

    /// Queued is not confirmed, refused is neither, and each keeps the outcome
    /// on screen. Pins all four states so a future `showsReportOutcome` that
    /// quietly hid the failed one would fail here.
    @Test("every settled delivery state is shown, and only the absent one is not")
    func everyDeliveryStateIsAccountedFor() {
        let expected: [(SafetyDeliveryState, Bool)] = [
            (.queued, true), (.confirmed, true), (.failed, true), (.unknown, false),
        ]
        for (state, shown) in expected {
            #expect(
                SafetySurfaceStrip.showsReportOutcome(state) == shown,
                "\(state) belongs on screen: \(shown)"
            )
            #expect(SafetySurfaceStrip(error: nil, reportState: state).isEmpty == !shown)
        }
    }
}

// MARK: - The invite path

/// `AcceptInviteView` filed reports from its post-accept confirmation and never
/// rendered the delivery outcome anywhere — not on the confirmation, not on the
/// screen behind it, and not on the deep-link path that reaches this screen with
/// a code pre-filled and no `load()` ever having run.
@Suite("WP-SAFE-03 the invite screen answers for the report it filed")
@MainActor
struct InviteReportOutcomeTests {

    @Test("the outcome is on the invite screen, and outlives the confirmation")
    func outcomeOutlivesTheConfirmation() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptConsented(code: "GOOD-9")

        #expect(await model.report(partnerId: accepted.partnerId, reason: .spam, details: ""))
        #expect(model.lastReportState == .queued)
        #expect(!inviteStrip(model).isEmpty, "the confirmation said nothing about the report")

        model.dismissAcceptedPair()

        #expect(
            SafetySurfaceStrip.showsReportOutcome(model.lastReportState),
            "the outcome left with the sheet the report was filed from"
        )
        #expect(!inviteStrip(model).isEmpty)
    }

    /// The deep-link path: this screen is reachable with a code already in the
    /// field and no `load()` behind it, and the drain that settles a report runs
    /// elsewhere and finishes without telling anybody. `refreshSafetyState()` —
    /// which the screen's `.task` and its foreground handler both call — is what
    /// makes the answer reachable there.
    @Test("the deep-link accept path picks up a report settled elsewhere")
    func deepLinkPathAdoptsTheOutcome() async throws {
        let repo = FakeSocialRepository(pairs: [])
        let key = try await repo.submitReport(
            targetUserId: "partner-7",
            contentId: nil,
            contentType: "reading_pair",
            reason: .harassment,
            details: nil
        )
        await repo.setSimulatedServerAnswer(.confirmed)

        // A model that has never loaded — exactly what a deep link produces.
        let model = PairsModel(repository: repo)
        #expect(model.lastReportState == .unknown)
        #expect(inviteStrip(model).isEmpty)

        await model.refreshSafetyState()

        #expect(await repo.reportDeliveryState(reportKey: key) == .confirmed)
        #expect(
            model.lastReportState == .confirmed,
            "the deep-link path never asked what became of the report"
        )
        #expect(!inviteStrip(model).isEmpty)
    }

    /// The failure half on this screen is shown WITHOUT a retry, on purpose:
    /// both of its failable actions are filed from a sheet that stays open with
    /// its own control, and once the confirmation is gone there is nobody a
    /// retry could be addressed to. Shown, and no dead button.
    @Test("a refused block from the confirmation is shown, with no retry that does nothing")
    func refusedBlockIsShownWithoutADeadRetry() async throws {
        let repo = FakeSocialRepository(pairs: [], safetyError: .offline)
        let model = PairsModel(repository: repo)
        await model.load()
        let accepted = try await model.acceptConsented(code: "GOOD-10")

        #expect(await model.block(partnerId: accepted.partnerId, displayName: "Partner") == false)

        let strip = inviteStrip(model)
        let state = try #require(strip.errorState, "the refused block showed the user nothing")
        #expect(!strip.showsErrorRetry)
        // This surface cannot say which action failed, so it invents no framing
        // sentence: the message itself is the headline, and the sheet the block
        // was filed from carries the named version.
        #expect(state.title == model.safetyError)
        #expect(state.message == nil)
    }

    /// Each failable action on the gift screen names itself, and no two share a
    /// name — a strip that called an unblock a block would be worse than silent.
    @Test("every gift-screen safety action has its own name for a failure")
    func everyGiftSafetyActionNamesItsFailure() {
        let actions: [GiftSafetyAction] = [
            .block, .unblock, .report(reason: .spam, details: ""),
        ]
        let titles = actions.map(\.failureTitle)
        #expect(titles.allSatisfy { !$0.isEmpty })
        #expect(Set(titles).count == actions.count, "two actions failed under one name: \(titles)")
    }
}

// MARK: - The render sites themselves

/// Every assertion above reads a value. These read the SOURCE, because a value
/// no `body` consumes is the failure mode this whole work package exists to
/// close — and because deleting a rendering site is exactly the revert the
/// red-team runs. Each test here fails when its site goes.
@Suite("WP-SAFE-03 the safety strip is actually rendered")
struct SafetyRenderSiteTests {

    @Test("the gift screen renders the strip above the switch and in no branch")
    func giftScreenRendersTheStripOutsideEveryPhase() throws {
        let source = try socialSource("Views/GiftClaimView.swift")

        let content = try region(of: source, from: "private var content: some View {", to: "/// The two safety facts")
        #expect(
            content.contains("safetyStrip"),
            "GiftClaimView.content no longer renders the safety strip"
        )
        #expect(content.contains("phaseContent"))

        let strip = try region(of: source, from: "private var safetyStrip: some View {", to: "private var phaseContent")
        #expect(
            strip.contains("SafetySurfaceStrip("),
            "the gift screen's safety strip renders nothing"
        )

        let switchBody = try region(of: source, from: "switch model.claimPhase {", to: "// MARK: - Entry")
        // The branches are still all six; a case added later without a
        // corresponding count change here is the reader's cue to re-check.
        #expect(occurrences(of: "\n        case ", in: switchBody) == 6)

        // Neither the switch nor the views its six branches delegate to may
        // render any safety state. Checking the switch alone would miss the
        // regression this replaced — the banner lived in `previewView`, which
        // the `.preview` branch merely names.
        let phaseViews = try region(of: source, from: "// MARK: - Entry", to: "// MARK: - Toolbar")
        for banned in [
            "SafetySurfaceStrip", "SafetyDeliveryBanner", "model.safetyError", "model.lastReportState",
        ] {
            #expect(
                !switchBody.contains(banned),
                "\(banned) is rendered inside a claim phase, so another phase loses it"
            )
            #expect(
                !phaseViews.contains(banned),
                "\(banned) is rendered by one phase's view, so every other phase loses it"
            )
        }
        // One strip, in `safetyStrip`; and the delivery banner reaches this
        // screen only through it, never directly.
        #expect(occurrences(of: "SafetySurfaceStrip(", in: source) == 1)
        #expect(
            occurrences(of: "SafetyDeliveryBanner", in: source) == 0,
            "the gift screen renders a delivery banner of its own again"
        )
    }

    @Test("the gift screen's retries run work rather than clearing a message")
    func giftScreenWiresBothRetries() throws {
        let source = try socialSource("Views/GiftClaimView.swift")
        #expect(
            source.contains("onRetryAction: { Task { await model.retryFailedSafetyAction() } }"),
            "the failure's retry is wired to nothing that re-runs the work"
        )
        #expect(
            source.contains("onRetryReport: { Task { await model.retryLastReport() } }"),
            "the delivery banner's retry no longer re-arms the held report"
        )
    }

    @Test("the invite screen renders the strip on the screen and on the confirmation")
    func inviteScreenRendersBothSites() throws {
        let source = try socialSource("Views/Pairs/AcceptInviteView.swift")

        let body = try region(of: source, from: "public var body: some View {", to: "/// What became of the safety work")
        #expect(
            body.contains("safetyStrip"),
            "the invite screen's own content no longer renders the outcome"
        )

        let sheet = try region(of: source, from: "private var successSheet: some View {", to: "/// The sentence that names")
        #expect(
            sheet.contains("safetyStrip"),
            "the confirmation the report is filed from no longer shows its outcome"
        )

        #expect(occurrences(of: "SafetySurfaceStrip(", in: source) == 1)
    }

    /// The outcome is only reachable on the deep-link path if something asks for
    /// it. Nothing else on this screen does.
    @Test("the invite screen asks what became of the report, on appear and on return")
    func inviteScreenRefreshesTheOutcome() throws {
        let source = try socialSource("Views/Pairs/AcceptInviteView.swift")
        #expect(
            source.contains(".task { await model.refreshSafetyState() }"),
            "the deep-link accept path never asks what became of the report"
        )
        #expect(source.contains(".onChange(of: scenePhase)"))
        #expect(source.contains("await model.refreshSafetyState()"))
    }
}

// MARK: - Source helpers

private func occurrences(of needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

/// The slice of `source` between two anchors, failing loudly when either anchor
/// has moved — a region test that silently matched an empty string would assert
/// nothing at all.
private func region(of source: String, from start: String, to end: String) throws -> String {
    let opening = try #require(source.range(of: start), "anchor not found: \(start)")
    let closing = try #require(
        source.range(of: end, range: opening.upperBound..<source.endIndex),
        "anchor not found after \(start): \(end)"
    )
    let slice = String(source[opening.upperBound..<closing.lowerBound])
    #expect(!slice.isEmpty)
    return slice
}

/// Reads a file from the package `Sources` tree relative to this test file, so
/// the source-level assertions are deterministic and fixture-free.
private func socialSource(_ relativePath: String, file: StaticString = #filePath) throws -> String {
    let sourceURL = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // SocialFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SocialFeature (package root)
        .appendingPathComponent("Sources/SocialFeature")
        .appendingPathComponent(relativePath)
    return try String(contentsOf: sourceURL, encoding: .utf8)
}
