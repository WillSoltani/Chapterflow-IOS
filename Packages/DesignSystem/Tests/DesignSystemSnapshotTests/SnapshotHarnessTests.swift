// Tests for the snapshot harness itself.
//
// The harness is the thing every other snapshot lane trusts, so its own
// failure modes are asserted directly rather than inferred from a green
// feature lane. Each test here fails against the pre-fix behaviour:
//
// - `missingReferenceIsAFailure` is CF2-010's red proof. The old helper wrote
//   the reference and returned success.
// - `recordModeIsRefusedInCI` closes the follow-on hole: record mode in CI
//   would rewrite every reference and report green.
// - `identicalStatesFailDistinctness` is the assertion no model test can make.
// - `unmeasurableSweepIsNotEvidence` pins the trap that made two feature suites
//   green while measuring nothing: `!outcome.isDefect` is true for a state that
//   grew AND for a host that never applied an accessibility size.
// - `unreadableRasterIsAFailure` and `tooFewCasesIsNotAPass` pin the two ways
//   `assertRendersDistinctly` used to reach the end having compared zero pairs
//   and report success anyway.
//
// Every test runs against a throwaway reference directory, so nothing here can
// create, overwrite, or depend on a committed reference.

import Foundation
import SwiftUI
import Testing
@testable import DesignSystemSnapshotSupport

@MainActor
@Suite("Snapshot harness fails closed")
struct SnapshotHarnessTests {

    private let size = CGSize(width: 40, height: 40)

    // MARK: - Scratch reference directory

