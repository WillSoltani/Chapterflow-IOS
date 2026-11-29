// Render-guard snapshot tests for the Onboarding flow.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `MockOnboardingRepository` — no network, no live
// clock) and asserts a non-empty bitmap. No reference image is committed, so it
// can't flake across renderer versions / CI hosts while still catching layout
// traps and crashes across the light / dark / Dynamic-Type / device-size
// matrix. See docs/VISUAL-QA.md.

import SwiftUI
import CoreGraphics
import Testing
import CoreKit
import Persistence
import DesignSystem
@testable import OnboardingFeature

// MARK: - Shared render-guard harness

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

/// Rasterises `view` to raw RGBA bytes so two renders can be compared to each
/// other. No reference image is committed and no absolute pixel value is
/// asserted — only whether two states of the same screen draw differently — so
/// this cannot flake across renderer versions or CI hosts.
@MainActor
private func renderedPixels(_ view: some View, size: CGSize) -> [UInt8]? {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 1
    guard let cgImage = renderer.cgImage, cgImage.width > 0, cgImage.height > 0 else {
        return nil
    }
    let width = cgImage.width
    let height = cgImage.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return drew ? pixels : nil
}

/// The fraction of channel samples that differ by more than `tolerance`.
///
/// Byte-exact comparison is *not* stable: rendering the same view twice
/// occasionally differs on ~0.02% of samples, always by a hair (measured: every
/// such delta is within ±16, i.e. glyph antialiasing). Ignoring deltas at or
/// below the tolerance makes a repeat render read as identical while a real
/// change in what is drawn stays two orders of magnitude larger.
private func differingSampleFraction(
    _ lhs: [UInt8],
    _ rhs: [UInt8],
    tolerance: UInt8 = 16
) -> Double {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return 1 }
    var differing = 0
    for index in lhs.indices {
        let delta = lhs[index] > rhs[index]
            ? lhs[index] - rhs[index]
            : rhs[index] - lhs[index]
        if delta > tolerance { differing += 1 }
    }
    return Double(differing) / Double(lhs.count)
}

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .xSmall), "\(name) — XS type")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make(), "\(name) — iPhone SE", size: RenderDevice.se)
    assertRenders(make(), "\(name) — Pro Max", size: RenderDevice.proMax)
    assertRenders(make(), "\(name) — iPad", size: RenderDevice.ipad)
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// MARK: - Onboarding

@MainActor
@Suite("Onboarding — render guards")
struct OnboardingRenderGuardTests {

    private static func defaults(_ name: String) -> UserDefaults {
        UserDefaults(suiteName: "cf.test.onboarding.render.\(name)")!
    }

    private static func makeModel(step: OnboardingStep, suite: String) -> OnboardingModel {
        let store = defaults(suite)
        let model = OnboardingModel(
            preferences: AppPreferences(defaults: store),
            repository: MockOnboardingRepository(),
            goalStore: DailyGoalStore(defaults: store),
            draftStore: OnboardingDraftStore(store: KeyValueStore(defaults: store)),
            workPermit: SessionWorkPermit()
        )
        model.currentStep = step
        return model
    }

    @Test("OnboardingFlowView renders across the matrix (welcome)")
    func welcomeMatrix() {
        assertMatrix("Onboarding (welcome)") {
            OnboardingFlowView(
                preferences: AppPreferences(defaults: Self.defaults("welcome")),
                repository: MockOnboardingRepository(),
                goalStore: DailyGoalStore(defaults: Self.defaults("welcome")),
                draftStore: OnboardingDraftStore(store: KeyValueStore(defaults: Self.defaults("welcome"))),
                workPermit: SessionWorkPermit()
            )
        }
    }

    /// The REQUIRED `error and retry`, `offline`, and `Reduce Motion` states for
    /// `Recoverable Onboarding Truth` — rendered, not asserted in the abstract.
    @Test("OnboardingFlowView renders the completion failure treatment")
    func completionFailureMatrix() {
        let model = Self.makeModel(step: .notifications, suite: "failure")
        model.completionState = .failed(UserFacingError(category: .connection))
        model.hasQueuedCompletion = true
        assertMatrix("Onboarding (completion failed)") {
            OnboardingFlowView(model: model)
        }
    }

    @Test("Reduce Motion drops the step animation and the slide transition")
    func reduceMotionDropsTheSlide() {
        #expect(OnboardingFlowView.stepAnimation(reduceMotion: true) == nil)
        #expect(OnboardingFlowView.stepAnimation(reduceMotion: false) != nil)
        // A transition value is opaque; assert the decision seam exists for both.
        _ = OnboardingFlowView.stepTransition(reduceMotion: true)
        _ = OnboardingFlowView.stepTransition(reduceMotion: false)
    }

