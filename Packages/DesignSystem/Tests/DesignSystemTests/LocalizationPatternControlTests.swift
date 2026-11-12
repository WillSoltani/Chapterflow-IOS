import Foundation
import Testing

/// Positive controls for the lane's hand-written patterns — the half of the
/// lane that nothing else can check.
///
/// Every other test in the localization suite reports success by finding
/// nothing. `scanIsNotEmpty` proves the walk reached the repository, but not
/// that a given *pattern* can see a violation: a pattern with a typo in it
/// scans 700 files, matches nothing, and leaves the suite green. That is how
/// `.alert`, `.confirmationDialog` and `.searchable(prompt:)` copy went
/// unguarded while `docs/LOCALIZATION.md` §2 listed them as extracted, and how
/// a call split across lines was invisible to a line-anchored matcher.
///
/// Each test here hands the *shipping* scanner (`userFacingLiterals(inContents:)`
/// and `count(rule:inContents:)` — the same regexes, the same `#if DEBUG` /
/// `#Preview` stripping, the same comment and literal stripping, the same
/// document joining) a snippet with one deliberate violation, and requires that
/// it comes back. A pattern that stops matching fails here rather than going
/// quiet.
///
/// **Which rules need a control, and which do not.** `R2`, `R5`, `R6`, `R7` and
/// `R9` each carry a non-empty register asserted exact in both directions, so a
/// pattern that stopped matching turns every registered row into a
/// `settled: … has 0 …` failure — the register is their control. `R1`, `R3` and
/// `R4` have no such backstop: `R1` is measured only against a `≥ 1000` literal
/// floor that survives losing a whole sink family, `R4`'s expected count is 0 so
/// it has no register at all, and `R3`'s register is checked for the *presence*
/// of its keys in a catalog, which stays true whether or not the shape still
/// reads as an artifact. Those three are controlled here, sink by sink.
@Suite("Localization pattern controls")
struct LocalizationPatternControlTests {

    private static func literals(_ source: String) throws -> [String] {
        try LocalizationScan.userFacingLiterals(inContents: source).map(\.text)
    }

    // MARK: - R1: every sink in the inventory, one deliberate violation each

    /// The literal every sink control plants. One string, so the assertion is
    /// the same everywhere and a control cannot pass by matching its own noise.
    private static let marker = "Hardcoded copy"

    private struct SinkControl: Sendable {
        /// The name exactly as it is spelled in `LocalizationScan.literalPatterns`.
        let sink: String
        let call: String
    }

