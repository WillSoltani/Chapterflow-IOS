// CFSnapshotReference — comparing a render against its committed reference,
// and the one condition under which that comparison cannot be made at all.
//
// Split out of `CFSnapshotRunner.swift` so neither file grows past the 600-line
// bound; the runner keeps the distinctness sweep and the Dynamic Type
// measurement, this file keeps everything about committed PNGs.
//
// Two entry points, and the difference between them is the whole point of the
// file:
//
//   * `assertMatchesReference` — strict. A host that does not paint from the
//     recorded palette is a hard failure. This is right for a suite that only
//     ever runs on the recording host, because there the condition cannot
//     legitimately arise: it means somebody changed the runner image without
//     re-recording, and silence would be worse than red.
//   * `referenceEvidence` — returns the verdict instead of throwing it, so a
//     suite that a *second* runner image reaches can tell "the picture changed"
//     (a defect) apart from "this host cannot be asked" (a lane limitation) and
//     report each as itself. Exactly the split
//     ``CFSnapshotRunner/dynamicTypeOutcome(for:width:)`` already makes for
//     Dynamic Type, for the same reason: collapsing the two is how an
//     unanswerable question turns into a green tick — or, in the direction this
//     lane failed, how a lane that can never be green gets its reference
//     coverage quietly deleted by whoever gets tired of the red.
//
// `.github/workflows/contract-drift.yml` runs
// `swift test --package-path Packages/SocialFeature` on macos-15, unfiltered,
// while `pr.yml` and `pr-v2.yml` run every package on macos-26. The references
// in `Packages/SocialFeature` were recorded on macos-26 (their
// `__Snapshots__/recording-host.json` says so), so on macos-15 the strict form
// has no green path at all if that OS moved any of the nine AppKit colours the
// tokens alias. `SafetyStateSnapshotTests` therefore uses the evidence form: on
// the recording host it is the same strict gate it always was, and on a
// repainted host it records a known issue naming the moved colours instead of
// accusing the design of a change it did not make.

import SwiftUI

/// The internal verdict of one reference comparison. Public callers see either
/// a throw (``CFSnapshotRunner/assertMatchesReference(_:named:variant:size:tolerance:)``)
/// or a ``CFSnapshotReferenceEvidence`` — this type is what keeps those two
/// spellings of the same comparison from drifting apart.
enum CFReferenceComparison {
    /// Compared, and within tolerance.
    case matched
    /// `SNAPSHOT_RECORD=1`: the reference was written, nothing was compared.
    case recorded
    /// This platform has no bitmap back end. The render happened (which is the
    /// part that can crash); no pixels exist to compare.
    case notComparable
    /// The pixels differ, and so do the palettes, so the difference measures
    /// the OS rather than the design. Carries the fully-diagnosed failure so
    /// the strict form can throw exactly what it always threw.
    case hostPaletteMoved(CFSnapshotFailure)
}

extension CFSnapshotRunner {

    // MARK: - Strict form

    /// Renders `view` in `variant` and compares it against the committed
    /// reference, or records it when a human explicitly asked for that.
    ///
    /// - Throws: ``CFSnapshotFailure/missingReference(name:expectedPath:)``
    ///   when there is no reference. That is the point: a state nobody
    ///   recorded is a state nobody pinned. Also
    ///   ``CFSnapshotFailure/recordingHostMismatch(name:path:recorded:measured:differences:)``
    ///   when this host paints from a different palette — use
    ///   ``referenceEvidence(_:named:variant:size:tolerance:)`` instead if the
    ///   suite is reached by a lane where that is expected rather than wrong.
    public func assertMatchesReference(
        _ view: some View,
        named name: String,
        variant: CFSnapshotVariant,
        size: CGSize,
        tolerance: Double = 0.01
    ) throws {
        let comparison = try compareToReference(
            view,
            named: name,
            variant: variant,
            size: size,
            tolerance: tolerance
        )
        if case .hostPaletteMoved(let failure) = comparison { throw failure }
    }

    /// Reference comparison for a view that pins its own environment.
    ///
    /// The variant-free form exists for the DesignSystem gallery references,
    /// which were recorded before this harness and must keep rendering through
    /// exactly the environment their tests set. New callers should prefer the
    /// variant form, which pins locale, calendar, time zone, and direction too.
    public func assertMatchesReference(
        _ view: some View,
        fileNamed fileName: String,
        size: CGSize,
        tolerance: Double = 0.01
    ) throws {
        let comparison = try compareToReference(
            view,
            fileNamed: fileName,
            size: size,
            tolerance: tolerance
        )
        if case .hostPaletteMoved(let failure) = comparison { throw failure }
    }

    // MARK: - Evidence form

    /// The same comparison, with the host limitation returned rather than
    /// thrown.
    ///
    /// Everything that is a statement about the *view* still throws: a missing
    /// reference, an unreadable one, a render that produced nothing, and a
    /// picture that changed beyond tolerance while both hosts painted from the
    /// same palette. The only outcome handed back is the one that is a
    /// statement about the *host*, because that is the one a suite has to
    /// decide what to do about.
    public func referenceEvidence(
        _ view: some View,
        named name: String,
        variant: CFSnapshotVariant,
        size: CGSize,
        tolerance: Double = 0.01
    ) throws -> CFSnapshotReferenceEvidence {
        let fileName = "\(name)-\(variant.name)"
        let comparison = try compareToReference(
            view,
            named: name,
            variant: variant,
            size: size,
            tolerance: tolerance
        )
        switch comparison {
        case .matched:
            return .matchedReference(name: fileName)
        case .recorded:
            return .recorded(name: fileName)
        case .notComparable:
            return .unanswerableOnThisHost(
                name: fileName,
                differences: ["this platform has no bitmap back end"],
                detail: "Nothing was rasterised, so nothing was compared."
            )
        case .hostPaletteMoved(let failure):
            guard case .recordingHostMismatch(_, _, _, _, let differences) = failure else {
                // Unreachable by construction, and rethrown rather than mapped:
                // a verdict this file did not build must never be laundered
                // into "the host could not answer".
                throw failure
            }
            return .unanswerableOnThisHost(
                name: fileName,
                differences: differences,
                detail: String(describing: failure)
            )
        }
    }