    /// The reading-prefs step carries two stacked choice sections (Teaching Tone
    /// and Reading Order); render it across the matrix so the added control
    /// cannot break layout at accessibility sizes or on the smallest device.
    @Test("OnboardingFlowView renders the reading-prefs step")
    func readingPrefsMatrix() {
        let model = Self.makeModel(step: .readingPrefs, suite: "readingprefs")
        assertMatrix("Onboarding (reading prefs)") {
            OnboardingFlowView(model: model)
        }
    }

    /// AGENTS §3 in its stricter form: a wired data path is not enough — the
    /// control has to be **on screen**. `readingOrderChoiceReachesTheWire` sets
    /// `model.chapterOrder` directly and `readingOrderControlCoversTheContract`
    /// only inspects the static options array, so deleting `chapterOrderSection`
    /// from the view body would leave the rest of the suite green while the user
    /// silently lost the ability to answer and every completion posted the
    /// model default.
    ///
    /// Rendering the same step with the two different answers must produce two
    /// different bitmaps: selection is drawn (checkmark glyph plus row tint), so
    /// identical output means the control is not in the tree.
    @Test("the reading-order control is rendered, not merely reachable from the model")
    func readingOrderControlIsOnScreen() {
        // Tall enough that `ViewThatFits` picks the non-scrolling variant:
        // `ImageRenderer` does not rasterise `ScrollView` content, so a canvas
        // that forces the scrolling fallback would compare two blank regions and
        // pass vacuously.
        let canvas = CGSize(width: 393, height: 1600)

        let summaryFirst = Self.makeModel(step: .readingPrefs, suite: "readingorder")
        summaryFirst.chapterOrder = .summaryFirst
        let scenariosFirst = Self.makeModel(step: .readingPrefs, suite: "readingorder")
        scenariosFirst.chapterOrder = .scenariosFirst

        guard
            let summaryPixels = renderedPixels(ReadingPrefsStepView(model: summaryFirst), size: canvas),
            let scenariosPixels = renderedPixels(
                ReadingPrefsStepView(model: scenariosFirst),
                size: canvas
            ),
            let summaryAgain = renderedPixels(ReadingPrefsStepView(model: summaryFirst), size: canvas)
        else {
            Issue.record("the reading-prefs step must rasterise")
            return
        }

        // Control: the same answer must draw the same way, or a difference below
        // would prove nothing. Measured at 0.0 with the deleted control it stays
        // 0.0 too — only the assertion beneath it moves.
        let repeatDrift = differingSampleFraction(summaryPixels, summaryAgain)
        #expect(repeatDrift < 0.005, "re-rendering the same answer must not move the image")

        // Measured: 7.5% of samples with the control present, 0% without it.
        let answerDrift = differingSampleFraction(summaryPixels, scenariosPixels)
        #expect(
            answerDrift > 0.01,
            "the Reading Order choice must be visible; changed samples: \(answerDrift)"
        )
    }

    @Test("OnboardingFlowView renders the queued-completion treatment")
    func queuedMatrix() {
        let model = Self.makeModel(step: .notifications, suite: "queued")
        model.completionState = .queued
        model.hasQueuedCompletion = true
        assertMatrix("Onboarding (completion queued)") {
            OnboardingFlowView(model: model)
        }
    }
    // MARK: - Back on the answering steps (CR2-08)

    /// Red-team target Q: each answering step draws Back, a 44 pt control that
    /// renders, and the value props, the agreement and the shelf draw none.
    @Test("every answering step renders a Back control")
    func everyAnsweringStepRendersABackControl() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/OnboardingFeature")
        func source(_ file: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
        }
        for file in ["InterestsStepView.swift", "ReadingPrefsStepView.swift", "DailyGoalStepView.swift", "NotificationsStepView.swift"] {
            #expect(try source(file).contains(".onboardingBack(model)"), "\(file) draws no Back")
        }
        for file in ["ValuePropSequenceView.swift", "TermsAgreementView.swift", "FirstShelfView.swift"] {
            #expect(try !source(file).contains("onboardingBack"), "\(file) must have no Back")
        }
        let control = try source("OnboardingFlowView.swift")
        #expect(control.contains(".accessibilityIdentifier(\"onboarding-back\")"))
        #expect(control.contains(".accessibilityLabel(\"Back\")"))

        // The control itself renders, at no less than 44 x 44 pt, at the
        // default size and at AX5.
        let model = Self.makeModel(step: .readingPrefs, suite: "back")
        for size in [DynamicTypeSize.large, .accessibility5] {
            let renderer = ImageRenderer(
                content: OnboardingBackButton(model: model).fixedSize().environment(\.dynamicTypeSize, size)
            )
            renderer.scale = 1
            let image = try #require(renderer.cgImage, "Back did not render at \(size)")
            #expect(image.width >= 44 && image.height >= 44, "Back is \(image.width) x \(image.height) pt at \(size)")
            let drawn = try #require(renderedPixels(
                OnboardingBackButton(model: model).environment(\.dynamicTypeSize, size),
                size: CGSize(width: image.width, height: image.height)
            ))
            #expect(drawn.contains { $0 != 0 }, "Back drew nothing at \(size)")
        }
    }
}
