import Testing
import Foundation

/// P10.13 — regression guard for the security & privacy audit.
///
/// Validates that every shipping target's `PrivacyInfo.xcprivacy` exists, is a
/// well-formed plist, declares NO tracking, and declares its required-reason API
/// usage. These files are app/extension resources (not SPM resources), so the
/// suite locates the repo root from `#filePath` and reads them directly.
@Suite("Privacy manifest audit")
struct PrivacyManifestAuditTests {

    /// Walks up from this source file until it finds the directory containing
    /// `ChapterFlow.xcodeproj`. Returns nil if the package is checked out in
    /// isolation (outside the monorepo).
    static func repoRoot(from filePath: String = #filePath) -> URL? {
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

    /// (relative path, whether the target must declare the UserDefaults category).
    static let manifests: [(path: String, usesUserDefaults: Bool)] = [
        ("ChapterFlow/PrivacyInfo.xcprivacy", true),
        ("ChapterflowWidgets/PrivacyInfo.xcprivacy", true),
        ("ShareExtension/PrivacyInfo.xcprivacy", true),
        ("ActionExtension/PrivacyInfo.xcprivacy", true),
        ("NotificationService/PrivacyInfo.xcprivacy", false),
        ("NotificationContent/PrivacyInfo.xcprivacy", false)
    ]

    private func load(_ relative: String) throws -> [String: Any] {
        let root = try #require(Self.repoRoot(), "repo root not found from #filePath")
        let url = root.appendingPathComponent(relative)
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any], "manifest is not a dictionary: \(relative)")
    }

    @Test("every shipping target has a valid privacy manifest", arguments: manifests)
    func manifestIsValid(entry: (path: String, usesUserDefaults: Bool)) throws {
        // Skip cleanly when checked out outside the monorepo (isolated package).
        try withKnownIssueIfNoRepo {
            let dict = try load(entry.path)

            // No tracking anywhere.
            let tracking = try #require(dict["NSPrivacyTracking"] as? Bool)
            #expect(tracking == false)
            let domains = dict["NSPrivacyTrackingDomains"] as? [String] ?? []
            #expect(domains.isEmpty, "tracking domains must be empty when tracking is off")

            // Required keys are present (arrays).
            #expect(dict["NSPrivacyCollectedDataTypes"] is [Any])
            let apis = try #require(dict["NSPrivacyAccessedAPITypes"] as? [[String: Any]])

            let userDefaults = apis.first {
                $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults"
            }
            if entry.usesUserDefaults {
                let ud = try #require(userDefaults, "\(entry.path) must declare UserDefaults")
                let reasons = try #require(ud["NSPrivacyAccessedAPITypeReasons"] as? [String])
                // Every reason must be a real UserDefaults reason code.
                let valid: Set<String> = ["CA92.1", "1C8F.1", "C56D.1", "AC6B.1"]
                #expect(!reasons.isEmpty)
                #expect(reasons.allSatisfy { valid.contains($0) })
            }
        }
    }

    @Test("main app declares the expected collected data types")
    func appCollectedDataTypes() throws {
        try withKnownIssueIfNoRepo {
            let dict = try load("ChapterFlow/PrivacyInfo.xcprivacy")
            let types = try #require(dict["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
            let ids = Set(types.compactMap { $0["NSPrivacyCollectedDataType"] as? String })
            let expected: Set<String> = [
                "NSPrivacyCollectedDataTypeEmailAddress",
                "NSPrivacyCollectedDataTypeName",
                "NSPrivacyCollectedDataTypeUserID",
                "NSPrivacyCollectedDataTypePurchaseHistory",
                "NSPrivacyCollectedDataTypeOtherUserContent",
                "NSPrivacyCollectedDataTypeProductInteraction",
                "NSPrivacyCollectedDataTypeCrashData",
                "NSPrivacyCollectedDataTypePerformanceData",
                "NSPrivacyCollectedDataTypeOtherDiagnosticData",
                // NL-app-store-submission-08: IP-derived coarse location stored
                // with reading sessions while analytics is on.
                "NSPrivacyCollectedDataTypeCoarseLocation"
            ]
            #expect(ids == expected)
            // Nothing is flagged as used for tracking.
            for type in types {
                #expect((type["NSPrivacyCollectedDataTypeTracking"] as? Bool) == false)
            }
            // Coarse location is stored with the account's reading sessions
            // (linked) and only for analytics (W2-BE-WEB-LEGAL report).
            let coarse = types.first {
                $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeCoarseLocation"
            }
            #expect((coarse?["NSPrivacyCollectedDataTypeLinked"] as? Bool) == true)
            #expect(
                (coarse?["NSPrivacyCollectedDataTypePurposes"] as? [String])
                    == ["NSPrivacyCollectedDataTypePurposeAnalytics"]
            )
        }
    }

    /// CL-142 / OD-15: crash reports carry no account identifier (no
    /// `setUser`; `CrashIdentityTests` pins that), so the three diagnostic
    /// types are declared NOT linked. The set of collected types is unchanged.
    @Test("crash, performance and other diagnostics are declared not linked")
    func diagnosticsAreDeclaredNotLinked() throws {
        try withKnownIssueIfNoRepo {
            let dict = try load("ChapterFlow/PrivacyInfo.xcprivacy")
            let types = try #require(dict["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
            let diagnostics = [
                "NSPrivacyCollectedDataTypeCrashData",
                "NSPrivacyCollectedDataTypePerformanceData",
                "NSPrivacyCollectedDataTypeOtherDiagnosticData"
            ]
            for name in diagnostics {
                let entry = try #require(
                    types.first { $0["NSPrivacyCollectedDataType"] as? String == name },
                    "\(name) is no longer declared"
                )
                let linked = try #require(
                    entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, "\(name) has no Linked value"
                )
                #expect(linked == false, "\(name) is declared linked to the account")
            }
            // The header comment states the same thing the values do.
            let root = try #require(Self.repoRoot())
            let source = try String(
                contentsOf: root.appendingPathComponent("ChapterFlow/PrivacyInfo.xcprivacy"), encoding: .utf8
            )
            #expect(
                !source.contains("for crash correlation, Sentry"),
                "the header still says the user id goes to Sentry"
            )
        }
    }

    // MARK: - Required-reason APIs (NL-release-pipeline-04)

    /// The required-reason API families Apple lists, as the source patterns that
    /// reach them. A manifest must declare a category whenever code compiled
    /// into its target matches one of these.
    static let requiredReasonFamilies: [(category: String, patterns: [String])] = [
        ("NSPrivacyAccessedAPICategoryFileTimestamp", [
            #"\.(creationDate|modificationDate|fileModificationDate)\b"#,
            #"\b(creationDate|contentModificationDate|contentAccessDate|attributeModificationDate|addedToDirectoryDate)Key\b"#,
            #"\battributesOfItem\("#,
            #"(?<![A-Za-z0-9_.])(getattrlist|getattrlistbulk|fgetattrlist|getattrlistat|stat|fstat|fstatat|lstat)\("#
        ]),
        ("NSPrivacyAccessedAPICategorySystemBootTime", [
            #"\bsystemUptime\b"#, #"\bmach_absolute_time\("#, #"\bKERN_BOOTTIME\b"#
        ]),
        ("NSPrivacyAccessedAPICategoryDiskSpace", [
            #"\bvolume(Available|Total)Capacity"#, #"\.system(Free)?Size\b"#, #"(?<![A-Za-z0-9_.])f?statv?fs\("#
        ]),
        ("NSPrivacyAccessedAPICategoryActiveKeyboards", [#"\bactiveInputModes\b"#]),
        ("NSPrivacyAccessedAPICategoryUserDefaults", [
            #"\bUserDefaults\b"#, #"@AppStorage\b"#, #"\bNSUserDefaults\b"#
        ])
    ]

    /// A source root of a shipping target: a directory walked recursively, or
    /// (SharedExtensionKit, whose `Package.swift` uses `path: "."`) only its
    /// top-level `*.swift`.
    struct SourceRoot: Sendable, CustomStringConvertible {
        let path: String
        let recursive: Bool
        var description: String { recursive ? "\(path)/**" : "\(path)/*.swift" }
    }

    /// Each shipping target's manifest and the source roots compiled into it.
    /// The app's roots are expanded to every `Packages/*/Sources` at run time.
    static func shippingTargets(root: URL) throws -> [(manifest: String, roots: [SourceRoot])] {
        let packages = try FileManager.default
            .contentsOfDirectory(atPath: root.appendingPathComponent("Packages").path)
            .sorted()
            .filter {
                FileManager.default.fileExists(atPath: root.appendingPathComponent("Packages/\($0)/Sources").path)
            }
            .map { SourceRoot(path: "Packages/\($0)/Sources", recursive: true) }
        try #require(!packages.isEmpty, "no Packages/*/Sources found: the scan would certify nothing")
        let extensionKit = SourceRoot(path: "SharedExtensionKit", recursive: false)
        return [
            ("ChapterFlow/PrivacyInfo.xcprivacy", [SourceRoot(path: "ChapterFlow", recursive: true)] + packages),
            ("ShareExtension/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "ShareExtension", recursive: true), extensionKit]),
            ("ActionExtension/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "ActionExtension", recursive: true), extensionKit]),
            ("ChapterflowWidgets/PrivacyInfo.xcprivacy", [SourceRoot(path: "ChapterflowWidgets", recursive: true)]),
            ("NotificationService/PrivacyInfo.xcprivacy", [SourceRoot(path: "NotificationService", recursive: true)]),
            ("NotificationContent/PrivacyInfo.xcprivacy", [SourceRoot(path: "NotificationContent", recursive: true)])
        ]
    }

    /// The Swift sources under `sourceRoot`, excluding test targets and build
    /// products. Never empty: a root that yields nothing would certify nothing.
    static func swiftSources(of sourceRoot: SourceRoot, in root: URL) throws -> [(path: String, source: String)] {
        let base = root.appendingPathComponent(sourceRoot.path)
        let urls: [URL]
        if sourceRoot.recursive {
            let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            urls = (walker?.allObjects as? [URL]) ?? []
        } else {
            urls = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        }
        let files = try urls
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "Package.swift" }
            .filter { !$0.path.contains("/Tests/") && !$0.path.contains("/.build/") }
            .map { url in
                (path: String(url.path.dropFirst(root.path.count + 1)),
                 source: try String(contentsOf: url, encoding: .utf8))
            }
        try #require(!files.isEmpty, "\(sourceRoot) yields no Swift source: the scan would certify nothing")
        return files
    }

    @Test("every shipping target declares each required-reason API its sources use")
    func everyTargetDeclaresTheRequiredReasonAPIsItsSourcesUse() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let regexes = try Self.requiredReasonFamilies.map { family in
                (family.category, try family.patterns.map { try NSRegularExpression(pattern: $0) })
            }
            for target in try Self.shippingTargets(root: root) {
                let manifest = try load(target.manifest)
                let apis = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
                var declared: [String: [String]] = [:]
                for api in apis {
                    if let category = api["NSPrivacyAccessedAPIType"] as? String {
                        declared[category] = api["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
                    }
                }
                let sources = try target.roots.flatMap { try Self.swiftSources(of: $0, in: root) }
                for (category, patterns) in regexes {
                    let users = sources.filter { file in
                        let range = NSRange(file.source.startIndex..., in: file.source)
                        return patterns.contains { $0.firstMatch(in: file.source, range: range) != nil }
                    }.map(\.path)
                    guard !users.isEmpty else { continue }
                    #expect(
                        !(declared[category] ?? []).isEmpty,
                        "\(target.manifest) does not declare \(category) with a reason, but \(users.sorted()) use it"
                    )
                }
            }
        }
    }

    /// Runs `body`; if the repo root can't be found (isolated checkout), records a
    /// known issue instead of failing so the package still builds standalone.
    private func withKnownIssueIfNoRepo(_ body: () throws -> Void) throws {
        if Self.repoRoot() == nil {
            withKnownIssue("privacy manifests unavailable outside the monorepo") {
                try body()
            }
        } else {
            try body()
        }
    }
}
