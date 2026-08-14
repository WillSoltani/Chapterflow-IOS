import Foundation

/// Call-site scanner for the **`String`-parameter component layer** — the hole
/// `LocalizationScan` cannot see.
///
/// `LocalizationScan.userFacingLiterals()` matches a fixed list of SwiftUI
/// initialisers and modifiers, all of which take `LocalizedStringKey`. But the
/// app renders most of its copy through its *own* components, and those declare
/// their copy as `String`:
///
/// ```swift
/// public struct CFEmptyState: View {
///     private let title: String        // ← StringProtocol, not LocalizedStringKey
///     …
///     Label(title, systemImage: systemImage)   // ← renders verbatim
/// }
/// ```
///
/// `CFEmptyState(title: "No Results")` is therefore a hardcoded user-facing
/// string that no catalog will ever carry, and that `R1` reports as absent from
/// nothing because it never sees it. Same shape in `CFErrorState`,
/// `AuthSecureField`, and in per-file `sectionHeader(_ title: String)` helpers.
///
/// Two scans live here:
///
/// - ``components()`` **discovers** the offending parameters instead of
///   hardcoding them, so a *new* component of the same shape is a lane failure
///   rather than a silent gap (`R7a` pins the discovered set against a written
///   register).
/// - ``literalArgumentSites(components:)`` and ``localViewHelperLiteralSites()``
///   find the literals actually passed to them (`R7b`).
///
/// Like `LocalizationScan` this is a bounded regex/character scan, not
/// SwiftSyntax: it terminates unconditionally over a finite file set, it is a
/// floor rather than a ceiling, and everything it reports is real.
enum LocalizationComponentScan {

    // MARK: - Scope

    /// The shared component layer: packages whose views take copy as a
    /// parameter and render it, so the literal lives at a call site in some
    /// *other* package. Feature-local views are covered instead by
    /// ``localViewHelperLiteralSites()``.
    static let componentLayerRoots = [
        "Packages/DesignSystem/Sources",
        "Packages/AuthKit/Sources",
    ]

    /// A component whose initialiser takes user-facing copy as `String`.
    struct Component: Sendable {
        let name: String
        /// Parameter labels that reach a localizing sink inside the component.
        let userFacingParameters: Set<String>
        /// True when the component takes its copy as `_ label: String`.
        let acceptsUnlabelledFirstArgument: Bool
    }

    // MARK: - Discovery

    /// Every component-layer `struct` with a stored `String` property that is
    /// rendered as visible copy, keyed by type name.
    static func components() throws -> [String: Component] {
        var result: [String: Component] = [:]
        for file in try LocalizationScan.swiftSources()
        where componentLayerRoots.contains(where: { file.hasPrefix($0) }) {
            let doc = try document(of: file)
            let sinks = sinkIdentifiers(in: doc)
            guard !sinks.isEmpty else { continue }
            for declaration in try structDeclarations(in: file) {
                let userFacing = declaration.storedStringProperties.intersection(sinks)
                guard !userFacing.isEmpty else { continue }
                result[declaration.name] = Component(
                    name: declaration.name,
                    userFacingParameters: userFacing,
                    acceptsUnlabelledFirstArgument:
                        !declaration.unlabelledStringParameters.isDisjoint(with: userFacing)
                )
            }
        }
        return result
    }

    private struct StructDeclaration {
        let name: String
        var storedStringProperties: Set<String> = []
        var unlabelledStringParameters: Set<String> = []
    }

    /// Stored `String` properties and `_ x: String` initialiser parameters,
    /// attributed to the `struct` that lexically contains them.
    ///
    /// A computed property (`var x: String {`) is deliberately excluded — that
    /// is `R6`'s territory, and it has no call-site parameter to check.
    private static func structDeclarations(in file: String) throws -> [StructDeclaration] {
        var declarations: [StructDeclaration] = []
        var stack: [(index: Int, depth: Int)] = []
        var depth = 0
        for site in try LocalizationScan.liveLines(of: file) {
            let code = LocalizationScan.stripLineComment(site.text)
            let trimmed = code.trimmingCharacters(in: .whitespaces)
            if let name = firstCapture(Patterns.structHeader, in: trimmed) {
                declarations.append(StructDeclaration(name: name))
                stack.append((declarations.count - 1, depth))
            } else if let last = stack.last {
                if let property = firstCapture(Patterns.storedStringProperty, in: trimmed) {
                    declarations[last.index].storedStringProperties.insert(property)
                } else if let parameter = firstCapture(Patterns.unlabelledStringParameter, in: trimmed) {
                    declarations[last.index].unlabelledStringParameters.insert(parameter)
                }
            }
            depth += code.filter { $0 == "{" }.count
            depth -= code.filter { $0 == "}" }.count
            while let last = stack.last, depth <= last.depth { stack.removeLast() }
        }
        return declarations
    }