    // MARK: - The one comparison both forms use

    private func compareToReference(
        _ view: some View,
        named name: String,
        variant: CFSnapshotVariant,
        size: CGSize,
        tolerance: Double
    ) throws -> CFReferenceComparison {
        // An accessibility-size reference on a host that ignores Dynamic Type
        // would be a standard render filed under an accessibility name — and
        // once committed, a permanently green lie. Refuse before rendering.
        if variant.dynamicTypeSize.isAccessibilitySize, !Self.hostAppliesDynamicType {
            throw CFSnapshotFailure.accessibilitySizeUnavailable(
                name: name,
                variant: variant.name
            )
        }
        return try compareToReference(
            view.cfSnapshotEnvironment(variant),
            fileNamed: "\(name)-\(variant.name)",
            size: size,
            tolerance: tolerance
        )
    }

    private func compareToReference(
        _ view: some View,
        fileNamed fileName: String,
        size: CGSize,
        tolerance: Double
    ) throws -> CFReferenceComparison {
        guard let rendered = CFSnapshotRaster.render(view, size: size, scale: scale) else {
            throw CFSnapshotFailure.renderFailed(name: fileName)
        }
        guard let png = rendered.png else {
            // Platforms without a bitmap back end still prove the view renders;
            // they cannot prove what it looks like, and they do not claim to.
            return .notComparable
        }

        let referenceURL = referenceDirectory.appendingPathComponent("\(fileName).png")

        if mode == .record {
            try FileManager.default.createDirectory(
                at: referenceDirectory,
                withIntermediateDirectories: true
            )
            try png.write(to: referenceURL)
            // The palette that drew it travels with it. A PNG whose host is not
            // written down cannot later be told apart from a different macOS
            // drawing the same design.
            try Self.hostFingerprint.encoded().write(to: recordingHostURL)
            print("[snapshot] recorded \(referenceURL.path) — commit this file")
            print("[snapshot] recorded \(recordingHostURL.path) — commit this file too")
            return .recorded
        }

        guard FileManager.default.fileExists(atPath: referenceURL.path) else {
            throw CFSnapshotFailure.missingReference(
                name: fileName,
                expectedPath: referenceURL.path
            )
        }
        guard let referenceData = try? Data(contentsOf: referenceURL) else {
            throw CFSnapshotFailure.unreadableReference(
                name: fileName,
                path: referenceURL.path
            )
        }
        // Byte-identical is the overwhelmingly common case; decoding and walking
        // several million pixels to confirm it costs seconds per reference and
        // buys nothing.
        if png == referenceData { return .matched }

        guard let raster = rendered.raster else {
            throw CFSnapshotFailure.renderFailed(name: fileName)
        }
        guard let referenceRaster = CFSnapshotRaster.raster(fromPNG: referenceData) else {
            throw CFSnapshotFailure.unreadableReference(
                name: fileName,
                path: referenceURL.path
            )
        }

        // The pixels differ. Before that is reported as a change in the design,
        // establish that both pictures were painted from the same palette —
        // otherwise the number in the report is a property of the OS.
        if let moved = try recordingHostDifference(referenceName: fileName) {
            return .hostPaletteMoved(moved)
        }

        let comparison = CFSnapshotRaster.compare(raster, referenceRaster)
        guard comparison.ratio > tolerance else { return .matched }

        let artifacts = try writeFailureArtifacts(
            name: fileName,
            actual: png,
            expected: referenceData,
            diff: CFSnapshotRaster.diffMaskPNG(raster, referenceRaster)
        )
        throw CFSnapshotFailure.mismatch(
            CFSnapshotDiffReport(
                name: fileName,
                changedPixels: comparison.changedPixels,
                totalPixels: comparison.totalPixels,
                ratio: comparison.ratio,
                tolerance: tolerance,
                changedRegion: comparison.changedRegion,
                actualPath: artifacts.actual,
                expectedPath: artifacts.expected,
                diffPath: artifacts.diff
            )
        )
    }

    // MARK: - Artifacts

    private func writeFailureArtifacts(
        name: String,
        actual: Data,
        expected: Data,
        diff: Data?
    ) throws -> CFFailureArtifacts {
        try FileManager.default.createDirectory(
            at: failureDirectory,
            withIntermediateDirectories: true
        )
        let actualURL = failureDirectory.appendingPathComponent("\(name)-ACTUAL.png")
        let expectedURL = failureDirectory.appendingPathComponent("\(name)-EXPECTED.png")
        try actual.write(to: actualURL)
        try expected.write(to: expectedURL)
        var diffPath: String?
        if let diff {
            let diffURL = failureDirectory.appendingPathComponent("\(name)-DIFF.png")
            try diff.write(to: diffURL)
            diffPath = diffURL.path
        }
        return CFFailureArtifacts(
            actual: actualURL.path,
            expected: expectedURL.path,
            diff: diffPath
        )
    }
}
