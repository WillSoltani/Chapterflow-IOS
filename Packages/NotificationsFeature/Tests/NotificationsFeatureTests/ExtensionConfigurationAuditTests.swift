import Foundation
import Testing

/// CL-036 / CL-095 (invariants 23-24): what the shipped plists and
/// entitlements declare must match what production code implements. Reads the
/// real files by walking up from `#filePath` (``ExtensionConfigurationFiles``),
/// so an edit to the app's configuration is caught by host `swift test`.
@Suite("Extension configuration audit")
struct ExtensionConfigurationAuditTests {

    /// Every app-extension target with an entitlements file
    /// (`find . -name '*.entitlements'` minus the app's `Config/ChapterFlow.entitlements`).
    static let extensionTargets = [
        "ActionExtension", "ChapterflowWidgets", "NotificationContent", "NotificationService", "ShareExtension",
    ]

    /// Production Swift that ships in the app binary: every package's
    /// `Sources` and the app target. Tests, previews of build products and
    /// `.build` are not production.
    private static func productionSwiftSources() throws -> [URL] {
        let root = try ExtensionConfigurationFiles.repositoryRoot()
        var files: [URL] = []
        for top in ["Packages", "ChapterFlow"] {
            let base = root.appendingPathComponent(top)
            guard let walker = FileManager.default.enumerator(atPath: base.path) else { continue }
            for case let relative as String in walker {
                let parts = relative.split(separator: "/")
                if parts.contains(where: { $0 == ".build" || $0 == "Tests" || $0 == "TestSupport" }) {
                    walker.skipDescendants()
                    continue
                }
                if relative.hasSuffix(".swift") { files.append(base.appendingPathComponent(relative)) }
            }
        }
        return files
    }

    @Test("remote-notification is declared only with a silent-push handler")
    func remoteNotificationModeHasAHandler() throws {
        let modes = try ExtensionConfigurationFiles.plist("Config/Info.plist")["UIBackgroundModes"] as? [String]
        let declared = try #require(modes, "Config/Info.plist has no UIBackgroundModes array")

        let sources = try Self.productionSwiftSources()
        #expect(sources.count > 300, "the production scan reached \(sources.count) files")
        let implementsHandler = try sources.contains { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            return text.contains("didReceiveRemoteNotification") && text.contains("fetchCompletionHandler")
        }
        #expect(
            !declared.contains("remote-notification") || implementsHandler,
            """
            UIBackgroundModes declares remote-notification, but no production code implements \
            application(_:didReceiveRemoteNotification:fetchCompletionHandler:) (Guideline 2.5.4)
            """
        )
        // No silent-push sender or handler exists (CL-036), so the mode is gone.
        #expect(!implementsHandler)
        #expect(!declared.contains("remote-notification"))
    }

    @Test("removing remote-notification left audio, fetch and processing unchanged")
    func otherBackgroundModesUnchanged() throws {
        let modes = try ExtensionConfigurationFiles.plist("Config/Info.plist")["UIBackgroundModes"] as? [String]
        #expect(modes == ["audio", "fetch", "processing"])
    }

    @Test("no extension target declares aps-environment")
    func noExtensionDeclaresAPSEnvironment() throws {
        let root = try ExtensionConfigurationFiles.repositoryRoot()
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { name in
                let path = root.appendingPathComponent(name).appendingPathComponent("\(name).entitlements").path
                return FileManager.default.fileExists(atPath: path)
            }
        // The list above is every extension, not a sample (`Config` holds the app's).
        #expect(Set(onDisk) == Set(Self.extensionTargets), "entitlements on disk: \(onDisk.sorted())")

        var offenders: [String] = []
        for target in Self.extensionTargets {
            let entitlements = try ExtensionConfigurationFiles.plist("\(target)/\(target).entitlements")
            if entitlements["aps-environment"] != nil { offenders.append(target) }
        }
        #expect(offenders.isEmpty, "extensions declaring aps-environment: \(offenders)")
    }

    @Test("the app keeps its own aps-environment")
    func appKeepsAPSEnvironment() throws {
        let entitlements = try ExtensionConfigurationFiles.plist("Config/ChapterFlow.entitlements")
        #expect(entitlements["aps-environment"] != nil)
    }
}
