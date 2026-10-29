# Localization (P10.11, enforced by WP-L10N-02)

ChapterFlow is **localization-ready**: user-facing literals are routed through a
String Catalog, formatters are locale-aware, and layouts mirror correctly for
right-to-left languages. **Launch locale is English only**; this document is
also the pipeline for adding more locales later.

**Scope (D2-L10N-SCOPE).** `knownRegions = (en, Base)` and there are zero
`.lproj` bundles, so nothing here is about translations. It is about
*infrastructure* correctness: strings are extractable, plurals use real plural
rules, numbers and durations go through formatters, and layout survives a
longer string in either direction.

> **P10.11's claim did not hold on its own.** By the 35-package integration at
> `d9f92d0`, **136 user-facing literals across 51 files were in no catalog at
> all** — `Update Now`, `Sign In Again`, `Preparing ChapterFlow`, the whole
> bootstrap-recovery and re-auth surfaces. The extraction pipeline was correct;
> nothing ran it, because the only gate (`scripts/l10n-verify.sh`) costs a full
> app build and never entered CI (`CF2-011`). WP-L10N-02 re-extracted the
> catalogs and added a **static lane** (§7A) that fails a pull request in about
> a second.
>
> **Being in a package shard was not enough, and the first version of this
> sentence was wrong.** The lane lives in `DesignSystem`'s tests, and
> `pr-v2.yml` selects packages by *reverse* closure — the changed package plus
> its dependents. `DesignSystem` is a dependency of every UI package and never a
> dependent, so a pull request touching only `LibraryFeature` selected
> `['AppFeature', 'LibraryFeature']` and the lane did not run on exactly the
> change class it exists to catch. `scripts/ci/plan.py` now selects
> `DesignSystem` explicitly whenever a Swift file under a localization scan root
> changes (§7A).

---

## 1. What P10.11 fixed

P0.8 was supposed to make the app "localization-ready from day one," but that
groundwork **was never actually present**: there were **no String Catalogs**
anywhere in the tree, and **no package set `defaultLocalization`**. Roughly
800–1000 user-facing string literals lived in views with nowhere to be
extracted to. P10.11 closes that gap:

- Added `Localizable.xcstrings` to the app target and to every extension that
  renders user-facing text (see §3).
- Added `defaultLocalization: "en"` to every UI-bearing local package.
- Added the reproducible extraction pipeline (`scripts/l10n-extract.sh`).
- Verified formatters, RTL, and pseudo-locale QA (see §5–§7).

The change is **purely additive**: no view body was restructured and no call
site was rewritten to `bundle: .module` (see §2 for why that is unnecessary).

---

## 2. Architecture — one app catalog in `Bundle.main`

SwiftUI resolves a `LocalizedStringKey` (`Text("Hi")`, `Button("Save")`,
`.navigationTitle("Library")`, `.alert(…)`, `.accessibilityLabel("…")`, …)
against **`Bundle.main` by default** — even when that call site lives inside a
local SwiftPM package. Most of those convenience initializers have **no
`bundle:` override**, so the *only* way to point a package string at a
per-package catalog is to rewrite the call site (`Text("Hi", bundle: .module)`)
— which means restructuring hundreds of view bodies.

We don't need to. Because package strings already resolve against `Bundle.main`,
a **single `Localizable.xcstrings` in the app target** localizes every
LocalizedStringKey string across all ~16 packages with **zero call-site edits**.

### What is (and isn't) extracted

| Extracted → catalog | Not extracted (by design) |
| --- | --- |
| `Text("…")`, `Label("…", …)`, `Button("…")` | `Text(verbatim: …)` |
| `.navigationTitle`, `.alert`, `.confirmationDialog` | `Text(someStringVariable)` |
| `TextField`/`SecureField`/`Toggle`/`Picker` titles | server/user content (book titles, notes, quiz text) |
| `.accessibilityLabel/Hint("…")` | interpolated **runtime values** (the *template* is localized, the value stays data) |
| `String(localized: "…")`, `AttributedString(localized: "…")` | preview / gallery / debug / diagnostics strings (denylisted) |
| `.searchable(…, prompt: "…")` | ⛔ `Text("first half " + "second half")` — `+` exists only on `String`, so the call takes the *verbatim* overload. Not by design; `R9` blocks new ones (§7A) |

Every row of the left column is asserted by `R1`, and **every sink name in
`R1`'s pattern list** — all 26, which is a superset of this table — has a
positive control in `LocalizationPatternControlTests` that plants one hardcoded
literal and requires it back. The control list is not maintained by hand beside
the pattern list: `controlsCoverEverySinkInThePatterns` reads the sink names
back out of the regexes and asserts the two are the same set in both directions,
so a sink added without a control fails the lane.

That machinery exists because the failure mode is silent. Before round 3 the
`.alert`, `.confirmationDialog` and `.searchable(prompt:)` rows were a
documentation claim with nothing behind them — nine live sites, unguarded — and
`scanIsNotEmpty`'s "at least 1,000 literals" floor could not have caught it.
Measured over the scan roots at this revision, `R1` reports **1,345** literals,
of which `Text` alone contributes 549 and `.accessibilityLabel` 351. Deleting
any alternative *other than* those two leaves the total above 1,000 — `Label`
137, `Button` 115, `.navigationTitle` 70, `Section` 37, `.accessibilityHint` 36,
`String(localized:)` 27, `TextField` 14, `.alert` 8, `.searchable(prompt:)` 7 —
so the floor stays green while a whole sink family goes dark. Seven sinks
(`Toggle`, `SecureField`, `Stepper`, `Menu`, `NavigationLink`, `.help`,
`.navigationBarTitle`) have **zero** live sites today and three more have
exactly one, so for those the control is the only thing that ever runs the
pattern.

Server- and user-generated content must **never** be localized. The extractor is
literal-only (it never pulls a `String` variable), and dev-only strings are
filtered by a denylist — but always spot-check new catalog diffs.

### The `String`-parameter component layer — extracted by nothing ⛔

The right-hand column above is "not extracted **by design**". There is a third
category that is not by design: copy that reaches a `String` parameter of one of
the app's *own* components.

