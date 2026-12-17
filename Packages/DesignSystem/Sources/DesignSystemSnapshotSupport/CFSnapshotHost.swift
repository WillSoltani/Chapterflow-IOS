// CFSnapshotHost — which host a committed reference is a picture OF.
//
// Why this file exists
// --------------------
// A committed PNG in this repository is not a picture of the shipped app. It is
// a picture of the *rendering host* resolving the semantic colour tokens
// through the non-UIKit branch of `Color+CF.swift` (docs/VISUAL-QA.md §3b).
// That makes the host part of the reference's identity — and an identity nobody
// writes down is an identity nobody can check.
//
// It stopped being hypothetical the moment a second host ran these suites.
// `.github/workflows/pr.yml` and `.github/workflows/pr-v2.yml` run every
// package's `swift test` on `macos-26`, but
// `.github/workflows/contract-drift.yml` runs `swift test` for
// `Packages/Models`, `Packages/Networking` and `Packages/SocialFeature` on
// `macos-15`, unfiltered — which reaches `SafetyStateSnapshotTests` and its two
// committed references. AppKit's system colours are not the same across a macOS
// major. Measured: `NSColor.windowBackgroundColor` under `.aqua` resolves to
// 255,255,255 on the host that recorded these references, and that is the value
// they are painted with (`__Snapshots__/recording-host.json`). NOT measured
// here, and deliberately hard-coded nowhere in this file: what it resolves to
// on macOS 15 — this checkout has no macOS 15 host or SDK to ask, and a number
// nobody measured is exactly what this package exists to keep out of the
// repository. Hence the shape of the check below: it compares a palette
// measured on *this* host against one measured on the recording host, so it
// needs no per-OS table of expected values and cannot go stale when the next
// major ships. Two backgrounds are ~96% of `safety-delivery-stack-light.png`,
// so any move in that colour is not noise inside a 2% tolerance — it is a hard
// mismatch a reviewer would read as a design regression, on a lane where
// nothing about the design changed.
//
// So the palette is measured on the spot, recorded beside the references the
// same run produced, and checked before a pixel difference is reported as a
// design change. A foreign host is refused *by name*.
//
// What a suite does with that refusal is the suite's choice, and both choices
// are right somewhere (`CFSnapshotReference.swift`): a suite only the recording
// host runs throws, because there the condition means somebody swapped the
// runner image without re-recording; a suite a second runner image reaches
// records it as a known issue naming the moved colours, because a lane with no
// green path does not get fixed — it gets its reference coverage deleted.
//
// Raising the tolerance is never the fix either way: the tolerance is what makes
// the reference able to catch a lost retry button, and a tolerance wide enough
// to swallow a repainted background catches nothing at all.

import Foundation

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// The properties of a rendering host that a committed reference is a function
/// of — **measured**, never assumed, in the same spirit as
/// ``CFSnapshotRunner/hostAppliesDynamicType``.
public struct CFSnapshotHostFingerprint: Sendable, Codable {

    /// Which branch of the semantic colour tokens drew the reference: `macOS`
    /// (AppKit substitutions) or `iOS` (what users see). A reference recorded
    /// under one must never be compared under the other — that difference is
    /// the whole of docs/VISUAL-QA.md §3b.
    public let platform: String

    /// Diagnostic context for a human reading a failure. Deliberately **not**
    /// compared by ``differences(from:)``: an OS point release that leaves every
    /// colour where it was must not fail a lane, and one that moves a colour is
    /// caught by `palette` whatever the version string says.
    public let osVersion: String

    /// `appearance/systemColourName` → `"r,g,b,a"` in sRGB, 8-bit channels and
    /// 3-decimal alpha. These are the exact system colours the AppKit/UIKit
    /// branches of `Color+CF.swift` alias, i.e. the substrate every committed
    /// reference is painted with.
    public let palette: [String: String]

    /// The name of the record committed next to the references it describes.
    public static let fileName = "recording-host.json"

