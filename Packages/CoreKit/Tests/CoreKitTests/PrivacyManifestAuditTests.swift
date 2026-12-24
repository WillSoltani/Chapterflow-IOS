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
                // The identifier the API issues to this device and stores with the account.
                "NSPrivacyCollectedDataTypeDeviceID",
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
            // Coarse location is stored with the account's reading sessions, and
            // the device identifier with the account: both are linked.
            for name in ["CoarseLocation", "DeviceID"] {
                let entry = types.first {
                    $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataType\(name)"
                }
                #expect((entry?["NSPrivacyCollectedDataTypeLinked"] as? Bool) == true)
            }
        }
    }

    /// What each data type is used for. Announcements (developer marketing) go
    /// out by email and push, and their recipients can be chosen by plan, by
    /// country and by activity; activity also decides the recommended reading
    /// depth (product personalization). The App Privacy label answers the same.
    static let expectedPurposes: [String: Set<String>] = [
        "EmailAddress": ["AppFunctionality", "DeveloperAdvertising"],
        "Name": ["AppFunctionality"],
        "UserID": ["AppFunctionality"],
        "DeviceID": ["AppFunctionality", "DeveloperAdvertising"],
        "PurchaseHistory": ["AppFunctionality", "DeveloperAdvertising"],
        "OtherUserContent": ["AppFunctionality"],
        "ProductInteraction": [
            "Analytics", "AppFunctionality", "DeveloperAdvertising", "ProductPersonalization"
        ],
        "CoarseLocation": ["Analytics", "DeveloperAdvertising"],
        "CrashData": ["AppFunctionality"],
        "PerformanceData": ["AppFunctionality"],
        "OtherDiagnosticData": ["AppFunctionality"]
    ]

    @Test("main app declares every purpose of each data type, as the App Privacy label answers it")
    func appDataTypePurposes() throws {
        try withKnownIssueIfNoRepo {
            let dict = try load("ChapterFlow/PrivacyInfo.xcprivacy")
            let types = try #require(dict["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
            var declared: [String: Set<String>] = [:]
            for type in types {
                let name = try #require(type["NSPrivacyCollectedDataType"] as? String)
                let purposes = try #require(type["NSPrivacyCollectedDataTypePurposes"] as? [String])
                #expect(purposes.count == Set(purposes).count, "\(name) lists a purpose twice")
                declared[String(name.dropFirst("NSPrivacyCollectedDataType".count))] = Set(
                    purposes.map { String($0.dropFirst("NSPrivacyCollectedDataTypePurpose".count)) }
                )
            }
            #expect(declared == Self.expectedPurposes)

            let root = try #require(Self.repoRoot())
            let package = try JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appendingPathComponent("docs/appstore/appstore-package.json"))
            ) as? [String: Any]
            let label = try #require(
                (package?["app_privacy"] as? [String: Any])?["manifest_purposes"] as? [String: [String]]
            )
            #expect(label.mapValues(Set.init) == declared)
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
        // The widget also compiles the Live Activity attributes and intents from
        // the app folder; both notification extensions link RichNotificationCore.
        // `scanRootsCoverEveryCompiledSource` pins these lists to project.pbxproj.
        let liveActivities = SourceRoot(path: "ChapterFlow/LiveActivities", recursive: true)
        let richNotificationCore = SourceRoot(
            path: "Packages/NotificationsFeature/Sources/RichNotificationCore", recursive: true
        )
        return [
            ("ChapterFlow/PrivacyInfo.xcprivacy", [SourceRoot(path: "ChapterFlow", recursive: true)] + packages),
            ("ShareExtension/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "ShareExtension", recursive: true), extensionKit]),
            ("ActionExtension/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "ActionExtension", recursive: true), extensionKit]),
            ("ChapterflowWidgets/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "ChapterflowWidgets", recursive: true), liveActivities, extensionKit]),
            ("NotificationService/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "NotificationService", recursive: true), richNotificationCore]),
            ("NotificationContent/PrivacyInfo.xcprivacy",
             [SourceRoot(path: "NotificationContent", recursive: true), richNotificationCore])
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

// MARK: - Scan-root coverage against the Xcode project

/// The required-reason scan claims to read "the sources compiled into each of
/// the six targets". That claim is only as good as `shippingTargets`, so this
/// extension reads what `project.pbxproj` actually compiles into each shipping
/// target (its Sources build phase, its synchronized folders, the local-package
/// products it links and every local module those import) and fails when a
/// compiled source lies outside that target's scan roots.
extension PrivacyManifestAuditTests {

    /// One compiled input of a target: a single file, or a directory compiled
    /// whole (a synchronized folder, or a linked local-package module).
    struct CompiledInput: Hashable, CustomStringConvertible {
        let path: String
        let isDirectory: Bool
        var description: String { isDirectory ? "\(path)/**" : path }

        func isCovered(by roots: [SourceRoot]) -> Bool {
            roots.contains { root in
                if isDirectory {
                    return root.recursive && (path == root.path || path.hasPrefix(root.path + "/"))
                }
                if root.recursive { return path.hasPrefix(root.path + "/") }
                return (path as NSString).deletingLastPathComponent == root.path
            }
        }
    }

    /// The project's objects table, read with Foundation's OpenStep plist parser.
    static func projectObjects(root: URL) throws -> (objects: [String: [String: Any]], targets: [String: String]) {
        let url = root.appendingPathComponent("ChapterFlow.xcodeproj/project.pbxproj")
        let plist = try PropertyListSerialization.propertyList(from: try Data(contentsOf: url), format: nil)
        let objects = try #require((plist as? [String: Any])?["objects"] as? [String: [String: Any]])
        var targets: [String: String] = [:]
        for (id, object) in objects where object["isa"] as? String == "PBXNativeTarget" {
            if let name = object["name"] as? String { targets[name] = id }
        }
        return (objects, targets)
    }

    /// The repo-relative path of a `<group>`-relative file or folder reference.
    static func resolvedPath(of id: String, in objects: [String: [String: Any]]) throws -> String {
        var parent: [String: String] = [:]
        for (owner, object) in objects {
            for child in object["children"] as? [String] ?? [] { parent[child] = owner }
        }
        var parts: [String] = []
        var current: String? = id
        while let ref = current, let object = objects[ref] {
            if let path = object["path"] as? String { parts.append(path) }
            let tree = object["sourceTree"] as? String ?? "<group>"
            if tree == "SOURCE_ROOT" { break }
            try #require(tree == "<group>", "\(parts.reversed()) is relative to \(tree), not the repo")
            current = parent[ref]
        }
        return parts.reversed().joined(separator: "/")
    }

    /// Everything the project compiles into `target`, including the source
    /// directory of every local module reachable through its linked products.
    static func compiledInputs(of target: String, root: URL) throws -> Set<CompiledInput> {
        let (objects, targets) = try projectObjects(root: root)
        let targetID = try #require(targets[target], "no native target named \(target) in project.pbxproj")
        let native = try #require(objects[targetID])
        var inputs: Set<CompiledInput> = []
        for phase in native["buildPhases"] as? [String] ?? []
        where objects[phase]?["isa"] as? String == "PBXSourcesBuildPhase" {
            for file in objects[phase]?["files"] as? [String] ?? [] {
                let ref = try #require(objects[file]?["fileRef"] as? String, "build file \(file) has no file reference")
                inputs.insert(CompiledInput(path: try resolvedPath(of: ref, in: objects), isDirectory: false))
            }
        }
        for group in native["fileSystemSynchronizedGroups"] as? [String] ?? [] {
            inputs.insert(CompiledInput(path: try resolvedPath(of: group, in: objects), isDirectory: true))
        }
        var pending: [String] = []
        for dependency in native["packageProductDependencies"] as? [String] ?? [] {
            let product = try #require(objects[dependency]?["productName"] as? String)
            let package = try #require(objects[dependency]?["package"] as? String, "\(product) has no package")
            let packagePath = try #require(
                objects[package]?["relativePath"] as? String, "\(product) is not a local package"
            )
            pending.append("\(packagePath)/Sources/\(product)")
        }
        try inputs.formUnion(localModuleClosure(from: pending, root: root))
        return inputs
    }

    /// The source directories of `start` and of every local module they
    /// import, transitively. A linked product that is not a directory fails.
    static func localModuleClosure(from start: [String], root: URL) throws -> Set<CompiledInput> {
        let packages = root.appendingPathComponent("Packages")
        var modules: [String: String] = [:]
        for package in try FileManager.default.contentsOfDirectory(atPath: packages.path) {
            let sources = packages.appendingPathComponent("\(package)/Sources").path
            for module in (try? FileManager.default.contentsOfDirectory(atPath: sources)) ?? [] {
                modules[module] = "Packages/\(package)/Sources/\(module)"
            }
        }
        // `@testable`/`@preconcurrency`, an access level and a kind (`import struct M.T`) may precede the module.
        let importPattern = try NSRegularExpression(
            pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?"#
                + #"import\s+(?:(?:struct|class|enum|protocol|typealias|func|let|var)\s+)?(\w+)"#,
            options: .anchorsMatchLines
        )
        var seen: Set<String> = []
        var pending = start
        while let directory = pending.popLast() {
            guard seen.insert(directory).inserted else { continue }
            let sources = try swiftSources(of: SourceRoot(path: directory, recursive: true), in: root)
            for file in sources {
                let range = NSRange(file.source.startIndex..., in: file.source)
                for match in importPattern.matches(in: file.source, range: range) {
                    guard let name = Range(match.range(at: 1), in: file.source).map({ String(file.source[$0]) }),
                          let path = modules[name] else { continue }
                    pending.append(path)
                }
            }
        }
        return Set(seen.map { CompiledInput(path: $0, isDirectory: true) })
    }

    @Test("the required-reason scan roots cover every source the project compiles into each shipping target")
    func scanRootsCoverEveryCompiledSource() throws {
        try withKnownIssueIfNoRepo {
            let root = try #require(Self.repoRoot())
            let scanned = try Self.shippingTargets(root: root)
            // Exhaustive over targets too: every non-test native target ships
            // a manifest that the scan visits, and nothing else is listed.
            let (objects, targets) = try Self.projectObjects(root: root)
            let shipping = Set(targets.compactMap { name, id -> String? in
                let type = objects[id]?["productType"] as? String ?? ""
                return type.contains("test") ? nil : name
            })
            let listed = Set(scanned.map { ($0.manifest as NSString).deletingLastPathComponent })
            #expect(listed == shipping, "scanned targets \(listed.sorted()) differ from shipping targets \(shipping.sorted())")
            for target in scanned {
                let name = (target.manifest as NSString).deletingLastPathComponent
                let inputs = try Self.compiledInputs(of: name, root: root)
                try #require(!inputs.isEmpty, "\(name) compiles nothing per project.pbxproj: the check would certify nothing")
                let missed = inputs.filter { !$0.isCovered(by: target.roots) }.map(\.description).sorted()
                #expect(missed.isEmpty, "\(name) compiles \(missed) outside its scan roots \(target.roots)")
            }
        }
    }
}
