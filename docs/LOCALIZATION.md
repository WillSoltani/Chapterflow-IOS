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
| `String(localized: "…")` | preview / gallery / debug / diagnostics strings (denylisted) |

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

**74 literals in 18 files** reach a component parameter, plus **25** reaching a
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
| `ChapterFlow` (app) | `ChapterFlow/Localizable.xcstrings` | Covers the app shell **and every linked package** — *in the catalog*. ⛔ Nothing from it reaches the built product: the app ships **no strings table at all**, because the catalog compiles to zero output in its current entry state. See the box in §7. |
| `ChapterflowWidgets` | `ChapterflowWidgets/Localizable.xcstrings` | Widgets + Live Activities + Controls. |
| `NotificationContent` | `NotificationContent/Localizable.xcstrings` | Badge-celebration content extension. |
| `ShareExtension` | `ShareExtension/Localizable.xcstrings` | Save-to-Notebook share sheet. |
| `ActionExtension` | `ActionExtension/Localizable.xcstrings` | Ask-ChapterFlow action. |
| `NotificationService` | — none — | **Renders no user-facing literals** (it only mutates notification payloads), so it intentionally has no catalog. |

Extension catalogs are registered in the project by
`scripts/l10n-add-catalogs.rb` (via the `xcodeproj` gem — the pbxproj is never
hand-edited). The app catalog carries no such registration; it lives inside the
app target's `PBXFileSystemSynchronizedRootGroup`. **That is not why nothing
ships** — the four registered extension catalogs do not reach their bundles
either, because no catalog here compiles to any output at all. See §7.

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

**Verify (CI / pre-PR):**

```sh
scripts/l10n-verify.sh   # re-extracts and asserts a ZERO diff
```

This proves there are **no missing *extractable* keys** (every literal the
compiler can see is already in a catalog), the generator is **idempotent** (no
churn on re-run), and there are **no stale** entries. Note the qualifier: a
zero diff says nothing about copy the compiler cannot see, which is the whole
`String`-parameter component layer in §2. `R7` is the check for that half.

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
  because the count is 0 and there is nothing to grandfather.
- SF Symbol *names* legitimately contain `left`/`right` (`chevron.right`), so
  the check strips string literals before matching — the symbol auto-mirrors;
  it is the layout that must not be absolute.
- Directional SF Symbols (`chevron.right`, `arrow.up.right`, …) **auto-mirror**
  in RTL — SwiftUI flips them for you; no manual `.flipsForRightToLeftLayoutDirection`
  needed.
- ⛔ **Not** verified by running `ar-XB`: that run is a no-op today (§7). What is
  verified is the static assertion above, plus `.bidi` worst-case width in §7B.
  A real mirrored render remains unmeasured.

---

## 7. Pseudo-locale QA