    public init(platform: String, osVersion: String, palette: [String: String]) {
        self.platform = platform
        self.osVersion = osVersion
        self.palette = palette
    }

    /// Everything that differs between this host and the recorded one, named
    /// one line at a time so a failure says *which* colour moved.
    ///
    /// Empty means the two hosts paint from the same palette, which is the only
    /// condition under which a pixel difference is evidence about the design.
    public func differences(from recorded: CFSnapshotHostFingerprint) -> [String] {
        var differences: [String] = []
        if platform != recorded.platform {
            differences.append(
                "platform: recorded '\(recorded.platform)', this host '\(platform)'"
            )
        }
        for key in Set(palette.keys).union(recorded.palette.keys).sorted() {
            let measured = palette[key] ?? "absent"
            let expected = recorded.palette[key] ?? "absent"
            guard measured != expected else { continue }
            differences.append("\(key): recorded \(expected), this host \(measured)")
        }
        return differences
    }

    /// Pretty-printed and key-sorted, so the committed file reviews as a diff of
    /// colours rather than a reshuffled blob.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self) + Data("\n".utf8)
    }

    public static func decoded(from data: Data) -> CFSnapshotHostFingerprint? {
        try? JSONDecoder().decode(CFSnapshotHostFingerprint.self, from: data)
    }

    // MARK: - Measurement

    /// Resolves this host's palette right now.
    @MainActor
    public static func measured() -> CFSnapshotHostFingerprint {
        CFSnapshotHostFingerprint(
            platform: platformName,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            palette: measuredPalette()
        )
    }

    private static func format(
        red: Double,
        green: Double,
        blue: Double,
        alpha: Double
    ) -> String {
        func channel(_ value: Double) -> Int { Int((value * 255).rounded()) }
        return String(
            format: "%d,%d,%d,%.3f",
            channel(red),
            channel(green),
            channel(blue),
            alpha
        )
    }

#if canImport(AppKit)

    private static let platformName = "macOS"

    /// The AppKit colours the `#else` branch of `Color+CF.swift` aliases. Built
    /// inside a function because `NSColor` is not `Sendable` and a static array
    /// of them would need a concurrency escape to exist.
    @MainActor
    private static func systemColors() -> [(name: String, color: NSColor)] {
        [
            ("labelColor", .labelColor),
            ("secondaryLabelColor", .secondaryLabelColor),
            ("tertiaryLabelColor", .tertiaryLabelColor),
            ("quaternaryLabelColor", .quaternaryLabelColor),
            ("windowBackgroundColor", .windowBackgroundColor),
            ("underPageBackgroundColor", .underPageBackgroundColor),
            ("controlBackgroundColor", .controlBackgroundColor),
            ("controlColor", .controlColor),
            ("separatorColor", .separatorColor),
        ]
    }

    @MainActor
    private static func measuredPalette() -> [String: String] {
        var palette: [String: String] = [:]
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: appearanceName) else {
                // An appearance this host cannot even construct is recorded as
                // that, rather than omitted — an absent key would compare equal
                // to an absent key on the next host and prove nothing.
                palette["\(appearanceName.rawValue)/*"] = "appearance-unavailable"
                continue
            }
            appearance.performAsCurrentDrawingAppearance {
                for (name, color) in systemColors() {
                    palette["\(appearanceName.rawValue)/\(name)"] = components(of: color)
                }
            }
        }
        return palette
    }

    private static func components(of color: NSColor) -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else { return "unresolvable" }
        return format(
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: srgb.alphaComponent
        )
    }

