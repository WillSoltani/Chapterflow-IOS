import Testing
import Foundation
import CoreKit
import DesignSystem
@testable import SocialFeature

/// A failed block must reach a SURFACE, not just a model property.
///
/// The regression these cover: `safetyError` was set on both safety models and
/// rendered by nothing on the block path, so tapping Block stopped the spinner,
/// left the sheet open, hid nobody, and said nothing. The old coverage asserted
/// `model.safetyError != nil` and passed straight over the dead surface — a model
/// value nothing in production reads (AGENTS §3). Every assertion here goes
/// through the value a rendered view actually consumes.
@Suite("WP-SAFE-02 failed safety work is visible")
struct SafetyErrorSurfaceTests {

    private func pair(_ id: String) -> ReadingPair {
        ReadingPair(
            partnerId: id,
            partnerDisplayName: "Partner \(id)",
            partnerAvatarUrl: nil,
            partnerAvatarEmoji: nil,
            partnerTier: .reader,
            partnerCurrentStreak: 3,
            partnerBooksFinished: 1,
            status: .active,
            pairedAt: nil
        )
    }

    // MARK: - The sheet itself

    @Test("the block sheet says nothing when there is nothing to say")
    @MainActor
    func blockSheetIsSilentWithoutAnError() {
        let sheet = BlockConfirmationView(
            displayName: "Partner", onBlock: {}, onCancel: {}
        )
        #expect(sheet.errorState == nil)
    }

    @Test("the block sheet renders the failure it is handed")
    @MainActor
    func blockSheetRendersTheError() {
        let sheet = BlockConfirmationView(
            displayName: "Partner",
            errorMessage: "You appear to be offline.",
            onBlock: {},
            onCancel: {}
        )
        let state = sheet.errorState
        #expect(state != nil, "a failed block had nowhere to be shown")
        #expect(state?.kind == .error)
        #expect(state?.message == "You appear to be offline.")
    }

    // MARK: - Pairs surfaces

    @Test("a failed block from the pairs list is shown on the open sheet")
    @MainActor
    func failedBlockFromPairsIsShown() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")], error: .offline)
        let model = PairsModel(repository: repo)
        model.blockTarget = pair("partner-1")

        let blocked = await model.block(partnerId: "partner-1")
        #expect(blocked == false)
        #expect(model.blockedUserIds.isEmpty, "a block that was never recorded still hid someone")
        #expect(
            model.blockTarget?.partnerId == "partner-1",
            "the confirmation sheet closed on a block that did not happen"
        )

        // The sheet the user is looking at is built exactly as the two pairs
        // surfaces build it. If `safetyError` were unrendered this would be nil.
        let sheet = BlockConfirmationView(
            displayName: model.blockTarget?.partnerDisplayName,
            errorMessage: model.safetyError,
            isLoading: model.isSubmittingBlock,
            onBlock: {},
            onCancel: {}
        )
        #expect(sheet.errorState != nil, "the failed block showed the user nothing")
        #expect(sheet.errorState?.message == model.safetyError)
    }

    @Test("a successful block closes the sheet and shows no error")
    @MainActor
    func successfulBlockClosesTheSheet() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        model.blockTarget = model.pairs[0]

        let blocked = await model.block(partnerId: "partner-1")
        #expect(blocked)
        #expect(model.blockTarget == nil)
        #expect(model.safetyError == nil)
        let sheet = BlockConfirmationView(
            displayName: "Partner", errorMessage: model.safetyError, onBlock: {}, onCancel: {}
        )
        #expect(sheet.errorState == nil, "a block that succeeded still claimed a failure")
    }

    @Test("a refused unblock on the partner detail reaches an alert")
    @MainActor
    func refusedUnblockOnDetailIsShown() async {
        let repo = FakeSocialRepository(
            pairs: [pair("partner-1")], blockedUserIds: ["partner-1"], error: .offline
        )
        let model = PairsModel(repository: repo)
        let lifted = await model.unblock(partnerId: "partner-1")
        #expect(lifted == false)
        #expect(model.safetyError != nil)

        // Unblock is a toolbar action with no sheet of its own, so the alert is
        // the only surface it has — and it must be allowed to present.
        #expect(
            PairDetailView.showsSafetyAlert(
                safetyError: model.safetyError,
                operationError: model.operationError,
                safetySheetPresented: false
            ),
            "a refused unblock left the partner hidden and said nothing"
        )
    }

    @Test("the detail alert stands down while a safety sheet owns the error")
    @MainActor
    func detailAlertYieldsToTheSheet() {
        // An alert asked to present from a view already presenting a sheet is
        // dropped by UIKit; the sheet renders the message instead.
        #expect(
            PairDetailView.showsSafetyAlert(
                safetyError: "offline", operationError: nil, safetySheetPresented: true
            ) == false
        )
        // And it never fights the operation alert either.
        #expect(
            PairDetailView.showsSafetyAlert(
                safetyError: "offline", operationError: "nudge failed", safetySheetPresented: false
            ) == false
        )
        #expect(
            PairDetailView.showsSafetyAlert(
                safetyError: nil, operationError: nil, safetySheetPresented: false
            ) == false
        )
    }

    // MARK: - Public profile

    @Test("a failed block on a public profile is shown on the sheet, not a dropped alert")
    @MainActor
    func failedBlockOnPublicProfileIsShown() async {
        let repo = FakeSocialRepository(error: .offline)
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        model.showBlockConfirmation = true

        await model.blockUser()
        #expect(model.safetyError != nil)
        #expect(model.isBlocked == false, "a block that was never recorded still hid someone")
        #expect(
            model.showBlockConfirmation,
            "the confirmation sheet closed on a block that did not happen"
        )
        #expect(
            model.showsSafetyErrorAlert == false,
            "an alert was asked to present from a view already presenting the block sheet"
        )

        let sheet = BlockConfirmationView(
            displayName: model.profile?.displayName,
            errorMessage: model.safetyError,
            isLoading: model.isSubmittingBlock,
            onBlock: {},
            onCancel: {}
        )
        #expect(sheet.errorState != nil, "the failed block showed the user nothing")
    }

    @Test("a refused unblock on a public profile reaches the alert")
    @MainActor
    func refusedUnblockOnProfileIsShown() async {
        let repo = FakeSocialRepository(blockedUserIds: ["partner-1"], error: .offline)
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        await model.unblockUser()
        #expect(model.safetyError != nil)
        #expect(
            model.showsSafetyErrorAlert,
            "a refused unblock left the person hidden and said nothing"
        )
    }

    @Test("the report sheet still owns its own failure")
    @MainActor
    func reportSheetStillOwnsItsError() async {
        let repo = FakeSocialRepository(error: .offline)
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        model.showReportSheet = true
        await model.submitReport(reason: .spam, details: "")
        #expect(model.showReportSheet)
        #expect(model.showsSafetyErrorAlert == false)
    }
}

