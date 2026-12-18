import Foundation
import Testing

// MARK: - Reachability of NotificationsFeature's screens and coordinators (CL-098, invariant 28)

/// Every public `View` and every coordinator type in `NotificationsFeature` is
/// constructed by production code — outside its own file, outside every
/// `#Preview` block, outside tests and the DEBUG stub server — or it does not
/// exist. `docs/ios/PUSH-CONTRACT.md` names only types that production sources
/// declare, and a View or coordinator it names must itself be reachable.
///
/// A source scan, because "nothing constructs it" has no runtime witness. It
/// reads the real tree by walking up from `#filePath`.
@Suite("NotificationsFeature reachability")
struct NotificationsFeatureReachabilityTests {

    /// Types whose production use is a static member only. Each entry names the
    /// call production makes; the test checks that call exists. The instance API
    /// of these types has no production construction site (disclosed in the
    /// W5-NOTIFY-PUSH report as a dead-API finding, not hidden here).
    static let staticOnly: [String: String] = [
        // Snooze's fire time (`NotificationSnoozePolicy`, the session owner's
        // Snooze path). The actor's scheduling gate is not composed: a same-day
        // dedup would suppress every reschedule after the first.
        "NotificationCoordinator": "NotificationCoordinator.snoozeFireDate(",
    ]

    @Test("every public View and coordinator in NotificationsFeature has a production construction site")
    func everyViewAndCoordinatorIsConstructed() throws {
        let tree = try SourceTree.load()
        let declared = tree.notificationsFeatureViewsAndCoordinators()
        #expect(declared.contains("NotificationInboxView"), "the scan found no views: it checks nothing")
        #expect(declared.contains("NotificationSettingsView"), "the scan found no views: it checks nothing")

        var unreachable: [String] = []
        for type in declared.sorted() {
            if let call = Self.staticOnly[type] {
                if !tree.productionText(excludingDeclarationOf: type).contains(call) {
                    unreachable.append("\(type) (static-only, but `\(call)` is never called)")
                }
                continue
            }
            if !tree.isConstructedInProduction(type) { unreachable.append(type) }
        }
        #expect(unreachable.isEmpty, "no production construction site: \(unreachable)")
    }

    @Test("PUSH-CONTRACT.md names only types that exist in production sources")
    func pushContractNamesOnlyProductionTypes() throws {
        let tree = try SourceTree.load()
        let doc = try String(contentsOf: tree.root.appending(path: "docs/ios/PUSH-CONTRACT.md"), encoding: .utf8)
        let named = SourceTree.backtickedTypeNames(in: doc)
        #expect(!named.isEmpty, "the document names no type: the check is vacuous")

        let declared = tree.productionDeclaredTypeNames()
        let viewsAndCoordinators = tree.notificationsFeatureViewsAndCoordinators()
        var missing: [String] = []
        for name in named.sorted() {
            guard declared.contains(name) else {
                // A name shaped like one of ours that production does not declare
                // (a deleted screen or coordinator) is a stale claim. Platform
                // names (`UserDefaults`) are not ours and are not checked.
                if SourceTree.looksLikeChapterFlowType(name) {
                    missing.append("\(name) (not declared in production sources)")
                }
                continue
            }
            if viewsAndCoordinators.contains(name), Self.staticOnly[name] == nil,
               !tree.isConstructedInProduction(name) {
                missing.append("\(name) (declared, never constructed by production)")
            }
        }
        #expect(missing.isEmpty, "PUSH-CONTRACT.md describes what production does not execute: \(missing)")
    }
}

// MARK: - Source tree

private struct SourceTree {
    let root: URL
    /// Production Swift files: path relative to the root, and text with every
    /// `#Preview { … }` block removed.
    let production: [(path: String, text: String)]