```swift
CFEmptyState(systemImage: "tray", title: "No Results")     // never reaches a catalog
```

`CFEmptyState` declares `title: String` and renders `Label(title, systemImage:)`
— the verbatim `StringProtocol` overload, not `LocalizedStringKey`. The compiler
extracts nothing, so the literal is invisible to `l10n-extract.sh` *and* to
`l10n-verify.sh`. Re-extraction at this revision **removed 70 keys** from the app
catalog for exactly this reason; seven of them are still on screen today
(`No Results`, `No Notes Yet`, `Couldn't Load Notebook`, the Notebook empty-state
sentence, `Browse by Category`, `Search Unavailable`, `Password`). Removing them
was right — a catalog key nothing resolves is a false claim of coverage — but the
copy is still hardcoded.

**74 literals in 19 files** reach a component parameter, plus **25** reaching a
file-local `func sectionHeader(_ title: String) -> some View`. `CFEmptyState`
alone is every primary empty state in the product. WP-L10N-02 did **not** convert
these: the fix is `LocalizedStringKey` on a public API used by every feature
package, which is a package of its own. What it did instead is make the class
countable and un-growable — see `R7` in §7A, whose registers are the exact
inventory a successor starts from.

### Known limitation

A string that a package renders **and** that is displayed inside an *extension*
(each extension has its own `Bundle.main`) is only localized if it also lives in
that extension's catalog. In practice extensions render their own literals, so
this is a non-issue today; revisit if shared UI moves into an extension.

---

## 3. Which targets have catalogs

| Target | Catalog | Notes |
| --- | --- | --- |
| `ChapterFlow` (app) | `ChapterFlow/Localizable.xcstrings` | Covers the app shell **and every linked package**. Compiles to `en.lproj/Localizable.strings` (1,153 keys when §7 measured the compile) and Foundation resolves through it — asserted by `R8`. The table *is* copied into the built `.app`: 1,237 keys in the Release device build W0-RECONCILE measured on 2026-09-27, and CI's Release Build job asserts it is present (§7; that step is wired and run locally, and its first GitHub run is W8's PR). |
| `ChapterflowWidgets` | `ChapterflowWidgets/Localizable.xcstrings` | Widgets + Live Activities. The Control Center controls' strings are in it too, but the controls are declared, not registered (`ChapterflowWidgetsBundle`, P8.9), so no reader sees them. |
| `NotificationContent` | `NotificationContent/Localizable.xcstrings` | Badge-celebration content extension. |
| `ShareExtension` | `ShareExtension/Localizable.xcstrings` | Save-to-Notebook share sheet. |
| `ActionExtension` | `ActionExtension/Localizable.xcstrings` | Ask-ChapterFlow action. |
| `NotificationService` | — none — | **Renders no user-facing literals** (it only mutates notification payloads), so it intentionally has no catalog. |

Extension catalogs are registered in the project by
`scripts/l10n-add-catalogs.rb` (via the `xcodeproj` gem — the pbxproj is never
hand-edited). The app catalog carries no such registration; it lives inside the
app target's `PBXFileSystemSynchronizedRootGroup`. That was never the reason
nothing shipped — the registered extension catalogs emitted nothing either,
because no catalog compiled to any output at all until the source language was
sealed. See §7.

---

## 4. Extraction pipeline (source of truth)

Run whenever UI text changes, then commit the `.xcstrings` diffs:

```sh
scripts/l10n-extract.sh              # full: compiler-extract + sync all catalogs
SKIP_BUILD=1 scripts/l10n-extract.sh # reuse an existing .l10n-derived build
```

The script compiles the whole app with `SWIFT_EMIT_LOC_STRINGS=YES` — the **same
compiler extraction Xcode uses**, so string interpolations get correct
`%lld`/`%@` format specifiers — then `xcstringstool sync`s the per-file
`.stringsdata` into the correct catalog (see the script header for routing and
the deny/allow lists). `#Preview`/gallery/debug/diagnostics demo strings are
stripped by `scripts/l10n-filter-previews.py`; translator comments are applied
from `scripts/l10n-comments.json`. Both are invoked by `l10n-extract.sh`.

**The last step is what makes a catalog more than a document.**
`xcstringstool sync` leaves every entry either bare or `state: "new"`, and
`xcstringstool compile` emits a `.strings` **only** for `state: "translated"` —
so a synced catalog compiles to zero files and every string resolves by falling
back to its own key. `scripts/l10n-seal-source-language.py` (step 5, run
automatically) marks each source-language unit `translated`. It has a `--check`
mode, and `R8` asserts the same condition on every pull request. See §7.

**Verify (CI / pre-PR):**

```sh
scripts/l10n-verify.sh   # re-extracts and asserts a ZERO diff
```

This proves there are **no missing *extractable* keys** (every literal the
compiler can see is already in a catalog), the generator is **idempotent** (no
churn on re-run), there are **no stale** entries, and — since round 3 — that
every catalog **compiles to a strings table**. That last check was added because
all four of the others passed on catalogs that emitted nothing. Note the
qualifier that remains: a zero diff says nothing about copy the compiler cannot
see, which is the whole `String`-parameter component layer in §2. `R7` is the
check for that half.

### Why a script instead of the "Use Compiler to Extract Swift Strings" setting

Xcode's in-build extraction (`SWIFT_EMIT_LOC_STRINGS` on a target) only scans
that target's **own** sources — it never walks linked-package sources, so it
would capture almost nothing here (the app shell has ~0 literals; all UI text
lives in packages). Enabling it would also **mutate the committed `.xcstrings`
during every build** (dirty CI trees, noisy non-deterministic diffs) and mark
every package string `stale`. The script gives the same compiler-accurate
result as a **deterministic, reviewable, CI-safe** step. Translator comments and
translations added to a catalog are **preserved** across re-runs (`sync` only
adds/updates keys).

---

## 5. Formatters — locale-aware ✅

Dates, numbers, durations, and prices format per the user's locale + calendar +
time zone:

- **Prices** come straight from **StoreKit's localized `displayPrice`** — never
  hand-formatted (see `PaywallFeature`). This is also an App Store requirement.
- **Dates/relative dates** use `Date.FormatStyle` / `.formatted()` /
  `CoreKit.RelativeDate`, which localize by default.