> ### ⛔ Pseudo-locale QA does not currently work, and this is why
>
> WP-L10N-02 ran the app on a simulator under `en-XA` at
> `accessibility-extra-extra-extra-large`. **Nothing was accented.** The reason
> is not a missing key — it is that the app has no strings table at all:
>
> ```sh
> $ find ChapterFlow.app -name '*.lproj' -o -name '*.strings'   # → nothing
> ```
>
> **The cause named here before was wrong.** An earlier revision of this
> document asserted two causes as "both confirmed on the built product": that
> the app catalog is not a member of the app target, and that the catalogs carry
> no `en` localization to compile. The built product refutes the first. The
> second was right about the catalogs but wrong about the consequence — it was
> written as secondary to a project-membership fix, when it is in fact
> sufficient on its own and lives in this package's own write roots. What
> follows is what was actually measured.
>
> **Measured, at this revision** (`project.pbxproj` is byte-identical to the
> 35-package base, so the Debug-iphonesimulator product built from the sibling
> integration worktree is evidence for this revision's project structure):
>
> 1. The app target's Resources build phase (`15E7517B…`) is `files = ()`, and
>    the app's sources live in a `PBXFileSystemSynchronizedRootGroup` with
>    `exceptions = ()` (pbxproj §PBXFileSystemSynchronizedRootGroup). So the
>    catalog has no explicit build-file entry.
> 2. **That is not sufficient to explain anything.** The built `ChapterFlow.app`
>    contains `Assets.car`, `PrivacyInfo.xcprivacy` and `ChapterFlow.storekit` —
>    every one of them a file under `ChapterFlow/` with no `PBXBuildFile`
>    anywhere. A synchronized root group with no membership exceptions *does*
>    contribute resources to the target.
> 3. **Registration is provably not the differentiator.** The four extension
>    catalogs *are* explicitly registered in Resources phases (pbxproj lines
>    698/707/724/733), and `ChapterflowWidgets/Localizable.xcstrings` carried 9
>    keys with a real `en` `localizations` object at the base revision — yet
>    `PlugIns/ChapterflowWidgets.appex` in that same product contains no
>    `.lproj`, no `.strings` and no `.stringsdict` either. Registered and
>    unregistered catalogs behave identically here: neither emits.
>
> **A sufficient cause, now measured — and it is in the catalogs, not the
> project.** Running the compile step by hand needs no build and no project
> mutation:
>
> ```sh
> $ xcrun xcstringstool compile --dry-run -o /tmp/out ChapterFlow/Localizable.xcstrings
> $ xcrun xcstringstool compile -o /tmp/out ChapterflowWidgets/Localizable.xcstrings
> $ find /tmp/out -type f     # → nothing, for either catalog. Exit status 0.
> ```
>
> Both committed catalogs compile to **zero output files** and report success.
> Three one-key control catalogs isolate the rule:
>
> | Entry state | Emits |
> | --- | --- |
> | no `localizations` object | nothing |
> | `"en": {"state": "new", …}` | nothing |
> | `"en"` or `"fr"` with `"state": "translated"` | `<lang>.lproj/<name>.strings` |
>
> Every entry in both catalogs is in one of the first two states — 1,098 of
> 1,153 app keys have no `localizations` at all, and the 55 that do (like the 5
> remaining widget entries) are `state: "new"`. So **no catalog in this
> repository would produce a strings table even if its target membership were
> perfect**, which is exactly why the four correctly-registered extension
> catalogs emit nothing either.
>
> **Still open**, and now second-order: whether the app catalog's synchronized-
> group membership *also* blocks it. That cannot be tested until a catalog
> exists that would emit something, and fixing membership alone would change
> nothing today.
>
> **Impact.** English is unaffected — a `LocalizedStringKey` falls back to its
> own key, which is the English text, so the app looks correct and always has.
> But no string in this app is resolved through a bundle today, which means the
> pseudolanguages below are a no-op, `docs/LOCALIZATION-QA-CHECKLIST.md` cannot
> be executed as written, and the day a locale is added it would ship
> untranslated regardless of how good the catalog is.
>
> **The length half of deliverable 3 does not depend on this defect** and is no
> longer outstanding: §7B measures every surface this package changed under the
> same ±40 %/+100 % expansion at an accessibility text size, using the in-repo
> `PseudoLocalization` transform, which needs no bundle. What stays blocked here
> is the *whole-app* sweep across surfaces this package did not touch.
>
> **Successor instruction (re-scoped).** Do **not** start by adding a
> `PBXFileReference` + build file for the app catalog. It already lives in a
> synchronized root group; a second membership is at best a no-op and at worst a
> duplicate-resource / "Multiple commands produce" build failure, and the
> measurement above says it would fix nothing on its own. Start where the
> evidence points — `scripts/l10n-extract.sh` and the catalogs:
>
> 1. Make the source language emit. `xcstringstool` only writes a `.strings` for
>    an entry whose `stringUnit` is `state: "translated"`; the sync step leaves
>    every extracted entry `new` or bare. Decide deliberately whether `en`
>    entries should be marked translated at sync time (§5A's constraint applies:
>    `l10n-extract.sh` regenerates from an empty template every run, so this has
>    to be produced by the script, not typed into the catalog editor).
> 2. Re-run the compile probe above and confirm `en.lproj/Localizable.strings`
>    now appears for both a registered (extension) and an unregistered (app)
>    catalog.
> 3. **Only then** build the app and check the bundle. If the extension catalogs
>    now ship and the app catalog does not, membership is the remaining cause —
>    and the fix is an extension of `scripts/l10n-add-catalogs.rb` (the
>    `xcodeproj` gem; the pbxproj is never hand-edited).
> 4. Confirm `en.lproj/Localizable.strings` appears in the built product, then
>    re-run `scripts/l10n-pseudo-run.sh en-XA` and treat its output as meaningful
>    for the first time.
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
it is not in `pr-v2.yml` and is not going to be. That is exactly how the
catalogs went stale. The cheap half of the same gate now lives in the
`DesignSystem` package tests — no build, no simulator, ~1.5 s for both suites:

```sh
swift test --package-path Packages/DesignSystem \
  --filter "LocalizationGuardTests|LocalizationComponentGuardTests"
```

`LocalizationGuardTests.swift` asserts seven things and
`LocalizationComponentGuardTests.swift` three more. Each failure names the file,
the line and the remedy.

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
# .swift under Packages/, ChapterFlow/, ChapterflowWidgets/, ShareExtension/,
# ActionExtension/, NotificationContent/, SharedExtensionKit/ — the same roots
# LocalizationScan walks.
if not force_full and any(path_needs_localization_guard(p) for p in normalised):
    selected.add(LOCALIZATION_GUARD_PACKAGE)
```

`scripts/tests/test_ci_plan.py::test_swift_ui_change_selects_the_localization_guard`
pins that for a feature package, an extension and a widget, so the reach itself
cannot rot. The cost is one extra package shard entry on Swift pull requests.

> **A second thing was in the way.** `plan.py` verifies every
> `Packages/*/Package.swift` digest against `scripts/ci/package-graph.json` and
> raises on a mismatch, and four manifests had changed during the 35-package
> integration without the graph being regenerated (`EngagementFeature` and
> `ReaderFeature` took `SyncEngine`, `LibraryFeature` took `EngagementFeature`,
> `SocialFeature` took `Persistence`). The planner — and therefore `pr-v2.yml`'s
> `Plan` job, and every job that depends on it — could not run at all.
> Regenerated here with the repository's own
> `scripts/ci/generate_package_graph.py`, verified with `--check`.

| Test | Fails when | Fix |
| --- | --- | --- |
| `scanIsNotEmpty` | the walk reached fewer than 600 sources / 900 keys / 1000 literals | the guard's own path resolution broke — fix it, never lower the floor |
| `literalsAreCatalogBacked` | a `Text`/`Label`/`Button`/`.accessibilityLabel`/`String(localized:)` literal is in no catalog | run `scripts/l10n-extract.sh`, commit the `.xcstrings` diff |
| `manualPluralBranchesDoNotGrow` | a new `n == 1 ? … : …` string branch lands | use `^[\(n) noun](inflect: true)` (§5A) |
| `catalogsCarryNoPluralArtifact` | a catalog key glues a specifier to a word (`%lld item%@`) or contains `(s)` | same — fix the call site, re-extract |
| `layoutHasNoAbsoluteHorizontalEdge` | `.left`/`.right`/`.topLeft`… appears in layout | use `.leading`/`.trailing` |
| `formatStringsCarryNoHardcodedUnit` | `String(format:)` glues a unit letter onto a specifier (`%dd`, `%.1fk`) | use a `FormatStyle` — `Duration.units`, `.number.notation(.compactName)`, `.percent` |
| `verbatimProseDoesNotGrow` | a `String`-returning view helper carrying prose is rendered by `Text(value)` | return `LocalizedStringKey` or `Text` instead of `String` |
| `componentInventoryMatchesRegister` (R7a) | a component-layer view gains (or loses) a `String` parameter that it renders as copy | prefer `LocalizedStringKey` on the new parameter; otherwise register it and grandfather its call sites |
| `componentParametersCarryNoNewLiteral` (R7b) | a string literal is passed to one of those parameters — `CFEmptyState(title: "…")` | make the parameter `LocalizedStringKey`, or pass `String(localized: "…")` |
| `localViewHelpersCarryNoNewLiteral` (R7b) | a string literal is passed to a file-local `func x(_ title: String) -> some View` | take `LocalizedStringKey` in the helper's signature |
| `droppedKeysRegisterIsStillTrue` (R7c) | one of the seven removed-but-still-rendered keys stops being rendered, or reappears in a catalog | delete the row — the debt it records is gone |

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

Three properties make it hard to rot:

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

It is a **floor, not a ceiling**: regex, not SwiftSyntax. It can miss a
violation; what it reports is real. Known misses, stated so nobody reads silence
as coverage: R7 discovers components only under `Packages/DesignSystem/Sources`
and `Packages/AuthKit/Sources`, so a reusable `String`-parameter view defined
inside a *feature* package and used by another file in that package is seen only
if it is a file-local `-> some View` helper; and a literal reaching a component
through a `let` binding rather than directly is invisible to both R7 and R1.
`scripts/l10n-verify.sh` remains the authority before a release — with the
caveat in §7 that today it can only be as complete as the compiler's extraction,
which excludes everything in §2's `String`-parameter section.

---

## 7B. Pseudo-locale **length** under a large type size — measured

The OS pseudolanguage run produced no signal (§7), so the length half of the
brief's deliverable 3 was, for one revision of this document, simply not done.
It is done now, without a strings table, by measuring instead of launching:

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

**It found something.** The done state's pending line was first reworded to
`This device still holds ^[N grade](inflect: true) waiting to sync`, which
measured **2.0×** the height at 13 pt and **1.5×** at 44 pt bidi — two extra
lines on a screen that is a `Spacer`-balanced `VStack`, not a `ScrollView`. It
was shortened to `^[N grade](inflect: true) still waiting to sync`, which keeps
the plural rule, removes the verb agreement the base had, and is *shorter* than
what shipped. The register records that rather than granting an allowance.

The one allowance above 1.00 is `widget.streakAccessoryInline`: both branches of
the base ternary were `"day"`, so that accessory read "12 day streak" forever.
The corrected plural costs one grapheme (1.047× accented, 1.082× bidi).

**Not truncation, by construction.** `wrappingSurfacesDoNotClip` asserts that no
registered wrapping surface carries `.lineLimit`, `.minimumScaleFactor` or
`.truncationMode` on the changed `Text`, so expansion can only cost height —
which these surfaces have, being inside a `ScrollView`.

**What is still UNEVALUABLE here** (D2-RUNTIME-ENVIRONMENT — measure on lanes
that exist):

- absolute fit inside a Lock Screen widget accessory family: WidgetKit decides
  those container sizes on a device, so the widget claims are bounded to
  non-regression against what already shipped;
- a real RTL *render* (mirrored layout with a right-to-left system language).
  `.bidi` supplies worst-case width and RTL isolates; mirroring itself is
  covered statically by §6's zero-tolerance assertion, not by a screenshot;
- everything the OS pseudolanguages would have shown across surfaces this
  package did **not** change. That remains blocked on §7's catalog defect and is
  not claimed here.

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
