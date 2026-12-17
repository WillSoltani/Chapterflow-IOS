import SwiftUI
import Testing
@testable import DesignSystemSnapshotSupport

/// The other-build allowance is for a small pixel mismatch only, and never applies
/// on the build that recorded the reference.
@MainActor
@Suite("A system-drawn snapshot on another macOS build")
struct SystemDrawnSnapshotTests {

    private func mismatch(ratio: Double = 0.06) -> CFSnapshotFailure {
        .mismatch(
            CFSnapshotDiffReport(
                name: "panel", changedPixels: Int(ratio * 100), totalPixels: 100, ratio: ratio, tolerance: 0.05,
                changedRegion: .zero, actualPath: "actual", expectedPath: "expected", diffPath: nil
            )
        )
    }

    @Test("a mismatch on the recording build still fails")
    func recordingBuildStaysStrict() {
        #expect(throws: CFSnapshotFailure.self) {
            try systemDrawnSnapshotOutcome(recordedOSVersion: "A", currentOSVersion: "A") { throw mismatch() }
        }
    }

    @Test("a mismatch on another build is uncovered and names both builds")
    func otherBuildIsUncovered() throws {
        let outcome = try systemDrawnSnapshotOutcome(recordedOSVersion: "A", currentOSVersion: "B") { throw mismatch() }
        guard case .uncovered(let reason) = outcome else {
            Issue.record("expected an uncovered reference, got \(outcome)")
            return
        }
        #expect(reason.contains("'A'") && reason.contains("'B'") && reason.contains("6.000%"))
    }

    @Test("a mismatch beyond twice the tolerance fails on every build")
    func largeMismatchStaysStrict() {
        #expect(throws: CFSnapshotFailure.self) {
            try systemDrawnSnapshotOutcome(recordedOSVersion: "A", currentOSVersion: "B") { throw mismatch(ratio: 0.11) }
        }
    }

    @Test("a missing reference fails on every build")
    func missingReferenceStaysStrict() {
        #expect(throws: CFSnapshotFailure.self) {
            try systemDrawnSnapshotOutcome(recordedOSVersion: "A", currentOSVersion: "B") {
                throw CFSnapshotFailure.missingReference(name: "panel", expectedPath: "expected")
            }
        }
    }

    @Test("a match on another build is a match")
    func matchIsAMatch() throws {
        #expect(try systemDrawnSnapshotOutcome(recordedOSVersion: "A", currentOSVersion: "B") {} == .matched)
    }
}
