import Testing
import Foundation
@testable import CoreKit

/// WP-OBS-02 §5 — the campaign left an unaudited set of emission sites. This
/// suite is the mechanical form of "enumerate what exists, close what is in
/// scope, and list precisely what you did not."
///
/// `docs/diagnostic-emission-inventory.json` is the committed census of every
/// production diagnostic surface in the iOS packages. The tests below recompute
/// it from real source and fail when the two disagree, so a new emitter cannot
/// be added without appearing in the census and being classified. The census is
/// not a claim that every listed file is safe — it is the list a reviewer must
/// look at, and the ratchet that stops it growing silently.
///
/// The three surfaces and what each one's classification means:
///
/// - `app-log` (`redaction: choke-point`) — goes through ``AppLog``, which
///   stamps `.public` and therefore MUST redact. Closed by this package: every
///   `.public` message crosses ``DiagnosticRedaction``.
/// - `os-logger` (`redaction: os-log-default-private`) — constructs `os.Logger`
///   directly. `os.Logger` defaults an interpolated `String` to `.private`, so
///   these are redacted by the platform in release builds unless a call site
///   explicitly writes `privacy: .public`. NOT routed through the choke point;
///   this is the honestly-deferred set, enumerated rather than claimed clean.
/// - `print` — no redaction and no level. The census requires this list to stay
///   EMPTY for production sources.
@Suite("Diagnostic emission inventory")
struct DiagnosticEmissionInventoryTests {

    private struct Inventory: Decodable {
        struct Surface: Decodable {
            let kind: String
            let redaction: String
            let files: [String]
        }
        let schemaVersion: Int
        let surfaces: [Surface]
        /// The source roots the census states it covers (CL-144).
        let scanRoots: [String]?
    }

    // MARK: - Repo access

    private static func repoRoot(from filePath: String = #filePath) -> URL? {
        var dir = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("ChapterFlow.xcodeproj").path
            ) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    private func withKnownIssueIfNoRepo(_ body: () throws -> Void) throws {
        if Self.repoRoot() == nil {
            withKnownIssue("emission inventory unavailable outside the monorepo") {
                try body()
            }
        } else {
            try body()
        }
    }

    private func loadInventory(root: URL) throws -> Inventory {
        let url = root.appendingPathComponent("docs/diagnostic-emission-inventory.json")
        return try JSONDecoder().decode(Inventory.self, from: Data(contentsOf: url))
    }

    /// A directory whose Swift sources compile into a shipping target, walked
    /// recursively or (SharedExtensionKit) at its top level only.
    struct ScanRoot: Sendable, CustomStringConvertible {
        let path: String
        let recursive: Bool
        var description: String { recursive ? "\(path)/**" : "\(path)/*.swift" }
    }

    /// CL-144: the packages, the app host, the five extension targets and the
    /// SharedExtensionKit sources the Share, Action and widget extensions compile
    /// (its `Package.swift` uses `path: "."` and excludes `Tests`, so only its
    /// top-level files ship). `docs/diagnostic-emission-inventory.json` states
    /// the same list as `scanRoots`.
    static let shippingSourceRoots: [ScanRoot] = [
        ScanRoot(path: "Packages", recursive: true),
        ScanRoot(path: "ChapterFlow", recursive: true),
        ScanRoot(path: "ShareExtension", recursive: true),
        ScanRoot(path: "ActionExtension", recursive: true),
        ScanRoot(path: "ChapterflowWidgets", recursive: true),
        ScanRoot(path: "NotificationService", recursive: true),
        ScanRoot(path: "NotificationContent", recursive: true),
        ScanRoot(path: "SharedExtensionKit", recursive: false)
    ]

    /// Production Swift sources: every `.swift` under the shipping source roots,
    /// excluding build artifacts, checkouts, test targets and package manifests.
    private func productionSwiftSources(root: URL) -> [(path: String, source: String)] {
        Self.shippingSourceRoots.flatMap { productionSwiftSources(in: $0, root: root) }
    }

