import SwiftUI
import Testing
@testable import DesignSystem

#if canImport(AppKit)
import AppKit

// CL-133: `cfTapTarget()` gives a control a hit region of at least 44×44 pt,
// measured from the renderer's layout (the region `CFTapTargetRegionsKey`
// reports and the hosting view's fitting size), not from the modifier's
// arguments.

@MainActor
private final class RegionProbe {
    var regions: [CGSize] = []
}

/// Lays `view` out in a window and returns the tap-target regions it reported
/// and the size it fits in.
@MainActor
func measureTapTargets(_ view: some View, width: CGFloat = 390) async throws -> (regions: [CGSize], fitting: CGSize) {
    _ = NSApplication.shared
    let probe = RegionProbe()
    let host = NSHostingView(rootView: view.onPreferenceChange(CFTapTargetRegionsKey.self) { regions in
        MainActor.assumeIsolated { probe.regions = regions }
    })
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: width, height: 844),
        styleMask: [.titled], backing: .buffered, defer: false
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
    return (probe.regions, host.fittingSize)
}

@MainActor
@Suite("CL-133 — cfTapTarget")
struct TapTargetTests {

    @Test("a 10×10 pt control is given a hit region of at least 44×44 pt, at default and AX5", arguments: [
        DynamicTypeSize.large, .accessibility5,
    ])
    func cfTapTargetGivesATinyControlAFortyFourPointRegion(size: DynamicTypeSize) async throws {
        let tiny = Text("x")
            .frame(width: 10, height: 10)
            .cfTapTarget()
            .fixedSize()
            .dynamicTypeSize(size)
        let measured = try await measureTapTargets(tiny)

        #expect(measured.regions.count == 1, "the modifier reported \(measured.regions.count) regions")
        let region = try #require(measured.regions.first)
        #expect(region.width >= 44 && region.height >= 44, "region \(region) is under 44×44 pt")
        #expect(measured.fitting.width >= 44 && measured.fitting.height >= 44, "laid out at \(measured.fitting)")
    }

    @Test("a control already larger than the minimum keeps its own size")
    func aLargeControlKeepsItsSize() async throws {
        let large = Color.clear
            .frame(width: 120, height: 60)
            .cfTapTarget()
            .fixedSize()
        let measured = try await measureTapTargets(large)
        #expect(measured.regions == [CGSize(width: 120, height: 60)])
    }

    @Test("the glyph is not scaled: the content keeps its own frame inside the region")
    func theGlyphKeepsItsSize() async throws {
        let content = Color.clear.frame(width: 10, height: 18)
        let bare = try await measureTapTargets(content.fixedSize())
        let wrapped = try await measureTapTargets(
            content.cfTapTarget().fixedSize()
        )
        #expect(bare.fitting == CGSize(width: 10, height: 18))
        #expect(wrapped.regions == [CGSize(width: 44, height: 44)])
    }
}
#endif
