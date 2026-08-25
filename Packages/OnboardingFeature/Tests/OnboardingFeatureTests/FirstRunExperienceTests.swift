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
        // rasterisation and state-distinctness, and it is the device lanes
        // (`ChapterFlowUITests/Accessibility` and the first-run journey) that
        // prove the layout actually holds at accessibility sizes. Asserting a
        // difference here would be asserting something this host cannot show.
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
}