    /// Identifiers that appear in the *first argument* of something that
    /// renders visible copy. Taken as whole tokens rather than as a bare
    /// identifier, because a placeholder often arrives through an expression
    /// (`TextField(placeholder.isEmpty ? label : placeholder, …)`) and both
    /// names are user-facing there.
    private static func sinkIdentifiers(in doc: Doc) -> Set<String> {
        var identifiers: Set<String> = []
        for sink in Patterns.copySinks {
            for open in callOpenParens(of: sink, in: doc) {
                guard let arguments = arguments(from: open, in: doc), let first = arguments.first else { continue }
                identifiers.formUnion(identifierTokens(in: first.range, of: doc))
            }
        }
        return identifiers
    }

    // MARK: - Call sites

    /// Every string literal passed to a discovered user-facing `String`
    /// parameter, by file.
    static func literalArgumentSites(components: [String: Component]) throws -> [String: [LocalizationScan.Site]] {
        var hits: [String: [LocalizationScan.Site]] = [:]
        for file in try LocalizationScan.swiftSources() {
            let doc = try document(of: file)
            for (name, component) in components {
                for open in callOpenParens(of: name, in: doc) {
                    guard let arguments = arguments(from: open, in: doc) else { continue }
                    for (index, argument) in arguments.enumerated()
                    where isUserFacing(argument, at: index, of: component) {
                        for literal in stringLiterals(in: argument.range, of: doc) {
                            hits[file, default: []].append(
                                LocalizationScan.Site(
                                    line: doc.lines[literal.index],
                                    text: "\(name)(\(argument.label ?? "_"): \(literal.text.debugDescription))"
                                )
                            )
                        }
                    }
                }
            }
        }
        return hits.mapValues { $0.sorted { ($0.line, $0.text) < ($1.line, $1.text) } }
    }

    private static func isUserFacing(_ argument: Argument, at index: Int, of component: Component) -> Bool {
        if let label = argument.label { return component.userFacingParameters.contains(label) }
        return index == 0 && component.acceptsUnlabelledFirstArgument
    }

    /// Literals passed to a *file-local* view builder that takes its copy
    /// positionally as `String` — `private func sectionHeader(_ title: String)
    /// -> some View`, the same defect one scope down from a shared component.
    static func localViewHelperLiteralSites() throws -> [String: [LocalizationScan.Site]] {
        var hits: [String: [LocalizationScan.Site]] = [:]
        for file in try LocalizationScan.swiftSources() {
            let doc = try document(of: file)
            let helpers = helperNames(in: doc)
            guard !helpers.isEmpty else { continue }
            for helper in helpers {
                for open in callOpenParens(of: helper, in: doc) where !isDeclaration(at: open, in: doc) {
                    guard let first = arguments(from: open, in: doc)?.first, first.label == nil else { continue }
                    for literal in stringLiterals(in: first.range, of: doc) {
                        hits[file, default: []].append(
                            LocalizationScan.Site(line: doc.lines[literal.index], text: "\(helper)(\(literal.text.debugDescription))")
                        )
                    }
                }
            }
        }
        return hits.mapValues { $0.sorted { ($0.line, $0.text) < ($1.line, $1.text) } }
    }

    private static func helperNames(in doc: Doc) -> Set<String> {
        let text = doc.text
        let range = NSRange(text.startIndex..., in: text)
        var names: Set<String> = []
        for match in Patterns.localViewHelper.matches(in: text, range: range) {
            guard let captured = Range(match.range(at: 1), in: text) else { continue }
            names.insert(String(text[captured]))
        }
        return names
    }

    /// Whether the identifier immediately before this call is `func`, i.e. this
    /// occurrence is the declaration rather than a call to it.
    private static func isDeclaration(at open: Int, in doc: Doc) -> Bool {
        var cursor = open - 1
        while cursor >= 0, doc.chars[cursor].isLetter || doc.chars[cursor].isNumber || doc.chars[cursor] == "_" {
            cursor -= 1
        }
        while cursor >= 0, doc.chars[cursor] == " " { cursor -= 1 }
        return cursor >= 3 && String(doc.chars[(cursor - 3)...cursor]) == "func"
    }

