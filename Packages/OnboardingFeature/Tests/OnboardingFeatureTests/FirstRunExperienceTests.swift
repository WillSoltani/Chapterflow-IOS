import SwiftUI
import CoreGraphics
import Testing
import CoreKit
import DesignSystem
import Persistence
@testable import OnboardingFeature

// MARK: - Deterministic snapshot pins (SNAPSHOT-01 conventions)

/// Rasterises `view` to raw RGBA bytes.
///
/// No reference PNG is committed and no absolute pixel value is asserted — only
/// whether two states of the same surface draw differently, and whether the same
/// state draws the same way twice. That is the SNAPSHOT-01 convention for a
/// surface whose layout moves across OS releases: the pin is *self-consistency*,
/// so it cannot rot into a false failure on the next SDK while still failing the
/// moment two states that must not look alike start to.
@MainActor
private func pixels(_ view: some View, size: CGSize) -> [UInt8]? {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 1
    guard let cgImage = renderer.cgImage, cgImage.width > 0, cgImage.height > 0 else { return nil }
    var raw = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
    let drew = raw.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: cgImage.width,
            height: cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: cgImage.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        return true
    }
    return drew ? raw : nil
}

/// The fraction of channel samples differing by more than `tolerance`.
///
/// The tolerance is not slack: rendering the same view twice differs on ~0.02%
/// of samples, always within ±16 (glyph antialiasing). Ignoring those makes a
/// repeat render read as identical while a real change stays two orders of
/// magnitude larger.
private func drift(_ lhs: [UInt8], _ rhs: [UInt8], tolerance: UInt8 = 16) -> Double {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return 1 }
    var differing = 0
    for index in lhs.indices {
        let delta = lhs[index] > rhs[index] ? lhs[index] - rhs[index] : rhs[index] - lhs[index]
        if delta > tolerance { differing += 1 }
    }
    return Double(differing) / Double(lhs.count)
}

/// One point in the pin matrix: light/dark × default/AX3.
private struct Appearance: Sendable {
    let name: String
    let scheme: ColorScheme
    let type: DynamicTypeSize

    static let all: [Appearance] = [
        Appearance(name: "light/default", scheme: .light, type: .large),
        Appearance(name: "dark/default", scheme: .dark, type: .large),
        Appearance(name: "light/AX3", scheme: .light, type: .accessibility3),
        Appearance(name: "dark/AX3", scheme: .dark, type: .accessibility3),
    ]
}

/// Renders one point of the matrix.
///
/// The background is applied **inside** the environment overrides, not outside:
/// a `.background(Color.cfBackground)` layered above `.environment(\.colorScheme,
/// .dark)` resolves its token in the *outer* scheme, so the canvas stays light
/// and the dark pin is a light pin with dark text on it. Measured: 0.7% of
/// samples differ in the wrong order, 26% in this one.
@MainActor
private func pin(_ view: some View, _ appearance: Appearance, size: CGSize) -> [UInt8]? {
    pixels(
        view
            .background(Color.cfBackground)
            .environment(\.colorScheme, appearance.scheme)
            .environment(\.dynamicTypeSize, appearance.type),
        size: size
    )
}

// MARK: - Suite

@MainActor
@Suite("WP-ONB-03 — first-run experience")
struct FirstRunExperienceTests {

    /// Canvas sizes are deliberately close to the content they hold. A canvas
    /// much taller than the screen dilutes every measurement — the same real
    /// difference between two screens measured 0.4% of samples at 1200 pt and
    /// 4.2% at 420 pt, and the smaller number sits under the noise floor a
    /// stability control has to clear. None of these surfaces contains a
    /// `ScrollView`, which `ImageRenderer` does not rasterise.
    private static let screenCanvas = CGSize(width: 393, height: 420)
    private static let shelfCanvas = CGSize(width: 393, height: 700)
    private static let flowCanvas = CGSize(width: 393, height: 900)

