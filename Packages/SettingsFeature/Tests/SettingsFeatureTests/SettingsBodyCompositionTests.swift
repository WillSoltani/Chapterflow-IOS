import Foundation
import Testing
@testable import SettingsFeature

// MARK: - SettingsBodyCompositionTests

/// That the Settings form actually MOUNTS the sections whose rows are the only
/// route to a surface.
///
/// The captures row was red-teamed by unwiring it, and two of its three links
/// held: `CaptureEntryPointTests` pins the shell passing `onShowCaptures:`, and
/// `SettingsRenderGuardTests` pins `offersCaptures(hasHandler:)` and the
/// handler reaching the host. The third link had nothing on it. Deleting the
/// single line `capturesSection` from `SettingsView.body` removes the only
/// durable route to the captures screen — leaving it reachable from a banner
/// that fades after five seconds — and every lane in the repository stays
/// green: no test reads `SettingsView.swift`, `offersCaptures`, `capturesBadge`
/// and the row's handler are all exercised on a `SettingsView` value without
/// going through `body`, and the render guard only asserts that a bitmap came
/// out, which it does with or without the section.
///
/// `privacyLegalSection` is asserted beside it because it carries
/// `blockedPeopleRow`, the app's one Unblock control (WP-SAFE-02 round 4), and
/// it had the identical gap — so the precedent did not close this one.
///
/// Read from source rather than rendered: `body` is opaque, the sections are
/// `ViewBuilder` properties, and the `SettingsView` the shell really builds
/// needs a graph-backed session scope this lane cannot construct
/// deterministically. The needles are assembled at runtime so the guard cannot
/// match its own explanation, and comment lines are stripped from the source so
/// it cannot match a comment.
@Suite("Settings body composition")
struct SettingsBodyCompositionTests {

    @Test("the Settings form mounts the sections that are the only route to their surface")
    func bodyMountsTheRoutedSections() throws {
        let body = try settingsFormBody()
        let captures = "captures" + "Section"
        let privacy = "privacyLegal" + "Section"

        #expect(
            body.contains(captures),
            """
            SettingsView.body no longer mounts the captures section — the captures screen is \
            reachable only from a banner that fades, which is the state WP-EXT-02 exists to end.
            """
        )
        #expect(
            body.contains(privacy),
            """
            SettingsView.body no longer mounts the privacy & safety section — the app's only \
            Unblock control goes with it.
            """
        )
    }

    /// The guard is only worth having if it actually reads the form. If the
    /// extracted region is empty or does not contain the sections that were
    /// never in question, the needles above prove nothing.
    @Test("the guard reads the real form body")
    func theGuardReadsTheForm() throws {
        let body = try settingsFormBody()

        #expect(body.contains("Form {"))
        #expect(body.contains("account" + "Section"))
        #expect(body.contains("danger" + "ZoneSection"))
    }
}

// MARK: - Helpers

private struct MissingSourceRegion: Error, CustomStringConvertible {
    let what: String
    var description: String { "SettingsView.swift: could not find \(what)" }
}

/// The body of `SettingsView`, from its declaration to the navigation title
/// that closes the `Form`, with comment lines stripped.
private func settingsFormBody() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // SettingsFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // SettingsFeature (package root)
        .appending(path: "Sources/SettingsFeature/SettingsView.swift")
    let source = try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
    guard let start = source.range(of: "public var body: some View {")?.upperBound else {
        throw MissingSourceRegion(what: "the body declaration")
    }
    guard let end = source.range(of: ".navigationTitle(\"Settings\")", range: start..<source.endIndex)?.lowerBound
    else {
        throw MissingSourceRegion(what: "the end of the form")
    }
    return String(source[start..<end])
}
