// CFSnapshotRunner — the deterministic, fail-closed snapshot harness shared by
// the DesignSystem gallery lane and the feature-package state lanes.
//
// Why this target exists
// ----------------------
// Several packages ship *designed states* whose whole job is to not look like
// each other: "no cards due" vs "we could not load your cards",
// "empty because you blocked everyone" vs "no partners yet", queued vs
// confirmed, offline vs error. A model-level assertion can prove the model is
// in the right case; it cannot prove the two cases reach the user's eye as two
// different things. That is the only thing this harness is for.
//
// Three rules it enforces, in order of importance:
//
// 1. **Fail closed.** A missing reference is a FAILURE outside record mode.
//    The previous helper recorded a missing reference and returned success
//    (CF2-010), so a state with no reference at all reported as covered. The
//    same rule binds the distinctness sweep: a render it cannot compare, or a
//    sweep of fewer than two states, throws rather than reaching the end having
//    compared nothing. An unanswerable question is never a pass here.
// 2. **Deterministic.** Fixed locale, fixed calendar, fixed time zone, fixed
//    layout direction, fixed colour scheme / Dynamic Type / Reduce Motion, a
//    fixed render scale, and no clock, network, or ambient environment read.
//    A lane that flakes gets disabled and then rots.
// 3. **Diagnosable.** A failure writes the actual image, the expected image,
//    and a red diff mask, and names the changed-pixel count and the bounding
//    box of the change — not "images differ".

import SwiftUI

// MARK: - Mode

/// Compare (the default, and the only mode a gate may run in) or record.
public enum CFSnapshotMode: String, Sendable {
    case compare
    case record

    /// Record mode is opt-in through `SNAPSHOT_RECORD=1` and nothing else.
    ///
    /// It is additionally refused when `CI` is set: a CI run that silently
    /// entered record mode would rewrite every reference and report green,
    /// which is the same false-success this harness exists to remove.
    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> CFSnapshotMode {
        guard environment["SNAPSHOT_RECORD"] == "1" else { return .compare }
        if let ci = environment["CI"], isTruthy(ci) {
            throw CFSnapshotFailure.recordModeForbiddenInCI
        }
        return .record
    }

    private static func isTruthy(_ value: String) -> Bool {
        switch value.lowercased() {
        case "", "0", "false", "no": false
        default: true
        }
    }
}

// MARK: - Variant

/// One fully-pinned rendering environment.
///
/// Everything that could vary between two runs of the same test is named here,
/// so a reference image is a function of the view alone.
///
/// **Reduce Motion is deliberately absent.** `EnvironmentValues`
/// `.accessibilityReduceMotion` is read-only on this SDK, so a variant claiming
/// to snapshot with Reduce Motion on would render with the *host machine's*
/// setting and label it whatever we liked — a value the harness never measured.
/// The motion policy is asserted where it is actually decided, against the
/// production seams (`Motion.resolved(_:reduceMotion:)` and
/// `CFInlineStateView.animatesStateChanges(reduceMotion:)`) in
/// `DesignSystemTests`, which is the right tool for a branch a still frame
/// cannot show anyway.
public struct CFSnapshotVariant: Sendable, Hashable {
    public let name: String
    public let colorScheme: ColorScheme
    public let dynamicTypeSize: DynamicTypeSize

    public init(
        name: String,
        colorScheme: ColorScheme,
        dynamicTypeSize: DynamicTypeSize = .large
    ) {
        self.name = name
        self.colorScheme = colorScheme
        self.dynamicTypeSize = dynamicTypeSize
    }

    public static let light = CFSnapshotVariant(name: "light", colorScheme: .light)
    public static let dark = CFSnapshotVariant(name: "dark", colorScheme: .dark)

    /// The largest accessibility text size. A state that is unreadable here is
    /// not a designed state.
    ///
    /// This is the environment ``CFSnapshotRunner/dynamicTypeOutcome(for:width:)``
    /// measures against, and it is the only use it currently has: as a *render*
    /// variant, both snapshot entry points refuse it on a host that does not
    /// scale text with Dynamic Type, which is every host these package tests
    /// run on today. It is not dead — it is the accessibility size the harness
    /// lays views out at — but no committed reference or distinction assertion
    /// can use it until this suite runs on an iOS host.
    public static let accessibilityXXXL = CFSnapshotVariant(
        name: "ax5",
        colorScheme: .light,
        dynamicTypeSize: .accessibility5
    )
}

