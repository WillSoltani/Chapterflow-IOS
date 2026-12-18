import Foundation
import Testing

/// WP-L10N-02 — the enforcement lane that outlives the sweep.
///
/// `scripts/l10n-verify.sh` is the *authoritative* localization gate, but it
/// costs a full 15–30 minute app build, so it is not in `pr-v2.yml` and never
/// will be. That is exactly how the committed catalogs went stale: `P10.11`
/// extracted ~1060 keys, then ~35 integration packages landed new UI with no
/// re-extraction, and 136 user-facing literals ended up in no catalog at all.
///
/// This suite is the cheap static half of the same gate. It parses source and
/// the committed catalogs directly — no build, no simulator, under a second —
/// and runs wherever `DesignSystem`'s package tests run, which includes the
/// authoritative CI shard. It fails when:
///
/// - a user-facing literal is not present in any committed catalog (`R1`);
/// - a new manual plural branch (`n == 1 ? "" : "s"`) lands (`R2`);
/// - that manual-plural artifact reaches a catalog key as `word%@` (`R3`);
/// - an absolute `.left`/`.right` edge or alignment lands, which does not
///   mirror under a right-to-left layout direction (`R4`);
/// - a `String(format:)` glues a hardcoded English unit onto a number (`R5`);
/// - prose returned as `String` reaches `Text(value)`, which renders it
///   verbatim so it can never be in a catalog at all (`R6`);
/// - copy is assembled with `+`, which also takes the verbatim overload and is
///   extracted by nothing (`R9`).
///
/// Three sibling suites carry the rest: `LocalizationCatalogGuardTests` (`R8` —
/// the committed catalogs must compile to a strings table that Foundation can
/// resolve), `LocalizationComponentGuardTests` (`R7`) and
/// `LocalizationPatternControlTests`.
///
/// That last one is not decoration. `R2`, `R5`, `R6`, `R7` and `R9` are backed
/// by their own registers — non-empty, exact in both directions, so a pattern
/// that stopped matching settles every row and fails. `R1`, `R3` and `R4` have
/// no such backstop (`R1` is measured only against a literal floor a whole sink
/// family can vanish under, `R4`'s expected count is 0 so it has no register at
/// all, and `R3`'s register is checked for its keys' presence in a catalog),
/// so each of those three is controlled sink by sink over the shipping matcher.
///
/// Scope (D2-L10N-SCOPE): English is the only shipped language and there are
/// zero `.lproj` bundles. Nothing here checks translations; it checks that the
/// *infrastructure* is correct — strings are extractable, plurals are real
/// plural rules, numbers go through formatters, layout mirrors.
///
/// Grandfathered debt is an explicit per-file register with a written reason,
/// not an opaque count: `R2` and `R5` fail both when a count grows (rot) and
/// when it shrinks (a stale register that no longer tells the truth).
@Suite("Localization guard")
struct LocalizationGuardTests {

    // MARK: - R0: the scan must actually have scanned something

    /// `unknown != empty`. Every other test in this suite reports "no
    /// violations" by finding nothing; if the repository walk silently returned
    /// nothing, they would all pass having measured nothing. This test is what
    /// makes the other five mean anything.
    @Test("the guard actually reaches the repository it claims to check")
    func scanIsNotEmpty() throws {
        let repo = try #require(LocalizationScan.repositoryRoot, "repository root not found from #filePath")
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md").path))

        let sources = try LocalizationScan.swiftSources()
        #expect(sources.count >= 600, "expected the full source tree, scanned \(sources.count) files")

        let keys = try LocalizationScan.catalogKeys()
        #expect(keys.count >= 900, "expected the committed catalogs, loaded \(keys.count) keys")

        let literals = try LocalizationScan.userFacingLiterals()
        #expect(literals.count >= 1000, "expected the user-facing literals, found \(literals.count)")
    }

    // MARK: - R1: every user-facing literal is catalog-backed

