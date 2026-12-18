import Foundation
import Testing

/// `R7` — the `String`-parameter component layer, and the honest register of
/// what WP-L10N-02's re-extraction *dropped*.
///
/// `LocalizationGuardTests.R1` proves that every literal reaching a
/// `LocalizedStringKey` initialiser is catalog-backed. It cannot see the way
/// this app actually renders most of its copy: through its own components,
/// which declare that copy as `String`.
///
/// ```swift
/// CFEmptyState(systemImage: "tray", title: "No Results")   // R1 is blind to this
/// ```
///
/// `CFEmptyState.title` is a `String` handed to `Label(title, systemImage:)` —
/// the verbatim `StringProtocol` overload — so the literal never becomes a key,
/// the extractor never emits it, and R1 never asks about it. That is not
/// hypothetical: re-extracting the catalogs at this revision **removed 70 keys**,
/// and seven of them are literals still on screen today (see
/// ``droppedButStillRenderedRegister``). Without this suite, a new hardcoded
/// empty-state title lands and the whole lane stays green — which would make the
/// package's deliverable untrue.
///
/// Three assertions:
///
/// - `R7a` pins the *discovered* inventory of `String`-typed user-facing
///   component parameters against a written register, so a new component of the
///   same shape fails rather than opening a new silent hole;
/// - `R7b` fails when a string literal is passed to one of those parameters, or
///   to a file-local `func x(_ title: String) -> some View`, beyond the exact
///   per-file counts grandfathered here;
/// - `R7c` keeps ``droppedButStillRenderedRegister`` true: each entry must still
///   be in the source and still absent from every catalog.
///
/// Grandfathering is by exact count in both directions, like `R2`/`R5`: a count
/// that grows is new debt, a count that shrinks means this written inventory has
/// stopped describing reality.
@Suite("Localization component guard")
struct LocalizationComponentGuardTests {

    // MARK: - R7a: the inventory of String-typed user-facing parameters

    /// The set of components is **discovered**, not hardcoded: any
    /// component-layer `struct` with a stored `String` property that reaches
    /// `Text`/`Label`/`Button`/an accessibility modifier qualifies. Pinning the
    /// discovered set against this register is what stops the next
    /// `CFSomethingState(title: String)` from being invisible to R7b.
    ///
    /// A failure here is not a defect by itself — it means a component grew (or
    /// lost) user-facing `String` copy. Add or remove the row, and check whether
    /// the new parameter should have been `LocalizedStringKey` instead.
    @Test("the String-typed user-facing component inventory is exactly what is written down")
    func componentInventoryMatchesRegister() throws {
        let discovered = try LocalizationComponentScan.components()
        #expect(!discovered.isEmpty, "component discovery found nothing — the scan's paths broke")

        var problems: [String] = []
        for (name, component) in discovered.sorted(by: { $0.key < $1.key }) {
            let expected = Self.componentParameterRegister[name]
            let actual = component.userFacingParameters.sorted()
            if expected == nil {
                problems.append("NEW: \(name) takes user-facing String \(actual) — register it")
            } else if expected != actual {
                problems.append("CHANGED: \(name) takes \(actual), register says \(expected ?? [])")
            }
        }
        for name in Self.componentParameterRegister.keys.sorted() where discovered[name] == nil {
            problems.append("settled: \(name) no longer takes user-facing String copy — delete the row")
        }
        #expect(
            problems.isEmpty,
            """
            \(problems.count) String-parameter component(s) differ from the register. \
            A new one means new copy that no catalog can reach: prefer LocalizedStringKey, \
            or register it and grandfather its call sites.
            \(problems.joined(separator: "\n"))
            """
        )
    }

    // MARK: - R7b: no literal reaches those parameters

    @Test("no new string literal is passed to a String-typed component parameter")
    func componentParametersCarryNoNewLiteral() throws {
        let components = try LocalizationComponentScan.components()
        try LocalizationGuardTests.assertPerFile(
            counts: LocalizationComponentScan.literalArgumentSites(components: components),
            register: Self.componentLiteralRegister,
            rule: "literal passed to a String-typed component parameter",
            remedy: "make the component parameter LocalizedStringKey, or pass String(localized: \"…\")"
        )
    }

    @Test("no new string literal is passed to a file-local String-typed view builder")
    func localViewHelpersCarryNoNewLiteral() throws {
        try LocalizationGuardTests.assertPerFile(
            counts: LocalizationComponentScan.localViewHelperLiteralSites(),
            register: Self.localViewHelperLiteralRegister,
            rule: "literal passed to a local String-typed view builder",
            remedy: "take LocalizedStringKey instead of String in the helper's signature"
        )
    }

    // MARK: - R7c: the dropped-key register stays true

    /// Re-extraction removed these keys because the compiler is right: they
    /// never reach a `LocalizedStringKey`. They are still on screen. Recording
    /// them is the difference between "the catalogs are complete" (false) and
    /// "the catalogs contain exactly what the extractor can see, and here is
    /// what it cannot" (true).
    @Test("every dropped-but-still-rendered key is still rendered and still uncatalogued")
    func droppedKeysRegisterIsStillTrue() throws {
        let keys = try LocalizationScan.catalogKeys()
        var problems: [String] = []
        for entry in Self.droppedButStillRenderedRegister {
            let lines = try LocalizationScan.liveLines(of: entry.file)
            let present = lines.contains { $0.text.contains(entry.literal) }
            if !present {
                problems.append("settled: \(entry.file) no longer contains \(entry.literal.debugDescription) — delete the row")
            }
            if keys.contains(entry.literal) {
                problems.append("catalogued: \(entry.literal.debugDescription) is back in a catalog — delete the row")
            }
        }
        #expect(
            problems.isEmpty,
            """
            \(problems.count) row(s) of droppedButStillRenderedRegister are no longer true.
            \(problems.joined(separator: "\n"))
            """
        )
    }
}