// MARK: - One owner per flow

/// The pairs list and the partner detail are in the hierarchy at the same time.
/// If both bind their sheets to `model.reportTarget` / `model.blockTarget`, one
/// window is asked to present the same sheet twice; UIKit keeps one and drops
/// the other, and the loser's completion — the only caller of `refreshDelivery()`
/// on the detail screen — never runs. One authoritative owner per flow
/// (AGENTS §9): the detail presents from its own state.
@Suite("WP-SAFE-02 safety sheet ownership")
struct SafetySheetOwnershipTests {

    @Test("the partner detail does not present the list's sheets")
    func detailDoesNotBindTheSharedTargets() throws {
        let source = try socialSource("Views/Pairs/PairDetailView.swift")
        #expect(
            !source.contains("$model.reportTarget"),
            "the detail re-presents the list's report sheet from the same window"
        )
        #expect(
            !source.contains("$model.blockTarget"),
            "the detail re-presents the list's block sheet from the same window"
        )
        #expect(
            source.contains("sheet(item: $reportTarget)"),
            "the detail no longer owns its report sheet"
        )
        #expect(
            source.contains("sheet(item: $blockTarget)"),
            "the detail no longer owns its block sheet"
        )
    }

    @Test("the pairs list keeps the model's targets as its own presentation state")
    func listStillOwnsTheSharedTargets() throws {
        let source = try socialSource("Views/Pairs/PairsView.swift")
        #expect(source.contains("sheet(item: $model.reportTarget)"))
        #expect(source.contains("sheet(item: $model.blockTarget)"))
    }

    /// The models expose `blockTarget` / `reportTarget`, and the tests above
    /// prove what happens once one is set — but nothing proved the ROW gives the
    /// user any way to set one. Deleting the swipe actions and the VoiceOver
    /// actions left every model assertion green and the remedy unreachable on the
    /// surface that renders another person's name.
    @Test("the pairs row offers block and report by swipe, menu and VoiceOver")
    func pairsRowExposesTheRemedy() throws {
        let source = try socialSource("Views/Pairs/PairsView.swift")
        for affordance in [".swipeActions(edge: .trailing)", ".contextMenu {",
                           ".accessibilityActions {"] {
            #expect(
                source.contains(affordance),
                "the pairs row lost \(affordance), so a remedy it offers is unreachable"
            )
        }
        // Each affordance has to actually aim at the two safety flows.
        #expect(source.contains("model.blockTarget = pair"))
        #expect(source.contains("model.reportTarget = pair"))
    }

    @Test("every block sheet in the app is handed the error to render")
    func everyBlockSheetIsHandedTheError() throws {
        for path in [
            "Views/Pairs/PairsView.swift",
            "Views/Pairs/PairDetailView.swift",
            "Views/PublicProfileView.swift",
        ] {
            let source = try socialSource(path)
            guard let range = source.range(of: "BlockConfirmationView(") else { continue }
            let tail = source[range.upperBound...].prefix(400)
            #expect(
                tail.contains("errorMessage:"),
                "\(path) presents a block sheet that can never show a failure"
            )
        }
    }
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