    /// A `Text("Update Now")` with no catalog entry still *renders* "Update
    /// Now" — the key is its own fallback — so nothing looks broken in English.
    /// What is broken is that no translator ever sees it and, under a
    /// pseudo-locale, it renders in plain unaccented English while everything
    /// around it is accented. That is the signal this test turns into a
    /// failure, without paying for the extraction build.
    ///
    /// Fix a failure by running `scripts/l10n-extract.sh` and committing the
    /// `.xcstrings` diff — never by deleting the assertion.
    @Test("every user-facing literal is present in a committed string catalog")
    func literalsAreCatalogBacked() throws {
        let keys = try LocalizationScan.catalogKeys()
        let shapes = LocalizationScan.keyShapes(of: keys)

        var missing: [String] = []
        for literal in try LocalizationScan.userFacingLiterals() {
            if LocalizationScan.isAllowedUncatalogued(literal) { continue }
            // `Text("a " + "b")` is a String expression, not a
            // LocalizedStringKey — re-extraction cannot put it in a catalog, so
            // R1's remedy would be a false instruction. R9 owns that class.
            if literal.isConcatenated { continue }
            guard !LocalizationScan.catalogContains(literal.text, keys: keys, shapes: shapes) else { continue }
            missing.append("\(literal.file):\(literal.line): \(literal.text.debugDescription)")
        }
        #expect(
            missing.isEmpty,
            """
            \(missing.count) user-facing literal(s) are in no string catalog. \
            Run scripts/l10n-extract.sh and commit the .xcstrings diff.
            \(missing.prefix(40).joined(separator: "\n"))
            """
        )
    }

    // MARK: - R2: no new manual plural branch

    /// `"\(n) item\(n == 1 ? "" : "s")"` is not a plural rule. It is correct in
    /// English and wrong in every language with a dual, paucal, or
    /// zero category, and it cannot be expressed in a catalog at all — the
    /// extractor sees `%lld item%@` and hands a translator a fragment.
    ///
    /// The replacement is automatic grammar agreement:
    /// `Text("^[\(n) item](inflect: true)")`, which Foundation inflects from
    /// the real morphology of the rendering locale.
    @Test("no new manual plural branch (n == 1 ? … : …)")
    func manualPluralBranchesDoNotGrow() throws {
        try Self.assertPerFile(
            counts: LocalizationScan.count(rule: LocalizationScan.manualPluralRule),
            register: Self.manualPluralRegister,
            rule: "manual plural branch",
            remedy: #"replace with automatic grammar agreement: "^[\#\(n) item](inflect: true)""#
        )
    }

    // MARK: - R3: the artifact must not reach a catalog

    /// The catalog-side proof of R2. A manual plural branch inside a
    /// `LocalizedStringKey` extracts as a key with a format specifier glued to
    /// the end of a word (`%lld item%@`, `Syncing %lld item%@`). That shape is
    /// never legitimate: no real sentence needs a substitution welded to a
    /// letter with no separator. Checking the catalogs as well as the source
    /// means the sweep cannot be reported as done while the artifact is still
    /// shipping.
    @Test("no manual-plural artifact survives in a committed catalog")
    func catalogsCarryNoPluralArtifact() throws {
        let parenthesised = try NSRegularExpression(pattern: "\\((s|es)\\)")

        var offenders: [String] = []
        for key in try LocalizationScan.catalogKeys().sorted() {
            let range = NSRange(key.startIndex..., in: key)
            let isGlued = LocalizationScan.carriesGluedSubstitution(key)
            let isParenthesised = parenthesised.firstMatch(in: key, range: range) != nil
            guard isGlued || isParenthesised else { continue }
            guard !Self.pluralArtifactRegister.contains(key) else { continue }
            offenders.append(key.debugDescription)
        }
        #expect(
            offenders.isEmpty,
            """
            \(offenders.count) catalog key(s) carry a manual-plural artifact \
            (a specifier glued to a word, or "(s)"). Use ^[…](inflect: true) at the call site.
            \(offenders.joined(separator: "\n"))
            """
        )

        // The register must not outlive the debt it records — and a registered
        // key that no longer READS as an artifact settles the same way, because
        // from here that is indistinguishable from the rule having broken. The
        // shape check is what makes this register a backstop for the pattern and
        // not merely for the keys; the direct control lives in
        // `LocalizationPatternControlTests.gluedSubstitutionIsDetected`.
        let live = try LocalizationScan.catalogKeys()
        let settled = Self.pluralArtifactRegister.filter { key in
            guard live.contains(key) else { return true }
            let range = NSRange(key.startIndex..., in: key)
            return !LocalizationScan.carriesGluedSubstitution(key)
                && parenthesised.firstMatch(in: key, range: range) == nil
        }.sorted()
        #expect(
            settled.isEmpty,
            """
            \(settled.count) grandfathered plural artifact(s) no longer exist, or no longer \
            read as artifacts. Delete them from pluralArtifactRegister — or, if they are all \
            listed, fix carriesGluedSubstitution.
            \(settled.joined(separator: "\n"))
            """
        )
    }

    // MARK: - R4: RTL-safe layout

    /// D2-L10N-SCOPE ships no right-to-left language, so this is infrastructure
    /// rather than a live user outcome — which is precisely why it needs a lane:
    /// nothing else would notice an absolute edge until the day a RTL locale is
    /// added and every inset is on the wrong side.
    ///
    /// Zero tolerance, deliberately: the count at this revision is 0, so there
    /// is no debt to grandfather and no reason to accept any. String literals
    /// are stripped before matching, because SF Symbol names legitimately
    /// contain `left`/`right` (`chevron.right` auto-mirrors; it is the *layout*
    /// that must not be absolute).
    @Test("layout uses leading/trailing, never absolute left/right")
    func layoutHasNoAbsoluteHorizontalEdge() throws {
        let counts = try LocalizationScan.count(rule: LocalizationScan.absoluteEdgeRule)
        let offenders = counts
            .sorted { $0.key < $1.key }
            .flatMap { file, sites in sites.map { "\(file):\($0.line): \($0.text)" } }
        #expect(
            offenders.isEmpty,
            """
            \(offenders.count) absolute horizontal edge(s) — these do not mirror in a \
            right-to-left layout direction. Use .leading/.trailing.
            \(offenders.joined(separator: "\n"))
            """
        )
    }

    // MARK: - R5: numbers and durations go through formatters

    /// `String(format: "%dd %dh %dm", …)` is three hardcoded English unit
    /// abbreviations and a decimal separator that ignores the locale. The unit
    /// letters are unreachable by a translator and `%.1f` prints `1.5` in a
    /// locale that writes `1,5`.
    ///
    /// The replacement is a real format style — `Duration.formatted(.units(…))`,
    /// `.formatted(.number.notation(.compactName))`, `.formatted(.percent)`.
    @Test("no hardcoded unit letter glued onto a String(format:) specifier")
    func formatStringsCarryNoHardcodedUnit() throws {
        try Self.assertPerFile(
            counts: LocalizationScan.count(rule: LocalizationScan.formatUnitRule),
            register: Self.formatUnitRegister,
            rule: "hardcoded unit in String(format:)",
            remedy: "use a FormatStyle (Duration.units, .number.notation(.compactName), .percent)"
        )
    }

    // MARK: - R6: prose returned as String and rendered verbatim

    /// The largest remaining localization gap in the app, and the one nothing
    /// could see until a pseudo-locale run put it on screen: a view helper that
    /// returns `String` and is rendered with `Text(value)`.
    ///
    /// `Text(String)` renders verbatim. `ConfiguredAppRootView.heading` returns
    /// "ChapterFlow Can't Start" in a release build — a shipping failure screen
    /// whose copy has never been in a catalog and never will be, because the
    /// literal sits in a `return`, not in a `Text("…")`.
    ///
    /// **WP-L10N-02 converted none of these** and says so: 106 sites across 30
    /// files is a second, independently shippable outcome and does not fit this
    /// package's 20-file ceiling. Blocking growth and handing over an exact
    /// inventory is worth more than converting one file of thirty. The fix per
    /// site is to return `LocalizedStringKey` (or `Text`) instead of `String`.
    @Test("no new prose returned as String and rendered verbatim by Text")
    func verbatimProseDoesNotGrow() throws {
        try Self.assertPerFile(
            counts: LocalizationScan.verbatimProseHelpers(),
            register: Self.verbatimProseRegister,
            rule: "String-returning helper rendered verbatim",
            remedy: "return LocalizedStringKey or Text instead of String"
        )
    }

    // MARK: - R9: copy assembled with `+`

    /// `Text("first half " + "second half")` passes a `String`, not a
    /// `LocalizedStringKey`: `+` exists only on `String`, so overload
    /// resolution picks the verbatim initialiser and the compiler extracts
    /// nothing. The copy renders correctly in English and is invisible to
    /// every translator — the same outcome as `R6`, arrived at differently.
    ///
    /// Nothing could see this class until matching stopped being line-anchored:
    /// each site is written as `Text(\n    "…"\n        + "…"\n)` precisely
    /// because it is too long for one line. The remedy is a single literal
    /// (`Text("first half second half")`) — never a re-extraction, which is why
    /// these are held here rather than reported by `R1`.
    ///
    /// Registered rather than converted: merging the fragments changes the
    /// extracted key set, and a key can only be added to a catalog by
    /// `scripts/l10n-extract.sh`, which needs the 15–30 minute
    /// `SWIFT_EMIT_LOC_STRINGS` app build this lane exists to avoid. Handing
    /// over an exact, un-growable inventory is the honest half.
    @Test("no new copy assembled with + at a localizing call site")
    func concatenatedCopyDoesNotGrow() throws {
        try Self.assertPerFile(
            counts: LocalizationScan.concatenatedCopySites(),
            register: Self.concatenatedCopyRegister,
            rule: "concatenated copy",
            remedy: "merge the fragments into one string literal so it is a LocalizedStringKey"
        )
    }

    // MARK: - R10: notification content copy is catalog-backed

    /// A `UNMutableNotificationContent` title, subtitle or body assigned a raw
    /// literal is copy no extraction reaches: it is not a `LocalizedStringKey`,
    /// so `scripts/l10n-extract.sh` never sees it, and R1 never sees it either
    /// (R1 inventories localizing sinks, and a property assignment is not one).
    /// The local reminders shipped exactly that way (CL-135). Every assignment
    /// must be `String(localized:)` — plural-aware through
    /// `AttributedString(localized: "^[…](inflect: true)")` where it carries a
    /// count. Expected count 0 outside ``notificationContentLiteralRegister``.
    @Test("no notification content title, subtitle or body is a raw literal")
    func notificationContentIsLocalized() throws {
        try Self.assertPerFile(
            counts: LocalizationScan.count(rule: LocalizationScan.notificationContentLiteralRule),
            register: Self.notificationContentLiteralRegister,
            rule: "raw notification content literal",
            remedy: #"assign String(localized: "…") (a counted value: AttributedString(localized: "^[\#\(n) item](inflect: true)"))"#
        )
    }

    // MARK: - Per-file register comparison

    /// Exact match in both directions. A count that GROWS is rot. A count that
    /// SHRINKS means the register no longer describes what is actually left,
    /// and this package's honest "what I did not convert and why" would be a
    /// lie the next reader believes. Both fail.
    static func assertPerFile(
        counts: [String: [LocalizationScan.Site]],
        register: [String: Int],
        rule: String,
        remedy: String
    ) throws {
        var problems: [String] = []
        for (file, sites) in counts.sorted(by: { $0.key < $1.key }) {
            let allowed = register[file] ?? 0
            guard sites.count != allowed else { continue }
            let verb = sites.count > allowed ? "NEW" : "settled"
            problems.append(
                "\(verb): \(file) has \(sites.count) \(rule)(s), register says \(allowed)"
                    + sites.prefix(3).map { "\n      \($0.line): \($0.text)" }.joined()
            )
        }
        for (file, allowed) in register.sorted(by: { $0.key < $1.key }) where counts[file] == nil {
            problems.append("settled: \(file) has 0 \(rule)(s), register says \(allowed) — delete the row")
        }
        #expect(
            problems.isEmpty,
            """
            \(rule): register out of date. For a NEW site, \(remedy). \
            For a settled one, ratchet the register down.
            \(problems.joined(separator: "\n"))
            """
        )
    }
}