    // MARK: - Lexing primitives
    //
    // Character-level primitives behind ``LocalizationComponentScan``.
    //
    // A call like `CFEmptyState(systemImage: "…", title: "…", description: "…")`
    // spans several lines, so the line-at-a-time matching `LocalizationScan` uses
    // cannot attribute a literal to a parameter. These helpers flatten a file's
    // *shipping* lines (`#if DEBUG` regions, `#Preview` bodies and comments already
    // removed) into one character buffer with a line number per character, then
    // walk it with an explicit brace/paren/quote state machine.
    //
    // Every walk is bounded by the buffer length, so this fails rather than hangs.

    // MARK: - Flattened document

    /// A file's shipping characters, the source line each one came from, and a
    /// one-pass index of every call in the file.
    struct Doc {
        let chars: [Character]
        let lines: [Int]
        let text: String
        /// Callee name → index of the `(` opening each call to it. A call
        /// reached through a member access is keyed with its dot
        /// (`.accessibilityLabel`), so a bare `Text(` and a `view.Text(` are
        /// never confused. Built once per file: the whole scan is one pass over
        /// the buffer rather than one pass per name.
        let calls: [String: [Int]]
    }

    static func document(of file: String) throws -> Doc {
        var chars: [Character] = []
        var lines: [Int] = []
        for site in try LocalizationScan.liveLines(of: file) {
            for character in LocalizationScan.stripLineComment(site.text) {
                chars.append(character)
                lines.append(site.line)
            }
            chars.append("\n")
            lines.append(site.line)
        }
        return Doc(chars: chars, lines: lines, text: String(chars), calls: callIndex(of: chars))
    }

    /// Every `identifier(` in the buffer, skipping string-literal contents so a
    /// call written inside a literal is not indexed as code.
    private static func callIndex(of chars: [Character]) -> [String: [Int]] {
        var calls: [String: [Int]] = [:]
        var current = ""
        var currentStart = 0
        var index = 0
        while index < chars.count {
            let character = chars[index]
            if character == "\"" {
                current = ""
                index = endOfStringLiteral(from: index, chars: chars) + 1
                continue
            }
            if isIdentifierCharacter(character) {
                if current.isEmpty { currentStart = index }
                current.append(character)
                index += 1
                continue
            }
            if !current.isEmpty, character == "(" {
                let dotted = currentStart > 0 && chars[currentStart - 1] == "."
                calls[dotted ? ".\(current)" : current, default: []].append(index)
            }
            current = ""
            index += 1
        }
        return calls
    }

    // MARK: - Patterns

    enum Patterns {
        static let structHeader = expression(
            "^(?:(?:public|internal|fileprivate|private|final|@\\w+)\\s+)*struct\\s+(\\w+)"
        )
        /// A *stored, injected* `String` property: no `{` (that is a computed
        /// property, which has no call-site parameter and is `R6`'s territory)
        /// and no `=` (that is a value the type derives for itself, not copy a
        /// caller passes in).
        static let storedStringProperty = expression(
            "^(?:@\\w+\\s+)*(?:(?:public|internal|fileprivate|private)\\s+)?(?:let|var)\\s+(\\w+)"
                + "\\s*:\\s*String\\??\\s*$"
        )
        static let unlabelledStringParameter = expression("^_\\s+(\\w+)\\s*:\\s*String\\??")
        static let localViewHelper = expression(
            "func\\s+(\\w+)\\s*\\(\\s*_\\s+\\w+\\s*:\\s*String[^)]*\\)\\s*->\\s*some\\s+View"
        )

        /// Things that render a value as visible copy. An identifier reaching
        /// the first argument of any of these is user-facing by definition.
        static let copySinks = [
            "Text", "Label", "Button", "TextField", "SecureField", "Toggle", "Picker",
            "NavigationLink", "Link", "ContentUnavailableView", "LabeledContent", "Stepper",
            ".accessibilityLabel", ".accessibilityValue", ".accessibilityHint", ".navigationTitle",
        ]

        private static func expression(_ pattern: String) -> NSRegularExpression {
            // Force-try: these are compile-time-constant patterns. A failure here
            // is a bug in this file, and crashing the test names it immediately.
            // swiftlint:disable:next force_try
            try! NSRegularExpression(pattern: pattern)
        }
    }

