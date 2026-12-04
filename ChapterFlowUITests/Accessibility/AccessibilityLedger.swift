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
    ///
    /// The book card's save control (4 rows) and the reader's Contents chip
    /// (3 rows) left this ledger with their fix: W7-A11Y-REACH (CL-133) gave
    /// both a 44x44 pt hit region through `cfTapTarget()`, and a routed row
    /// that stops reproducing fails the matrix.
    static let routed: [AXRoutedDefect] = libraryFilterChips
        + bookDetailDownload
        + accountSurfaceFindings
        + notificationSurfaceFindings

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

    // Outside the H2 view hunks. Each row names a finding from matrix discovery.
    private static let accountSurfaceFindings: [AXRoutedDefect] = [
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:System in \"App appearance\"",
            owner: "SettingsFeature — SettingsView+AppearanceSection",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:Light",
            owner: "SettingsFeature — SettingsView+AppearanceSection",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:Dark",
            owner: "SettingsFeature — SettingsView+AppearanceSection",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:Depth, Default reading depth",
            owner: "SettingsFeature — SettingsView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:Tone, Teaching tone",
            owner: "SettingsFeature — SettingsView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Settings",
            rule: .undersizedTarget,
            element: "label:Reader Theme, Reader visual theme",
            owner: "SettingsFeature — SettingsView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Paywall",
            rule: .undersizedTarget,
            element: "label:Terms of Service",
            owner: "W7-SCREENSHOTS-EULA — PaywallView footer links",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Paywall",
            rule: .undersizedTarget,
            element: "label:Privacy Policy",
            owner: "W7-SCREENSHOTS-EULA — PaywallView footer links",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Social — pairing consent and Code of Conduct",
            rule: .undersizedTarget,
            element: "label:Decline",
            owner: "SocialFeature — PairingConsentView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Log In",
            rule: .undersizedTarget,
            element: "id:eye",
            owner: "AuthKit — AuthComponents password visibility control",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Log In",
            rule: .undersizedTarget,
            element: "label:Forgot password?",
            owner: "AuthKit — LogInView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Verify email",
            rule: .undersizedTarget,
            element: "label:Resend code",
            owner: "AuthKit — VerifyEmailView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Verify email",
            rule: .unlabelledControl,
            element: "textField@0.0.0.0.0.0.1.0.0.0.0.2.2.0",
            owner: "AuthKit — AuthComponents verification code input",
            expectation: "The verification code input exposes a name or value when focused."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome",
            rule: .undersizedTarget,
            element: "label:Already have an account? Log in",
            owner: "AuthKit — WelcomeView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome",
            rule: .undersizedTarget,
            element: "label:Continue browsing without creating an account",
            owner: "AuthKit — WelcomeView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome with pending verification",
            rule: .undersizedTarget,
            element: "label:Verify your email",
            owner: "AuthKit — WelcomeView verification reminder",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome with pending verification",
            rule: .undersizedTarget,
            element: "label:Dismiss the email verification reminder",
            owner: "AuthKit — WelcomeView verification reminder",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome with pending verification",
            rule: .undersizedTarget,
            element: "label:Already have an account? Log in",
            owner: "AuthKit — WelcomeView",
            expectation: "The control measures at least 44×44 pt."
        ),
        AXRoutedDefect(
            surface: "Auth — Welcome with pending verification",
            rule: .undersizedTarget,
            element: "label:Continue browsing without creating an account",
            owner: "AuthKit — WelcomeView",
            expectation: "The control measures at least 44×44 pt."
        ),
    ]

    // Exact elements from the notification discovery capture. The scope includes the
    // surrounding form and inbox rows that share the three measured controls.
    private static let notificationSurfaceFindings: [AXRoutedDefect] = notificationGroups.flatMap { group in
        group.elements.map { element in
            AXRoutedDefect(
                surface: group.surface,
                rule: group.rule,
                element: element,
                owner: group.owner,
                expectation: group.rule == .undersizedTarget
                    ? "The control measures at least 44×44 pt."
                    : "The row presents its relevant contents in reading order."
            )
        }
    }

    private struct NotificationFindingGroup {
        let surface: String
        let rule: AXRule
        let owner: String
        let elements: [String]
    }

    private static let notificationGroups: [NotificationFindingGroup] = [
        NotificationFindingGroup(
            surface: "Notifications — inbox with Load More",
            rule: .focusOrderInversion,
            owner: "NotificationsFeature — NotificationInboxView and its notification rows",
            elements: [
                "label:Streak milestone. Three days in a row.. 2 mos ago",
                "label:Unread. Badge earned. You finished your first chapter.. 2 mos ago",
            ]
        ),
        NotificationFindingGroup(
            surface: "Notifications — not-yet-synced notice with Retry",
            rule: .focusOrderInversion,
            owner: "NotificationsFeature — NotificationSettingsView",
            elements: [
                "label:Daily reading reminder on",
                "label:Email notifications on",
                "label:Push notifications on",
                "label:Review reminders on this device on",
                "label:Streak reminder on",
            ]
        ),
        NotificationFindingGroup(
            surface: "Notifications — not-yet-synced notice with Retry",
            rule: .undersizedTarget,
            owner: "NotificationsFeature — NotificationSettingsView",
            elements: [
                "label:Time Picker",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.11.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.12.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.17.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.20.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.22.1.0.0.0.3",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.8.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.9.1.0.0.0.1",
            ]
        ),
        NotificationFindingGroup(
            surface: "Notifications — settings with Announcement pushes",
            rule: .focusOrderInversion,
            owner: "NotificationsFeature — NotificationSettingsView",
            elements: [
                "label:Announcement pushes off",
                "label:Celebration emails on",
                "label:Quiet hours on",
                "label:Review reminders on this device on",
                "label:Weekly digest off",
            ]
        ),
        NotificationFindingGroup(
            surface: "Notifications — settings with Announcement pushes",
            rule: .undersizedTarget,
            owner: "NotificationsFeature — NotificationSettingsView",
            elements: [
                "label:Time Picker in \"Quiet hours end time\"",
                "label:Time Picker in \"Quiet hours start time\"",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.1.1.0.0.0.3",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.15.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.19.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.22.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.1.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.6.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.7.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.4.1.0.0.0.1",
                "switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.5.1.0.0.0.1",
            ]
        ),
    ]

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