// MARK: - Grandfathered debt, itemised

extension LocalizationGuardTests {

    /// Raw notification-content literals still in production (R10): none.
    /// W5-NOTIFY-PUSH stage 4 removed `CommitmentRepository`'s direct
    /// `UNUserNotificationCenter` path (invariant 16), the last row, so the
    /// expected count is 0 everywhere.
    static let notificationContentLiteralRegister: [String: Int] = [:]

    /// Manual plural branches WP-L10N-02 did not convert, and the reason each
    /// one survived. This is the package's honest "what I did not do" — the
    /// numbers are asserted, so the list cannot quietly stop being true.
    ///
    /// Two reasons recur, and neither is "ran out of enthusiasm":
    ///
    /// - **split-count layout.** The count is rendered in one type role and the
    ///   noun in another (a 52-point number above a caption). `inflect` needs
    ///   the number inside the same string to know what to agree with, so these
    ///   need a `DESIGN_LANGUAGE_SPEC.md`-owned layout change, not a string fix.
    /// - **asserted output.** An existing test pins the exact rendered string.
    ///   Converting would mean rewriting someone else's assertion, which this
    ///   package has no authority to do.
    static let manualPluralRegister: [String: Int] = [
        // split-count layout: number rendered separately, above the noun.
        "ChapterflowWidgets/StreakAtRiskLiveActivity.swift": 1,
        "ChapterflowWidgets/StreakWidget.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Dashboard/DashboardView.swift": 1,
        // WP-SNAPSHOT-01 moved the Reviews hero out of `ReviewsView` into
        // `ReviewsHeroView`, so this row moved file with the code. It is the
        // same site and the same reason: the due count is a large-title figure
        // in its own `Text` above the noun. The label VoiceOver speaks is not
        // split, and is inflected.
        "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsHeroView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Streak/StreakView.swift": 2,

        // asserted output: PaywallModel.periodLabel / offerPeriodText are pinned
        // by PaywallFeatureTests (StoreKitServiceTests, OfferSurfaceTests), and
        // paywall copy has no owning package (v05 AMEND-MONETIZATION). W2-PAYWALL
        // moved `ProductInfo` and its period labels out of `PaywallModel.swift`
        // into `PaywallModel+Products.swift`; the row moved file with the code
        // (same 8 sites, same reason).
        "Packages/PaywallFeature/Sources/PaywallFeature/PaywallModel+Products.swift": 8,

        // Out of the converted set purely to stay inside the 20-file ceiling.
        // Each is a single site of the same shape already fixed elsewhere; the
        // register keeps them visible instead of letting them disappear.
        // 2, not 1: the accessibility label's ternary is wrapped over three
        // lines and was invisible until R2 began rejoining wrapped lines
        // (W5-NOTIFY-PUSH, CL-135). Outside that package's write roots, so it is
        // registered here rather than converted.
        "Packages/DesignSystem/Sources/DesignSystem/Components/OfflineAffordances.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Dashboard/Charts/CategoryCoverageChart.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneyDetailView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneysListView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookStateViews.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/SeasonalEvent/SeasonalEventView.swift": 1,
        "Packages/ReaderFeature/Sources/ReaderFeature/Views/ReadingProgressBar.swift": 1,
        // W2-PAYWALL moved the subscription section (and this site) out of
        // `SettingsView.swift`; the row moved file with the code.
        // 2, not 1: the visible `Text(remainingFreeStarts == 1` ternary is
        // wrapped over three lines and was invisible until R2 began rejoining
        // wrapped lines (W5-NOTIFY-PUSH, CL-135); registered, not converted,
        // for the same write-root reason.
        "Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+SubscriptionSection.swift": 2,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/PublicProfileView.swift": 1,
    ]

