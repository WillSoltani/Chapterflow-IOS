import Foundation

/// R1's half of ``LocalizationScan``: which literals are *user-facing*.
///
/// Split out of `LocalizationScan.swift` when the matcher stopped being
/// line-anchored — the document machinery below plus the sink inventory is a
/// unit of its own, and the file it came from was at its length ceiling.
///
/// **Matching is over the whole file, not per line.** The first version matched
/// each source line independently, so a call the formatter had split across
/// lines was invisible:
///
/// ```swift
/// AttributedString(
///     localized: "Deleting your account is permanent."
/// )
/// ```
///
/// That is not hypothetical — `.searchable(text:placement:prompt:)` is written
/// exactly that way in `NotebookView` and `GlobalSearchView`, because it does
/// not fit in 120 columns. A guard that a line break defeats is a guard that
/// `swiftlint`'s line-length rule can switch off.
extension LocalizationScan {

    /// A file's shipping source rejoined into one document.
    ///
    /// Lines are comment-stripped first and keep their original numbers, so a
    /// match that spans a line break is still reported at the line the call
    /// *starts* on — the line a reader has to go and edit.
    struct Document {
        let text: String
        private let sites: [Site]

        init(sites: [Site]) {
            self.sites = sites
            self.text = sites.map(\.text).joined(separator: "\n")
        }

        /// The source line a match starting at `index` belongs to. The joined
        /// text uses exactly one `\n` per site, so counting them is exact.
        func line(startingAt index: String.Index) -> Int {
            var offset = 0
            for character in text[text.startIndex..<index] where character == "\n" { offset += 1 }
            guard offset < sites.count else { return sites.last?.line ?? 0 }
            return sites[offset].line
        }
    }

    /// SwiftUI initialisers and modifiers whose first argument is a
    /// `LocalizedStringKey`, plus `String(localized:)` and `.searchable`'s
    /// prompt. Every one of these ends up in a catalog when the extractor runs;
    /// a literal here that is in no catalog is a literal no translator will
    /// ever see.
    ///
    /// `.alert`, `.confirmationDialog` and `.searchable(prompt:)` were missing
    /// until round 3 — §2 of `docs/LOCALIZATION.md` had listed `.alert` and
    /// `.confirmationDialog` as extracted since P10.11, so the document claimed
    /// a guarantee the lane did not check. Nine live sites (five alert titles,
    /// four search prompts) were unguarded.
    static let literalPatterns = [
        // Initialisers taking the key as the first argument.
        "(?<![A-Za-z0-9_.])(?:Text|Label|Button|Toggle|TextField|SecureField|Picker|Section"
            + "|Link|NavigationLink|Stepper|LabeledContent|ProgressView|Menu|ContentUnavailableView)"
            + "\\(\\s*\"((?:[^\"\\\\]|\\\\.)*)\"",
        // Modifiers taking the key as the first argument. `.alert` and
        // `.confirmationDialog` belong here and nowhere else: their first
        // parameter is the title, and every other argument is a binding or a
        // closure.
        "\\.(?:navigationTitle|navigationBarTitle|accessibilityLabel|accessibilityValue"
            + "|accessibilityHint|help|alert|confirmationDialog)\\(\\s*\"((?:[^\"\\\\]|\\\\.)*)\"",
        "(?:String|AttributedString)\\(\\s*localized:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"",
        // `.searchable(text:placement:prompt:)`. The prompt is NOT the first
        // argument, so it needs its own pattern, and it must stay anchored to
        // `.searchable` — a bare `prompt:` also labels `QuizQuestion(prompt:)`
        // and `CelebrationEvent.insightSpark(prompt:)`, which carry *server
        // content* that must never be localized. The `[^{}]` run stops the
        // match from crossing into a trailing closure, and the {0,240} bound
        // keeps it terminating on a pathological file.
        "\\.searchable\\([^{}]{0,240}?prompt:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"",
    ]

    /// The sink names spelled out inside ``literalPatterns``, read back out of
    /// the patterns themselves rather than typed out a second time.
    ///
    /// `LocalizationPatternControlTests` requires a positive control for every
    /// name this returns, so adding a sink without a control fails the lane.
    /// That is the rot mode that let §2 of `docs/LOCALIZATION.md` list `.alert`
    /// as extracted for two rounds while nothing checked it: the `≥ 1000`
    /// literal floor in `scanIsNotEmpty` stays green when any one alternative
    /// stops matching, because `Text` alone contributes half the total.
    static func sinkAlternatives() throws -> Set<String> {
        // Only alternations that are a bare list of names — `(?:Text|Label|…)`.
        // The character-class groups (`(?:[^"\\]|\\.)*`) carry punctuation, so
        // they cannot match this.
        let group = try NSRegularExpression(pattern: "\\(\\?:([A-Za-z]+(?:\\|[A-Za-z]+)+)\\)")
        var names: Set<String> = []
        for pattern in literalPatterns {
            let range = NSRange(pattern.startIndex..., in: pattern)
            for match in group.matches(in: pattern, range: range) {
                guard let captured = Range(match.range(at: 1), in: pattern) else { continue }
                names.formUnion(pattern[captured].split(separator: "|").map(String.init))
            }
        }
        // `.searchable(…, prompt:)` is a pattern of its own with no alternation
        // — the prompt is not the first argument — so it is named here.
        names.insert("searchable")
        return names
    }

