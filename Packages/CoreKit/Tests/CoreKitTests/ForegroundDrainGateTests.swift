import Foundation
import Testing
@testable import CoreKit

// CL-077 (invariant 5). A foreground activation runs the refresh work, which
// drains the user's own queued writes, in Low Power Mode and with Background App
// Refresh off. Proactive processing stays suppressed under either condition.
// `BackgroundSyncCoordinator.swift` is iOS-only, so the gate lives in the
// platform-neutral `BackgroundWorkLanes` and this suite runs under `swift test`
// on macOS.

private actor RunCounter {
    private(set) var refreshRuns = 0
    private(set) var processingRuns = 0
    func refresh() { refreshRuns += 1 }
    func processing() { processingRuns += 1 }
}

private let restrictedConditions: [BackgroundWorkConditions] = [
    BackgroundWorkConditions(isLowPowerModeEnabled: true, isBackgroundRefreshDenied: false),
    BackgroundWorkConditions(isLowPowerModeEnabled: false, isBackgroundRefreshDenied: true),
    BackgroundWorkConditions(isLowPowerModeEnabled: true, isBackgroundRefreshDenied: true),
]

@MainActor
@Suite("Foreground drain gate")
struct ForegroundDrainGateTests {

    private static let unrestricted = BackgroundWorkConditions(
        isLowPowerModeEnabled: false, isBackgroundRefreshDenied: false
    )

    private func lanes(_ conditions: BackgroundWorkConditions, counter: RunCounter) -> BackgroundWorkLanes {
        BackgroundWorkLanes(
            conditions: { conditions },
            onRefreshWork: { await counter.refresh() },
            onProcessingWork: { await counter.processing() }
        )
    }

    @Test("a foreground activation runs the refresh work under Low Power Mode and with refresh denied", arguments: restrictedConditions)
    func foregroundRunsRefreshWorkUnderLowPowerAndRefreshDenied(conditions: BackgroundWorkConditions) async {
        let counter = RunCounter()
        let lanes = lanes(conditions, counter: counter)

        await lanes.startForegroundRefresh().value

        #expect(await counter.refreshRuns == 1)
        #expect(await counter.processingRuns == 0, "a foreground activation never starts prefetch")
    }

    @Test("proactive processing stays suppressed under Low Power Mode and with refresh denied", arguments: restrictedConditions)
    func processingStaysGatedUnderLowPower(conditions: BackgroundWorkConditions) async {
        let counter = RunCounter()
        let lanes = lanes(conditions, counter: counter)

        #expect(lanes.startProcessing() == nil)
        await lanes.cancelActiveWork()

        #expect(await counter.processingRuns == 0)
        #expect(lanes.activeWorkCount == 0)
    }

    @Test("with no restriction processing runs, so the gate is not simply closed")
    func processingRunsWhenPermitted() async {
        let counter = RunCounter()
        let lanes = lanes(Self.unrestricted, counter: counter)

        await lanes.startProcessing()?.value

        #expect(await counter.processingRuns == 1)
    }

    @Test("the gate reads the conditions at each decision, not once")
    func conditionsAreReadWhenDeciding() async {
        var current = Self.unrestricted
        let lanes = BackgroundWorkLanes(
            conditions: { current },
            onRefreshWork: {},
            onProcessingWork: {}
        )
        #expect(lanes.permitsProactiveWork)

        current.isLowPowerModeEnabled = true

        #expect(!lanes.permitsProactiveWork)
    }

    @Test("back-to-back foreground activations coalesce: the second replaces the first")
    func foregroundRefreshCoalesces() async {
        let counter = RunCounter()
        let lanes = BackgroundWorkLanes(
            conditions: { Self.unrestricted },
            onRefreshWork: {
                try? await Task.sleep(for: .milliseconds(40))
                if !Task.isCancelled { await counter.refresh() }
            },
            onProcessingWork: {}
        )

        let first = lanes.startForegroundRefresh()
        let second = lanes.startForegroundRefresh()
        await first.value
        await second.value

        #expect(await counter.refreshRuns == 1)
        #expect(lanes.activeWorkCount == 0)
    }

    @Test("cancelActiveWork cancels and joins both lanes, and repeating it is harmless")
    func cancelJoinsBothLanes() async {
        let lanes = BackgroundWorkLanes(
            conditions: { Self.unrestricted },
            onRefreshWork: { try? await Task.sleep(for: .seconds(60)) },
            onProcessingWork: { try? await Task.sleep(for: .seconds(60)) }
        )
        lanes.startForegroundRefresh()
        lanes.startProcessing()
        #expect(lanes.activeWorkCount == 2)

        await lanes.cancelActiveWork()
        await lanes.cancelActiveWork()

        #expect(lanes.activeWorkCount == 0)
    }

    @Test("the iOS coordinator's foreground trigger consults no gate")
    func coordinatorForegroundTriggerIsUngated() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appending(path: "Sources/CoreKit/BackgroundSync/BackgroundSyncCoordinator.swift"),
            encoding: .utf8
        )
        let start = try #require(source.range(of: "public func triggerForegroundSync()"))
        let end = try #require(source.range(of: "public func cancelActiveWork()", range: start.upperBound..<source.endIndex))
        let body = source[start.upperBound..<end.lowerBound]
        #expect(body.contains("lanes.startForegroundRefresh()"))
        #expect(!body.contains("permitsProactiveWork"))
        #expect(!body.contains("guard"))
    }
}
