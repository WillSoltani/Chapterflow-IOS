// A committed reference is a picture of a HOST. These tests pin that it says
// which one, and that a different one is refused rather than blamed on the
// design.
//
// The lane that made this checkable rather than theoretical:
// `.github/workflows/contract-drift.yml` runs `swift test` for
// `Packages/SocialFeature` — committed references and all — on `macos-15`,
// while `pr.yml` and `pr-v2.yml` run every package on `macos-26`. AppKit's
// system colours move across a macOS major: `NSColor.windowBackgroundColor`
// under `.aqua` is a measured 255,255,255 on the recording host, and what it is
// on macOS 15 is not something this checkout can measure — which is why the
// guard compares two measurements rather than a table of expected values. Two
// backgrounds are ~96 % of `safety-delivery-stack-light.png`, so against a 2 %
// tolerance any move there is a hard failure reading "does not match its committed
// reference" — a sentence that sends a reviewer hunting a regression that does
// not exist, on the one axis docs/VISUAL-QA.md §3b says these images never
// carried.
//
// Every test here runs against a throwaway reference directory, so nothing can
// create, overwrite, or depend on a committed reference.

import Foundation
import SwiftUI
import Testing
@testable import DesignSystemSnapshotSupport

@MainActor
@Suite("A reference names the host that drew it")
struct SnapshotHostGuardTests {

    private let size = CGSize(width: 40, height: 40)

