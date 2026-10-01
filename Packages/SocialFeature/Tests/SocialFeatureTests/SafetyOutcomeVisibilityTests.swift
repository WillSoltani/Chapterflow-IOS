import Testing
import Foundation
import CoreKit
import Models
import DesignSystem
@testable import SocialFeature

// MARK: - Fixtures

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

// The gift-screen suites (a refused unblock reaching the gift screen, the gift
// report's outcome across claim phases) went with the gift surfaces under OD-11.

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

    /// Queued is not confirmed, refused is neither, and each keeps the outcome
    /// on screen. Pins all four states so a future `showsReportOutcome` that
    /// quietly hid the failed one would fail here. (Moved unchanged from the
    /// gift-screen suite that OD-11 removed: it pins the strip, not the gift.)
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

// MARK: - The render sites themselves

/// Every assertion above reads a value. These read the SOURCE, because a value
/// no `body` consumes is the failure mode this whole work package exists to
/// close — and because deleting a rendering site is exactly the revert the
/// red-team runs. Each test here fails when its site goes.
@Suite("WP-SAFE-03 the safety strip is actually rendered")
struct SafetyRenderSiteTests {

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