extension View {
    /// Pins every ambient input a snapshot could otherwise inherit.
    @MainActor
    func cfSnapshotEnvironment(_ variant: CFSnapshotVariant) -> some View {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return self
            .environment(\.colorScheme, variant.colorScheme)
            .environment(\.dynamicTypeSize, variant.dynamicTypeSize)
            .environment(\.locale, Locale(identifier: "en_US_POSIX"))
            .environment(\.calendar, calendar)
            .environment(\.timeZone, TimeZone(secondsFromGMT: 0) ?? .gmt)
            .environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - Named case

/// A named state to render. The name is what a failure report says out loud,
/// so it must read as the fact the state claims ("queued", "confirmed").
public struct CFSnapshotCase {
    public let name: String
    let content: AnyView

    public init(_ name: String, @ViewBuilder content: () -> some View) {
        self.name = name
        self.content = AnyView(content())
    }
}

// MARK: - Runner

/// Renders SwiftUI views into pinned references and pinned distinctions.
///
/// The runner is intentionally *not* a global function: the reference
/// directory is resolved once from the calling test file, so each package owns
/// its own `__Snapshots__` folder and no test can write into another's.
@MainActor
public struct CFSnapshotRunner {

    /// Where committed references live.
    public let referenceDirectory: URL
    /// Where failure artifacts are written. Never read by the gate.
    public let failureDirectory: URL
    public let mode: CFSnapshotMode
    public let scale: CGFloat

    /// - Parameters:
    ///   - testFile: defaults to the calling test source file; the reference
    ///     folder is resolved next to it, which keeps references beside the
    ///     tests that own them on every checkout.
    ///   - mode: defaults to the environment, i.e. `.compare` unless a human
    ///     opted into recording.
    public init(
        testFile: String = #filePath,
        mode: CFSnapshotMode? = nil,
        scale: CGFloat = 2
    ) throws {
        let directory = URL(fileURLWithPath: testFile)
            .deletingLastPathComponent()
            .appendingPathComponent("__Snapshots__")
        self.referenceDirectory = directory
        self.failureDirectory = directory.appendingPathComponent("__Failures__")
        self.mode = try mode ?? CFSnapshotMode.fromEnvironment()
        self.scale = scale
    }

    // MARK: Reference comparison

    /// Renders `view` in `variant` and compares it against the committed
    /// reference, or records it when a human explicitly asked for that.
    ///
    /// - Throws: ``CFSnapshotFailure/missingReference(name:expectedPath:)``
    ///   when there is no reference. That is the point: a state nobody
    ///   recorded is a state nobody pinned.
    public func assertMatchesReference(
        _ view: some View,
        named name: String,
        variant: CFSnapshotVariant,
        size: CGSize,
        tolerance: Double = 0.01
    ) throws {
        // An accessibility-size reference on a host that ignores Dynamic Type
        // would be a standard render filed under an accessibility name — and
        // once committed, a permanently green lie. Refuse before rendering.
        if variant.dynamicTypeSize.isAccessibilitySize, !Self.hostAppliesDynamicType {
            throw CFSnapshotFailure.accessibilitySizeUnavailable(
                name: name,
                variant: variant.name
            )
        }
        try assertMatchesReference(
            view.cfSnapshotEnvironment(variant),
            fileNamed: "\(name)-\(variant.name)",
            size: size,
            tolerance: tolerance
        )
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
        guard let rendered = CFSnapshotRaster.render(view, size: size, scale: scale) else {
            throw CFSnapshotFailure.renderFailed(name: fileName)
        }
        guard let png = rendered.png else {
            // Platforms without a bitmap back end still prove the view renders;
            // they cannot prove what it looks like, and they do not claim to.
            return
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
            return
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
        if png == referenceData { return }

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
        try verifyRecordingHost(referenceName: fileName)

        let comparison = CFSnapshotRaster.compare(raster, referenceRaster)
        guard comparison.ratio > tolerance else { return }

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

    // MARK: Distinction

    /// Asserts every pair of `cases` reaches the eye as a different picture.
    ///
    /// This is the assertion a model test cannot make. It needs no committed
    /// reference, so it cannot drift with an OS point release — it compares the
    /// states against *each other*, in the same run, in the same environment.
    ///
    /// It is `async` on purpose. Rasterising is main-actor work, and a suite
    /// that renders a dozen states back to back holds the main actor for
    /// seconds — long enough to time out unrelated `@MainActor` tests that poll
    /// for a model to settle. Yielding between renders keeps this lane from
    /// making its neighbours flaky, which is the fastest way for a snapshot
    /// lane to get switched off.
    ///
    /// - Throws: ``CFSnapshotFailure/tooFewCasesToCompare(names:)`` when fewer
    ///   than two states are handed in, and
    ///   ``CFSnapshotFailure/renderFailed(name:)`` when a state renders into
    ///   something this harness cannot compare. Both are "no pair was
    ///   compared", and this method must never report success for that — rule
    ///   one of this harness is that an unanswerable question is not a pass.
    public func assertRendersDistinctly(
        _ cases: [CFSnapshotCase],
        variant: CFSnapshotVariant,
        size: CGSize,
        minimumDivergence: Double = 0.01
    ) async throws {
        if variant.dynamicTypeSize.isAccessibilitySize, !Self.hostAppliesDynamicType {
            throw CFSnapshotFailure.accessibilitySizeUnavailable(
                name: cases.map(\.name).joined(separator: "/"),
                variant: variant.name
            )
        }
        guard cases.count >= 2 else {
            // Distinctness is a statement about a pair. One state (or none)
            // produces zero comparisons, and zero comparisons passing is the
            // same green-over-nothing this type exists to remove.
            throw CFSnapshotFailure.tooFewCasesToCompare(names: cases.map(\.name))
        }
        var rendered: [CFRenderedCase] = []
        for snapshotCase in cases {
            await Task.yield()
            guard let output = CFSnapshotRaster.render(
                snapshotCase.content.cfSnapshotEnvironment(variant),
                size: size,
                scale: scale
            ) else {
                throw CFSnapshotFailure.renderFailed(name: "\(snapshotCase.name)-\(variant.name)")
            }
            guard let renderedCase = try Self.comparableCase(
                named: snapshotCase.name,
                variantName: variant.name,
                png: output.png,
                raster: output.raster
            ) else {
                // No bitmap back end on this platform: nothing was compared, so
                // say that out loud rather than let the caller's test name
                // ("… render as four different pictures") stand as the finding.
                print("""
                    [snapshot] this platform has no bitmap back end, so \
                    \(cases.map(\.name).joined(separator: ", ")) were rendered but NOT \
                    compared in variant '\(variant.name)'. Nothing here proves they differ.
                    """)
                return
            }
            rendered.append(renderedCase)
        }

        for i in rendered.indices {
            for j in rendered.indices where j > i {
                // Pixel comparison is pure arithmetic over two `Sendable`
                // rasters and has no business on the main actor. Leaving it
                // there is what makes a snapshot suite starve every other
                // `@MainActor` test in the package.
                let left = rendered[i].raster
                let right = rendered[j].raster
                let comparison = await Task.detached(priority: .utility) {
                    CFSnapshotRaster.compare(left, right)
                }.value
                guard comparison.ratio <= minimumDivergence else { continue }
                let artifacts = try writeAlikeArtifacts(
                    variant: variant,
                    first: rendered[i],
                    second: rendered[j]
                )
                throw CFSnapshotFailure.statesRenderAlike(
                    first: "\(rendered[i].name)-\(variant.name)",
                    second: "\(rendered[j].name)-\(variant.name)",
                    divergence: comparison.ratio,
                    minimum: minimumDivergence,
                    artifacts: artifacts
                )
            }
        }
    }

    /// Turns one render into the case a distinctness sweep can compare — or
    /// refuses to.
    ///
    /// Three answers, kept apart on purpose, because collapsing any two of them
    /// into a silent `return` is how a sweep reports success having compared
    /// nothing:
    ///
    /// - a `CFRenderedCase`: comparable, get on with it;
    /// - `nil`: **this platform has no bitmap back end at all**. That is the one
    ///   documented skip, it is a property of the host rather than of the view
    ///   (`CFSnapshotRaster.render` returns a nil `png` only from its
    ///   no-back-end branch, never from AppKit or UIKit), and it is the same
    ///   skip ``assertMatchesReference(_:fileNamed:size:tolerance:)`` takes for
    ///   the same reason;
    /// - a throw: a PNG arrived but no readable raster came with it, so this
    ///   state cannot be compared to anything. `NSBitmapImageRep.cgImage` and
    ///   `CFSnapshotRaster.canonicalRaster(from:)` are both Optional-returning
    ///   and neither is guaranteed. "I could not look at this picture" must not
    ///   reach the reader as "these states are distinct".
    static func comparableCase(
        named name: String,
        variantName: String,
        png: Data?,
        raster: CFSnapshotRaster?
    ) throws -> CFRenderedCase? {
        guard let png else { return nil }
        guard let raster else {
            throw CFSnapshotFailure.renderFailed(name: "\(name)-\(variantName)")
        }
        return CFRenderedCase(name: name, png: png, raster: raster)
    }

    // MARK: Dynamic Type

    /// Whether this renderer applies Dynamic Type at all — **measured**, on the
    /// spot, by laying a relative-size text style out at `.large` and at
    /// `.accessibility5` and seeing whether it moved.
    ///
    /// It does not on a macOS host: macOS has no Dynamic Type, so
    /// `\.dynamicTypeSize` is inert there and every "accessibility5" render on
    /// that host is a standard-size render with an accessibility name on it.
    /// The harness measures this rather than assuming either answer, because
    /// assuming "yes" is how a lane ends up shipping fake AX5 evidence.
    public static var hostAppliesDynamicType: Bool {
        let probe = Text(verbatim: "Dynamic Type probe, long enough to wrap onto a second line")
        let base = CFSnapshotRaster.intrinsicHeight(
            probe.font(.body).cfSnapshotEnvironment(.light),
            width: 180
        )
        let accessibility = CFSnapshotRaster.intrinsicHeight(
            probe.font(.body).cfSnapshotEnvironment(.accessibilityXXXL),
            width: 180
        )
        return accessibility > base
    }

    /// What happened when the state was laid out at an accessibility text size.
    ///
    /// Returned rather than thrown so a caller can tell "this text refuses to
    /// scale" (a defect) apart from "this host cannot answer the question"
    /// (a lane limitation). Collapsing those two into one boolean is how an
    /// unanswerable question turns into a green tick.
    public func dynamicTypeOutcome(
        for view: some View,
        width: CGFloat
    ) async -> CFSnapshotDynamicTypeOutcome {
        guard Self.hostAppliesDynamicType else { return .hostDoesNotApplyDynamicType }
        await Task.yield()
        let base = CFSnapshotRaster.intrinsicHeight(
            view.cfSnapshotEnvironment(.light),
            width: width
        )
        await Task.yield()
        let accessibility = CFSnapshotRaster.intrinsicHeight(
            view.cfSnapshotEnvironment(.accessibilityXXXL),
            width: width
        )
        return accessibility > base
            ? .scaled(baseHeight: base, accessibilityHeight: accessibility)
            : .notScaled(baseHeight: base, accessibilityHeight: accessibility)
    }

    /// Measures every named state and classifies the sweep **as a whole**.
    ///
    /// Callers should prefer this to looping over ``dynamicTypeOutcome(for:width:)``
    /// themselves. The per-state outcome is easy to reduce to `!isDefect`, which
    /// is `true` both when a state grew and when the host never applied an
    /// accessibility size at all — the shape that let two suites report an
    /// accessibility pass while measuring nothing.
    /// ``CFSnapshotDynamicTypeEvidence`` keeps those apart and names the states
    /// involved, so a suite has to decide what to do about an unanswerable
    /// question instead of inheriting a green tick.
    public func dynamicTypeEvidence(
        for cases: [CFSnapshotCase],
        width: CGFloat
    ) async -> CFSnapshotDynamicTypeEvidence {
        var measurements: [CFSnapshotDynamicTypeMeasurement] = []
        for snapshotCase in cases {
            let outcome = await dynamicTypeOutcome(for: snapshotCase.content, width: width)
            measurements.append(
                CFSnapshotDynamicTypeMeasurement(name: snapshotCase.name, outcome: outcome)
            )
        }
        return CFSnapshotDynamicTypeEvidence(measurements)
    }

    // MARK: Artifacts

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

    private func writeAlikeArtifacts(
        variant: CFSnapshotVariant,
        first: CFRenderedCase,
        second: CFRenderedCase
    ) throws -> [String] {
        try FileManager.default.createDirectory(
            at: failureDirectory,
            withIntermediateDirectories: true
        )
        let firstURL = failureDirectory
            .appendingPathComponent("\(first.name)-\(variant.name)-ALIKE.png")
        let secondURL = failureDirectory
            .appendingPathComponent("\(second.name)-\(variant.name)-ALIKE.png")
        try first.png.write(to: firstURL)
        try second.png.write(to: secondURL)
        return [firstURL.path, secondURL.path]
    }
}
