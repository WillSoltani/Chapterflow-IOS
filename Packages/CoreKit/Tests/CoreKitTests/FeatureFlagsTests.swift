import Testing
import Foundation
@testable import CoreKit

@MainActor
@Suite("FeatureFlags")
struct FeatureFlagsTests {
    // The original suite pinned a dark-launch provider (`ai_tutor`, `social`,
    // `audio_narration` off until a fetch turned them on). OD-19 makes these
    // kill switches over surfaces that ship (OD-07/08/09/11), so the same five
    // tests are re-expressed: no config means every surface is on, a served
    // key overrides only itself, and dropping the config restores the defaults.

    @Test("falls back to built-in defaults before any fetch")
    func defaultsBeforeFetch() {
        let flags = FeatureFlags()
        #expect(flags.served == nil)
        #expect(flags.isEnabled(.audioNarration) == FeatureFlags.Flag.audioNarration.defaultValue)
        #expect(flags.isEnabled(.aiTutor) == true)       // a shipped surface: on until a switch says false
        #expect(flags.isEnabled(.shop) == true)
        for flag in FeatureFlags.Flag.allCases {
            #expect(flags.isEnabled(flag), "\(flag.rawValue) is off with no config ever fetched")
        }
    }

    @Test("served keys no case names change nothing")
    func unknownKey() {
        let flags = FeatureFlags(served: ["totally_unknown_flag": false, "referrals": false])
        for flag in FeatureFlags.Flag.allCases {
            #expect(flags.isEnabled(flag), "an unknown served key switched \(flag.rawValue) off")
        }
    }

    @Test("applying remote config overrides only the keys it names")
    func remoteOverride() {
        let defaults = FeatureFlags()
        #expect(defaults.isEnabled(.aiTutor) == true)

        let served = FeatureFlags(served: ["ai_tutor": false, "social": true])

        #expect(served.served == ["ai_tutor": false, "social": true])
        #expect(served.isEnabled(.aiTutor) == false)               // overridden
        #expect(served.isEnabled(.social) == true)                 // explicitly true: unchanged
        #expect(served.isEnabled(.audioNarration) == true)         // untouched → default
        #expect(served.isEnabled(.shop) == true)                   // untouched → default
    }

    @Test("reset restores defaults and clears config")
    func reset() {
        let served = FeatureFlags(served: ["ai_tutor": false])
        #expect(served.isEnabled(.aiTutor) == false)

        // Holding no config again is the reset: the value carries nothing over.
        let cleared = FeatureFlags(served: nil)
        #expect(cleared.served == nil)
        #expect(cleared.isEnabled(.aiTutor) == true)
        #expect(cleared == FeatureFlags())
    }

    @Test("built-in defaults cover every known flag")
    func defaultsCoverAllFlags() {
        for flag in FeatureFlags.Flag.allCases {
            #expect(FeatureFlags.builtInDefaults[flag.rawValue] == flag.defaultValue)
        }
        #expect(FeatureFlags.builtInDefaults.count == FeatureFlags.Flag.allCases.count)
    }

    @Test("the four kill switches are exactly the four surfaces OD-19 names")
    func flagsAreTheFourSurfaces() {
        #expect(FeatureFlags.Flag.allCases.map(\.rawValue) == ["ai_tutor", "social", "audio_narration", "shop"])
    }

    /// Ops copies the keys from this document (invariant 15): each key is
    /// written there exactly as in code, and the table lists no other key.
    @Test("the kill-switch document lists exactly the flag keys")
    func killSwitchDocumentListsExactlyTheKeys() throws {
        let root = try #require(PrivacyManifestAuditTests.repoRoot(), "repo root not found from #filePath")
        let doc = try String(contentsOf: root.appending(path: "docs/ios/REMOTE-KILL-SWITCHES.md"), encoding: .utf8)
        let rows = doc.components(separatedBy: "\n").filter { $0.hasPrefix("| `") }
        let documented = rows.compactMap { row -> String? in
            let cell = row.dropFirst(3)
            return cell.firstIndex(of: "`").map { String(cell[..<$0]) }
        }
        #expect(documented == FeatureFlags.Flag.allCases.map(\.rawValue))
    }

    // MARK: - Every case is read (CR2-…-10, invariant 15)

    /// Every `.swift` file under `Packages/*/Sources` and `ChapterFlow`.
    static func productionSources() -> [(name: String, source: String)] {
        guard let root = PrivacyManifestAuditTests.repoRoot() else { return [] }
        let packages = root.appending(path: "Packages")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)) ?? []
        var files: [(name: String, source: String)] = []
        for base in dirs.map({ $0.appending(path: "Sources") }) + [root.appending(path: "ChapterFlow")] {
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                guard !url.path.contains("/.build/"), let source = try? String(contentsOf: url, encoding: .utf8) else {
                    continue
                }
                files.append((url.lastPathComponent, source))
            }
        }
        return files
    }

    /// A flag nothing reads is a switch that switches nothing (doctrine: a
    /// control that appears to do something must do it). Every case needs an
    /// `isEnabled(.<case>)` call outside its declaration, and its key string
    /// appears exactly once in code, in the declaration ops copies from.
    @Test("every flag case has a production reader, and its key appears once in code")
    func everyFeatureFlagCaseHasAProductionReader() {
        let files = Self.productionSources()
        #expect(files.count > 200, "the source scan covered only \(files.count) files")
        #expect(files.filter { $0.name == "FeatureFlags.swift" }.count == 1, "the scan did not reach the declaration")
        for flag in FeatureFlags.Flag.allCases {
            let call = "isEnabled(.\(flag))"
            let readers = files.filter { $0.name != "FeatureFlags.swift" && $0.source.contains(call) }
            #expect(!readers.isEmpty, "\(flag.rawValue) has no production reader (\(call))")
            let literal = "\"\(flag.rawValue)\""
            let count = files.reduce(0) { $0 + $1.source.components(separatedBy: literal).count - 1 }
            #expect(count == 1, "\(literal) appears \(count) times in production code, not once")
        }
    }
}