- **Numbers/percentages/durations** rendered via `Text("\(n) min")` /
  `Text("\(pct)%")` become the catalog keys `%lld min` / `%lld%%`; SwiftUI
  formats the interpolated number using the environment locale (so digits are
  localized, e.g. Eastern-Arabic numerals in `ar`).

**Correctly fixed (POSIX) formatters — not user-facing, do not localize:**
`"yyyy-MM-dd"` day-bucket keys (`EngagementRepository`, `StreakModel`,
`DailyGoalModel`) and the RFC-1123 HTTP date parser in `APIClient`. These are
wire/keying formats and must stay locale-independent.

**Known minor gaps (documented, not fixed — fixing changes logic/signatures):**
a handful of Swift-Charts axis label closures and model helpers build plain
`String`s like `"\(v) min"` (e.g. `WeeklyGoalChart`, `ReadingTimeTrendChart`
axis marks, `AudioPlayer.durationLabel`). These are not `LocalizedStringKey`, so
their unit word isn't translated. They are low-visibility chart axes; converting
them to `Measurement`/`LocalizedStringResource` is a follow-up.

### 5A. Plurals — automatic grammar agreement, never a hand-written branch

`"\(n) item\(n == 1 ? "" : "s")"` is not a plural rule. It is right in English
and wrong in every language with a dual, paucal or zero category, and the
extractor turns it into `%lld item%@` — a fragment no translator can act on.
The repository had **60 such branches**; WP-L10N-02 converted 29 of them.

Write instead:

```swift
Text("^[\(count) card](inflect: true) due today")
```

Foundation inflects from the rendering locale's morphology. Two rules follow
from how agreement works:

- **The number must be inside the marked span.** `"\(n) minute^[s](inflect:)"`
  renders "1 minutes" — the span has nothing to agree with. Mark the whole
  noun phrase: `"^[\(n) minute](inflect: true)"`.
- **`String(localized:)` does not inflect; `AttributedString(localized:)` does.**
  For a helper that must return a `String` (a model property rendered by
  `Text(value)`, a widget snapshot), use
  `String(AttributedString(localized: "…").characters)`.

Agreement outside the counted noun — "It's"/"They're", "is"/"are" — cannot be
expressed in a catalog at all. Reword so only the noun agrees.

**Hand-authored plural variations in the `.xcstrings` are not an option here:**
`scripts/l10n-extract.sh` regenerates each catalog from an empty template every
run (see its header for why), so anything typed into the catalog editor is
erased on the next extraction. Agreement has to live at the call site.

**Still hand-branched, on purpose.** ~31 sites remain, itemised with a reason in
`LocalizationGuardTests.manualPluralRegister`. Almost all are *split-count
layouts*: a 52-point number in one `Text` and the noun in a caption below it, so
there is no single string for the number to agree with. Fixing those is a
`DESIGN_LANGUAGE_SPEC.md` layout decision, not a string change.

---

## 6. Right-to-left (RTL) — correct ✅ and now asserted

- Layout uses `.leading`/`.trailing` throughout; there are **no** `.left`/
  `.right` alignments or edges. Padding/alignment mirror automatically. This is
  no longer a counted observation that decays: it is a **zero-tolerance
  assertion** (§7A, `layoutHasNoAbsoluteHorizontalEdge`) with no allowlist,
  because the count is 0 and there is nothing to grandfather. A zero-tolerance
  rule is exactly the kind that can rot silently — with no register, nothing
  settles when its pattern breaks — so the rule *itself* has a positive control
  (`absoluteEdgeRuleSeesEveryEdge`) that plants each of the eight absolute edges
  and requires them back.
- SF Symbol *names* legitimately contain `left`/`right` (`chevron.right`), so
  the check strips string literals before matching — the symbol auto-mirrors;
  it is the layout that must not be absolute.
- Directional SF Symbols (`chevron.right`, `arrow.up.right`, …) **auto-mirror**
  in RTL — SwiftUI flips them for you; no manual `.flipsForRightToLeftLayoutDirection`
  needed.
- ⛔ **Not** verified by running `ar-XB`. The compiled table now reaches the built
  bundles (measured, §7), so such a run would no longer be a no-op, but nobody has
  run it. What is verified is the static assertion above, plus `.bidi` worst-case
  width in §7B. A real mirrored render remains unmeasured.

---

## 7. Pseudo-locale QA