#elseif canImport(UIKit)

    private static let platformName = "iOS"

    @MainActor
    private static func systemColors() -> [(name: String, color: UIColor)] {
        [
            ("label", .label),
            ("secondaryLabel", .secondaryLabel),
            ("tertiaryLabel", .tertiaryLabel),
            ("quaternaryLabel", .quaternaryLabel),
            ("systemBackground", .systemBackground),
            ("secondarySystemBackground", .secondarySystemBackground),
            ("tertiarySystemBackground", .tertiarySystemBackground),
            ("systemGroupedBackground", .systemGroupedBackground),
            ("systemFill", .systemFill),
            ("secondarySystemFill", .secondarySystemFill),
            ("separator", .separator),
            ("opaqueSeparator", .opaqueSeparator),
        ]
    }

    @MainActor
    private static func measuredPalette() -> [String: String] {
        var palette: [String: String] = [:]
        for (styleName, style) in [
            ("light", UIUserInterfaceStyle.light),
            ("dark", UIUserInterfaceStyle.dark),
        ] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            for (name, color) in systemColors() {
                palette["\(styleName)/\(name)"] = components(
                    of: color.resolvedColor(with: traits)
                )
            }
        }
        return palette
    }

    private static func components(of color: UIColor) -> String {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return "unresolvable"
        }
        return format(red: red, green: green, blue: blue, alpha: alpha)
    }

#else

    private static let platformName = "unknown"

    /// No colour back end to measure. The empty palette is not a pass: the
    /// `platform` field alone already differs from every recorded reference, so
    /// a comparison here is refused rather than waved through.
    @MainActor
    private static func measuredPalette() -> [String: String] { [:] }

#endif
}

// MARK: - The runner's half

extension CFSnapshotRunner {

    /// This host's palette, measured once per process.
    ///
    /// Measured rather than derived from the OS version, for the same reason
    /// ``CFSnapshotRunner/hostAppliesDynamicType`` lays out a probe instead of
    /// checking `#if os(macOS)`: the question is what this renderer actually
    /// paints with, and the answer has to be a measurement or it is a guess
    /// wearing a fact's clothes.
    static let hostFingerprint = CFSnapshotHostFingerprint.measured()

    /// Where the palette that recorded this directory's references is committed.
    public var recordingHostURL: URL {
        referenceDirectory.appendingPathComponent(CFSnapshotHostFingerprint.fileName)
    }

    /// Whether this host paints from the palette the committed references were
    /// recorded with — and, when it does not, the fully-diagnosed failure that
    /// says which colours moved.
    ///
    /// *Returned* rather than thrown, because the two callers need it in two
    /// shapes and neither may invent one:
    /// ``CFSnapshotRunner/assertMatchesReference(_:named:variant:size:tolerance:)``
    /// throws it (a suite that only ever runs on the recording host meets this
    /// condition only when somebody swapped the runner image without
    /// re-recording), while
    /// ``CFSnapshotRunner/referenceEvidence(_:named:variant:size:tolerance:)``
    /// hands it to the suite as ``CFSnapshotReferenceEvidence`` so a lane on a
    /// second runner image can report "not covered here", by name, instead of
    /// accusing the design of a change it did not make.
    ///
    /// A reference that does not say which host drew it still throws from here
    /// on both paths: that is a missing record, not a host limitation, and
    /// nothing about it is unanswerable.
    ///
    /// - Returns: `nil` when the palettes agree — the only condition under
    ///   which a pixel difference is evidence about the design.
    func recordingHostDifference(referenceName: String) throws -> CFSnapshotFailure? {
        guard
            let data = try? Data(contentsOf: recordingHostURL),
            let recorded = CFSnapshotHostFingerprint.decoded(from: data)
        else {
            throw CFSnapshotFailure.recordingHostUnrecorded(
                name: referenceName,
                expectedPath: recordingHostURL.path
            )
        }
        let measured = Self.hostFingerprint
        let differences = measured.differences(from: recorded)
        guard differences.isEmpty else {
            return CFSnapshotFailure.recordingHostMismatch(
                name: referenceName,
                path: recordingHostURL.path,
                recorded: recorded,
                measured: measured,
                differences: differences
            )
        }
        return nil
    }
}
