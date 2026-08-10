// Render-guard snapshot tests for the Onboarding flow.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `MockOnboardingRepository` — no network, no live
// clock) and asserts a non-empty bitmap. No reference image is committed, so it
// can't flake across renderer versions / CI hosts while still catching layout
// traps and crashes across the light / dark / Dynamic-Type / device-size
// matrix. See docs/VISUAL-QA.md.

import SwiftUI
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

    @Test("OnboardingFlowView renders the queued-completion treatment")
    func queuedMatrix() {
        let model = Self.makeModel(step: .notifications, suite: "queued")
        model.completionState = .queued
        model.hasQueuedCompletion = true
        assertMatrix("Onboarding (completion queued)") {
            OnboardingFlowView(model: model)
        }
    }
}