    /// Every `String`-returning helper currently rendered verbatim, by file.
    ///
    /// This is an inventory of a known, measured, unconverted gap — not a claim
    /// that any of it is acceptable. It exists so the gap cannot grow while it
    /// waits for a package of its own, and so the successor knows exactly where
    /// to start (`TierExplainerView` first, by volume;
    /// `ConfiguredAppRootView` and `BootstrapRecoveryViews` first by
    /// severity — they are the screens a reader sees when nothing else works).
    static let verbatimProseRegister: [String: Int] = [
        "ChapterflowWidgets/ProgressRingWidget.swift": 1,
        "ChapterflowWidgets/StreakAtRiskLiveActivity.swift": 1,
        "Packages/AIFeature/Sources/AIFeature/Views/Audio/MiniPlayerBar.swift": 1,
        "Packages/AppFeature/Sources/AppFeature/BootstrapRecoveryViews.swift": 4,
        // W7-RELEASE-POLISH (7fb5f970) moved the invalid-configuration guidance
        // into `InvalidConfigurationGuidance`: the non-Debug copy is now
        // `String(localized:)`; the Debug-only developer copy is still a raw
        // literal, outside R6's same-file sink match. 6 -> 4.
        "Packages/AppFeature/Sources/AppFeature/ConfiguredAppRootView.swift": 4,
        "Packages/DesignSystem/Sources/DesignSystem/Components/OfflineAffordances.swift": 1,
        "Packages/DesignSystem/Sources/DesignSystem/Components/OfflineBannerView.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Badges/BadgeGridCell.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Celebration/CelebrationCardView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Commitments/CommitmentReflectionView.swift": 7,
        "Packages/EngagementFeature/Sources/EngagementFeature/Commitments/CommitmentsView.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/Dashboard/Charts/CategoryCoverageChart.swift": 2,
        "Packages/EngagementFeature/Sources/EngagementFeature/Journeys/JourneyBookRowView.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookEntryRowView.swift": 1,
        "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenarioDetailView.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenarioRow.swift": 3,
        "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenarioStatusBadge.swift": 2,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift": 5,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/Components/ChapterRowView.swift": 2,
        // NotificationRowView.swift left this register (W7-A11Y-AUTH-NOTIFY,
        // 9ffce568) because its `accessibilityLabel` helper is now drawn through
        // `Text(verbatim:)`, a sink R6 does not match — NOT because it was
        // converted. Its "Unread. " VoiceOver prefix is still unlocalized: an
        // open finding for NotificationsFeature, not a settled site.
        "Packages/NotificationsFeature/Sources/NotificationsFeature/NotificationSettingsView.swift": 1,
        // W2-PAYWALL split the paywall view: three of `PaywallView.swift`'s six
        // sites moved file with the code into `PaywallView+Sections.swift`, and
        // the Subscription screen's copy moved into a `String(localized:)` table
        // (`SubscriptionCopy`), leaving one site. Down 22 overall, up nowhere.
        "Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift": 3,
        "Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift": 3,
        "Packages/PaywallFeature/Sources/PaywallFeature/SubscriptionManagementView.swift": 1,
        // W3-QUIZ-REVIEW: the Try Again label now returns a LocalizedStringResource.
        "Packages/QuizFeature/Sources/QuizFeature/Views/QuizResultView.swift": 2,
        "Packages/QuizFeature/Sources/QuizFeature/Views/QuizView.swift": 3,
        "Packages/ReaderFeature/Sources/ReaderFeature/Navigation/TableOfContentsView.swift": 1,
        "Packages/ReaderFeature/Sources/ReaderFeature/Views/ChapterCompletionBadgesView.swift": 4,
        "Packages/ReaderFeature/Sources/ReaderFeature/Views/ReadingProgressBar.swift": 2,
    ]

