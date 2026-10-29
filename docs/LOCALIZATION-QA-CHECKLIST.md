# Localization QA Checklist (P10.11)

Run before shipping any locale change. Automated proofs first, then the manual
pseudo-locale sweep.

## Automated (run these before shipping)

In CI: the `DesignSystem` localization guards (including `R8`) run on pull requests that touch
localizable sources, catalogs or the `scripts/l10n*` pipeline; `scripts/l10n-verify.sh` runs only in
the Scheduled Guards job of `.github/workflows/pr-v2.yml` (nightly and manual `full` dispatch); the
bundle check below runs in its Release Build job whenever the plan builds the app. Both jobs are new
with W0-RECONCILE, wired and run locally: Release Build's first GitHub run is W8's PR, Scheduled
Guards' the first nightly or manual `full` run after W8.

- [x] **No missing keys / idempotent generator** — `scripts/l10n-verify.sh`
      re-extracts and asserts the committed catalogs are unchanged (every
      extractable literal is present) and that a second run produces a zero diff.
      **Passes at `f82bc39`** (W4-DESIGN-COPY, 2026-10-29): a full
      `scripts/l10n-extract.sh` build changed no catalog, then
      `SKIP_BUILD=1 scripts/l10n-verify.sh` printed "catalogs in sync", "no stale
      entries" and "every catalog compiles", exit 0. The W0-RECONCILE failure
      (2026-09-27, drift in the app and widget catalogs) no longer reproduces.
      Only `scripts/l10n-verify.sh` itself enforces this; CI runs it in Scheduled
      Guards only.
- [x] **No stale entries** — same script asserts no `stale` string units.
- [x] **No server/dynamic/demo leakage** — the extractor is literal-only
      (never a `String` variable), `#Preview`/gallery/debug/diagnostics strings
      are filtered, and the catalog was spot-checked (see PR body).
- [x] **Pseudo transform unit tests** — `DesignSystemTests/PseudoLocalizationTests`.
- [x] **Catalogs compile, and the table resolves** — `LocalizationCatalogGuardTests`
      (`R8`) runs `xcrun xcstringstool compile` on all five catalogs and loads
      the result through `Bundle`. Every entry must be `state: "translated"`;
      `scripts/l10n-seal-source-language.py --check` is the same assertion
      outside the test target.
- [x] **The compiled table reaches the built bundles** — measured by W0-RECONCILE
      on 2026-09-27 on a Release build for `generic/platform=iOS` (signing off,
      Xcode 26.6, revision `21ea9d7`): `en.lproj/Localizable.strings` is present in
      `ChapterFlow.app` (1,237 keys) and in `ChapterflowWidgets.appex` (69),
      `NotificationContent.appex` (1), `ShareExtension.appex` (22) and
      `ActionExtension.appex` (18); `NotificationService.appex` has no catalog by
      design (`docs/LOCALIZATION.md` §3, §7). The Release Build job of
      `.github/workflows/pr-v2.yml` (wired and run locally; first GitHub run is W8's PR)
      fails unless the table exists and is non-empty
      in those five bundles; it does not count keys. No package test covers this,
      and the pseudolanguage sweep below has not been run against such a build.

## Manual pseudo-locale sweep

Launch with each pseudolanguage and walk **every tab / sheet / alert**:

```sh
scripts/l10n-pseudo-run.sh en-XA    # accented, +40% length
scripts/l10n-pseudo-run.sh ar-XB    # bidi, double-length, RTL
```

> **The script does not produce a usable sweep at `f82bc39`.** It passes
> `-CF_STUB_SERVER 1` and `-CF_UITEST_BYPASS_AUTH 1` as launch *arguments*, but the
> app reads both from the process *environment* (`CFAppLaunchSupport.swift`,
> `AppModel.swift`), and it never sets `CF_HERMETIC_TEST_CONFIGURATION`. With the
> example `Secrets.xcconfig` the app opens on the fail-closed "ChapterFlow Needs
> Setup" root, in plain English. `-AppleLanguages (en-XA)` alone also leaves catalog
> strings un-accented on iOS 26.5. The 2026-10-29 run used the script for the
> build and install only, then relaunched the app by hand:
>
> ```sh
> SIMCTL_CHILD_CF_STUB_SERVER=1 SIMCTL_CHILD_CF_HERMETIC_TEST_CONFIGURATION=1 \
> SIMCTL_CHILD_CF_UITEST_BYPASS_AUTH=1 xcrun simctl launch --terminate-running-process \
>   "$UDID" com.chapterflow.ios -AppleLanguages "(en-XA)" -AppleLocale en-XA \
>   -NSAccentuateLocalizedStrings YES -NSDoubleLocalizedStrings YES
> # ar-XB: -AppleLanguages "(ar-XB)" -AppleLocale ar-XB -NSForceRightToLeftWritingDirection YES
> #        -AppleTextDirection YES -NSAccentuateLocalizedStrings YES -NSDoubleLocalizedStrings YES
> ```
>
> Each `chapterflow://` link raises an "Open in ChapterFlow?" confirmation that has
> to be accepted before the screenshot. The accent flag also accents format
> specifiers, so a number drawn through a `%lld` key renders as `ÌÌd` (for example
> the Home tiles and "1$ÌÌd of 2$ÌÌd" on Book Detail). That is the tool, not the app.

### Run record — 2026-10-29, product revision `f82bc39`

Build: Debug, iPhone 17 Pro simulator (iOS 26.5), hermetic stub, by the
W4-DESIGN-COPY round-3 remediation, on the package's final product revision (the
commits after it change only this checklist and `docs/LOCALIZATION.md`). It replaces
the 2026-10-28 run at `c152fef`, which predated the last product commit. Screenshots:
Home, Library, Book Detail (`chapterflow://book/b-atomic-habits`), Reviews, Paywall,
Profile and Settings (reached by tapping its tab) in each pseudolanguage, plus
Settings at `accessibility-extra-extra-extra-large` under en-XA and the Library
filter's no-results state at the same size in English. Every PNG was opened before its
box was judged. They are evidence files kept outside the repository, under
`~/cf-wt/_scratch/W4-DESIGN-COPY/remed-r3/pseudo/` (`f82bc39-<locale>-<screen>.png`).
Only the screens listed were walked. Sheets, alerts, the reader, quiz, onboarding,
extensions and the rest of "Screens to cover" were not, so no box below covers them.