    /// A private reference root, removed when the body returns.
    private func withScratchRoot<T>(_ body: (URL) async throws -> T) async rethrows -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-snapshot-harness-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }

    private func runner(mode: CFSnapshotMode, root: URL) throws -> CFSnapshotRunner {
        // The runner resolves `__Snapshots__` next to the file it is handed, so
        // a synthetic path is all it takes to isolate a test.
        try CFSnapshotRunner(
            testFile: root.appendingPathComponent("Harness.swift").path,
            mode: mode
        )
    }

    // MARK: - CF2-010: a missing reference is a failure

    @Test("Comparing with no committed reference fails instead of recording one")
    func missingReferenceIsAFailure() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            var reported: String?
            do {
                try subject.assertMatchesReference(
                    Color.black,
                    named: "never-recorded",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }

            let message = try #require(reported, "a missing reference must fail the gate")
            #expect(message.contains("no committed reference"))
            // ...and it must not have quietly created one on the way out.
            let written = subject.referenceDirectory
                .appendingPathComponent("never-recorded-light.png")
            #expect(
                !FileManager.default.fileExists(atPath: written.path),
                "compare mode must never write a reference"
            )
        }
    }

    @Test("Record mode writes a reference that a later comparison accepts")
    func recordModeRecordsAndThenMatches() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "recorded",
                variant: .light,
                size: size
            )
            let reference = root
                .appendingPathComponent("__Snapshots__")
                .appendingPathComponent("recorded-light.png")
            #expect(FileManager.default.fileExists(atPath: reference.path))
            // ...and the palette that drew it, so a later run can tell a
            // repainted OS apart from a redesigned view.
            #expect(
                FileManager.default.fileExists(
                    atPath: root
                        .appendingPathComponent("__Snapshots__")
                        .appendingPathComponent(CFSnapshotHostFingerprint.fileName)
                        .path
                ),
                "a recorded reference must say which host drew it"
            )

            // Same view, compare mode: green, and no artifacts written.
            try runner(mode: .compare, root: root).assertMatchesReference(
                Color.black,
                named: "recorded",
                variant: .light,
                size: size
            )
        }
    }

    // MARK: - Diagnosable failure output

    @Test("A mismatch reports what changed and writes actual / expected / diff images")
    func mismatchIsDiagnosable() async throws {
        try await withScratchRoot { root in
            try runner(mode: .record, root: root).assertMatchesReference(
                Color.black,
                named: "shifted",
                variant: .light,
                size: size
            )

            let compare = try runner(mode: .compare, root: root)
            var reported: String?
            do {
                try compare.assertMatchesReference(
                    Color.white,
                    named: "shifted",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }

            let message = try #require(reported, "a changed render must fail")
            #expect(message.contains("does not match its committed reference"))
            #expect(message.contains("changed:"))
            #expect(message.contains("region:"))

            let failures = compare.failureDirectory
            for suffix in ["ACTUAL", "EXPECTED", "DIFF"] {
                let artifact = failures.appendingPathComponent("shifted-light-\(suffix).png")
                #expect(
                    FileManager.default.fileExists(atPath: artifact.path),
                    "a human needs the \(suffix) image, not just a percentage"
                )
                #expect(message.contains(artifact.path))
            }
        }
    }

    @Test("A reference that is not a readable image fails rather than being skipped")
    func corruptReferenceIsAFailure() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            try FileManager.default.createDirectory(
                at: subject.referenceDirectory,
                withIntermediateDirectories: true
            )
            try Data("not a png".utf8).write(
                to: subject.referenceDirectory.appendingPathComponent("corrupt-light.png")
            )

            var reported: String?
            do {
                try subject.assertMatchesReference(
                    Color.black,
                    named: "corrupt",
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let message = try #require(reported, "a corrupt reference must fail")
            #expect(message.contains("could not be read as an image"))
        }
    }

    // MARK: - Record mode is opt-in, and never in CI

    @Test("Record mode is opt-in and refused in CI")
    func recordModeIsRefusedInCI() throws {
        #expect(try CFSnapshotMode.fromEnvironment([:]) == .compare)
        #expect(try CFSnapshotMode.fromEnvironment(["SNAPSHOT_RECORD": "0"]) == .compare)
        #expect(try CFSnapshotMode.fromEnvironment(["SNAPSHOT_RECORD": "1"]) == .record)
        #expect(try CFSnapshotMode.fromEnvironment(["SNAPSHOT_RECORD": "1", "CI": "false"]) == .record)

        var reported: String?
        do {
            _ = try CFSnapshotMode.fromEnvironment(["SNAPSHOT_RECORD": "1", "CI": "true"])
        } catch {
            reported = String(describing: error)
        }
        let message = try #require(reported, "record mode in CI must be refused")
        #expect(message.contains("Recording in CI"))
    }

    // MARK: - Distinctness

    @Test("Two states that render identically fail the distinctness assertion")
    func identicalStatesFailDistinctness() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            var reported: String?
            do {
                try await subject.assertRendersDistinctly(
                    [
                        CFSnapshotCase("queued") { Color.black },
                        CFSnapshotCase("confirmed") { Color.black },
                    ],
                    variant: .light,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let message = try #require(reported, "identical renders must fail")
            #expect(message.contains("render alike"))
            #expect(message.contains("queued-light"))
            #expect(message.contains("confirmed-light"))
        }
    }

    @Test("Genuinely different states pass the distinctness assertion")
    func distinctStatesPass() async throws {
        try await withScratchRoot { root in
            try await runner(mode: .compare, root: root).assertRendersDistinctly(
                [
                    CFSnapshotCase("queued") { Color.black },
                    CFSnapshotCase("confirmed") { Color.white },
                ],
                variant: .light,
                size: size
            )
        }
    }

    // MARK: - A sweep that compared nothing is not a pass

    /// A render that produced a PNG but no readable raster is an *unanswerable*
    /// question: this state cannot be held up against any other. The sweep used
    /// to `return` here — leaving the caller's test ("queued, confirmed, failed
    /// and nothing-recorded render as four different pictures") printing a green
    /// tick over zero comparisons, on the safety surface, for exactly the
    /// confusion the suite exists to pin.
    @Test("A render with no readable raster fails the sweep instead of ending it")
    func unreadableRasterIsAFailure() throws {
        var reported: String?
        do {
            _ = try CFSnapshotRunner.comparableCase(
                named: "queued",
                variantName: "light",
                png: Data([0x89, 0x50, 0x4E, 0x47]),
                raster: nil
            )
        } catch {
            reported = String(describing: error)
        }
        let message = try #require(
            reported,
            "a state the harness cannot compare must fail, not silently end the sweep"
        )
        #expect(message.contains("queued-light"))
        #expect(message.contains("produced no image"))
    }

    /// The one skip that is allowed, and it is a property of the platform, not
    /// of the view: no bitmap back end at all means no PNG for *any* case.
    @Test("A platform with no bitmap back end is a skip, distinct from a comparison")
    func noBitmapBackEndIsASkipNotAVerdict() throws {
        #expect(
            try CFSnapshotRunner.comparableCase(
                named: "queued",
                variantName: "light",
                png: nil,
                raster: nil
            ) == nil
        )
        // ...and a raster is not enough on its own: without the PNG there is no
        // failure artifact to hand a human, which is rule three of the harness.
        #expect(
            try CFSnapshotRunner.comparableCase(
                named: "queued",
                variantName: "light",
                png: nil,
                raster: CFSnapshotRaster(width: 1, height: 1, pixels: [0, 0, 0, 255])
            ) == nil
        )
    }

    @Test("Distinctness over fewer than two states fails instead of passing vacuously")
    func tooFewCasesIsNotAPass() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            let sweeps: [[CFSnapshotCase]] = [
                [],
                [CFSnapshotCase("queued") { Color.black }],
            ]
            for cases in sweeps {
                var reported: String?
                do {
                    try await subject.assertRendersDistinctly(
                        cases,
                        variant: .light,
                        size: size
                    )
                } catch {
                    reported = String(describing: error)
                }
                let message = try #require(
                    reported,
                    "\(cases.count) state(s) produce zero comparisons; that is not distinctness"
                )
                #expect(message.contains("at least two states"))
            }
        }
    }

    // MARK: - Dynamic Type is measured, never assumed

    @Test("A host that ignores Dynamic Type reports that, instead of a verdict")
    func dynamicTypeOutcomeIsHonestAboutTheHost() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            let scalable = await subject.dynamicTypeOutcome(
                for: Text(verbatim: "Report saved and waiting to send").font(.body),
                width: 300
            )
            let pinned = await subject.dynamicTypeOutcome(
                for: Text(verbatim: "Report saved").font(.system(size: 13)),
                width: 300
            )

            if CFSnapshotRunner.hostAppliesDynamicType {
                // A host that answers must separate the two answers.
                #expect(scalable.isScaled, "relative text must grow at accessibility5")
                #expect(pinned.isDefect, "text pinned to a point size must be reported")
            } else {
                // A host that cannot answer must say so on BOTH, so nobody reads
                // a green run as accessibility evidence.
                #expect(scalable == .hostDoesNotApplyDynamicType)
                #expect(pinned == .hostDoesNotApplyDynamicType)
                #expect(!scalable.isScaled, "an unanswerable question is not a pass")
            }
        }
    }

    // MARK: - A sweep that measured nothing is not accessibility coverage

    @Test("A sweep on a host that cannot scale text reports no evidence, not a pass")
    func unmeasurableSweepIsNotEvidence() {
        let measurements = ["queued", "confirmed"].map {
            CFSnapshotDynamicTypeMeasurement(name: $0, outcome: .hostDoesNotApplyDynamicType)
        }
        let evidence = CFSnapshotDynamicTypeEvidence(measurements)

        #expect(evidence == .unmeasurableOnThisHost(states: ["queued", "confirmed"]))
        #expect(!evidence.isEvidence, "an unanswerable question is not accessibility coverage")
        #expect(evidence.report.contains("no accessibility evidence"))
        #expect(evidence.report.contains("queued"), "the report must name the uncovered states")

        // The predicate two feature suites asserted before this type existed.
        // It is TRUE for every one of these measurements — which is precisely
        // how they reported an accessibility pass having measured nothing.
        #expect(measurements.allSatisfy { !$0.outcome.isDefect })
    }

    @Test("A state that refuses to grow is a defect, and is named")
    func refusalToScaleIsADefect() {
        let evidence = CFSnapshotDynamicTypeEvidence([
            CFSnapshotDynamicTypeMeasurement(
                name: "queued",
                outcome: .scaled(baseHeight: 40, accessibilityHeight: 96)
            ),
            CFSnapshotDynamicTypeMeasurement(
                name: "confirmed",
                outcome: .notScaled(baseHeight: 40, accessibilityHeight: 40)
            ),
        ])

        #expect(evidence == .refusedToScale(states: ["confirmed"]))
        #expect(!evidence.isEvidence)
        #expect(evidence.report.contains("confirmed"))
    }

    @Test("A measured defect outranks an unmeasured neighbour")
    func defectIsNotHiddenBehindAnUnmeasuredState() {
        let evidence = CFSnapshotDynamicTypeEvidence([
            CFSnapshotDynamicTypeMeasurement(
                name: "failed",
                outcome: .notScaled(baseHeight: 40, accessibilityHeight: 40)
            ),
            CFSnapshotDynamicTypeMeasurement(
                name: "offline",
                outcome: .hostDoesNotApplyDynamicType
            ),
        ])
        #expect(evidence == .refusedToScale(states: ["failed"]))
    }

    @Test("A sweep over no states is not a pass")
    func emptySweepIsNotAPass() {
        let evidence = CFSnapshotDynamicTypeEvidence([])
        #expect(evidence == .nothingMeasured)
        #expect(!evidence.isEvidence)
    }

    @Test("Every state growing is the only shape that counts as evidence")
    func everyStateGrowingIsTheOnlyPass() {
        let evidence = CFSnapshotDynamicTypeEvidence([
            CFSnapshotDynamicTypeMeasurement(
                name: "queued",
                outcome: .scaled(baseHeight: 40, accessibilityHeight: 96)
            ),
        ])
        #expect(evidence == .scaledEverywhere)
        #expect(evidence.isEvidence)
    }

    @Test("A real sweep reports exactly what this host is able to measure")
    func realSweepMatchesHostCapability() async throws {
        try await withScratchRoot { root in
            let subject = try runner(mode: .compare, root: root)
            let evidence = await subject.dynamicTypeEvidence(
                for: [
                    CFSnapshotCase("relative-text") {
                        Text(verbatim: "Report saved and waiting to send").font(.body)
                    },
                ],
                width: 300
            )
            if CFSnapshotRunner.hostAppliesDynamicType {
                #expect(evidence == .scaledEverywhere)
            } else {
                #expect(evidence == .unmeasurableOnThisHost(states: ["relative-text"]))
                #expect(!evidence.isEvidence)
            }
        }
    }

    @Test("An accessibility-size reference is refused on a host that ignores Dynamic Type")
    func accessibilityReferenceIsRefusedWhenUnmeasurable() async throws {
        try await withScratchRoot { root in
            // Record mode, which is the *most* permissive mode there is: even
            // here the harness must not mint an image named for a text size it
            // did not render at.
            let subject = try runner(mode: .record, root: root)
            var reported: String?
            do {
                try subject.assertMatchesReference(
                    Text(verbatim: "All caught up").font(.body),
                    named: "caught-up",
                    variant: .accessibilityXXXL,
                    size: size
                )
            } catch {
                reported = String(describing: error)
            }
            let recorded = subject.referenceDirectory
                .appendingPathComponent("caught-up-ax5.png").path

            if CFSnapshotRunner.hostAppliesDynamicType {
                #expect(reported == nil, "a host that honours Dynamic Type may record AX5")
                #expect(FileManager.default.fileExists(atPath: recorded))
            } else {
                let message = try #require(reported, "a fake AX5 reference must be refused")
                #expect(message.contains("does not apply Dynamic Type"))
                #expect(
                    !FileManager.default.fileExists(atPath: recorded),
                    "nothing may be written under an accessibility name"
                )
            }
        }
    }
}