    /// A private reference root, removed when the body returns.
    private func withScratchRoot<T>(_ body: (URL) async throws -> T) async rethrows -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-snapshot-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }

    private func runner(mode: CFSnapshotMode, root: URL) throws -> CFSnapshotRunner {
        try CFSnapshotRunner(
            testFile: root.appendingPathComponent("Harness.swift").path,
            mode: mode
        )
    }

    /// Without the guard this test fails with "does not match its committed
    /// reference" — the exact accusation the guard exists to replace.
    @Test("A host with a different palette is refused instead of reported as a restyle")
    func foreignHostIsRefusedRatherThanBlamedOnTheDesign() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "stack",
                variant: .light,
                size: size
            )

            // Repaint one system colour, exactly as a macOS major does.
            let record = try runner(mode: .compare, root: root).recordingHostURL
            let recorded = try #require(
                CFSnapshotHostFingerprint.decoded(from: try Data(contentsOf: record))
            )
            let repaintedKey = try #require(recorded.palette.keys.sorted().first)
            var repainted = recorded.palette
            repainted[repaintedKey] = "236,236,236,1.000"
            try CFSnapshotHostFingerprint(
                platform: recorded.platform,
                osVersion: "Version 15.7.0 (Build 24G000)",
                palette: repainted
            ).encoded().write(to: record)

            var reported: String?
            do {
                // A different view, so the bytes genuinely differ and the
                // comparison is reached at all.
                try runner(mode: .compare, root: root).assertMatchesReference(
                    Color.white,
                    named: "stack",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }

            let message = try #require(reported, "a foreign palette must fail the gate")
            #expect(
                message.contains("does not paint from the palette"),
                "the failure must name the host, not accuse the design"
            )
            #expect(message.contains(repaintedKey), "the differing colour must be named")
            #expect(message.contains("236,236,236,1.000"))
            #expect(message.contains("15.7.0"), "the recorded host must be identified")
            #expect(
                message.contains("Raising the tolerance is not the fix"),
                "the one wrong fix must be closed off in the message"
            )
        }
    }

    /// The other half of the same fact, and the reason `referenceEvidence`
    /// exists: `contract-drift.yml` runs `Packages/SocialFeature` on macos-15
    /// while its references were recorded on macos-26, so the strict form above
    /// gives that lane no green path at all. A lane that can never be green does
    /// not get fixed — it gets its reference coverage deleted. So the same
    /// condition is *returned* here, naming the moved colour, for a suite to
    /// report as the known limitation it is.
    @Test("A foreign palette is returned as unanswerable, so the second lane has a green path")
    func foreignHostIsUnanswerableRatherThanUnrunnable() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "stack",
                variant: .light,
                size: size
            )
            let record = try runner(mode: .compare, root: root).recordingHostURL
            let recorded = try #require(
                CFSnapshotHostFingerprint.decoded(from: try Data(contentsOf: record))
            )
            let repaintedKey = try #require(recorded.palette.keys.sorted().first)
            var repainted = recorded.palette
            repainted[repaintedKey] = "236,236,236,1.000"
            try CFSnapshotHostFingerprint(
                platform: recorded.platform,
                osVersion: "Version 15.7.0 (Build 24G000)",
                palette: repainted
            ).encoded().write(to: record)

            let evidence = try runner(mode: .compare, root: root).referenceEvidence(
                Color.white,
                named: "stack",
                variant: .light,
                size: size
            )
            guard case .unanswerableOnThisHost(let name, let differences, _) = evidence else {
                Issue.record("a repainted host must be unanswerable, not \(evidence)")
                return
            }
            #expect(name == "stack-light")
            #expect(differences.contains { $0.contains(repaintedKey) })
            #expect(!evidence.isEvidence, "an unanswerable question is never coverage")
            #expect(evidence.report.contains("UNCOVERED on this lane"))
        }
    }

    /// The evidence form must hand back *only* the statement about the host.
    /// A picture that changed while both hosts painted from the same palette is
    /// still a hard failure — otherwise this would be a tolerance raise wearing
    /// a different name.
    @Test("On the recording host, a changed picture still fails the evidence form")
    func changedPictureStillFailsTheEvidenceForm() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "stack",
                variant: .light,
                size: size
            )
            var reported: String?
            do {
                _ = try runner(mode: .compare, root: root).referenceEvidence(
                    Color.white,
                    named: "stack",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let message = try #require(reported, "a restyle on the recording host must fail")
            #expect(message.contains("does not match its committed reference"))
        }
    }

    /// …and so is a reference nobody recorded. `referenceEvidence` softens the
    /// host question only; every question about the view keeps throwing.
    @Test("A missing reference still fails the evidence form")
    func missingReferenceStillFailsTheEvidenceForm() async throws {
        try await withScratchRoot { root in
            var reported: String?
            do {
                _ = try runner(mode: .compare, root: root).referenceEvidence(
                    Color.white,
                    named: "never-recorded",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let message = try #require(reported, "a missing reference is a failure, not a skip")
            #expect(message.contains("no committed reference"))
        }
    }

    @Test("References that do not say which host drew them are refused")
    func unrecordedHostIsRefused() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "stack",
                variant: .light,
                size: size
            )
            let subject = try runner(mode: .compare, root: root)
            try FileManager.default.removeItem(at: subject.recordingHostURL)

            var reported: String?
            do {
                try subject.assertMatchesReference(
                    Color.white,
                    named: "stack",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let message = try #require(reported, "an unattributed reference must fail")
            #expect(message.contains("do not say which host drew them"))
            #expect(message.contains(CFSnapshotHostFingerprint.fileName))
        }
    }

    @Test("Record mode writes the palette that drew the reference")
    func recordModeWritesTheHostRecord() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .record, root: root)
            try subject.assertMatchesReference(
                Color.black,
                named: "stack",
                variant: .light,
                size: size
            )
            let data = try Data(contentsOf: subject.recordingHostURL)
            let recorded = try #require(CFSnapshotHostFingerprint.decoded(from: data))
            #expect(
                recorded.differences(from: CFSnapshotHostFingerprint.measured()).isEmpty,
                "the record must describe the host that just recorded"
            )
            #expect(
                !recorded.palette.isEmpty,
                "a record with no measured colours would compare equal to anything"
            )
        }
    }

    @Test("A fingerprint compares the palette, not the version string")
    func fingerprintComparesPaletteNotVersion() throws {
        let recorded = CFSnapshotHostFingerprint(
            platform: "macOS",
            osVersion: "Version 26.5.0",
            palette: ["aqua/windowBackgroundColor": "255,255,255,1.000"]
        )
        // Same palette, later point release: not a difference. An OS bump that
        // moved nothing must not fail a lane.
        #expect(
            CFSnapshotHostFingerprint(
                platform: "macOS",
                osVersion: "Version 26.6.0",
                palette: recorded.palette
            ).differences(from: recorded).isEmpty
        )
        // The shipped platform is a different picture even where the numbers
        // agree — that is the whole of docs/VISUAL-QA.md §3b.
        let foreign = CFSnapshotHostFingerprint(
            platform: "iOS",
            osVersion: "Version 26.5.0",
            palette: ["aqua/windowBackgroundColor": "236,236,236,1.000"]
        ).differences(from: recorded)
        #expect(foreign.count == 2)
        #expect(foreign.contains { $0.contains("platform") && $0.contains("iOS") })
        #expect(foreign.contains { $0.contains("236,236,236") && $0.contains("255,255,255") })
    }
}
