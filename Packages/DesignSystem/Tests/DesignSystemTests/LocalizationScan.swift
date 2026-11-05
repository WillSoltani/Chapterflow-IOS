import Foundation

/// Static source + catalog scanner behind ``LocalizationGuardTests``.
///
/// Deliberately parse-by-regex rather than SwiftSyntax: this must run in the
/// `DesignSystem` package test target with no extra dependency, in under a
/// second, on every CI shard. It is a floor, not a ceiling — it can miss a
/// violation, but everything it reports is real, and it terminates
/// unconditionally (a bounded walk over a finite file set; no waiting, so it
/// fails rather than hangs).
enum LocalizationScan {

    // MARK: - Repository

    /// The repository root, derived from this file's compile-time path:
    /// `<root>/Packages/DesignSystem/Tests/DesignSystemTests/LocalizationScan.swift`.
    static let repositoryRoot: URL? = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let marker = url.appendingPathComponent("ChapterFlow.xcodeproj")
        return FileManager.default.fileExists(atPath: marker.path) ? url : nil
    }()

    /// Targets that ship user-facing text. Mirrors `scripts/l10n-extract.sh`
    /// routing, so the guard's scope and the extractor's scope are the same set.
    private static let scanRoots = [
        "Packages", "ChapterFlow", "ChapterflowWidgets",
        "ShareExtension", "ActionExtension", "NotificationContent", "SharedExtensionKit",
    ]

    /// Directories the extractor never routes into a catalog.
    private static let skippedDirectories: Set<String> = [
        ".build", "Tests", "TestSupport", "Fixtures", ".git",
    ]

    /// File-name fragments on `scripts/l10n-extract.sh`'s `DENY_REGEX`, plus
    /// `Inspector` — developer/QA surfaces whose strings must never reach a
    /// translator, so they are out of scope here for the same reason.
    private static let skippedNameFragments = [
        "+Previews", "Gallery", "PreviewSupport", "DebugMenu", "Diagnostics", "Inspector",
    ]

    struct Site: Sendable {
        let line: Int
        let text: String
    }

    struct Literal: Sendable {
        let file: String
        let line: Int
        let text: String
        /// Whether the literal is the first fragment of a `"a" + "b"`
        /// concatenation. Such an argument is a `String` expression, so the
        /// call resolves to the *verbatim* overload and the compiler extracts
        /// nothing — see ``LocalizationScan/concatenatedCopySites()``.
        let isConcatenated: Bool

        init(file: String, line: Int, text: String, isConcatenated: Bool = false) {
            self.file = file
            self.line = line
            self.text = text
            self.isConcatenated = isConcatenated
        }
    }

    enum ScanError: Error, CustomStringConvertible {
        case noRepositoryRoot
        var description: String { "repository root not resolvable from #filePath" }
    }

    // MARK: - Source enumeration

    static func swiftSources() throws -> [String] {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        var results: [String] = []
        for scanRoot in scanRoots {
            let base = root.appendingPathComponent(scanRoot)
            guard let walker = FileManager.default.enumerator(atPath: base.path) else { continue }
            for case let relative as String in walker {
                let components = relative.split(separator: "/").map(String.init)
                if components.contains(where: { skippedDirectories.contains($0) }) {
                    walker.skipDescendants()
                    continue
                }
                guard relative.hasSuffix(".swift") else { continue }
                let name = components.last ?? relative
                guard !skippedNameFragments.contains(where: { name.contains($0) }) else { continue }
                results.append("\(scanRoot)/\(relative)")
            }
        }
        return results.sorted()
    }

    /// Source lines that actually ship, with `#if DEBUG` regions and `#Preview`
    /// blocks removed. Both are excluded by the extractor too, so including
    /// them here would report violations that can never reach a catalog.
    static func liveLines(of relativePath: String) throws -> [Site] {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        return liveLines(inContents: try String(
            contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8
        ))
    }

    /// The same reduction over source held in memory, so a pattern's positive
    /// control runs through the exact pipeline the repository walk uses rather
    /// than a simplified stand-in of it.
    static func liveLines(inContents contents: String) -> [Site] {
        let lines = contents.components(separatedBy: "\n")

        var result: [Site] = []
        var conditionalStack: [Bool] = []
        var debugDepth = 0
        var index = 0

        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("#Preview") {
                var depth = 0
                var opened = false
                while index < lines.count {
                    depth += lines[index].filter { $0 == "{" }.count
                    depth -= lines[index].filter { $0 == "}" }.count
                    if lines[index].contains("{") { opened = true }
                    index += 1
                    if opened && depth <= 0 { break }
                }
                continue
            }
            if trimmed.hasPrefix("#if") {
                let isDebug = trimmed == "#if DEBUG" || trimmed.hasPrefix("#if DEBUG ")
                conditionalStack.append(isDebug)
                if isDebug { debugDepth += 1 }
                index += 1
                continue
            }
            // `#else` of a `#if DEBUG` is shipping code again, so it must be
            // scanned; without this a whole release branch would be invisible.
            if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if let wasDebug = conditionalStack.last, wasDebug {
                    debugDepth -= 1
                    conditionalStack[conditionalStack.count - 1] = false
                }
                index += 1
                continue
            }
            if trimmed.hasPrefix("#endif") {
                if let wasDebug = conditionalStack.popLast(), wasDebug { debugDepth -= 1 }
                index += 1
                continue
            }
            if debugDepth == 0 {
                result.append(Site(line: index + 1, text: lines[index]))
            }
            index += 1
        }
        return result
    }

    // MARK: - Rules

    /// A ternary switching on a comparison against 1 whose branches contain a
    /// string literal — the manual-plural shape. Wrapped continuation lines are
    /// rejoined first, so `x = n == 1` / `? "a"` / `: "b"` on three lines is the
    /// same violation as on one (CL-135: a wrapped ternary evaded this rule).
    static let manualPluralRule = Rule(
        pattern: "(?:==|!=|>=|<=|>|<)\\s*1\\s*\\?[^\n]*\"",
        stripsStringLiterals: false,
        rejoinsWrappedLines: true
    )

    /// A `title`, `subtitle` or `body` of a `UNMutableNotificationContent`
    /// assigned anything but a `String(localized:)` / `AttributedString(localized:)`
    /// expression while the right-hand side holds a string literal: notification
    /// copy no catalog can reach (CL-135). Scoped to files that build notification
    /// content, and evaluated on rejoined lines so a wrapped ternary of literals
    /// counts too.
    static let notificationContentLiteralRule = Rule(
        pattern: "\\.(?:title|subtitle|body)\\s*=(?!=|\\s*(?:String|AttributedString)\\s*\\()[^\n]*\"",
        stripsStringLiterals: false,
        rejoinsWrappedLines: true,
        requiredFileToken: "UNMutableNotificationContent"
    )

    /// An absolute horizontal edge or alignment. String literals are stripped
    /// first: SF Symbol names contain `left`/`right` and auto-mirror.
    static let absoluteEdgeRule = Rule(
        pattern: "\\.(left|right|topLeft|topRight|bottomLeft|bottomRight|leftMirrored|rightMirrored)\\b",
        stripsStringLiterals: true
    )

    /// A `String(format:)` whose format literal glues an ASCII letter directly
    /// onto a conversion specifier — a hardcoded unit abbreviation (`%dd`,
    /// `%.1fk`). Hex/byte formats (`%02x`, `%02.2hhx`) end at the conversion
    /// character and correctly do not match.
    static let formatUnitRule = Rule(
        pattern: "String\\(format:\\s*\"[^\"]*"
            + "%(?:[0-9]+\\$)?[-+ 0#']*[0-9]*(?:\\.[0-9]+)?(?:hh|h|ll|l|q|L|z|t|j)?"
            + "[@diouxXeEfgGaAcsSp][A-Za-z]",
        stripsStringLiterals: false
    )

    struct Rule: Sendable {
        let pattern: String
        let stripsStringLiterals: Bool
        /// Evaluate each statement with its wrapped continuation lines joined
        /// onto the line it starts on (``rejoinWrappedLines(_:)``).
        var rejoinsWrappedLines = false
        /// When set, only a file whose source contains this token is scanned.
        var requiredFileToken: String?
    }

    static func count(rule: Rule) throws -> [String: [Site]] {
        let regex = try NSRegularExpression(pattern: rule.pattern)
        var hits: [String: [Site]] = [:]
        for file in try swiftSources() {
            let lines = try liveLines(of: file)
            if let token = rule.requiredFileToken, !lines.contains(where: { $0.text.contains(token) }) { continue }
            let found = matches(of: rule, regex: regex, in: lines)
            if !found.isEmpty { hits[file] = found }
        }
        return hits
    }

    /// The same rule evaluation over source held in memory, so a rule's
    /// positive control drives the shipping matcher rather than a
    /// reimplementation of it.
    ///
    /// `R4` (``absoluteEdgeRule``) is why this exists. Its expected count is 0,
    /// so it has no register, so `assertPerFile`'s "settled" branch — the thing
    /// that fails when any other rule's pattern stops matching — can never fire
    /// for it. Without a control, a future edit that breaks the pattern leaves
    /// §6's zero-tolerance claim enforced by nothing, silently and permanently.
    static func count(rule: Rule, inContents contents: String) throws -> [Site] {
        let lines = liveLines(inContents: contents)
        if let token = rule.requiredFileToken, !lines.contains(where: { $0.text.contains(token) }) { return [] }
        return matches(
            of: rule,
            regex: try NSRegularExpression(pattern: rule.pattern),
            in: lines
        )
    }

    /// Joins each wrapped continuation onto the line its statement starts on,
    /// keeping that first line's number. A line continues the previous one when
    /// it starts with a ternary `?` or `:`, or when the previous line ends with a
    /// dangling `=`, ` ?` or ` :`. Comments are stripped first, so a `//` on one
    /// line cannot swallow the next.
    static func rejoinWrappedLines(_ sites: [Site]) -> [Site] {
        var joined: [Site] = []
        for site in sites {
            let code = stripLineComment(site.text)
            let trimmed = code.trimmingCharacters(in: .whitespaces)
            if let previous = joined.last {
                let tail = previous.text.trimmingCharacters(in: .whitespaces)
                let continues = trimmed.hasPrefix("?") || trimmed.hasPrefix(":")
                    || tail.hasSuffix("=") || tail.hasSuffix(" ?") || tail.hasSuffix(" :")
                if continues && !trimmed.isEmpty {
                    joined[joined.count - 1] = Site(line: previous.line, text: tail + " " + trimmed)
                    continue
                }
            }
            joined.append(Site(line: site.line, text: code))
        }
        return joined
    }

    private static func matches(
        of rule: Rule,
        regex: NSRegularExpression,
        in sites: [Site]
    ) -> [Site] {
        var found: [Site] = []
        for site in rule.rejoinsWrappedLines ? rejoinWrappedLines(sites) : sites {
            // Comments are stripped first, always: a doc comment that quotes
            // the very pattern it explains must not read as a violation.
            let code = stripLineComment(site.text)
            let subject = rule.stripsStringLiterals ? stripStringLiterals(code) : code
            let range = NSRange(subject.startIndex..., in: subject)
            guard regex.firstMatch(in: subject, range: range) != nil else { continue }
            let shown = site.text.trimmingCharacters(in: .whitespaces)
            found.append(Site(line: site.line, text: String(shown.prefix(140))))
        }
        return found
    }

    /// Drops everything from an unquoted `//` to end of line.
    static func stripLineComment(_ line: String) -> String {
        var result = ""
        var inLiteral = false
        var escaped = false
        var previous: Character?
        for character in line {
            if escaped { result.append(character); escaped = false; previous = character; continue }
            if inLiteral && character == "\\" {
                result.append(character)
                escaped = true
                previous = character
                continue
            }
            if character == "\"" { inLiteral.toggle() }
            if !inLiteral && character == "/" && previous == "/" {
                result.removeLast()
                return result
            }
            result.append(character)
            previous = character
        }
        return result
    }

    static func stripStringLiterals(_ line: String) -> String {
        var result = ""
        var inLiteral = false
        var escaped = false
        for character in line {
            if escaped { escaped = false; continue }
            if character == "\\" && inLiteral { escaped = true; continue }
            if character == "\"" { inLiteral.toggle(); result.append("\""); continue }
            if !inLiteral { result.append(character) }
        }
        return result
    }

    // MARK: - Catalog-key shapes

    /// Whether a catalog key welds a substitution onto the end of a *word*.
    ///
    /// `%lld item%@` is the extracted form of `"\(n) item\(n == 1 ? "" : "s")"`,
    /// and `%lld/%lld min%@` of a conditionally appended marker: in both cases a
    /// translator receives a word fragment with a hole in it. Adjacent
    /// specifiers (`%lld%@`) are NOT this — the letter before the hole there is
    /// the `d` of `%lld`, so the key is tokenized rather than pattern-matched.
    static func carriesGluedSubstitution(_ key: String) -> Bool {
        guard let specifier = try? NSRegularExpression(
            pattern: "%%|%(?:[0-9]+\\$)?[-+ 0#']*[0-9]*(?:\\.[0-9]+)?(?:hh|h|ll|l|q|L|z|t|j)?[@a-zA-Z]"
        ) else { return false }
        var cursor = key.startIndex
        for match in specifier.matches(in: key, range: NSRange(key.startIndex..., in: key)) {
            guard let matched = Range(match.range, in: key) else { continue }
            let literalRun = key[cursor..<matched.lowerBound]
            // A hole immediately after literal text ending in a letter.
            if key[matched] != "%%", let last = literalRun.last, last.isLetter { return true }
            cursor = matched.upperBound
        }
        return false
    }

    // MARK: - Verbatim prose helpers

    /// A member that returns `String` **and** is handed straight to `Text` or an
    /// accessibility modifier in the same file.
    ///
    /// `Text(heading)` where `heading` is a `String` renders *verbatim*: the
    /// value never becomes a `LocalizedStringKey`, so the extractor never sees
    /// it and the catalog never gets it. Nothing else in this suite can see
    /// that — the literal is in a `return`, not in a `Text("…")` — which is why
    /// it survived P10.11 and was only found by a pseudo-locale run.
    ///
    /// Two conditions must both hold before a site is reported, which is what
    /// keeps this from flagging every `String` helper in the app:
    /// the member's type is `String`, and its own name is passed bare to a
    /// localizing API somewhere in the file.
    static func verbatimProseHelpers() throws -> [String: [Site]] {
        let declaration = try NSRegularExpression(
            pattern: "\\bvar\\s+(\\w+)\\s*:\\s*String\\s*\\{"
                + "|\\bfunc\\s+(\\w+)\\s*\\([^)]*\\)\\s*->\\s*String\\s*\\{"
        )
        var hits: [String: [Site]] = [:]
        for file in try swiftSources() where try fileImportsSwiftUI(file) {
            let lines = try liveLines(of: file).map { Site(line: $0.line, text: stripLineComment($0.text)) }
            let sinks = try localizingSinkIdentifiers(in: lines)
            guard !sinks.isEmpty else { continue }

            for (offset, site) in lines.enumerated() {
                guard let name = firstCapture(of: declaration, in: site.text), sinks.contains(name) else {
                    continue
                }
                let sites = try proseSites(inBodyFrom: offset, of: lines)
                if !sites.isEmpty { hits[file, default: []].append(contentsOf: sites) }
            }
        }
        return hits
    }

    /// Identifiers handed bare (not as a literal) to `Text`, `Label`, or an
    /// accessibility modifier — the places a `String` becomes visible copy.
    private static func localizingSinkIdentifiers(in lines: [Site]) throws -> Set<String> {
        let sink = try NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_.])(?:Text|Label)\\(\\s*(\\w+)"
                + "|\\.accessibility(?:Label|Value|Hint)\\(\\s*(\\w+)"
        )
        var identifiers: Set<String> = []
        for site in lines {
            let range = NSRange(site.text.startIndex..., in: site.text)
            for match in sink.matches(in: site.text, range: range) {
                if let name = capture(of: match, in: site.text) { identifiers.insert(name) }
            }
        }
        return identifiers
    }

    /// Lines of the brace-balanced body starting at `offset` that contain prose:
    /// a literal with a space and a lowercase letter, so an identifier, a format
    /// key, or a symbol name does not qualify.
    private static func proseSites(inBodyFrom offset: Int, of lines: [Site]) throws -> [Site] {
        let prose = try NSRegularExpression(pattern: "\"[^\"\\\\]*[a-z][^\"\\\\]* [^\"\\\\]*\"")
        var found: [Site] = []
        var depth = 0
        var opened = false
        for body in lines[offset...] {
            depth += body.text.filter { $0 == "{" }.count
            depth -= body.text.filter { $0 == "}" }.count
            if body.text.contains("{") { opened = true }
            let range = NSRange(body.text.startIndex..., in: body.text)
            if prose.firstMatch(in: body.text, range: range) != nil {
                let shown = body.text.trimmingCharacters(in: .whitespaces)
                found.append(Site(line: body.line, text: String(shown.prefix(120))))
            }
            if opened && depth <= 0 { break }
        }
        return found
    }

    /// The first non-empty capture group of the first match, if any.
    private static func firstCapture(of regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return capture(of: match, in: text)
    }

    private static func capture(of match: NSTextCheckingResult, in text: String) -> String? {
        for group in 1..<match.numberOfRanges where match.range(at: group).location != NSNotFound {
            if let range = Range(match.range(at: group), in: text) { return String(text[range]) }
        }
        return nil
    }

    private static func fileImportsSwiftUI(_ relativePath: String) throws -> Bool {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        let contents = try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
        return contents.contains("import SwiftUI")
    }

    // MARK: - Catalog matching

    /// Every committed catalog, in the order `scripts/l10n-extract.sh` writes
    /// them. The app catalog is first because it is the one that localizes all
    /// ~16 packages (`docs/LOCALIZATION.md` §2).
    static let catalogPaths = [
        "ChapterFlow/Localizable.xcstrings",
        "ChapterflowWidgets/Localizable.xcstrings",
        "NotificationContent/Localizable.xcstrings",
        "ShareExtension/Localizable.xcstrings",
        "ActionExtension/Localizable.xcstrings",
    ]

    static func catalogKeys() throws -> Set<String> {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        var keys: Set<String> = []
        for catalog in catalogPaths {
            let data = try Data(contentsOf: root.appendingPathComponent(catalog))
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let strings = json?["strings"] as? [String: Any] ?? [:]
            keys.formUnion(strings.keys)
        }
        return keys
    }

    /// Sentinel standing in for "some interpolated value goes here".
    private static let hole: Character = "\u{1}"

    /// Both sides are reduced to the same shape so an interpolated literal can
    /// be matched against a catalog key without knowing the argument's type:
    /// `"\(n) of \(m)"` and `"%lld of %lld"` both become `"␁ of ␁"`.
    static func keyShapes(of keys: Set<String>) -> Set<String> {
        Set(keys.map(shapeOfCatalogKey))
    }

    static func catalogContains(_ literal: String, keys: Set<String>, shapes: Set<String>) -> Bool {
        let shape = shapeOfSourceLiteral(literal)
        return keys.contains(literal) || shapes.contains(shape)
    }

    /// `%%` is a literal per-cent sign; anything else matching a `printf`
    /// specifier is a hole.
    static func shapeOfCatalogKey(_ key: String) -> String {
        let specifier = try? NSRegularExpression(
            pattern: "%%|%(?:[0-9]+\\$)?[-+ 0#']*[0-9]*(?:\\.[0-9]+)?(?:hh|h|ll|l|q|L|z|t|j)?[@a-zA-Z]"
        )
        guard let specifier else { return key }
        var result = ""
        var cursor = key.startIndex
        let range = NSRange(key.startIndex..., in: key)
        for match in specifier.matches(in: key, range: range) {
            guard let matched = Range(match.range, in: key) else { continue }
            result += key[cursor..<matched.lowerBound]
            result.append(key[matched] == "%%" ? "%" : hole)
            cursor = matched.upperBound
        }
        result += key[cursor...]
        return result
    }

    /// Unescapes the Swift literal, then replaces each `\(…)` interpolation
    /// (brace-balanced, so nested parentheses survive) with the same hole.
    static func shapeOfSourceLiteral(_ literal: String) -> String {
        let unescaped = unescape(literal)
        var result = ""
        var characters = Array(unescaped)
        var index = 0
        while index < characters.count {
            if characters[index] == "\\", index + 1 < characters.count, characters[index + 1] == "(" {
                var depth = 0
                var cursor = index + 1
                while cursor < characters.count {
                    if characters[cursor] == "(" { depth += 1 }
                    if characters[cursor] == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    cursor += 1
                }
                result.append(hole)
                index = cursor + 1
                continue
            }
            result.append(characters[index])
            index += 1
        }
        characters = []
        return result
    }

    private static func unescape(_ literal: String) -> String {
        var result = ""
        let characters = Array(literal)
        var index = 0
        while index < characters.count {
            guard characters[index] == "\\", index + 1 < characters.count else {
                result.append(characters[index])
                index += 1
                continue
            }
            let next = characters[index + 1]
            switch next {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "0": result.append("\0")
            case "(": result.append("\\(")     // interpolation marker, preserved
            case "u":
                // `\u{201C}` is a real character in the catalog key, not four
                // literal characters; without this every typographic quote and
                // ellipsis read as an uncatalogued string.
                guard index + 2 < characters.count, characters[index + 2] == "{",
                      let close = characters[(index + 3)...].firstIndex(of: "}"),
                      let scalarValue = UInt32(String(characters[(index + 3)..<close]), radix: 16),
                      let scalar = Unicode.Scalar(scalarValue) else {
                    result.append(next)
                    index += 2
                    continue
                }
                result.append(Character(scalar))
                index = close + 1
                continue
            default: result.append(next)
            }
            index += 2
        }
        return result
    }
}