    static func load(filePath: StaticString = #filePath) throws -> SourceTree {
        var dir = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appending(path: "ChapterFlow.xcodeproj").path) {
            let parent = dir.deletingLastPathComponent()
            guard parent.path != dir.path else { throw ScanError.rootNotFound }
            dir = parent
        }
        var files: [(String, String)] = []
        let roots = ["Packages", "ChapterFlow", "NotificationContent", "NotificationService",
                     "ChapterflowWidgets", "ShareExtension", "ActionExtension", "SharedExtensionKit"]
        for top in roots {
            let base = dir.appending(path: top)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let relative = String(url.path.dropFirst(dir.path.count + 1))
                guard isProduction(relative) else { continue }
                let text = try String(contentsOf: url, encoding: .utf8)
                files.append((relative, stripPreviews(stripCommentLines(text))))
            }
        }
        guard files.count > 50 else { throw ScanError.tooFewFiles(files.count) }
        return SourceTree(root: dir, production: files)
    }

    private static func isProduction(_ path: String) -> Bool {
        let excluded = ["/.build/", "/Tests/", "UITests/", "/TestSupport/", "/Preview/", "PreviewSupport"]
        return !excluded.contains { path.contains($0) }
    }

    /// Drops whole-line `//` comments and `/* … */` blocks: a type named in a
    /// comment (a doc example, a wiring note) is not a construction site.
    static func stripCommentLines(_ text: String) -> String {
        var kept: [Substring] = []
        var inBlock = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if inBlock {
                if trimmed.contains("*/") { inBlock = false }
                continue
            }
            if trimmed.hasPrefix("/*") {
                inBlock = !trimmed.contains("*/")
                continue
            }
            if trimmed.hasPrefix("//") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    /// Removes each `#Preview … { … }` block (a line that starts with
    /// `#Preview`), braces balanced.
    static func stripPreviews(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let marker = rest.range(of: #"(?m)^[ \t]*#Preview\b"#, options: .regularExpression) {
            result += rest[..<marker.lowerBound]
            guard let open = rest[marker.upperBound...].firstIndex(of: "{") else { return result }
            var depth = 0
            var index = open
            while index < rest.endIndex {
                if rest[index] == "{" { depth += 1 }
                if rest[index] == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                index = rest.index(after: index)
            }
            guard index < rest.endIndex else { return result }
            rest = rest[rest.index(after: index)...]
        }
        return result + rest
    }

    /// Public `View` types and every `…Coordinator` type declared in NotificationsFeature.
    func notificationsFeatureViewsAndCoordinators() -> Set<String> {
        let prefix = "Packages/NotificationsFeature/Sources/NotificationsFeature/"
        var names: Set<String> = []
        for file in production where file.path.hasPrefix(prefix) {
            names.formUnion(Self.matches(
                #"public\s+(?:final\s+)?(?:struct|class)\s+(\w+)\s*:\s*[^{]*\bView\b"#, in: file.text
            ))
            names.formUnion(Self.matches(
                #"(?:public\s+)?(?:final\s+)?(?:struct|class|actor)\s+(\w+Coordinator)\b"#, in: file.text
            ))
        }
        return names
    }

    /// The file that declares `type`, if one does.
    private func declaringFile(of type: String) -> String? {
        let pattern = #"(?:struct|class|actor|enum)\s+"# + type + #"\b"#
        return production.first { !Self.matches(pattern, in: $0.text, group: 0).isEmpty }?.path
    }

    /// Production text of every file except the one that declares `type`.
    func productionText(excludingDeclarationOf type: String) -> String {
        let own = declaringFile(of: type)
        return production.filter { $0.path != own }.map(\.text).joined(separator: "\n")
    }

    /// `Type(` or `Type<…>(` outside its own file, previews and tests.
    func isConstructedInProduction(_ type: String) -> Bool {
        let text = productionText(excludingDeclarationOf: type)
        return !Self.matches(#"(?<![\w.])"# + type + #"(?:<[^>()]*>)?\("#, in: text, group: 0).isEmpty
    }

    func productionDeclaredTypeNames() -> Set<String> {
        var names: Set<String> = []
        for file in production {
            names.formUnion(Self.matches(
                #"(?:struct|class|actor|enum|protocol|typealias)\s+(\w+)"#, in: file.text
            ))
        }
        return names
    }

    /// UpperCamel identifiers at the head of a backticked span, minus Apple
    /// framework types (`UN…`, `UI…`, `NS…`, `BG…`) and ALL-CAPS wire strings.
    static func backtickedTypeNames(in doc: String) -> Set<String> {
        var names: Set<String> = []
        for span in matches(#"`([^`\n]+)`"#, in: doc) {
            guard let head = matches(#"^([A-Z][A-Za-z0-9]*)"#, in: span).first else { continue }
            guard head.contains(where: \.isLowercase) else { continue }
            if ["UN", "UI", "NS", "BG"].contains(where: { head.hasPrefix($0) && head.dropFirst(2).first?.isUppercase == true }) {
                continue
            }
            names.insert(head)
        }
        return names
    }

    /// The suffixes ChapterFlow's own screens, coordinators and services use.
    static func looksLikeChapterFlowType(_ name: String) -> Bool {
        let suffixes = ["View", "Coordinator", "Model", "Manager", "Repository", "Bridge", "Scheduler",
                        "Registrar", "Handler", "Authorizer", "Sink", "Policy", "Table", "Dispatch", "Notifications"]
        return suffixes.contains { name.hasSuffix($0) }
    }

    static func matches(_ pattern: String, in text: String, group: Int = 1) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    enum ScanError: Error {
        case rootNotFound
        case tooFewFiles(Int)
    }
}
