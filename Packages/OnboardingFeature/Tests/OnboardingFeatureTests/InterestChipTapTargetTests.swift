import DesignSystem
import Foundation
import SwiftUI
import Testing
@testable import OnboardingFeature

#if canImport(AppKit)
import AppKit
#endif

// MARK: - The interest chips' touch target

/// Every interest chip on the interests step must give a finger at least a
/// 44×44 pt region (AGENTS §14, Apple HIG).
///
/// The test lays the production step out in a window and reads the regions
/// the renderer gave each `cfTapTarget()` — not the modifier's arguments.
/// Back sizes itself with its own frame and Continue is full-width, so
/// neither publishes a region: every region on this screen is a chip.
@MainActor
@Suite("Interests step — each interest chip is at least 44x44 pt")
struct InterestChipTapTargetTests {
    #if canImport(AppKit)
    /// Hosts the interests step tall enough that the lazy grid lays out every
    /// chip, and returns the tap-target regions it reported.
    private func tapTargets(_ step: InterestsStepView) async throws -> [CGSize] {
        _ = NSApplication.shared
        let probe = InterestChipTapTargetProbe()
        let host = NSHostingView(rootView: step
            .frame(width: 390, height: 2000)
            .dynamicTypeSize(.large)
            .onPreferenceChange(CFTapTargetRegionsKey.self) { regions in
                MainActor.assumeIsolated { probe.regions = regions }
            })
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 2000), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return probe.regions
    }

    @Test("every interest chip reports one tap target of at least 44x44 pt")
    func everyInterestChipMeetsTheTouchMinimum() async throws {
        let environment = OnboardingTestEnvironment()
        defer { environment.tearDown() }
        let model = makeOnboardingModel(environment.account("chips"), repository: MockOnboardingRepository())

        let regions = try await tapTargets(InterestsStepView(model: model))

        #expect(
            regions.count == defaultInterestCategories.count,
            "expected one tap target per interest chip (\(defaultInterestCategories.count)), got \(regions)"
        )
        for region in regions {
            #expect(region.width >= 44 && region.height >= 44, "an interest chip measures \(region) pt")
        }
    }
    #endif
}

@MainActor
private final class InterestChipTapTargetProbe {
    var regions: [CGSize] = []
}