// MARK: - Registers

extension LocalizationComponentGuardTests {

    /// Every component-layer type that takes user-facing copy as `String`, and
    /// which parameters those are. Discovered by ``LocalizationComponentScan``
    /// and asserted equal here, so the inventory cannot silently grow.
    ///
    /// `CFEmptyState` alone is every primary empty state in the product — Home,
    /// Discover, Search, Reviews, Notebook, Journeys, FlowPoints. None of that
    /// copy can reach a catalog while the parameter is `String`.
    ///
    /// The fix for each row is `LocalizedStringKey` on the parameter. That
    /// changes a public API used by every feature package (and `String?`
    /// defaults like `CFErrorState(title: "Something went wrong")` become
    /// `LocalizedStringKey?`, which does not bridge for free), so it is a
    /// package of its own. What this register buys today is that the class of
    /// defect is named, bounded, and unable to grow silently.
    ///
    /// `detail` on `CFErrorState` is the one row that should *not* become
    /// `LocalizedStringKey`: it carries a request id and a status code behind a
    /// disclosure, which is data, not copy. It is listed because the scan finds
    /// it and the inventory must be exhaustive to be trustworthy.
    static let componentParameterRegister: [String: [String]] = [
        "AuthSecureField": ["label", "placeholder"],
        "AuthTextField": ["label", "placeholder"],
        "CFEditorialSectionHeader": ["actionTitle", "subtitle", "title"],
        "CFEmptyState": ["description", "title"],
        "CFErrorState": ["detail", "message", "retryLabel", "title"],
        "CFInlineRetryAction": ["title"],
        "CFInlineState": ["message", "title"],
        "CFPrimaryButton": ["title"],
        "CFTextButton": ["title"],
        "CFToast": ["message"],
        "CFToastModifier": ["message"],
        "CacheMissView": ["title"],
        "OfflineReasonLabel": ["text"],
        // W7-A11Y-AUTH-NOTIFY (9ffce568) made the hidden field's accessibility
        // value the entered digits. Like `detail` above, `code` is data (what
        // the user typed), not copy: listed because the scan finds it.
        "VerificationCodeField": ["code"],
    ]

