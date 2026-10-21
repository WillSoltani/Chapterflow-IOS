import Foundation

/// A defect the matrix found in SOURCE, routed to the package that owns it.
///
/// WP-AX-02 is a **qualification** package: it certifies, and what it finds it
/// hands back. A row here is therefore a routing record, not a waiver, and it is
/// held to two rules that a suppression list is not:
///
/// 1. **It must be exact.** A row names one surface, one rule and one element —
///    and the element key it names is unique inside the capture it came from
///    (``AXNode/disambiguatedKeys()``), so a row cannot quietly absorb a second
///    control that merely shares an identifier. There is no wildcard, no
///    per-rule mute and no per-surface mute, so a new defect of a kind already
///    routed still fails the matrix.
/// 2. **It must still be true.** ``AccessibilityMatrixTestCase`` fails when a
///    row for a certified surface is NOT reproduced. A ledger cannot rot into a
///    claim about an app that has since been fixed, and it cannot be padded
///    with rows "just in case" — every row is an assertion that the defect is
///    live at the certified revision.
///
/// A certificate with any rows in it reads `CERTIFIED_WITH_ROUTED_DEFECTS`, not
/// `CERTIFIED`. The distinction is the point.
struct AXRoutedDefect {
    /// The surface the defect is on, exactly as the matrix names it.
    let surface: String
    /// The rule it fails.
    let rule: AXRule
    /// The element key, as ``AXNode/key`` computes it.
    let element: String
    /// The package that owns the source, and therefore the fix.
    let owner: String
    /// What the surface is expected to do instead.
    let expectation: String

    var ledgerKey: String { "\(surface)|\(rule.rawValue)|\(element)" }
}

enum AccessibilityLedger {

    /// Defects found by this matrix and routed to their owning packages.
    ///
    /// Empty means the certified surfaces are clean at the certified revision —
    /// which is a claim the lane has to earn on every run, because the matrix
    /// fails on any finding that is not listed here.
    static let routed: [AXRoutedDefect] = bookCardSaveControl
        + libraryFilterChips
        + bookDetailDownload
        + bookCardFocusOrder
        + readerControlChips

    // MARK: - Packages/LibraryFeature — BookCardView's save control

    /// `BookCardView.swift:61-68`: the save affordance is a bare
    /// `Image(systemName:).font(.body)` inside a `.plain` button, so its hit
    /// region is the glyph. Measured at 11.3×18.0 pt at the default type size
    /// and 35.0×55.7 pt at AX5 — under the minimum in both, and under it in the
    /// width axis even at the largest type size iOS offers.
    ///
    /// **One row per card, not one row per surface.** Every card's save control
    /// carries the identifier `bookmark`, so before ``AXNode/key`` was made
    /// unique inside a capture a single row absorbed both cards and a third card
    /// with the same defect would have been routed in silence. Each row now
    /// names the card that contains the control it is about.
    private static let bookCardSaveControl: [AXRoutedDefect] = [
        "Discover — Home", "Discover — Library catalog",
    ].flatMap { surface in
        ["Atomic Habits, by James Clear", "Deep Work, by Cal Newport"].map { card in
            AXRoutedDefect(
                surface: surface,
                rule: .undersizedTarget,
                element: "id:bookmark in \"\(card)\"",
                owner: "Packages/LibraryFeature — BookCardView save control",
                expectation: """
                A control a user taps measures at least 44×44 pt (AGENTS §14). The \
                glyph may stay small; the button needs a frame or contentShape that \
                does not.
                """
            )
        }
    }

    // MARK: - Packages/LibraryFeature — the catalog filter chips

    /// `LibraryView.swift:332-350`: a `.cfCaption` label with 8 pt vertical
    /// padding is 32.3 pt tall at the default type size. The chips do grow past
    /// the minimum at AX5, so this is a default-size defect specifically.
    ///
    /// `Saved` and `Productivity` are named with the container they sit in
    /// because the same words are announced elsewhere on the surface (the cards'
    /// category line, the saved-books section), and a key that names one element
    /// has to say which. Their nearest ancestor that announces itself at all is
    /// the application element, hence `in "ChapterFlow"`; `All` is unique on the
    /// surface and needs no qualifier.
    private static let libraryFilterChips: [AXRoutedDefect] = AccessibilitySelectionGroups
        .libraryFilterChipKeys
        .map { element in
            AXRoutedDefect(
                surface: "Discover — Library catalog",
                rule: .undersizedTarget,
                element: element,
                owner: "Packages/LibraryFeature — LibraryView category/saved chips",
                expectation: """
                A filter chip is a control, so it measures at least 44 pt in the \
                axis a finger has to hit. Measured 32.3 pt tall at the default \
                type size.
                """
            )
        }