**The Aug 13 set under `~/cf-wt/l10n-02-logs/pseudo/` is not evidence.** It was
captured before the catalogs were sealed (`docs/LOCALIZATION.md` §7), so its plain
English says nothing about this revision.

For each screen confirm:

- [ ] **No plain English.** Every visible label is accented/expanded. Plain
      English text = a hardcoded literal that escaped the catalog → fix the call
      site (or, if it's server/user data, that's expected — verify it is).
      **Fails at `f82bc39`.** Allowed server or user data: book titles, authors and
      the "Productivity" category (catalog), the profile name "Journey Reader" (hermetic
      account), and the three paywall benefit lines (the `benefits` array of the
      entitlement response). App copy that is still plain English:
      Home "Continue Reading" section header (`HomeView.swift:385`); Library "All" chip
      (`LibraryView.swift:345`); Book Detail "Continue Reading" button
      (`BookDetailView.swift:371`) and "Easy · Medium · Hard"
      (`BookDetailView+Support.swift:194`); the Reviews load-failure copy "We couldn't
      load your cards", "Your cards came back in a form we didn't understand." and
      "Try Again" (`ReviewsHeroView.swift:221`, `ReviewsView.swift:289`); Profile "Streak",
      "Books", "Points" and the tier badge "Reader" (`ProfileView.swift:228-230`,
      `ProfileTier.displayLabel`); Paywall "ChapterFlow Pro" and "Read smarter. Learn more.
      Own your knowledge." (`PaywallContext.swift:23`, `:35`), "Subscription products are
      unavailable right now. Please try again later." (`StoreKitService+Contract.swift:94`)
      and "Subscribe" (`PaywallView.swift:281`); Settings picker values "Medium", "Direct"
      and "System" (`SettingsView.swift:270` and `:280` draw `rawValue.capitalized`;
      `AppPreferences.swift:40`).
      None of these files is one W4-DESIGN-COPY changes, so each is reported as a new
      finding for its owner, not fixed here.
- [ ] **No truncation / overflow.** Buttons, list rows, toolbar titles, tab bar
      items, badges, chart labels, and empty-states all fit or wrap. Watch
      fixed-width `HStack`s and `.frame(width:)`.
      **Not met at `f82bc39`.** Rows, section headers, buttons and the paywall legal
      text wrap at the default size. With double-length strings the tab bar labels run
      into each other in both locales, and the Library filter placeholder ends in an
      ellipsis. Both are system controls drawing a doubled string.
- [ ] **RTL mirrored (ar-XB).** Leading/trailing padding flips; chevrons/arrows
      point the other way; back-swipe and navigation feel native.
      **Partly met at `f82bc39`.** Alignment, tab order, toolbar placement, the Book
      Detail back chevron and the paywall close button mirror. The custom disclosure
      chevrons do not: they still point right on the Settings "Upgrade" row, the Book
      Detail "Reading Preferences" row and every Profile row
      (`Image(systemName: "chevron.right")`, for example
      `SettingsView+SubscriptionSection.swift:250` and `BookDetailView.swift:458`;
      `chevron.forward` mirrors). Back-swipe was not exercised.
- [ ] **Numbers/dates/durations/prices** use the locale (digits, separators,
      order). Prices come from StoreKit `displayPrice`.
      **Not evaluable from this run.** The accent flag mangles `%lld` (see above). No
      price was on screen: the simulator has no StoreKit products, so the paywall shows
      "Subscription products are unavailable". No date was on the walked screens.
- [ ] **Dynamic Type.** Repeat a spot-check at the largest accessibility size
      (Settings ▸ Accessibility ▸ Display & Text Size, or the XXL previews).
      **Spot-checked, not met.** At `accessibility-extra-extra-extra-large` under en-XA,
      Settings rows and section headers wrap, and the large navigation title ends in an
      ellipsis ("Sëttïñgş Së…"). In English at the same size, the Library filter's
      no-results title ends in an ellipsis ("No Results…") while its body wraps, and
      the book rows truncate the author and category ("James C…", "Productivi…").
      The Search screen's no-results state was not reached in this run.

## Screens to cover

Library · Discover · Search · Book detail · Reader (+ toolbar, TOC, chapter-end)
· Quiz (+ result) · Paywall · Subscription management · Onboarding · Settings
(+ downloads, push, sync, delete-account) · Engagement (dashboard, streak,
badges, commitments, notebook, reviews, tier, journeys) · AI (ask, history)
· Social (pairs, invites) · Notifications · Widgets · Live
Activities · Share & Action extensions · Notification content (badge).