    static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captured])
    }

    // MARK: - Call sites

    /// Index of the `(` opening each call to `name`, from the document's
    /// pre-built index. A bare type or function name never matches a member
    /// access of the same name (`foo.Text(` is keyed `.Text`), and a modifier is
    /// looked up with its leading dot.
    static func callOpenParens(of name: String, in doc: Doc) -> [Int] {
        doc.calls[name] ?? []
    }

    struct Argument {
        let label: String?
        let range: Range<Int>
    }

    /// Top-level arguments of the call whose `(` sits at `open`, or `nil` when
    /// the call does not close inside the file (an unbalanced parse is reported
    /// as nothing rather than as a violation).
    static func arguments(from open: Int, in doc: Doc) -> [Argument]? {
        var depth = 0
        var index = open
        var start = open + 1
        var result: [Argument] = []
        while index < doc.chars.count {
            let character = doc.chars[index]
            if character == "\"" {
                index = endOfStringLiteral(from: index, chars: doc.chars) + 1
                continue
            }
            if character == "(" || character == "[" || character == "{" {
                depth += 1
            } else if character == ")" || character == "]" || character == "}" {
                depth -= 1
                if depth == 0 {
                    if start < index { result.append(argument(start..<index, in: doc)) }
                    return result
                }
            } else if character == "," && depth == 1 {
                result.append(argument(start..<index, in: doc))
                start = index + 1
            }
            index += 1
        }
        return nil
    }

    private static func argument(_ range: Range<Int>, in doc: Doc) -> Argument {
        var start = range.lowerBound
        while start < range.upperBound, doc.chars[start].isWhitespace { start += 1 }
        var cursor = start
        var identifier = ""
        while cursor < range.upperBound, isIdentifierCharacter(doc.chars[cursor]) {
            identifier.append(doc.chars[cursor])
            cursor += 1
        }
        var probe = cursor
        while probe < range.upperBound, doc.chars[probe] == " " { probe += 1 }
        guard !identifier.isEmpty, probe < range.upperBound, doc.chars[probe] == ":",
              probe + 1 >= range.upperBound || doc.chars[probe + 1] != ":" else {
            return Argument(label: nil, range: start..<range.upperBound)
        }
        return Argument(label: identifier, range: (probe + 1)..<range.upperBound)
    }

    // MARK: - Literals and identifiers

    struct FoundLiteral {
        let index: Int
        let text: String
    }

    /// String literals inside `range` that carry visible copy: a letter is
    /// required, and an SF Symbol name is excluded.
    ///
    /// Symbol names matter because a `String`-typed view builder often takes
    /// one (`benefitRow("book.closed.fill")`). A symbol name is not copy, has
    /// no translation, and reporting it would train the reader to ignore this
    /// lane. The test is deliberately narrow — lowercase dot-separated segments
    /// only — so `"Couldn't load. Try again."` is never mistaken for one.
    static func stringLiterals(in range: Range<Int>, of doc: Doc) -> [FoundLiteral] {
        var found: [FoundLiteral] = []
        var index = range.lowerBound
        while index < range.upperBound {
            guard doc.chars[index] == "\"" else { index += 1; continue }
            let close = endOfStringLiteral(from: index, chars: doc.chars)
            guard close < range.upperBound else { break }
            let content = String(doc.chars[(index + 1)..<close])
            if content.contains(where: { $0.isLetter }), !isSymbolName(content) {
                found.append(FoundLiteral(index: index, text: content))
            }
            index = close + 1
        }
        return found
    }

    static func isSymbolName(_ literal: String) -> Bool {
        guard literal.contains(".") else { return false }
        let segments = literal.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count > 1 else { return false }
        return segments.allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy { $0.isLowercase && $0.isASCII || $0.isNumber }
        }
    }

    /// Identifier tokens in `range`, ignoring anything inside a string literal.
    static func identifierTokens(in range: Range<Int>, of doc: Doc) -> Set<String> {
        var tokens: Set<String> = []
        var current = ""
        var index = range.lowerBound
        while index < range.upperBound {
            let character = doc.chars[index]
            if character == "\"" {
                if !current.isEmpty { tokens.insert(current); current = "" }
                index = endOfStringLiteral(from: index, chars: doc.chars) + 1
                continue
            }
            if isIdentifierCharacter(character) {
                current.append(character)
            } else if !current.isEmpty {
                tokens.insert(current)
                current = ""
            }
            index += 1
        }
        if !current.isEmpty { tokens.insert(current) }
        return tokens
    }

    /// Index of the closing quote of the literal opening at `open`, or the last
    /// index when the literal never closes.
    static func endOfStringLiteral(from open: Int, chars: [Character]) -> Int {
        var index = open + 1
        while index < chars.count {
            if chars[index] == "\\" { index += 2; continue }
            if chars[index] == "\"" { return index }
            index += 1
        }
        return chars.count - 1
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}
