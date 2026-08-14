import Foundation
import Testing

/// Positive controls for `R1`'s sink inventory — the half of the lane that
/// nothing else can check.
///
/// Every other test in the localization suite reports success by finding
/// nothing. `scanIsNotEmpty` proves the walk reached the repository, but not
/// that a given *pattern* can see a violation: a pattern with a typo in it
/// scans 700 files, matches nothing, and leaves the suite green. That is how
/// `.alert`, `.confirmationDialog` and `.searchable(prompt:)` copy went
/// unguarded while `docs/LOCALIZATION.md` §2 listed them as extracted, and how
/// a call split across lines was invisible to a line-anchored matcher.
///
/// Each test here hands the *shipping* scanner
/// (`LocalizationScan.userFacingLiterals(inContents:)` — the same regexes, the
/// same `#if DEBUG`/`#Preview` stripping, the same document joining) a snippet
/// with one deliberately hardcoded string, and requires that it comes back. A
/// pattern that stops matching fails here rather than going quiet.
@Suite("Localization pattern controls")
struct LocalizationPatternControlTests {

    private static func literals(_ source: String) throws -> [String] {
        try LocalizationScan.userFacingLiterals(inContents: source).map(\.text)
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