> ### ✅ The catalogs compile now. What that does and does not buy.
>
> **The defect.** WP-L10N-02 ran the app under `en-XA` at
> `accessibility-extra-extra-extra-large` and **nothing was accented**. The
> cause was not a missing key and not target membership: no catalog in the
> repository compiled to any output at all.
>
> ```sh
> $ xcrun xcstringstool compile -o /tmp/out ChapterFlow/Localizable.xcstrings
> $ find /tmp/out -type f     # → nothing, for every catalog. Exit status 0.
> ```
>
> `xcstringstool compile` writes a `<lang>.lproj/<name>.strings` only for a
> string unit whose state is `translated`; `xcstringstool sync` — the extraction
> step — leaves every entry bare or `new`. 1,098 of the 1,153 app keys had no
> `localizations` object at all and the other 55 were `new`, so the whole app
> resolved every `LocalizedStringKey` by falling back to its own key. English
> looked perfect, which is exactly why this survived two rounds.
>
> | Entry state | Emits |
> | --- | --- |
> | no `localizations` object | nothing |
> | `"en": {"state": "new", …}` | nothing |
> | `"en"` with `"state": "translated"` | `en.lproj/<name>.strings` |
>
> **The fix.** `scripts/l10n-seal-source-language.py` marks every
> source-language unit `translated`, and `scripts/l10n-extract.sh` runs it as
> step 5 — it has to be produced by the pipeline, because extraction regenerates
> each catalog from an empty template on every run. Nothing was lost by sealing:
> for the source language the state was `new` for *every* key on *every* run,
> including keys that had shipped for a year.
>
> **Measured after the fix, at this revision** — all five catalogs, not just the
> app one:
>
> ```sh
> $ xcrun xcstringstool compile -o out/ChapterFlow ChapterFlow/Localizable.xcstrings
> $ find out -type f
> out/ChapterFlow/en.lproj/Localizable.strings          # 93,140 bytes, 1,153 keys
> out/ChapterflowWidgets/en.lproj/Localizable.strings   # 5,628 bytes
> out/ShareExtension/en.lproj/Localizable.strings       # 866 bytes
> out/ActionExtension/en.lproj/Localizable.strings      # 922 bytes
> out/NotificationContent/en.lproj/Localizable.strings  # 244 bytes
> ```
>
> **And it resolves at runtime, not just on disk.** `R8c` loads the compiled
> directory as a `Bundle` and performs the lookup a `LocalizedStringKey`
> performs — `localizedString(forKey:value:table:)` with a sentinel `value:`,
> which is the only way to tell a table hit from the key-fallback that hid the
> defect. A key absent from the table returns the sentinel; `"%@ %@"` returns
> `"%1$@ %2$@"`, a value the fallback could not have produced.
>
> **Measured in the built bundles (W0-RECONCILE, 2026-09-27).** The compiled
> tables are copied into the app and its extensions. Build: `xcodebuild build
> -project ChapterFlow.xcodeproj -scheme ChapterFlow -configuration Release
> -destination 'generic/platform=iOS'` with signing off, Xcode 26.6 (17F113),
> fresh DerivedData, at revision `21ea9d7` (the later W0-RECONCILE commits change
> no app, extension, package or catalog source). Under
> `Build/Products/Release-iphoneos/`, counted with `plutil -p <table> | grep -c '=>'`:
>
> | Bundle | `en.lproj/Localizable.strings` | Keys |
> | --- | --- | --- |
> | `ChapterFlow.app` | present | 1,237 |
> | `ChapterFlow.app/PlugIns/ChapterflowWidgets.appex` | present | 69 |
> | `ChapterFlow.app/PlugIns/NotificationContent.appex` | present | 1 |
> | `ChapterFlow.app/PlugIns/ShareExtension.appex` | present | 22 |
> | `ChapterFlow.app/PlugIns/ActionExtension.appex` | present | 18 |
> | `ChapterFlow.app/PlugIns/NotificationService.appex` | absent, by design (§3) | — |
>
> That settles the app catalog's synchronized-group membership for this
> configuration: the app catalog is copied.
>
> **What CI asserts** (wired and run locally; first GitHub run is W8's PR). The
> Release Build job of `.github/workflows/pr-v2.yml` (CI — Required) runs that
> build whenever the plan builds the app, and its step
> "Verify English string tables in the app and extensions" fails unless
> `en.lproj/Localizable.strings` exists and is non-empty in `ChapterFlow.app` and
> in the four extensions above. It checks presence and size, not key counts or
> content.
>
> **What is still not proven.** Only the Release device build was inspected: not
> the Debug or Release simulator builds, and not a signed archive. `en` is the only
> locale. `scripts/l10n-pseudo-run.sh en-XA` and `ar-XB` have not been run against
> a build with sealed catalogs, so treat a pseudolanguage sweep as unproven rather
> than as a passing check. The `find ChapterFlow.app -name '*.lproj'` result
> quoted in earlier revisions was measured on a product built from **unsealed**
> catalogs and says nothing about this one.
>
> **The sweep has since been run (W4-DESIGN-COPY, 2026-10-29, revision `f82bc39`).**
> The record, the screenshots it is based on, a verdict for each manual box and the
> plain-English strings it found are in `docs/LOCALIZATION-QA-CHECKLIST.md` ("Run
> record"). That record also explains why `scripts/l10n-pseudo-run.sh` alone does not
> produce a usable sweep at that revision. The Aug 13 screenshots under
> `~/cf-wt/l10n-02-logs/pseudo/` predate the sealing fix and are not evidence.
>
> **What this box does not say.** It does not say the catalogs are complete.
> They contain exactly what the compiler can extract, which is less than what the
> app renders — see the `String`-parameter component layer in §2 and `R7` in §7A.
> What §7A enforces is that the gap is counted and cannot grow, not that it is
> closed.


Two OS pseudolanguages exercise the app without any translations:

| Pseudolanguage | Reveals |
| --- | --- |
| `en-XA` (accented, ~+40% length) | **Missing keys** (un-accented text = not localized) and **truncation/overflow**. |
| `ar-XB` (bidi, double-length, RTL) | **RTL mirroring** + worst-case width. |

Run it against a stub-seeded simulator:

```sh
scripts/l10n-pseudo-run.sh en-XA     # accented / length
scripts/l10n-pseudo-run.sh ar-XB     # RTL / double-length
```

Or, in Xcode: **Product ▸ Scheme ▸ Edit Scheme ▸ Run ▸ Options ▸ App Language**
→ *Accented / Right-to-Left / Double-Length Pseudolanguage*.

Preview-based checks live alongside the design system
(`PseudoLocalization` + its `#Preview`s render light/dark/XXL with expanded,
accented, bidi-wrapped text so truncation is visible in the canvas).

### QA checklist — see `docs/LOCALIZATION-QA-CHECKLIST.md`.

---

## 7A. Enforcement lane (WP-L10N-02) — the part that outlives the sweep

`scripts/l10n-verify.sh` is authoritative but costs a 15–30 minute app build, so
it does not run on pull requests. For a long time it ran in no workflow at all,
which is exactly how the catalogs went stale; since W0-RECONCILE it is a step of the
Scheduled Guards job of `pr-v2.yml` (nightly schedule and manual `full` dispatch
only; wired and run locally, and its first GitHub run is the first nightly or
manual `full` run after W8). The cheap half of the same gate now lives in the
`DesignSystem` package tests — no build, no simulator, ~1.7 s for all four
suites:

```sh
swift test --package-path Packages/DesignSystem \
  --filter "LocalizationGuardTests|LocalizationComponentGuardTests|LocalizationCatalogGuardTests|LocalizationPatternControlTests"
```

`LocalizationGuardTests.swift` asserts eight things,
`LocalizationCatalogGuardTests.swift` five and
`LocalizationComponentGuardTests.swift` four more, with eighteen controls in
`LocalizationPatternControlTests.swift` behind them — **35 tests in four
suites**. Each failure names the file, the line and the remedy.

**Matching is over the whole file, not per line.** The first version matched
each source line independently, so a call the formatter had split across lines
was invisible — `AttributedString(\n    localized: "…"\n)`, and every
`.searchable(text:placement:prompt:)` in the app, which does not fit in 120
columns. A guard that a line break defeats is a guard `swiftlint`'s
line-length rule can switch off. Rejoining the file also surfaced `R9`: eleven
sites where copy is assembled with `+`.

### How it reaches the pull requests it exists to catch

Being a package test is **not** sufficient here, and assuming it was is how this
document told a reader they were protected when they were not:

- `.github/workflows/pr.yml` — the workflow that runs *every* package — is
  `on: workflow_dispatch` only, and is titled "Legacy CI — Manual Fallback". It
  does not run on pull requests.
- `pr-v2.yml` is authoritative and selects packages through
  `scripts/ci/plan.py`: `impacted = reverse_closure(directly_changed, graph)`,
  the changed package plus its **dependents**. `DesignSystem` is a dependency of
  every UI package and never a dependent, and no UI-bearing feature package is
  in `FOUNDATION_PACKAGES`, so nothing about a `LibraryFeature` or
  `ChapterflowWidgets` change selected it.
- `ChapterFlow.xctestplan` contains only `ChapterFlowUITests`, so there is no
  second path that runs `DesignSystemTests`.

Measured consequence before the fix: a pull request adding
`CFEmptyState(title: "Hardcoded")` to `DiscoverView.swift` — the exact shape the
lane was written for, and how the 35-package integration drift arrived — left
the pull-request check green and was caught only at or after merge
(`merge_group`, push to `main`, the nightly schedule, or a `ci-full` label).

`plan.py` therefore selects the guard package directly:

```python
LOCALIZATION_GUARD_PACKAGE = "DesignSystem"
# Three classes, because the guard reads three kinds of file:
#   .swift under Packages/, ChapterFlow/, ChapterflowWidgets/, ShareExtension/,
#     ActionExtension/, NotificationContent/, SharedExtensionKit/ — the same
#     roots LocalizationScan walks (R1–R7, R9);
#   any .xcstrings — R8 reads the committed catalogs;
#   scripts/l10n* — the pipeline that writes them.
if not force_full and any(path_needs_localization_guard(p) for p in normalised):
    selected.add(LOCALIZATION_GUARD_PACKAGE)
```

`scripts/tests/test_ci_plan.py::test_swift_ui_change_selects_the_localization_guard`
pins that for a feature package, an extension and a widget, and
`::test_catalog_and_pipeline_changes_select_the_localization_guard` for the
catalogs and the scripts — subject to the box below, which is why they are
described as pinned rather than as passing. The catalog half was
not rhetorical: before it, a pull request editing only
`ChapterflowWidgets/Localizable.xcstrings` selected **no package at all**, so
`R8` — the check that the catalog still compiles — would not have run on a
catalog-only change. The cost is one extra package shard entry.

> **Update (W0-RECONCILE, 2026-09-27): closed.** `scripts/ci/package-graph.json`
> is current (`python3 scripts/ci/generate_package_graph.py --check` passes),
> `plan.py` loads it, and both guard-selection tests pass locally in the Plan
> job's unit-test step of `pr-v2.yml`, which discovers every
> `scripts/tests/test_*.py` (that discovery is wired and run locally; first
> GitHub run is W8's PR). The box below is kept as the record of why they were
> once pinned but not running.

> **⛔ A second thing is in the way, and WP-L10N-02 did not fix it.** `plan.py`
> verifies every `Packages/*/Package.swift` digest against
> `scripts/ci/package-graph.json` and raises on a mismatch, and four manifests
> changed during the 35-package integration without the graph being regenerated
> (`EngagementFeature` and `ReaderFeature` took `SyncEngine`, `LibraryFeature`
> took `EngagementFeature`, `SocialFeature` took `Persistence`). So at this
> revision the planner cannot run at all — `plan.load_graph` raises
> `stale or malformed manifest digest for EngagementFeature`, which errors
> `scripts/tests/test_ci_plan.py`'s `setUpClass` and takes every test in that
> file, including the two selection tests below, down with it.
>
> That drift is **root-owned**: `package-graph.json` is a machine-generated
> artifact regenerated once at integration, and regenerating it here would have
> written four other packages' dependency edges into this branch and guaranteed
> a conflict on a file neither side reviews by hand. It is therefore left
> exactly as it is on `main`. **Until it is regenerated, the guard-selection
> tests below are pinned but not running, and the selection itself is unproven
> in CI** — `plan.py`'s `LOCALIZATION_GUARD_PACKAGE` block is present and the
> tests are written against it, and both start being enforced the moment the
> graph is current. Nothing else in this lane depends on it: the `DesignSystem`
> guard suites are Swift package tests and run today.

| Test | Fails when | Fix |
| --- | --- | --- |
| `scanIsNotEmpty` | the walk reached fewer than 600 sources / 900 keys / 1000 literals | the guard's own path resolution broke — fix it, never lower the floor |
| `literalsAreCatalogBacked` | a `Text`/`Label`/`Button`/`.alert`/`.confirmationDialog`/`.searchable(prompt:)`/`.accessibilityLabel`/`String(localized:)` literal is in no catalog | run `scripts/l10n-extract.sh`, commit the `.xcstrings` diff |
| `manualPluralBranchesDoNotGrow` | a new `n == 1 ? … : …` string branch lands | use `^[\(n) noun](inflect: true)` (§5A) |
| `catalogsCarryNoPluralArtifact` | a catalog key glues a specifier to a word (`%lld item%@`) or contains `(s)` | same — fix the call site, re-extract |
| `layoutHasNoAbsoluteHorizontalEdge` | `.left`/`.right`/`.topLeft`… appears in layout | use `.leading`/`.trailing` |
| `formatStringsCarryNoHardcodedUnit` | `String(format:)` glues a unit letter onto a specifier (`%dd`, `%.1fk`) | use a `FormatStyle` — `Duration.units`, `.number.notation(.compactName)`, `.percent` |
| `verbatimProseDoesNotGrow` | a `String`-returning view helper carrying prose is rendered by `Text(value)` | return `LocalizedStringKey` or `Text` instead of `String` |
| `componentInventoryMatchesRegister` (R7a) | a component-layer view gains (or loses) a `String` parameter that it renders as copy | prefer `LocalizedStringKey` on the new parameter; otherwise register it and grandfather its call sites |
| `componentParametersCarryNoNewLiteral` (R7b) | a string literal is passed to one of those parameters — `CFEmptyState(title: "…")` | make the parameter `LocalizedStringKey`, or pass `String(localized: "…")` |
| `localViewHelpersCarryNoNewLiteral` (R7b) | a string literal is passed to a file-local `func x(_ title: String) -> some View` | take `LocalizedStringKey` in the helper's signature |
| `droppedKeysRegisterIsStillTrue` (R7c) | one of the seven removed-but-still-rendered keys stops being rendered, or reappears in a catalog | delete the row — the debt it records is gone |
| `concatenatedCopyDoesNotGrow` (R9) | copy is assembled with `+` at a localizing call site, so the call takes the verbatim overload and the compiler extracts nothing | merge the fragments into one string literal |
| `catalogsSealTheSourceLanguage` (R8a) | a catalog entry's source-language unit is not `translated`, so it compiles to nothing | run `scripts/l10n-seal-source-language.py` (or `l10n-extract.sh`) |
| `catalogsCompileToAStringsTable` / `appCatalogCompilesEveryKey` (R8b) | `xcstringstool compile` emits no `en.lproj/Localizable.strings`, or drops keys | same — a partial table is worse than none, because English hides it |
| `unsealedEntriesCompileToNothing` (R8b control) | a `state: new` catalog starts emitting, or a `translated` one stops | re-measure: R8a's premise about the toolchain has changed |
| `compiledTableResolvesAtRuntime` (R8c) | `Bundle.localizedString(forKey:value:table:)` falls back to the key instead of hitting the compiled table | the table exists but is not loadable — check what `compile` wrote |
| `everySinkCatchesAHardcodedLiteral` / `controlsCoverEverySinkInThePatterns` | any of R1's 26 sinks stops catching a deliberately hardcoded string, or a sink is added to the pattern list with no control | fix the pattern — never the control |
| `absoluteEdgeRuleSeesEveryEdge` (R4 control) | R4's pattern stops seeing one of the eight absolute edges — the only thing that can notice, since R4 has no register | fix the pattern; §6's zero-tolerance claim rests on it |
| `gluedSubstitutionIsDetected` (R3 control), `manualPluralRuleIsSensitive` (R2), `formatUnitRuleIsSensitive` (R5) | the rule stops matching its artifact, or starts matching a legitimate key/format (`%lld%@`, `%02x`, a ternary with no string branch) | fix the rule — never the control |
| the multi-line, `+`, `#if DEBUG`/`#Preview` and `Text(verbatim:)` controls | the whole-file matcher regresses to line-anchored, or an exclusion stops excluding | fix the scanner — never the control |

### What it caught first — a merge, not a commit

The lane's first real catch was not a hand-written literal. WP-SNAPSHOT-01
extracted the Reviews deck hero into `ReviewsHeroView.swift` so the four states
could be rendered side by side; WP-L10N-02 localized `ReviewsView.swift` from a
branch cut *before* that file existed. Both diffs are correct and the union
merge is correct — and the merged tree had an un-inflected
`"\(dueCount) \(dueCount == 1 ? "card" : "cards") due today"` back on screen, in
a file no register mentioned. Nothing in a per-diff review sees this: neither
side changed a line the other side touched.

R2 and R7b reported it in about a second, in the shape that made it obvious a
file had moved rather than a string regressed — a `NEW` row for the new file and
a `settled` row for the old one, with counts that add up:

```
NEW:     …/Reviews/ReviewsHeroView.swift has 2 manual plural branch(s), register says 0
settled: …/Reviews/ReviewsView.swift    has 0 manual plural branch(s), register says 1 — delete the row
NEW:     …/Reviews/ReviewsHeroView.swift has 7 literal passed to a String-typed component parameter(s), register says 0
settled: …/Reviews/ReviewsView.swift    has 4 literal passed to a String-typed component parameter(s), register says 11
```

That symmetry is the point of asserting registers in **both** directions: a
one-directional "must not grow" ratchet would have accepted the new file's two
branches as a settled row's debt moving around and stayed green. The resolution
was one call site (the spoken label went back to
`^[\(dueCount) card](inflect: true) due today`, whose key was already in the
catalog) and two register rows moved file. The visible caption stayed branched
and stayed registered — its count is a large-title figure in a separate `Text`,
which is the split-count layout §5A describes, not something a string change can
fix.

### Why R7 exists

R1 only sees literals that reach a `LocalizedStringKey` initialiser, so a
deliberately hardcoded `CFEmptyState(description: "…")` added to
`NotebookStateViews.swift` leaves **the entire R0–R6 suite green**. That was
measured, not assumed: with the string in place, "Localization guard" passed all
seven and only R7b failed. Without R7 the package's stated deliverable — a lane
that fails when a new hardcoded user-facing string lands — would have been false
for every empty state, error state and auth field in the product.

R7a is what stops R7b from decaying: the component inventory is **discovered**
from source (any component-layer `struct` with a stored `String` property that
reaches `Text`/`Label`/`Button`/an accessibility modifier) and asserted equal to
a written register, so the next `CFSomethingState(title: String)` fails the lane
on the day it is added rather than opening a new silent hole.

`verbatimProseDoesNotGrow` covers the app's **largest open localization gap**: 106 sites in 30
files, including the release-build failure screens (`ConfiguredAppRootView`,
`BootstrapRecoveryViews`). `Text(String)` renders verbatim, so none of that copy
has ever reached a catalog, and no amount of re-extraction will change that —
the literal is inside a `return`, not a `Text("…")`. WP-L10N-02 converted none
of it: it is a second, independently shippable outcome that does not fit a
20-file package. The register in `verbatimProseRegister` is the exact inventory
a successor starts from, and it blocks the gap from growing meanwhile.

Five properties make it hard to rot:

1. **`scanIsNotEmpty` runs first.** Every other check reports success by finding
   nothing, so without it a broken path would turn the whole suite green having
   measured nothing.
2. **The registers are exact in both directions.** A count that grows is new
   debt; a count that *shrinks* means the written "what we did not convert and
   why" has stopped being true, and that fails too.
3. **Scope mirrors the extractor.** The same deny-lists (`+Previews`,
   `Gallery`, `DebugMenu`, `Diagnostics`, `Inspector`, `Fixtures`, `Tests`), plus
   `#if DEBUG` regions and `#Preview` bodies. A string the extractor will never
   route to a catalog is not reported as missing from one.
4. **The sink inventory is derived, not typed in.** R1's list of localizing
   initialisers is fixed by SwiftUI, but the app's own component layer is not —
   so R7a discovers it and fails when it changes.
5. **Every hand-written pattern is backed by something that fails when it stops
   matching** — but by two different things, and the difference matters.

   - **R2, R5, R6, R7 and R9** are backed by their own registers. Each register
     is non-empty and asserted exact in *both* directions, so a pattern that
     stopped matching would report `settled: <file> has 0 …, register says N`
     and fail. This is a real control, with one stated limit: it proves the
     pattern still sees the shapes already in the register, not that it sees a
     new shape.
   - **R1, R3 and R4** have no such backstop, so each has an explicit positive
     control in `LocalizationPatternControlTests` that drives the *shipping*
     matcher (`userFacingLiterals(inContents:)`, `count(rule:inContents:)`) over
     a snippet with one deliberate violation. R1 has no register at all and its
     only other floor is `scanIsNotEmpty`'s literal count, which survives losing
     a whole sink family (§2) — so all 26 sinks are controlled individually, and
     the inventory is checked against the pattern list. R4's expected count is
     **0**, so it has no register that could ever settle: without its control,
     §6's promotion of "no absolute `.left`/`.right`" from an observation to a
     zero-tolerance assertion would be enforced by nothing the moment its regex
     broke. R3's register is checked for the *presence* of its keys in a
     catalog, which stays true whether or not the key still reads as an artifact
     — round 3 both added a direct control for `carriesGluedSubstitution` and
     tightened the register check to re-assert the shape.

   R8b's control is the same idea on the catalog side: it proves a `state: new`
   entry compiles to nothing, so R8a is asserting the condition that actually
   governs emission.

   Negative controls matter as much here. R4 must not fire on `chevron.right`,
   R5 must not fire on `%02x`, R2 must not fire on a ternary with no string
   branch, and R1 must not fire on `prompt:` where it labels *server* content —
   a pattern that cries wolf is a pattern the next reader disables.

It is a **floor, not a ceiling**: regex, not SwiftSyntax. It can miss a
violation; what it reports is real. Known misses, stated so nobody reads silence
as coverage: R7 discovers components only under `Packages/DesignSystem/Sources`
and `Packages/AuthKit/Sources`, so a reusable `String`-parameter view defined
inside a *feature* package and used by another file in that package is seen only
if it is a file-local `-> some View` helper; a literal reaching a component
through a `let` binding rather than directly is invisible to both R7 and R1; and
R1 skips a literal whose interpolation contains its own string literal, because
the regex cuts it short and reporting the fragment would be a false positive.
`scripts/l10n-verify.sh` remains the authority before a release — with the
caveat in §7 that today it can only be as complete as the compiler's extraction,
which excludes everything in §2's `String`-parameter section.

---

## 7B. Pseudo-locale **length** under a large type size — measured

The OS pseudolanguage run produced no signal — the catalogs compiled to nothing,
which §7 has since fixed — so the length half of the brief's deliverable 3 was,
for one revision of this document, simply not done. It is done now, and needs no
bundle at all: it measures instead of launching, so it stays valid whatever the
app build turns out to say.

```sh
swift test --package-path Packages/DesignSystem --filter "LocalizationLayoutGuardTests"
```

`Packages/DesignSystem/Tests/DesignSystemSnapshotTests/LocalizationLayout*.swift`
registers **every surface whose visible copy WP-L10N-02 changed**, quoting the
literal it ships and the literal it replaced at `d9f92d0`, then:

- expands both with `PseudoLocalization.transform` — `.accented` (+40 %, mirrors
  `en-XA`) and `.bidi` (+100 % with RTL isolates, mirrors `ar-XB`);
- renders each through SwiftUI's own layout engine (`ImageRenderer` at ideal
  size) at the surface's shipped width on the **narrowest iPhone this app
  supports** (375 pt), with the leading icon's width *measured* rather than
  assumed, since an SF Symbol at an accessibility size is several times its
  default width;
- and requires the shipped copy to stay within a recorded allowance relative to
  the copy it replaced.

**Two things this harness had to learn the hard way, both now executable.**
`DynamicTypeSize` is **inert on macOS**, so an environment-based check would
have measured nothing and passed — the same failure mode as `en-XA`. The size is
therefore stated as the point size iOS gives that text style at `accessibility5`
(footnote 13 → 44 pt, body 17 → 53 pt, from Apple's Dynamic Type table), and
`dynamicTypeSizeIsInertOnThisHost` fails the day this host starts honouring the
environment, so the suite gets switched rather than quietly diverging. Every
assertion is a *ratio* between two strings measured at the same point size, so
the platform constant cannot manufacture a pass. `probeRespondsToLengthAndTextSize`
runs first and fails unless more text and a larger size both cost more height.

**Measured at this revision** (`L10N-LAYOUT` lines in the test log are the
evidence; ratio = shipped ÷ replaced):

| Surface | 13 pt accented | 44 pt accented | 44 pt bidi | Allowance |
| --- | --- | --- | --- | --- |
| `reviews.heldBadge` | 1.00 | 1.00 | 1.00 | 1.00 |
| `reviews.legacyHeldBadge` | 1.00 | 0.93 | 0.90 | 1.00 |
| `reviews.startBlockedMessage` | 1.00 | 1.00 | 0.93 | 1.00 |
| `session.doneWaitingToSync` | 1.00 | 1.00 | 1.00 | 1.00 |
| `widget.streakAccessoryInline` | 1.047 | — (fixed 13 pt) | 1.082 @13 pt | 1.09 |
| `app.extensionInboxBanner` | 1.255 | 1.257 | 1.246 | 1.26 |

**It found something.** The done state's pending line was first reworded to
`This device still holds ^[N grade](inflect: true) waiting to sync`, which
measured **2.0×** the height at 13 pt and **1.5×** at 44 pt bidi — two extra
lines on a screen that is a `Spacer`-balanced `VStack`, not a `ScrollView`. It
was shortened to `^[N grade](inflect: true) still waiting to sync`, which keeps
the plural rule, removes the verb agreement the base had, and is *shorter* than
what shipped. The register records that rather than granting an allowance.

Two allowances are above 1.00. `widget.streakAccessoryInline`: both branches of
the base ternary were `"day"`, so that accessory read "12 day streak" forever.
The corrected plural costs one grapheme (1.047× accented, 1.082× bidi).

`app.extensionInboxBanner` joined the measured set in WP-EXT-02. WP-L10N-02 had
registered it as **unchanged** — its inflection rewrite of "N items saved to
Notebook" rendered identically — but that surface no longer ships: the banner now
reports what a drain of the extension outbox actually measured, and the direct
successor for the same state is
`^[N capture](inflect: true) saved to ChapterFlow`, which names the destination the reader recognises rather than a
Notebook the capture never went to. Four characters longer: 1.255× accented and
1.244× bidi at 13 pt, 1.257× / 1.246× at 44 pt. It is `.singleLine` here for the
same reason the widget accessory is — the pill is a top overlay that SwiftUI
sizes to its content on a device, so absolute fit is UNEVALUABLE on this lane
(D2-RUNTIME-ENVIRONMENT) and only the growth against what it replaced is
claimed.

**Not truncation, by construction — for four surfaces, within a stated scope.**
`wrappingSurfacesDoNotClip` asserts that none of the **four** registered wrapping
surfaces — `reviews.heldBadge`, `reviews.legacyHeldBadge`,
`reviews.startBlockedMessage`, `session.doneWaitingToSync` — carries
`.lineLimit`, `.minimumScaleFactor` or `.truncationMode`, so expansion costs
height rather than meaning. `widget.streakAccessoryInline` is not in that set: it
is `.singleLine` and is measured by width instead.

> **⛔ Until round 4 this sentence named four surfaces and the check covered
> three.** `reviews.startBlockedMessage` is the one it missed, and the reason
> generalises. The check anchored its read to the *literal*, which for the other
> three is the `Text` argument — but this sentence is built by
> `ReviewsView.copy(for:)`, a `String`-returning helper, and reaches the reader
> forty lines above through `Text(message)`. So the chain being inspected was a
> `switch` body, which cannot contain a view modifier and therefore never
> contained a clipper. Measured, not inferred: a `.lineLimit(2)` planted on that
> `Text(message)` left the check **green**, while the same plant on
> `reviews.heldBadge` failed it. A bounded guarantee stated as complete is the
> defect, so the fix was to cover the surface rather than to soften the sentence:
> the register now carries an explicit `renderSite` per surface, and the same
> plant now fails naming `reviews.startBlockedMessage`.

**What bounds the check, exactly.** It reads source text, not a view tree. The
modifier chain it inspects is *the remainder of the render anchor's own line plus
the run of following lines whose first non-space character is `.`* — how this
repository formats every chain. Three things are therefore **outside** it, and
are not claimed:

- a clipper applied to an **enclosing container**. SwiftUI propagates `lineLimit`
  down the view tree; finding the enclosing view needs a parse, not a line scan;
- a clipper arriving through a shared `ViewModifier` or a `ViewBuilder` helper;
- a chain broken by a blank line before the clipper.

Two things stop that scope from narrowing again in silence. The anchor must
resolve to **exactly one** occurrence outside whole-line comments, or the lane
**fails** — `Text(message)` is also quoted in a doc comment in the same file, so
comment-stripping is what makes it unique, and both the not-found and the
ambiguous cases were driven red at this revision. And
`clipDetectionSeesEveryWrappingSurface` plants each of the three clippers at each
of the four anchors, in both placements a developer writes them (same line and
next line), and requires the rule to fire — 24 plants, so a surface the rule
cannot see fails there rather than passing here. Its floor asserts the wrapping
count is 4, because a register that emptied would make the assertion vacuous.

**Where the height comes from, per surface.** The three `ReviewsView` surfaces
are inside a `ScrollView`, so extra lines are free. `session.doneWaitingToSync`
is **not** — it sits in a `Spacer`-balanced `VStack` in `ReviewSessionView`,
which has no `ScrollView` at all. That is precisely why its first wording, at
2.0× height, was shortened rather than granted an allowance.

**What is still UNEVALUABLE here** (D2-RUNTIME-ENVIRONMENT — measure on lanes
that exist):

- absolute fit inside a Lock Screen widget accessory family: WidgetKit decides
  those container sizes on a device, so the widget claims are bounded to
  non-regression against what already shipped;
- a real RTL *render* (mirrored layout with a right-to-left system language).
  `.bidi` supplies worst-case width and RTL isolates; mirroring itself is
  covered statically by §6's zero-tolerance assertion, not by a screenshot;
- everything the OS pseudolanguages would have shown across surfaces this
  package did **not** change. The catalogs compile now and the compiled tables
  reach the built bundles (measured, §7), so the run would not be a no-op — but it
  has not been run. Unproven, not claimed.

---

## 8. Adding a locale (English → +N)

1. Open `ChapterFlow/Localizable.xcstrings` in Xcode → **＋** → add the language.
   Repeat for each extension catalog (or use **Product ▸ Export Localizations**
   to hand translators a single `.xcloc` bundle spanning all catalogs).
2. Translate. Ambiguous keys already carry translator **comments** (add more via
   the catalog's *Comment* field — they survive `l10n-extract.sh` re-runs).
3. Add the locale to the app target's **Localizations** (writes `knownRegions`).
4. Re-run pseudo QA in that locale's direction; fix truncation.
5. `scripts/l10n-extract.sh` to pick up any new keys; commit.

No code changes are required to add a locale — only translations.
