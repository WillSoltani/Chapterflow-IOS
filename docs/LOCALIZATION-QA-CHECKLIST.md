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

- [ ] **No missing keys / idempotent generator** — `scripts/l10n-verify.sh`
      re-extracts and asserts the committed catalogs are unchanged (every
      extractable literal is present) and that a second run produces a zero diff.
      **Fails at this revision** (W0-RECONCILE, 2026-09-27): re-extraction changes
      `ChapterFlow/Localizable.xcstrings` and `ChapterflowWidgets/Localizable.xcstrings`.
      The same drift exists at `ea093c9`, before `origin/main` was merged. The catalogs
      belong to W0-ENGAGE02 and are to be regenerated at integration; until then expect the
      Scheduled Guards job to fail.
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

For each screen confirm:

- [ ] **No plain English.** Every visible label is accented/expanded. Plain
      English text = a hardcoded literal that escaped the catalog → fix the call
      site (or, if it's server/user data, that's expected — verify it is).
- [ ] **No truncation / overflow.** Buttons, list rows, toolbar titles, tab bar
      items, badges, chart labels, and empty-states all fit or wrap. Watch
      fixed-width `HStack`s and `.frame(width:)`.
- [ ] **RTL mirrored (ar-XB).** Leading/trailing padding flips; chevrons/arrows
      point the other way; back-swipe and navigation feel native.
- [ ] **Numbers/dates/durations/prices** use the locale (digits, separators,
      order). Prices come from StoreKit `displayPrice`.
- [ ] **Dynamic Type.** Repeat a spot-check at the largest accessibility size
      (Settings ▸ Accessibility ▸ Display & Text Size, or the XXL previews).

## Screens to cover

Library · Discover · Search · Book detail · Reader (+ toolbar, TOC, chapter-end)
· Quiz (+ result) · Paywall · Subscription management · Onboarding · Settings
(+ downloads, push, sync, delete-account) · Engagement (dashboard, streak,
badges, commitments, notebook, reviews, tier, journeys) · AI (ask, history,
concept graph) · Social (pairs, invites) · Notifications · Widgets · Live
Activities · Share & Action extensions · Notification content (badge).