    private func productionSwiftSources(in top: ScanRoot, root: URL) -> [(path: String, source: String)] {
        var files: [(String, String)] = []
        let base = root.appendingPathComponent(top.path)
        var urls: [URL] = []
        if top.recursive, let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                // Build products and checkouts never ship; do not descend.
                if [".build", ".git", "checkouts"].contains(url.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                urls.append(url)
            }
        } else if !top.recursive {
            urls = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        }
        for url in urls where url.pathExtension == "swift" && url.lastPathComponent != "Package.swift" {
            let path = url.path
            if path.contains("/.build/") || path.contains("/Tests/")
                || path.contains("/checkouts/") || path.contains("/.git/") {
                continue
            }
            // DesignSystemSnapshotSupport is snapshot TEST tooling that
            // lives under Sources/ only because SwiftPM requires targets
            // there. It is linked exclusively by testTargets — a claim the
            // census does not take on faith: `snapshotSupportStaysTestOnly`
            // below fails the day a production target links it, at which
            // point this exclusion becomes wrong and must go with it.
            if path.contains("/Sources/DesignSystemSnapshotSupport/") {
                continue
            }
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let relative = String(path.dropFirst(root.path.count + 1))
            files.append((relative, source))
        }
        return files
    }

    private func matches(_ pattern: String, in source: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return regex.firstMatch(
            in: source, range: NSRange(source.startIndex..., in: source)
        ) != nil
    }

    private func files(matching pattern: String,
                       in sources: [(path: String, source: String)]) throws -> Set<String> {
        var result: Set<String> = []
        for file in sources where try matches(pattern, in: file.source) {
            result.insert(file.path)
        }
        return result
    }

    private func surface(_ kind: String, in inventory: Inventory) throws -> Inventory.Surface {
        try #require(inventory.surfaces.first { $0.kind == kind },
                     "inventory has no '\(kind)' surface")
    }

    // MARK: - Census reconciliation

    @Test("the committed census names exactly the real AppLog emission sites")
    func appLogCensusReconciles() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let sources = productionSwiftSources(root: root)
            #expect(!sources.isEmpty, "no production Swift sources found — the scan is broken")

            let real = try files(matching: #"\bAppLog\("#, in: sources)
            #expect(!real.isEmpty, "the AppLog scan found nothing — the scan is broken")

            let census = Set(try surface("app-log", in: try loadInventory(root: root)).files)
            #expect(real.subtracting(census).isEmpty,
                    "AppLog emission sites missing from docs/diagnostic-emission-inventory.json: \(real.subtracting(census).sorted())")
            #expect(census.subtracting(real).isEmpty,
                    "census lists AppLog sites that no longer emit: \(census.subtracting(real).sorted())")
        }
    }

    /// CL-144: the census covers every shipping source root, each root yields
    /// at least one production file (an empty walk certifies nothing), and the
    /// committed census claims exactly the roots this suite walks.
    @Test("the census walks every shipping source root and says so")
    func censusWalksEveryShippingSourceRoot() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            for scanRoot in Self.shippingSourceRoots {
                #expect(!productionSwiftSources(in: scanRoot, root: root).isEmpty,
                        "\(scanRoot) yields no production Swift source: the census walk is vacuous there")
            }
            let claimed = try #require(try loadInventory(root: root).scanRoots,
                                       "docs/diagnostic-emission-inventory.json states no scanRoots")
            #expect(claimed == Self.shippingSourceRoots.map(\.description),
                    "the census claims roots \(claimed), the suite walks \(Self.shippingSourceRoots)")
        }
    }

    @Test("the committed census names exactly the real direct os.Logger emission sites")
    func osLoggerCensusReconciles() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let sources = productionSwiftSources(root: root)

            // AppLog itself constructs an `os.Logger`; it is the choke point, not
            // an unrouted emission site, and is classified under `app-log`.
            let real = try files(matching: #"Logger\(subsystem"#, in: sources)
                .subtracting(["Packages/CoreKit/Sources/CoreKit/Logging/AppLog.swift"])
            #expect(!real.isEmpty, "the os.Logger scan found nothing — the scan is broken")

            let census = Set(try surface("os-logger", in: try loadInventory(root: root)).files)
            #expect(real.subtracting(census).isEmpty,
                    "unaudited os.Logger emission sites missing from the census: \(real.subtracting(census).sorted())")
            #expect(census.subtracting(real).isEmpty,
                    "census lists os.Logger sites that no longer emit: \(census.subtracting(real).sorted())")
        }
    }

    /// `print` has no level, no subsystem and no redaction, so a production one
    /// is never acceptable. Preview and `#if DEBUG` blocks are excluded, which is
    /// where the repository's two remaining calls live.
    @Test("no production source emits through print, NSLog, debugPrint or dump")
    func noUnroutedPrintEmission() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let sources = productionSwiftSources(root: root)
                .map { (path: $0.path, source: Self.strippingDebugAndPreviewBlocks($0.source)) }

            let real = try files(matching: #"(?<![A-Za-z0-9_.])(print|NSLog|debugPrint|dump)\("#,
                                 in: sources)
            #expect(real.isEmpty,
                    "unrouted print-style emission in production code: \(real.sorted())")

            let census = Set(try surface("print", in: try loadInventory(root: root)).files)
            #expect(census.isEmpty,
                    "the census must record zero production print sites, found: \(census.sorted())")
        }
    }

    /// Removes `#if DEBUG` … `#endif` regions and `#Preview` bodies so a debug-only
    /// or preview-only call is not reported as a production emission.
    static func strippingDebugAndPreviewBlocks(_ source: String) -> String {
        var kept: [Substring] = []
        var debugDepth = 0
        var conditionalDepth = 0
        var previewDepth = 0
        var previewBraces = 0

        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("#if") {
                conditionalDepth += 1
                if debugDepth == 0, trimmed.contains("DEBUG") { debugDepth = conditionalDepth }
                continue
            }
            // The `#else` arm of `#if DEBUG` is the RELEASE arm. Stripping it too
            // would hide a production emitter and make the whole scan lie.
            if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if debugDepth == conditionalDepth { debugDepth = 0 }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                if debugDepth == conditionalDepth { debugDepth = 0 }
                conditionalDepth = max(0, conditionalDepth - 1)
                continue
            }
            if debugDepth > 0 { continue }

            if previewDepth == 0, trimmed.hasPrefix("#Preview") {
                previewDepth = 1
                previewBraces = trimmed.filter { $0 == "{" }.count
                    - trimmed.filter { $0 == "}" }.count
                if previewBraces <= 0 { previewDepth = 0 }
                continue
            }
            if previewDepth > 0 {
                previewBraces += trimmed.filter { $0 == "{" }.count
                    - trimmed.filter { $0 == "}" }.count
                if previewBraces <= 0 { previewDepth = 0 }
                continue
            }

            kept.append(line[...])
        }
        return kept.joined(separator: "\n")
    }

    // MARK: - The census's own claims must be true

    @Test("the AppLog surface really is redacted at the choke point")
    func appLogSurfaceIsRedacted() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let inventory = try loadInventory(root: root)
            #expect(try surface("app-log", in: inventory).redaction == "choke-point")

            // Every `.public` emission inside AppLog must route through the pass.
            let url = root.appendingPathComponent(
                "Packages/CoreKit/Sources/CoreKit/Logging/AppLog.swift"
            )
            let source = try String(contentsOf: url, encoding: .utf8)
            let regex = try NSRegularExpression(
                pattern: #"\\\((?!Self\.publicMessage)[^)]*, privacy: \.public\)"#
            )
            let unrouted = regex.matches(
                in: source, range: NSRange(source.startIndex..., in: source)
            ).compactMap { Range($0.range, in: source).map { String(source[$0]) } }
            // `appError.code` is a closed, non-sensitive enum code, not caller text.
            let disallowed = unrouted.filter { !$0.contains("appError.code") }
            #expect(disallowed.isEmpty,
                    "AppLog emits an unredacted .public value: \(disallowed)")
        }
    }

    @Test("the strip helper removes debug-only and preview-only calls but keeps real ones")
    func stripHelperIsHonest() {
        let source = """
        func live() { print("live") }
        #if DEBUG
        func debugOnly() { print("debug") }
        #else
        func releaseOnly() { print("release") }
        #endif
        #if os(iOS)
        func platformScoped() { print("platform") }
        #endif
        #Preview("x") {
            print("preview")
        }
        """
        let stripped = Self.strippingDebugAndPreviewBlocks(source)
        #expect(stripped.contains("print(\"live\")"),
                "the helper hid a real production call — it would make the scan lie")
        // The `#else` arm of `#if DEBUG` ships in release; hiding it would be the
        // exact way a production emitter escapes this audit.
        #expect(stripped.contains("print(\"release\")"),
                "the helper hid the release arm of an #if DEBUG block")
        #expect(stripped.contains("print(\"platform\")"),
                "the helper hid a non-DEBUG conditional block")
        #expect(!stripped.contains("print(\"debug\")"))
        #expect(!stripped.contains("print(\"preview\")"))
    }
}