    private static func model(
        _ env: OnboardingTestEnvironment,
        interests: Set<String> = [],
        step: OnboardingStep = .welcome
    ) -> OnboardingModel {
        let account = env.account("pin")
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit(),
            requestNotificationAuthorization: { true }
        )
        model.selectedInterestIds = interests
        model.currentStep = step
        return model
    }

    // MARK: - The sequence itself

    /// WP-ONB-03 acceptance 1: three screens **maximum**.
    @Test("the value-prop sequence is capped at three screens and ends")
    func firstRunSequenceIsCappedAtThreeScreens() {
        #expect(OnboardingValueProp.allCases.count == 3)
        #expect(OnboardingValueProp.allCases.map(\.position) == [1, 2, 3])
        #expect(OnboardingValueProp.understand.next == .retain)
        #expect(OnboardingValueProp.retain.next == .progress)
        #expect(
            OnboardingValueProp.progress.next == nil,
            "the sequence must hand over to the flow rather than continue"
        )
        #expect(
            Set(OnboardingValueProp.allCases.map(\.accessibilityIdentifier)).count == 3,
            "each screen needs its own identifier or the journey cannot tell them apart"
        )
    }

    /// Named Transitions (DESIGN_LANGUAGE_SPEC §Motion): page → page is the
    /// spec's horizontal push with a 12 pt parallax, and every named transition
    /// has a cross-fade fallback under Reduce Motion.
    @Test("the named transitions carry their spec values and their Reduce Motion fallback")
    func namedTransitionsMatchTheSpec() {
        #expect(OnboardingTransition.parallaxPoints == 12)
        #expect(OnboardingTransition.pageAnimation(reduceMotion: false) == Motion.standard)
        #expect(OnboardingTransition.pageAnimation(reduceMotion: true) == Motion.quick)
        #expect(OnboardingTransition.shelfAnimation(reduceMotion: false) == Motion.celebrate)
        #expect(OnboardingTransition.shelfAnimation(reduceMotion: true) == Motion.quick)
        // A transition value is opaque; assert both decision seams exist.
        _ = OnboardingTransition.page(reduceMotion: true)
        _ = OnboardingTransition.page(reduceMotion: false)
        _ = OnboardingTransition.shelfReveal(reduceMotion: true)
        _ = OnboardingTransition.shelfReveal(reduceMotion: false)
    }

    /// The named curves above are only evidence if the flow actually spends
    /// them, and one of them did not: `shelfAnimation` had no production caller
    /// — the shelf arrived on the flow's own `.easeInOut(duration: 0.35)`, a
    /// custom curve DESIGN_LANGUAGE_SPEC §Motion forbids in feature code, so
    /// `Motion.celebrate` was asserted here and never reached the screen.
    ///
    /// This asserts the seam the flow reads for every step, so a milestone that
    /// stops being a milestone, or a curve that stops being a token, fails.
    @Test("the flow spends the named curves — the milestone one included")
    func flowStepCurvesAreTheNamedTokens() {
        #expect(
            OnboardingFlowView.stepAnimation(arrivingAt: .completed, reduceMotion: false)
                == Motion.celebrate,
            "arriving at the first shelf is the milestone, not another page"
        )
        for step in OnboardingStep.allCases where step != .completed {
            #expect(
                OnboardingFlowView.stepAnimation(arrivingAt: step, reduceMotion: false)
                    == Motion.standard,
                "step \(step.rawValue) must arrive on the page curve"
            )
        }
        // No custom curves in feature code: every step resolves to a token.
        let tokens = [Motion.standard, Motion.quick, Motion.celebrate]
        for step in OnboardingStep.allCases {
            let curve = OnboardingFlowView.stepAnimation(arrivingAt: step, reduceMotion: false)
            #expect(
                tokens.contains { $0 == curve },
                "step \(step.rawValue) arrives on a curve that is not a Motion token"
            )
        }
        // Reduce Motion drops the step animation for every step, milestone
        // included — a celebration is exactly what Reduce Motion is asking not
        // to be shown.
        for step in OnboardingStep.allCases {
            #expect(OnboardingFlowView.stepAnimation(arrivingAt: step, reduceMotion: true) == nil)
        }
        // Transition values are opaque; assert the per-step seam exists.
        for step in OnboardingStep.allCases {
            _ = OnboardingFlowView.stepTransition(arrivingAt: step, reduceMotion: true)
            _ = OnboardingFlowView.stepTransition(arrivingAt: step, reduceMotion: false)
        }
    }

    // MARK: - Snapshot pins, per screen, light/dark × default/AX3

    /// The pin matrix. Three assertions per appearance, each of which fails on a
    /// different real defect:
    ///
    /// 1. every screen rasterises (a layout trap or crash at AX3 fails here);
    /// 2. the same screen drawn twice is stable (the control — without it the
    ///    third assertion could pass on noise);
    /// 3. the three screens do not look alike (a copy or symbol that stopped
    ///    reaching the screen collapses them into each other).
    @Test("every value-prop screen pins in light, dark, default and AX3 type")
    func valuePropScreensPinAcrossTheMatrix() {
        for appearance in Appearance.all {
            var rendered: [String: [UInt8]] = [:]

            for screen in OnboardingValueProp.allCases {
                guard let bytes = pin(
                    ValuePropScreenView(screen: screen),
                    appearance,
                    size: Self.screenCanvas
                ) else {
                    Issue.record("value-prop \(screen.rawValue) did not rasterise at \(appearance.name)")
                    return
                }
                rendered[screen.rawValue] = bytes
            }

            guard let control = pin(
                ValuePropScreenView(screen: .understand),
                appearance,
                size: Self.screenCanvas
            ), let first = rendered["understand"] else {
                Issue.record("control render failed at \(appearance.name)")
                return
            }
            #expect(
                drift(first, control) < 0.005,
                "re-rendering the same screen must not move the image (\(appearance.name))"
            )

            for pair in [("understand", "retain"), ("retain", "progress"), ("understand", "progress")] {
                guard let lhs = rendered[pair.0], let rhs = rendered[pair.1] else { continue }
                #expect(
                    drift(lhs, rhs) > 0.01,
                    "\(pair.0) and \(pair.1) must not look alike at \(appearance.name)"
                )
            }
        }
    }

    /// Light and dark are not the same picture, and AX3 is not the same layout.
    /// Without these, the matrix above could be four renders of one appearance.
    @Test("the pin matrix really varies appearance and type size")
    func pinMatrixVariesWhatItClaimsToVary() {
        let view = ValuePropScreenView(screen: .understand)
        guard
            let light = pin(view, Appearance.all[0], size: Self.screenCanvas),
            let dark = pin(view, Appearance.all[1], size: Self.screenCanvas),
            let lightAX3 = pin(view, Appearance.all[2], size: Self.screenCanvas)
        else {
            Issue.record("the value-prop screen must rasterise")
            return
        }
        // Measured 0.26 with the background inside the overrides.
        #expect(drift(light, dark) > 0.05, "dark mode must repaint the screen")

        // The type-size axis is an honest gap on this host, not a passing pin.
        // These package tests run on macOS, where `dynamicTypeSize` does not
        // resize `Font.TextStyle` — the AX3 render is byte-identical to the
        // default one (measured drift exactly 0.0). So AX3 is pinned here for
        // rasterisation and state-distinctness only. Asserting a difference here
        // would be asserting something this host cannot show.
        //
        // The device half is `FirstRunJourneyAccessibilityTests`, and it had to
        // be written for this: `AccessibilityMatrixTestCase` pins the type size
        // but never sets `CF_UITEST_FIRST_RUN`, so onboarding is suppressed for
        // it by construction and none of its four surfaces is a first-run one;
        // `FirstRunJourneyTests` walks the flow but at the shipping default
        // size. That lane launches the same first run at
        // `UICTContentSizeCategoryAccessibilityXXXL`, proves the pin took effect
        // by measuring the layout against the default-size launch, and then
        // requires every control on the value props, the pre-prompt and the
        // shelf to still be hittable and on screen.
        #expect(lightAX3.count == light.count, "the AX3 pin must rasterise at the same canvas")
    }

    /// The sequence view — the thing actually mounted for `.welcome` — renders
    /// across the matrix, page indicator and actions included.
    @Test("the mounted value-prop sequence renders across the matrix")
    func sequenceRendersAcrossTheMatrix() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        for appearance in Appearance.all {
            let rendered = pin(
                ValuePropSequenceView(model: Self.model(env)),
                appearance,
                size: Self.flowCanvas
            )
            #expect(rendered != nil, "the value-prop sequence must render at \(appearance.name)")
        }
    }

    // MARK: - The first shelf

    /// The landing screen is personalised from the answers this run gave, not
    /// from a fixture: two different topic sets must draw differently, and the
    /// same set must draw the same way twice.
    @Test("the first shelf is drawn from the answers this run actually gave")
    func firstShelfIsPersonalised() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }

        guard
            let psychology = pixels(
                FirstShelfView(model: Self.model(env, interests: ["psychology"], step: .completed)),
                size: Self.shelfCanvas
            ),
            let psychologyAgain = pixels(
                FirstShelfView(model: Self.model(env, interests: ["psychology"], step: .completed)),
                size: Self.shelfCanvas
            ),
            let business = pixels(
                FirstShelfView(
                    model: Self.model(env, interests: ["business", "science"], step: .completed)
                ),
                size: Self.shelfCanvas
            ),
            let none = pixels(
                FirstShelfView(model: Self.model(env, interests: [], step: .completed)),
                size: Self.shelfCanvas
            )
        else {
            Issue.record("the first shelf must rasterise")
            return
        }

        #expect(drift(psychology, psychologyAgain) < 0.005, "the same answers must draw the same shelf")
        // Measured 0.0016 against a repeat-render control of exactly 0.0 — the
        // chips are a small part of the screen, so the floor is set by the
        // noise (none) rather than by the size of the difference.
        #expect(
            drift(psychology, business) > 0.0005,
            "a different topic choice must draw a different shelf"
        )
        #expect(drift(psychology, none) > 0.01, "the no-topics state must be its own designed state")
    }

    /// At the two default-type appearances this pins that the shelf *draws
    /// something*, not merely that a canvas came back — a distinction this test
    /// did not make, and one that now matters: at accessibility sizes the shelf
    /// puts its summary in a `ScrollView` (see ``FirstShelfView``), and
    /// `ImageRenderer` does not rasterise one. So the AX rows here pin an empty
    /// canvas by construction and are declared as rasterisation-only; the
    /// accessibility-size evidence for this screen is the device lane,
    /// `FirstRunJourneyAccessibilityTests`, which walks the shelf at
    /// `UICTContentSizeCategoryAccessibilityXXXL` and requires its CTA to be
    /// hittable and on screen.
    @Test("the first shelf pins across light, dark, default and AX3 type")
    func firstShelfPinsAcrossTheMatrix() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        for appearance in Appearance.all {
            let rendered = pin(
                FirstShelfView(model: Self.model(env, interests: ["psychology"], step: .completed)),
                appearance,
                size: Self.shelfCanvas
            )
            #expect(rendered != nil, "the first shelf must render at \(appearance.name)")

            guard !appearance.type.isAccessibilitySize else { continue }
            guard
                let drawn = rendered,
                let blank = pin(Color.clear, appearance, size: Self.shelfCanvas)
            else {
                Issue.record("the blank comparator must rasterise at \(appearance.name)")
                continue
            }
            #expect(
                drift(drawn, blank) > 0.01,
                "the first shelf must draw content, not an empty canvas, at \(appearance.name)"
            )
        }
    }

    /// Accepting and declining the reminder must not produce the same shelf: the
    /// reminder line is the one thing on this screen that can lie, so it has to
    /// be visibly different in the two cases it reports.
    @Test("the shelf's reminder line reflects the answer rather than a default")
    func firstShelfReminderLineReflectsTheAnswer() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }

        let accepted = Self.model(env, interests: ["psychology"], step: .notifications)
        accepted.acceptNotificationPrePrompt()
        let declined = Self.model(env, interests: ["psychology"], step: .notifications)
        declined.declineNotificationPrePrompt()

        #expect(accepted.currentStep == .completed)
        #expect(declined.currentStep == .completed)

        guard
            let acceptedPixels = pixels(FirstShelfView(model: accepted), size: Self.shelfCanvas),
            let declinedPixels = pixels(FirstShelfView(model: declined), size: Self.shelfCanvas)
        else {
            Issue.record("the first shelf must rasterise")
            return
        }
        #expect(
            drift(acceptedPixels, declinedPixels) > 0.005,
            "the reminder line must differ between an accepted and a declined pre-prompt"
        )
    }

    // MARK: - The flow presents them

    /// The flow's own step switch: `.welcome` and `.completed` are not the same
    /// screen, and neither is blank. `.completed` used to render `Color.clear`,
    /// so a regression to that is exactly what this catches.
    @Test("the flow presents a value sequence at welcome and a shelf at completed")
    func flowPresentsBothEnds() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }

        let welcome = Self.model(env, interests: ["psychology"], step: .welcome)
        let shelf = Self.model(env, interests: ["psychology"], step: .completed)
        let blank = Color.cfBackground

        guard
            let welcomePixels = pixels(OnboardingFlowView(model: welcome), size: Self.flowCanvas),
            let shelfPixels = pixels(OnboardingFlowView(model: shelf), size: Self.flowCanvas),
            let blankPixels = pixels(blank, size: Self.flowCanvas)
        else {
            Issue.record("the onboarding flow must rasterise")
            return
        }
        #expect(drift(welcomePixels, blankPixels) > 0.01, "the first screen after auth must not be blank")
        #expect(drift(shelfPixels, blankPixels) > 0.01, "the first shelf must not be blank")
        #expect(drift(welcomePixels, shelfPixels) > 0.01, "the two ends of the flow must not look alike")
    }

    /// Acceptance 1's landing claim, guarded where it actually lives: the flow's
    /// routing of `.completed`.
    ///
    /// ``flowPresentsBothEnds`` cannot carry this and a red-team proved it.
    /// `OnboardingFlowView`'s ZStack / `safeAreaInset` / `ignoresSafeArea`
    /// wrapper differs from a raw `Color.cfBackground` on ~75% of samples
    /// whatever the step mounts, so both of its "must not be blank" assertions
    /// and its welcome-vs-shelf distinctness assertion still passed with
    /// `case .completed` reverted to `Color.clear` — the literal prior
    /// regression its own docstring names. Above the wrapper's noise floor,
    /// "the flow at `.completed` is not blank" is not a measurable claim.
    ///
    /// So this compares the flow at `.completed` against **itself with different
    /// answers**. The wrapper is then common mode and cancels, and what is left
    /// is only what the mounted screen drew: anything answer-independent at
    /// `.completed` — `Color.clear`, a fixed illustration, another step's screen
    /// — draws the same image twice and fails. The control render makes the
    /// threshold meaningful rather than a number that happens to clear noise.
    ///
    /// Measured on this host: control 0.0 exactly, different answers 0.0629, and
    /// with `case .completed` reverted to `Color.clear` the difference collapses
    /// to 0.0 and this test — and only this test — goes red.
    @Test("the flow routes completed to the personalised shelf and not to a blank")
    func flowRoutesCompletedToTheShelf() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }

        // Two runs that answered differently at every question the shelf reads:
        // topics, and the streak pre-prompt (which also decides whether the
        // "iOS will ask you next" notice is drawn).
        let rich = Self.model(env, interests: ["psychology", "business", "science"], step: .notifications)
        rich.acceptNotificationPrePrompt()
        let richAgain = Self.model(env, interests: ["psychology", "business", "science"], step: .notifications)
        richAgain.acceptNotificationPrePrompt()
        let sparse = Self.model(env, interests: [], step: .notifications)
        sparse.declineNotificationPrePrompt()

        #expect(rich.currentStep == .completed, "the pre-prompt is the last question before the shelf")
        #expect(sparse.currentStep == .completed)

        guard
            let richPixels = pixels(OnboardingFlowView(model: rich), size: Self.flowCanvas),
            let controlPixels = pixels(OnboardingFlowView(model: richAgain), size: Self.flowCanvas),
            let sparsePixels = pixels(OnboardingFlowView(model: sparse), size: Self.flowCanvas)
        else {
            Issue.record("the onboarding flow must rasterise at .completed")
            return
        }

        // The control: the same answers through the same wrapper are the same
        // picture, so the difference below cannot be attributed to the wrapper.
        #expect(
            drift(richPixels, controlPixels) < 0.001,
            "the same answers must draw the same flow twice"
        )
        #expect(
            drift(richPixels, sparsePixels) > 0.005,
            """
            the flow at .completed must draw the answers this run gave; a step that \
            mounts anything answer-independent draws these two identically
            """
        )
    }
    // MARK: - Where the shelf says the answers are (CR2-07)

    /// A run walked to the shelf through the real model: every progress PATCH
    /// answers as `repository` does, then the pre-prompt is declined.
    private static func walkedToShelf(
        _ env: OnboardingTestEnvironment,
        _ name: String,
        repository: MockOnboardingRepository
    ) async -> OnboardingModel {
        let model = makeOnboardingModel(env.account(name), repository: repository)
        await model.advance()
        model.selectedInterestIds = ["psychology"]
        await model.advance()
        await model.advance()
        await model.advance()
        model.declineNotificationPrePrompt()
        return model
    }

    @Test("the shelf claims the account only after a confirmed progress write")
    func shelfClaimsTheAccountOnlyAfterAConfirmedWrite() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }

        let confirmedRepo = MockOnboardingRepository()
        let confirmed = await Self.walkedToShelf(env, "confirmed", repository: confirmedRepo)
        #expect(confirmed.currentStep == .completed)
        #expect(await confirmedRepo.savedProgressBodies.count == 3)
        #expect(confirmed.answersConfirmedByAccount, "every PATCH returned 2xx and nothing changed after")

        // A failed latest PATCH still moves forward, and claims nothing.
        let failingRepo = MockOnboardingRepository()
        await failingRepo.setSaveShouldThrow(AppError.offline)
        let failed = await Self.walkedToShelf(env, "failed", repository: failingRepo)
        #expect(failed.currentStep == .completed, "a failed PATCH must still move forward")
        #expect(!failed.answersConfirmedByAccount)

        // An answer changed after the confirmed PATCH was built: the account
        // does not have it yet.
        let changed = await Self.walkedToShelf(env, "changed", repository: MockOnboardingRepository())
        changed.selectedInterestIds.insert("history")
        #expect(!changed.answersConfirmedByAccount)
        changed.selectedInterestIds.remove("history")
        #expect(changed.answersConfirmedByAccount, "the confirmed answers are exactly what is on the shelf again")

        // The measured pixel pair: the two claims draw differently, and the same
        // claim draws the same way twice.
        let confirmedAgain = await Self.walkedToShelf(env, "confirmed-again", repository: MockOnboardingRepository())
        guard
            let confirmedPixels = pixels(FirstShelfView(model: confirmed), size: Self.shelfCanvas),
            let controlPixels = pixels(FirstShelfView(model: confirmedAgain), size: Self.shelfCanvas),
            let devicePixels = pixels(FirstShelfView(model: failed), size: Self.shelfCanvas)
        else {
            Issue.record("the first shelf must rasterise")
            return
        }
        let control = drift(confirmedPixels, controlPixels)
        let difference = drift(confirmedPixels, devicePixels)
        print("CR2-07 shelf pixel pair: control \(control), difference \(difference)")
        // Measured on this host: control 0.0 exactly, difference 0.0022 (one line
        // of the header in a 393 x 700 canvas). The floor sits at half of that.
        #expect(control < 0.0005, "the same claim must draw the same shelf (control \(control))")
        #expect(
            difference > 0.001,
            "'saved to your account' and 'saved on this device' must not draw the same shelf (\(difference))"
        )
    }

    @Test("a resumed run never claims the account")
    func resumedRunNeverClaimsTheAccount() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let first = await Self.walkedToShelf(env, "resume", repository: MockOnboardingRepository())
        #expect(first.answersConfirmedByAccount)

        // A relaunch: a new model over the same account stores. This process has
        // sent no PATCH, so nothing it shows may claim the account.
        let account = env.account("resume")
        let resumed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        resumed.currentStep = .completed
        #expect(resumed.selectedInterestIds == ["psychology"], "the resumed run must carry the answers")
        #expect(resumed.confirmedProgressAnswers == nil)
        #expect(!resumed.answersConfirmedByAccount, "a resumed run claimed the account")

        // Nothing durable carries the claim: the draft has no field for it.
        let fields = Mirror(reflecting: try #require(account.draftStore.load())).children.compactMap(\.label)
        #expect(fields.contains("interestIds") && !fields.contains { $0.lowercased().contains("confirm") || $0.lowercased().contains("saved") })
    }
}