    /// Copy assembled with `+` at a localizing call site, by file. See
    /// ``concatenatedCopyDoesNotGrow`` for why each is registered rather than
    /// merged. Four of them also carry interpolation, so merging changes the
    /// extracted specifier shape as well as the key.
    static let concatenatedCopyRegister: [String: Int] = [
        // Interpolated accessibility labels: merging also changes the extracted
        // specifier shape, so these need the extraction build to land together
        // with the source change.
        "Packages/EngagementFeature/Sources/EngagementFeature/Dashboard/Charts/WeeklyGoalChart.swift": 1,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView+Support.swift": 1,
        // Moved file with the product row when W2-PAYWALL split `PaywallView.swift`.
        "Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift": 1,

        // Plain prose split across lines for width. The near-duplicate key
        // "They won't be able to pair with you, send nudges, or view your
        // profile…" IS in the app catalog, from a screen that wrote the same
        // sentence as one literal — which is what this class costs: two copies
        // of one message, one of them translatable.
        "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingFlowView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairDetailView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/BlockedPeopleView.swift": 3,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/PairingConsentView.swift": 1,
        "Packages/SocialFeature/Sources/SocialFeature/Views/Safety/ReportView.swift": 1,
    ]

    /// `String(format:)` sites that still glue an English unit onto a number.
    ///
    /// `SeasonalEventModel.formatCountdown` is the whole remaining set. The
    /// locale-correct replacement, `Duration.formatted(.units(width: .narrow))`,
    /// renders "2d 3h 15min" where this renders "2d 3h 15m" — a wider string in
    /// a fixed-width countdown chip, which is a `DESIGN_LANGUAGE_SPEC.md`
    /// decision, and five existing `SeasonalEventTests` assertions pin the
    /// current output exactly. Converting it needs the design owner, not this
    /// package.
    static let formatUnitRegister: [String: Int] = [
        "Packages/EngagementFeature/Sources/EngagementFeature/SeasonalEvent/SeasonalEventModel.swift": 3,
    ]

    /// Catalog keys that still carry a manual-plural artifact, one per
    /// surviving call site in ``manualPluralRegister``. Listed by key rather
    /// than by count so a *different* artifact appearing is a failure even if
    /// the total happens to stay the same.
    static let pluralArtifactRegister: Set<String> = [
        "%@ depth%@",                              // BookPreferencesSheet depth picker
        "%lld Badge%@ Earned",                     // PublicProfileView:285
        "%lld book%@",                             // CategoryCoverageChart:64
        "%lld result%@",                           // NotebookView:149
        // Not a plural: ProgressRingWidget:117 appends a " ✓" marker onto the
        // unit word. Same defect shape — a word with a hole in it — and it is
        // held here rather than fixed only because of the 20-file ceiling.
        "%lld/%lld min%@",
    ]
}