// MARK: - The census exclusion above is only valid while this holds

extension DiagnosticEmissionInventoryTests {
    /// `DesignSystemSnapshotSupport` is excluded from the production-source
    /// census because only test targets link it. This test keeps that sentence
    /// true: for every occurrence of the product name in every other package's
    /// manifest, the nearest preceding target introducer must be
    /// `.testTarget(`. The moment a plain `.target(` links it, its `print`
    /// calls ARE production emissions — this test fails, and the exclusion in
    /// `productionSwiftSources` must be removed together with this test.
    @Test("snapshot support is linked by test targets only")
    func snapshotSupportStaysTestOnly() throws {
        let root = try #require(Self.repoRoot())
        let packagesDir = root.appendingPathComponent("Packages")
        let manifests = try FileManager.default
            .contentsOfDirectory(atPath: packagesDir.path)
            .sorted()
            .map { packagesDir.appendingPathComponent("\($0)/Package.swift") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        for manifest in manifests where !manifest.path.contains("/Packages/DesignSystem/") {
            let source = try String(contentsOf: manifest, encoding: .utf8)
            var searchFrom = source.startIndex
            while let hit = source.range(
                of: "DesignSystemSnapshotSupport", range: searchFrom..<source.endIndex
            ) {
                let before = source[..<hit.lowerBound]
                let lastTest = before.range(of: ".testTarget(", options: .backwards)?.lowerBound
                let lastPlain = before.range(of: ".target(", options: .backwards)?.lowerBound
                let inTestBlock: Bool
                switch (lastTest, lastPlain) {
                case (nil, _):
                    inTestBlock = false
                case (let t?, nil):
                    _ = t
                    inTestBlock = true
                case (let t?, let p?):
                    inTestBlock = t > p
                }
                #expect(
                    inTestBlock,
                    "\(manifest.deletingLastPathComponent().lastPathComponent)/Package.swift links DesignSystemSnapshotSupport outside a .testTarget block"
                )
                searchFrom = hit.upperBound
            }
        }
    }
}