    static func userFacingLiterals() throws -> [Literal] {
        let regexes = try literalPatterns.map { try NSRegularExpression(pattern: $0) }
        var results: [Literal] = []
        for file in try swiftSources() {
            let document = try document(of: liveLines(of: file))
            results.append(contentsOf: literals(in: document, file: file, regexes: regexes))
        }
        return results
    }

    /// The same scan over source held in memory. This is what a pattern's
    /// positive control drives, so a control proves the shipping matcher and
    /// not a reimplementation of it.
    static func userFacingLiterals(inContents contents: String, file: String = "control.swift") throws
        -> [Literal] {
        let regexes = try literalPatterns.map { try NSRegularExpression(pattern: $0) }
        return literals(in: document(of: liveLines(inContents: contents)), file: file, regexes: regexes)
    }

    /// Doc comments carry ```swift usage examples full of `Text("…")` that is
    /// documentation, not shipping UI, and is correctly in no catalog.
    private static func document(of sites: [Site]) -> Document {
        Document(sites: sites.map { Site(line: $0.line, text: stripLineComment($0.text)) })
    }

    private static func literals(
        in document: Document,
        file: String,
        regexes: [NSRegularExpression]
    ) -> [Literal] {
        let text = document.text
        let range = NSRange(text.startIndex..., in: text)
        var results: [Literal] = []
        for regex in regexes {
            for match in regex.matches(in: text, range: range) {
                guard match.numberOfRanges > 1,
                      let whole = Range(match.range, in: text),
                      let captured = Range(match.range(at: 1), in: text) else { continue }
                let literal = String(text[captured])
                guard !literal.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                // A literal whose interpolation contains its own string literal
                // (`"Pair with \(name ?? "someone")"`) is cut short by this
                // regex. Reporting the fragment would be a false positive, so it
                // is skipped — one of the places this guard is a floor and not a
                // ceiling.
                guard hasBalancedInterpolation(literal) else { continue }
                results.append(
                    Literal(
                        file: file,
                        line: document.line(startingAt: whole.lowerBound),
                        text: literal,
                        isConcatenated: continuesWithConcatenation(text[whole.upperBound...])
                    )
                )
            }
        }
        return results
    }

    /// Whether the argument continues as `… + "…"`.
    ///
    /// `Text("a " + "b")` does not take a `LocalizedStringKey`: `+` is only
    /// defined on `String`, so overload resolution picks the verbatim
    /// `StringProtocol` initialiser and the compiler extracts nothing. Such a
    /// site can never be fixed by re-running the extractor, which is why R1
    /// hands it to R9 instead of reporting it with R1's remedy.
    private static func continuesWithConcatenation(_ remainder: Substring) -> Bool {
        for character in remainder {
            if character == "+" { return true }
            guard character.isWhitespace else { return false }
        }
        return false
    }

    /// Copy assembled by `+` at a localizing call site, by file.
    ///
    /// Only reachable now that matching spans lines: every one of these is
    /// written as `Text(\n "…" \n + "…"\n)` because it does not fit on one
    /// line, so the line-anchored matcher saw the opening `Text(` and the
    /// literal as unrelated.
    static func concatenatedCopySites() throws -> [String: [Site]] {
        var hits: [String: [Site]] = [:]
        for literal in try userFacingLiterals() where literal.isConcatenated {
            hits[literal.file, default: []].append(
                Site(line: literal.line, text: String(literal.text.prefix(100)))
            )
        }
        return hits
    }

    /// Whether every `\(` in the literal has a matching `)`.
    static func hasBalancedInterpolation(_ literal: String) -> Bool {
        let characters = Array(literal)
        var index = 0
        while index < characters.count {
            guard characters[index] == "\\", index + 1 < characters.count,
                  characters[index + 1] == "(" else { index += 1; continue }
            var depth = 0
            var cursor = index + 1
            var closed = false
            while cursor < characters.count {
                if characters[cursor] == "(" { depth += 1 }
                if characters[cursor] == ")" {
                    depth -= 1
                    if depth == 0 { closed = true; break }
                }
                cursor += 1
            }
            guard closed else { return false }
            index = cursor + 1
        }
        return true
    }

    /// Literals that are legitimately absent from every catalog.
    ///
    /// Kept as exact strings rather than a pattern so each exemption has to be
    /// argued for once, in writing, and cannot silently widen.
    private static let uncataloguedByDesign: Set<String> = [
        // Placeholder wired to an accessibility hint that is empty when the
        // control is not blocked — an empty key is not extractable and must not
        // be, because there is nothing to translate.
        "",
    ]

    static func isAllowedUncatalogued(_ literal: Literal) -> Bool {
        uncataloguedByDesign.contains(literal.text)
    }
}