    /// One call per alternative in `literalPatterns`.
    ///
    /// `controlsCoverEverySinkInThePatterns` asserts this list and the pattern
    /// list are the same set, in both directions, so a sink added to the scanner
    /// without a control here fails — and a control left behind for a sink that
    /// was removed fails too.
    private static let sinkControls: [SinkControl] = [
        SinkControl(sink: "Text", call: #"Text("Hardcoded copy")"#),
        SinkControl(sink: "Label", call: #"Label("Hardcoded copy", systemImage: "book")"#),
        SinkControl(sink: "Button", call: #"Button("Hardcoded copy") { save() }"#),
        SinkControl(sink: "Toggle", call: #"Toggle("Hardcoded copy", isOn: $enabled)"#),
        SinkControl(sink: "TextField", call: #"TextField("Hardcoded copy", text: $query)"#),
        SinkControl(sink: "SecureField", call: #"SecureField("Hardcoded copy", text: $password)"#),
        SinkControl(sink: "Picker", call: #"Picker("Hardcoded copy", selection: $choice) { }"#),
        SinkControl(sink: "Section", call: #"Section("Hardcoded copy") { rows }"#),
        SinkControl(sink: "Link", call: #"Link("Hardcoded copy", destination: url)"#),
        SinkControl(sink: "NavigationLink", call: #"NavigationLink("Hardcoded copy") { detail }"#),
        SinkControl(sink: "Stepper", call: #"Stepper("Hardcoded copy", value: $minutes)"#),
        SinkControl(sink: "LabeledContent", call: #"LabeledContent("Hardcoded copy") { value }"#),
        SinkControl(sink: "ProgressView", call: #"ProgressView("Hardcoded copy")"#),
        SinkControl(sink: "Menu", call: #"Menu("Hardcoded copy") { actions }"#),
        SinkControl(
            sink: "ContentUnavailableView",
            call: #"ContentUnavailableView("Hardcoded copy", systemImage: "tray")"#
        ),
        SinkControl(sink: "navigationTitle", call: #".navigationTitle("Hardcoded copy")"#),
        SinkControl(sink: "navigationBarTitle", call: #".navigationBarTitle("Hardcoded copy")"#),
        SinkControl(sink: "accessibilityLabel", call: #".accessibilityLabel("Hardcoded copy")"#),
        SinkControl(sink: "accessibilityValue", call: #".accessibilityValue("Hardcoded copy")"#),
        SinkControl(sink: "accessibilityHint", call: #".accessibilityHint("Hardcoded copy")"#),
        SinkControl(sink: "help", call: #".help("Hardcoded copy")"#),
        SinkControl(sink: "alert", call: #".alert("Hardcoded copy", isPresented: $showing) { }"#),
        SinkControl(
            sink: "confirmationDialog",
            call: #".confirmationDialog("Hardcoded copy", isPresented: $showing) { }"#
        ),
        SinkControl(sink: "searchable", call: #".searchable(text: $query, prompt: "Hardcoded copy")"#),
        SinkControl(sink: "String", call: #"let title = String(localized: "Hardcoded copy")"#),
        SinkControl(
            sink: "AttributedString",
            call: #"let body = AttributedString(localized: "Hardcoded copy")"#
        ),
    ]

    private static func wrap(_ call: String) -> String {
        """
        struct S: View {
            var body: some View {
                content
                    \(call)
            }
        }
        """
    }

    @Test("every localizing sink in R1's inventory catches a hardcoded literal")
    func everySinkCatchesAHardcodedLiteral() throws {
        var blind: [String] = []
        for control in Self.sinkControls {
            let found = try Self.literals(Self.wrap(control.call))
            if !found.contains(Self.marker) { blind.append("\(control.sink) — \(control.call)") }
        }
        #expect(
            blind.isEmpty,
            """
            \(blind.count) sink(s) in LocalizationScan.literalPatterns no longer catch a \
            hardcoded literal. Fix the pattern, never the control — R1 has no register, and \
            scanIsNotEmpty's >= 1000 floor stays green when one sink family goes dark.
            \(blind.joined(separator: "\n"))
            """
        )
    }

    /// The control list is compared against the pattern list rather than
    /// maintained beside it, so it cannot fall behind in either direction.
    @Test("the control inventory and R1's pattern list are the same set of sinks")
    func controlsCoverEverySinkInThePatterns() throws {
        let alternatives = try LocalizationScan.sinkAlternatives()
        // Anti-vacuity: an extraction that returned one name would make the two
        // set comparisons below pass having compared nothing.
        #expect(
            alternatives.count >= 26,
            "sink extraction itself broke — read back \(alternatives.count): \(alternatives.sorted())"
        )

        let controlled = Set(Self.sinkControls.map(\.sink))
        #expect(
            alternatives.subtracting(controlled).isEmpty,
            """
            sink(s) in literalPatterns with no positive control: \
            \(alternatives.subtracting(controlled).sorted()). Add one to sinkControls.
            """
        )
        #expect(
            controlled.subtracting(alternatives).isEmpty,
            """
            control(s) for sink(s) literalPatterns no longer scans: \
            \(controlled.subtracting(alternatives).sorted()). Delete the row.
            """
        )
    }

    // MARK: - R2/R4/R5: the counted rules, driven in memory

    /// `R4` is the reason `count(rule:inContents:)` exists. §6 of
    /// `docs/LOCALIZATION.md` promotes it from a counted observation to a
    /// zero-tolerance assertion — which means its register is empty, which means
    /// `assertPerFile`'s "settled" branch can never fire for it, which means this
    /// is the only thing standing between a broken pattern and a permanently
    /// silent claim.
    @Test("R4 sees every absolute horizontal edge it names")
    func absoluteEdgeRuleSeesEveryEdge() throws {
        var blind: [String] = []
        for edge in [
            "left", "right", "topLeft", "topRight",
            "bottomLeft", "bottomRight", "leftMirrored", "rightMirrored",
        ] {
            let sites = try LocalizationScan.count(
                rule: LocalizationScan.absoluteEdgeRule,
                inContents: Self.wrap(".padding(.\(edge), 8)")
            )
            if sites.isEmpty { blind.append(".\(edge)") }
        }
        #expect(
            blind.isEmpty,
            """
            R4's pattern no longer sees \(blind.joined(separator: ", ")). §6 states this is a \
            zero-tolerance assertion with no allowlist; with the pattern broken it asserts nothing.
            """
        )
    }

    /// The other half of R4: SF Symbol names contain `left`/`right` and mirror
    /// themselves. A pattern that flagged them would be turned off within a week.
    @Test("R4 ignores left/right inside a string literal, and .leading/.trailing")
    func absoluteEdgeRuleIgnoresSymbolNamesAndRelativeEdges() throws {
        let sites = try LocalizationScan.count(
            rule: LocalizationScan.absoluteEdgeRule,
            inContents: """
            struct S: View {
                var body: some View {
                    Image(systemName: "chevron.right")
                    Text("Swipe left to dismiss")
                        .padding(.leading, 8)
                        .frame(alignment: .trailing)
                }
            }
            """
        )
        #expect(sites.isEmpty, "R4 flagged a symbol name or a relative edge: \(sites.map(\.text))")
    }

    @Test("R2 sees a manual plural branch, and not a plain ternary")
    func manualPluralRuleIsSensitive() throws {
        let found = try LocalizationScan.count(
            rule: LocalizationScan.manualPluralRule,
            inContents: #"let label = "\(count) item\(count == 1 ? "" : "s")""#
        )
        #expect(!found.isEmpty, "R2 no longer sees a manual plural branch")

        let quiet = try LocalizationScan.count(
            rule: LocalizationScan.manualPluralRule,
            inContents: "let column = columns == 1 ? narrow : wide"
        )
        #expect(quiet.isEmpty, "R2 flagged a ternary with no string branch: \(quiet.map(\.text))")
    }

    /// CL-135: the local review reminder shipped its plural as a ternary
    /// wrapped over three lines, and R2 — a line-at-a-time match — never saw it.
    @Test("R2 counts a manual-plural ternary wrapped across lines")
    func manualPluralRuleSeesAWrappedTernary() throws {
        let found = try LocalizationScan.count(
            rule: LocalizationScan.manualPluralRule,
            inContents: #"""
            content.body  = dueCount == 1
                ? "1 card is due for review."
                : "\(dueCount) cards are due for review."
            """#
        )
        #expect(found.count == 1, "R2 must count the wrapped ternary exactly once: \(found.map(\.text))")
        #expect(found.first?.line == 1, "a wrapped site is reported at the line its statement starts on")
    }

    /// R10 has a register as its control while a row remains; this is the
    /// control that survives the register emptying out.
    @Test("the content-literal rule counts content.body = \"…\"")
    func notificationContentLiteralRuleIsSensitive() throws {
        let rule = LocalizationScan.notificationContentLiteralRule
        let plain = try LocalizationScan.count(
            rule: rule,
            inContents: #"""
            let content = UNMutableNotificationContent()
            content.title = "Hardcoded copy"
            content.subtitle = "Hardcoded copy"
            content.body = "Hardcoded \(count) copy"
            """#
        )
        #expect(plain.count == 3, "R10 missed a literal title, subtitle or body: \(plain.map(\.text))")

        let wrapped = try LocalizationScan.count(
            rule: rule,
            inContents: #"""
            let content = UNMutableNotificationContent()
            content.body = count == 1
                ? "Hardcoded copy"
                : "Hardcoded copies"
            """#
        )
        #expect(wrapped.count == 1, "R10 missed a wrapped literal ternary: \(wrapped.map(\.text))")

        let localized = try LocalizationScan.count(
            rule: rule,
            inContents: #"""
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Hardcoded copy")
            content.body = String(AttributedString(localized: "^[\(count) card](inflect: true) due").characters)
            content.subtitle = summary
            """#
        )
        #expect(localized.isEmpty, "R10 flagged localized or non-literal content: \(localized.map(\.text))")

        let elsewhere = try LocalizationScan.count(
            rule: rule,
            inContents: #"""
            struct Row { var title = "" }
            row.title = "Not notification content"
            """#
        )
        #expect(elsewhere.isEmpty, "R10 is scoped to files that build notification content")
    }

    @Test("R5 sees a unit letter welded to a specifier, and not a hex format")
    func formatUnitRuleIsSensitive() throws {
        for source in [
            #"let text = String(format: "%dd %dh %dm", days, hours, minutes)"#,
            #"let text = String(format: "%.1fk", value)"#,
        ] {
            let found = try LocalizationScan.count(
                rule: LocalizationScan.formatUnitRule, inContents: source
            )
            #expect(!found.isEmpty, "R5 no longer sees \(source)")
        }
        for source in [
            #"let hex = String(format: "%02x", byte)"#,
            #"let line = String(format: "%@ · %lld", title, count)"#,
        ] {
            let found = try LocalizationScan.count(
                rule: LocalizationScan.formatUnitRule, inContents: source
            )
            #expect(found.isEmpty, "R5 flagged a legitimate format: \(source)")
        }
    }

    // MARK: - R3: the catalog-side shape

    /// `R3`'s register is checked for the *presence* of its keys in a catalog,
    /// which stays true whether or not `carriesGluedSubstitution` still reads
    /// them as artifacts — so the register cannot control the pattern. This can.
    @Test("R3 sees a specifier welded onto a word, and not an adjacent one")
    func gluedSubstitutionIsDetected() throws {
        for key in ["%lld item%@", "Syncing %lld item%@", "%lld/%lld min%@", "%@ depth%@"] {
            #expect(
                LocalizationScan.carriesGluedSubstitution(key),
                "R3 stopped seeing \(key.debugDescription) — the artifact shape it exists to catch"
            )
        }
        for key in ["%lld%@", "%lld of %lld", "%@ books", "100%% complete", "%lld"] {
            #expect(
                !LocalizationScan.carriesGluedSubstitution(key),
                "R3 now flags \(key.debugDescription), which is a legitimate key"
            )
        }
    }

    // MARK: - The three sinks the lane could not see

    @Test("an .alert title literal is caught")
    func alertTitleIsCaught() throws {
        let found = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    content
                        .alert("Couldn't unblock", isPresented: $showing) { Button("OK") {} }
                }
            }
            """
        )
        #expect(found.contains("Couldn't unblock"))
    }

    @Test("a .confirmationDialog title literal is caught")
    func confirmationDialogTitleIsCaught() throws {
        let found = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    content
                        .confirmationDialog("Delete this note?", isPresented: $showing) { }
                }
            }
            """
        )
        #expect(found.contains("Delete this note?"))
    }

    @Test("a .searchable prompt literal is caught, on one line and across four")
    func searchablePromptIsCaught() throws {
        let inline = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    list.searchable(text: $query, prompt: "Search books")
                }
            }
            """
        )
        #expect(inline.contains("Search books"))

        // The shape the codebase actually uses — it does not fit in 120 columns.
        let wrapped = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    list
                        .searchable(
                            text: $query,
                            placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Search notes, highlights, tags…"
                        )
                }
            }
            """
        )
        #expect(wrapped.contains("Search notes, highlights, tags…"))
    }

    /// `prompt:` is not a localizing sink on its own. `QuizQuestion(prompt:)`
    /// and `CelebrationEvent.insightSpark(prompt:)` carry *server content*,
    /// which must never be localized — a pattern that flagged them would push a
    /// successor to put user data in a translator's file.
    @Test("a prompt: label that is not .searchable is left alone")
    func modelPromptIsNotASink() throws {
        let found = try Self.literals(
            """
            let question = QuizQuestion(id: id, prompt: "What is an atomic habit?", choices: [])
            """
        )
        #expect(found.isEmpty, "matched server content: \(found)")
    }

    // MARK: - Line breaks must not defeat the scan

    @Test("a multi-line AttributedString(localized:) is caught")
    func multiLineAttributedStringIsCaught() throws {
        let found = try Self.literals(
            """
            let warning = AttributedString(
                localized: "Deleting your account is permanent."
            )
            """
        )
        #expect(found.contains("Deleting your account is permanent."))
    }

    @Test("a multi-line Text( and .accessibilityLabel( are caught")
    func multiLineTextAndModifierAreCaught() throws {
        let found = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    Text(
                        "Preparing ChapterFlow"
                    )
                    .accessibilityLabel(
                        "Reading progress"
                    )
                }
            }
            """
        )
        #expect(found.contains("Preparing ChapterFlow"))
        #expect(found.contains("Reading progress"))
    }

    /// The line the reader has to open is the one the *call* starts on, not the
    /// one the quote happens to land on.
    @Test("a multi-line match is reported at the line the call starts on")
    func multiLineMatchReportsTheCallSite() throws {
        let literals = try LocalizationScan.userFacingLiterals(
            inContents: """
            struct S: View {
                var body: some View {
                    Text(
                        "Preparing ChapterFlow"
                    )
                }
            }
            """
        )
        let site = try #require(literals.first { $0.text == "Preparing ChapterFlow" })
        #expect(site.line == 3)
    }

    // MARK: - Concatenation (R9) is a different defect from R1

    @Test("copy assembled with + is reported as concatenated, not as missing")
    func concatenatedCopyIsClassifiedSeparately() throws {
        let literals = try LocalizationScan.userFacingLiterals(
            inContents: """
            struct S: View {
                var body: some View {
                    Text(
                        "Blocked people can't pair with you, "
                            + "and they're hidden from your Reading Partners."
                    )
                }
            }
            """
        )
        let site = try #require(literals.first)
        #expect(site.isConcatenated)
    }

    @Test("a plain literal is not mistaken for a concatenation")
    func plainLiteralIsNotConcatenated() throws {
        let literals = try LocalizationScan.userFacingLiterals(
            inContents: #"""
            struct S: View {
                var body: some View {
                    Text("Blocked people can't pair with you.")
                    Text("Two plus two") // + is only in this comment
                }
            }
            """#
        )
        #expect(literals.count == 2)
        #expect(literals.allSatisfy { !$0.isConcatenated })
    }

    // MARK: - Negative controls: the exclusions still exclude

    @Test("a literal inside #if DEBUG or #Preview is not reported")
    func developerOnlySourceIsExcluded() throws {
        let found = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    #if DEBUG
                    Text("Debug-only banner")
                    #endif
                    Text("Shipping copy")
                }
            }

            #Preview {
                Text("Preview-only demo copy")
            }
            """
        )
        #expect(found == ["Shipping copy"])
    }

    @Test("Text(verbatim:) and Text(variable) are not reported")
    func nonLocalizingCallsAreExcluded() throws {
        let found = try Self.literals(
            """
            struct S: View {
                var body: some View {
                    Text(verbatim: "1,024")
                    Text(book.title)
                }
            }
            """
        )
        #expect(found.isEmpty, "reported a non-key argument: \(found)")
    }
}
