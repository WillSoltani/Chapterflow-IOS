import Foundation
import Testing

/// CL-142 / OD-15: crash reports are NOT linked to the account. No production
/// source may attach an account identifier to the crash reporter, so the
/// privacy manifest can truthfully declare diagnostics not linked.
@Suite("Crash identity (CL-142)")
struct CrashIdentityTests {

    /// Every production `.swift` file under `Packages/*/Sources` and `ChapterFlow`.
    private static func productionSources(root: URL) -> [URL] {
        var files: [URL] = []
        let packages = root.appendingPathComponent("Packages")
        let packageDirs = (try? FileManager.default.contentsOfDirectory(
            at: packages, includingPropertiesForKeys: nil
        )) ?? []
        let bases = packageDirs.map { $0.appendingPathComponent("Sources") }
            + [root.appendingPathComponent("ChapterFlow")]
        for base in bases {
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else {
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.path
                if path.contains("/.build/") || path.contains("/checkouts/") { continue }
                files.append(url)
            }
        }
        return files
    }

    /// Patterns that attach an identity to a crash report: the protocol's old
    /// `setUser(id:)`, Sentry's `SentrySDK.setUser` / `scope.setUser`, and a
    /// `Sentry.User` / `User(userId:)` construction.
    private static let identityPatterns = [
        #"\bsetUser\s*\("#,
        #"\bSentry\.User\b"#,
        #"\bUser\s*\(\s*userId\s*:"#
    ]

    @Test("no production source attaches an account to crash reports")
    func noProductionSourceAttachesAnAccountToCrashReports() throws {
        let root = try #require(PrivacyManifestAuditTests.repoRoot(), "repo root not found from #filePath")
        let files = Self.productionSources(root: root)
        // Refuse a vacuous scan: it must cover many files, including the Sentry sink itself.
        #expect(files.count > 200, "the production-source scan covered only \(files.count) files")
        let sentrySink = files.first { $0.lastPathComponent == "SentryCrashReporter.swift" }
        let sinkURL = try #require(sentrySink, "the scan did not reach SentryCrashReporter.swift")
        let sinkSource = try String(contentsOf: sinkURL, encoding: .utf8)
        #expect(sinkSource.contains("SentrySDK"), "the scan read the wrong crash sink")

        let regexes = try Self.identityPatterns.map { try NSRegularExpression(pattern: $0) }
        var hits: [String] = []
        for url in files {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if regexes.contains(where: { $0.firstMatch(in: line, range: range) != nil }) {
                    hits.append("\(url.path.replacingOccurrences(of: root.path + "/", with: "")):\(index + 1)")
                }
            }
        }
        #expect(hits.isEmpty, "crash identity attached at \(hits)")
    }
}