    // MARK: - Packages/LibraryFeature — the download control

    /// `BookDownloadButton.swift`: measured 195.3×20.0 pt on Book Detail.
    private static let bookDetailDownload: [AXRoutedDefect] = [
        AXRoutedDefect(
            surface: "Book Detail",
            rule: .undersizedTarget,
            element: "label:Download book for offline reading",
            owner: "Packages/LibraryFeature — BookDownloadButton",
            expectation: """
            The download control measures at least 44 pt tall. Measured 20.0 pt, \
            which is a row of text with a tap handler rather than a button.
            """
        ),
    ]

    // MARK: - Packages/LibraryFeature — reading order inside a book card

    /// The save control is laid out at the card's top-right, above the title,
    /// author and category, and is handed to VoiceOver last. So a VoiceOver user
    /// swiping through the card is carried back UP the card to reach it.
    ///
    /// Recorded rather than judged: whether the fix is an explicit
    /// `accessibilitySortPriority`, a different layout, or an accepted
    /// convention is the owning package's call. What the matrix states is only
    /// what it measured — the order VoiceOver uses is not the order the card is
    /// read in.
    private static let bookCardFocusOrder: [AXRoutedDefect] = [
        ("Discover — Home", "Atomic Habits, by James Clear"),
        ("Discover — Home", "Deep Work, by Cal Newport"),
        ("Discover — Library catalog", "Atomic Habits, by James Clear"),
        ("Discover — Library catalog", "Deep Work, by Cal Newport"),
    ].map { surface, card in
        AXRoutedDefect(
            surface: surface,
            rule: .focusOrderInversion,
            element: "label:\(card)",
            owner: "Packages/LibraryFeature — BookCardView layout order",
            expectation: """
            VoiceOver's order matches the card's reading order. The save control \
            sits above the metadata it is announced after, at both the default \
            type size and AX5.
            """
        )
    }

    // MARK: - Packages/ReaderFeature — the reader's control surface

    /// `ReaderToolbar.swift`: the Contents chip is a `.cfCaption` label with
    /// 8 pt vertical padding (96.0×32.3 pt measured). It is the reader's own
    /// control, in content, not a system bar item — and one a reader uses
    /// mid-chapter, which is when precision is worst.
    ///
    /// The depth and tone chips that shared this row (110.0×36.0 pt) were raised
    /// to `ReaderToolbar.chipMinHeight` (44 pt) by W3-READER-LOOP
    /// (NL-codex-reconcile-14), so their rows are gone: a routed row that stops
    /// reproducing fails the matrix.
    ///
    /// Present on every reader surface because the control surface is, so the
    /// rows are generated across the three rather than written out: a row per
    /// (surface, control) is still one exact row per measured defect.
    private static let readerControlChipKeys = ["label:Table of Contents"]

    private static let readerControlChips: [AXRoutedDefect] = AccessibilitySelectionGroups
        .readerSurfaces
        .flatMap { surface in
            readerControlChipKeys.map { control in
                AXRoutedDefect(
                    surface: surface,
                    rule: .undersizedTarget,
                    element: control,
                    owner: "Packages/ReaderFeature — ReaderToolbar contents chip",
                    expectation: """
                    A reader control measures at least 44 pt in the axis a finger \
                    has to hit. Measured 32.3 pt (contents) tall at the default \
                    type size.
                    """
                )
            }
        }

    static func routed(for surface: String) -> [AXRoutedDefect] {
        routed.filter { $0.surface == surface }
    }

    /// Rows that claim a defect on a surface the run certified without
    /// reproducing it.
    ///
    /// Pure, so the guard that stops the ledger becoming a suppression list is
    /// itself provable in both directions by ``AccessibilityRuleSelfTests``,
    /// instead of being an `XCTFail` nothing has been seen to reach.
    static func staleRows(
        certifiedSurfaces: [String],
        reproduced: Set<String>
    ) -> [AXRoutedDefect] {
        certifiedSurfaces.flatMap { surface in
            routed(for: surface).filter { !reproduced.contains($0.ledgerKey) }
        }
    }