    /// String literals currently passed to those parameters, by file: 74 sites
    /// in 19 files, none of them catalog-backed and none of them convertible
    /// without changing the components' public signatures first.
    ///
    /// This is the honest scope statement WP-L10N-02 owes: the sweep converted
    /// what reaches a `LocalizedStringKey`, and this is what does not.
    static let componentLiteralRegister: [String: Int] = [
        "Packages/AuthKit/Sources/AuthKit/ForgotPasswordView.swift": 2,
        "Packages/AuthKit/Sources/AuthKit/LogInView.swift": 2,
        "Packages/AuthKit/Sources/AuthKit/SignUpView.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/FlowPoints/FlowPointsView.swift": 4,
        "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneysListView.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookEntryDetailSheet.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift": 9,
        // 11 sites split across two files when WP-SNAPSHOT-01 extracted the deck
        // hero: the four `CFEmptyState`/`CFErrorState` heroes (7) went to
        // `ReviewsHeroView`, the refresh-failure `CFInlineState` (4) stayed. No
        // literal was added or removed — the total is still 11, and both halves
        // are still `String` parameters this package has no authority to retype.
        "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsHeroView.swift": 7,
        "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift": 4,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView+Support.swift": 7,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift": 4,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/GlobalSearchView.swift": 8,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/HomeView.swift": 4,
        "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingCompletionState.swift": 4,
        "Packages/ReaderFeature/Sources/ReaderFeature/Views/ReaderView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/BlockConfirmationView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/BlockedPeopleView.swift": 4,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/ReportView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/SafetyDeliveryBanner.swift": 4,
    ]

    /// String literals currently passed to a file-local
    /// `func x(_ title: String) -> some View` — 16 sites in 7 files.
    ///
    /// One scope down from a shared component and the same defect: the helper's
    /// signature makes the literal verbatim. These are cheaper to fix (the
    /// signature is private to the file), which is why they are tracked
    /// separately from the component register rather than merged into it.
    static let localViewHelperLiteralRegister: [String: Int] = [
        "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ComposeScenarioView.swift": 1,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookPreferencesSheet.swift": 2,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/Components/ChapterRowView.swift": 2,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift": 2,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/HomeView.swift": 3,
        "Packages/ReaderFeature/Sources/ReaderFeature/Controls/ReaderToolbar.swift": 3,
        "Packages/ReaderFeature/Sources/ReaderFeature/Views/Blocks/ExampleBlockView.swift": 3,
    ]

    struct DroppedKey: Sendable {
        let literal: String
        let file: String
    }

    /// Keys the WP-L10N-02 re-extraction **removed** from
    /// `ChapterFlow/Localizable.xcstrings` that are **still on screen**.
    ///
    /// Re-extraction removed 70 keys at this revision. Most were genuinely
    /// dead. These seven are not: the compiler dropped them because they reach a
    /// `String` parameter rather than a `LocalizedStringKey`, so the catalog
    /// entry was never doing anything. Deleting them is correct — a catalog key
    /// that nothing resolves is a false claim of coverage — but deleting them
    /// *silently* would have turned a visible gap into an invisible one.
    ///
    /// Each row is asserted in both directions by `R7c`: still in the source,
    /// still in no catalog. Convert the call site (or the component's parameter
    /// type) and the row must be deleted.
    static let droppedButStillRenderedRegister: [DroppedKey] = [
        // CFEmptyState / CFErrorState — String title/description parameters.
        DroppedKey(
            literal: "No Notes Yet",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift"
        ),
        DroppedKey(
            literal: "Highlights, notes, and bookmarks you make while reading will appear here.",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift"
        ),
        DroppedKey(
            literal: "No Results",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift"
        ),
        DroppedKey(
            literal: "Couldn't Load Notebook",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift"
        ),
        DroppedKey(
            literal: "Search Unavailable",
            file: "Packages/LibraryFeature/Sources/LibraryFeature/Views/GlobalSearchView.swift"
        ),
        // Local `func sectionHeader(_ title: String) -> some View`.
        DroppedKey(
            literal: "Browse by Category",
            file: "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift"
        ),
        // AuthSecureField's unlabelled `_ label: String`.
        DroppedKey(
            literal: "Password",
            file: "Packages/AuthKit/Sources/AuthKit/LogInView.swift"
        ),
    ]
}