    /// The findings this ledger does not route — the ones that must fail the
    /// lane, because WP-AX-02 certifies and routes and never absorbs.
    static func unrouted(_ findings: [AXFinding]) -> [AXFinding] {
        findings.filter { route($0) == nil }
    }

    private static let byKey: [String: AXRoutedDefect] = Dictionary(
        routed.map { ($0.ledgerKey, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    static func route(_ finding: AXFinding) -> AXRoutedDefect? {
        byKey[finding.ledgerKey]
    }
}

// MARK: - Selection groups

/// A set of controls on a certified surface only one of which can be the
/// current choice: a filter row, a depth picker, a tone picker.
///
/// **Declared rather than derived, and the tree forces that.** A chip that is
/// simply not the current choice and a chip whose
/// `.accessibilityAddTraits(.isSelected)` was never written produce the
/// identical node — same type, same label, same frame, `isSelected == false`.
/// A rule that inferred the group from the capture would therefore go silent
/// in exactly the case worth catching: the trait removed from every member.
/// Naming the members in a committed table makes the claim falsifiable in both
/// directions — strip the traits and no member is selected, so the lane goes
/// red; rename a control and the member is not found, so the lane goes red
/// instead of certifying an empty claim.
///
/// A group is only declared where "exactly one member is the current choice" is
/// true of the state the matrix certifies. That is why the quiz's choices are
/// not here: unanswered, none of them is chosen, and answered, the choice's own
/// label carries the state (`QuizChoiceButton.accessibilityLabel` appends
/// `", selected"`), which changes its key. `docs/ACCESSIBILITY-MATRIX.md` states
/// that limit rather than implying the coverage.
struct AXSelectionGroup {
    /// The surface the group is on, exactly as the matrix names it.
    let surface: String
    /// What the group is, as a finding and the certificate name it.
    let name: String
    /// The exact ``AXNode/key`` of every member, named the way the routing
    /// ledger names an element.
    let members: [String]
    /// The package that owns the controls, so a failure routes without a hunt.
    let owner: String

    /// How the group is named in a finding.
    var element: String { "group:\(name)" }
}

/// The mutually-exclusive control groups the matrix certifies the selected
/// state of, per surface.
///
/// The member keys are shared with ``AccessibilityLedger``'s rows for the same
/// controls rather than written twice, so the two tables cannot drift into
/// naming different elements.
enum AccessibilitySelectionGroups {

    /// `LibraryView.swift:332-368` — the category chips and the Saved chip are
    /// one selection: choosing a category clears `showSavedOnly` and choosing
    /// Saved clears the category, so exactly one of them is the current filter.
    /// `All` is the one the catalog opens on.
    static let libraryFilterChipKeys = [
        "label:All", "label:Saved in \"ChapterFlow\"", "label:Productivity in \"ChapterFlow\"",
    ]

    /// `ReaderToolbar.swift:220-253` — the depth chips. `model.selectedVariant`
    /// is one variant, so one chip carries the trait.
    static let readerDepthChipKeys = ["label:Easy depth", "label:Medium depth", "label:Hard depth"]

    /// `ReaderToolbar.swift:271-289` — the tone chips, on `model.selectedTone`.
    static let readerToneChipKeys = [
        "label:Gentle tone", "label:Direct tone", "label:Competitive tone",
    ]

    /// The reader surfaces the toolbar is present on, and therefore the ones
    /// both its routed rows and its selection groups are generated across.
    static let readerSurfaces = [
        "Reader — scroll mode", "Reader — paginated mode", "Reader — chapter end",
    ]

    static let all: [AXSelectionGroup] = [
        AXSelectionGroup(
            surface: "Discover — Library catalog",
            name: "the catalog filter chips",
            members: libraryFilterChipKeys,
            owner: "Packages/LibraryFeature — LibraryView category/saved chips"
        ),
    ] + readerSurfaces.flatMap { surface in
        [
            AXSelectionGroup(
                surface: surface,
                name: "the reader's depth chips",
                members: readerDepthChipKeys,
                owner: "Packages/ReaderFeature — ReaderToolbar depth chips"
            ),
            AXSelectionGroup(
                surface: surface,
                name: "the reader's tone chips",
                members: readerToneChipKeys,
                owner: "Packages/ReaderFeature — ReaderToolbar tone chips"
            ),
        ]
    }

    static func groups(for surface: String) -> [AXSelectionGroup] {
        all.filter { $0.surface == surface }
    }
}
