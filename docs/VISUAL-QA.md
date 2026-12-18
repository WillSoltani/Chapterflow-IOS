# P10.12 — Visual-QA matrix

A systematic audit of every top screen across appearance, Dynamic Type, device
size and accessibility axes, plus the regression tests that keep it from
drifting. This document is the **checklist** the Definition of Done refers to.

## Matrix

| Axis | Values covered |
|------|----------------|
| Appearance | Light, Dark |
| Dynamic Type | XS → AX5 (both extremes exercised: `.xSmall` and `.accessibility5`) |
| Device size | iPhone SE (320 pt), iPhone 16 Pro (393 pt), Pro Max (440 pt), iPad portrait (834 pt) & landscape / split |
| Accessibility | Increased contrast, Reduce Transparency, RTL layout |
| Data state | Loaded, Empty, Loading (skeleton), Error / Offline |

## Top screens audited

1. Library (`LibraryView`) + Book Detail (`BookDetailView`)
2. Reader (`ReaderView`)
3. Quiz (`QuizView`) + result (`QuizResultView`)
4. Paywall (`PaywallView`)
5. Ask-the-Book AI (`AskTheBookSheet`)
6. Social profile (`ProfileView`)
7. Engagement dashboard (`DashboardView`)
8. Onboarding (`OnboardingFlowView`)
9. Settings (`SettingsView`)
10. Design system component catalogue (`DesignSystemGallery`)

## How the matrix is enforced in CI

Two complementary, **flake-free** layers.

Which lanes run these suites — the whole list, because a partial one is what
made the paragraph this replaces wrong:

| Workflow | Job | Runner | Runs |
|----------|-----|--------|------|
| `pr.yml` (legacy manual fallback: manual dispatch only, never on a pull request) | Build & Test | `macos-26` | `swift test` for every package, then the app build |
| `pr.yml` (legacy manual fallback: manual dispatch only, never on a pull request) | XCUITest Flows | `macos-26` | `xcodebuild test -only-testing:ChapterFlowUITests` |
| `pr-v2.yml` | Packages (sharded) | `macos-26` | `swift test` per package, via `scripts/ci/run_package_shard.py` |
| `pr-v2.yml` | App & UI | `macos-26` | `xcodebuild test -only-testing:ChapterFlowUITests` |
| `contract-drift.yml` | Generate, compare, and consume backend contract | **`macos-15`** | `swift test` for `Models`, `Networking` and **`SocialFeature`** — unfiltered |
| `pr.yml` (legacy manual fallback: manual dispatch only) | Lint | `macos-15` | no Swift tests |
| `pr-v2.yml` | Plan, Lint, Native Contract Semantics, Release Build (new; wired and run locally; first GitHub run is W8's PR), Aggregate | `ubuntu-latest` / `macos-26` | no Swift tests (Release Build compiles the app in Release and runs none) |
| `pr-v2.yml` | Scheduled Guards (new; nightly schedule and manual `full` dispatch only; no GitHub run before W8) | `macos-26` | only the `scripts/perf-budget.sh` performance filters, plus builds; none of these suites |
| `release.yml` | prepare / testflight | `ubuntu-latest` / `macos-26` | `xcodebuild archive`; no tests |

So it is **not** true that every reference is only ever compared on `macos-26`.
`contract-drift.yml` (contract-path PRs, a weekly `cron`, and
`workflow_dispatch`) has no *Select Xcode 26* step and reaches
`SafetyStateSnapshotTests` — committed references included — on a second macOS
major. What that host resolves the AppKit system colours to is **not stated
here**: nothing in this checkout can measure a macOS 15 palette, and a repository
that polices unmeasured numbers must not print one. What is stated is the
consequence, which does not need the number: those colours *are* what the
references are made of (§3b), so a reference committed here is pinned to the
palette that drew it. `SNAPSHOT_RECORD=1` writes
`__Snapshots__/recording-host.json` — the measured sRGB resolution of every
system colour the tokens alias, under both appearances — and any comparison that
finds a pixel difference re-measures the current host before saying anything
about the design. Two measurements, no expected-value table, nothing to go stale
when the next major ships.

What that guard then does, stated as two branches because the difference is the
whole of it:

- **The palettes agree.** The difference is about the design, and the reference
  gate applies in full: a changed picture fails by name, with actual / expected /
  diff images and the bounding box of the change.
- **The palettes disagree.** Every pixel measured here is a property of the OS,
  so the comparison is *refused*. `SafetyStateSnapshotTests` — the only
  reference suite a second runner image reaches — takes that refusal as
  `CFSnapshotReferenceEvidence.unanswerableOnThisHost` and records a **known
  issue naming every moved colour**. The run is green and those two references
  are **uncovered on that lane**, which is said out loud in its output rather
  than implied by a tick. Every other reference suite
  (`DesignSystemSnapshotTests`, with one exception below) keeps the strict form,
  which throws: those suites are reached only by `macos-26`, where a moved
  palette means somebody changed the runner image without re-recording, and
  silence would be worse than red.
- **One exception, `cache-miss-action`: the palettes agree, the macOS builds do
  not.** Recorded on 26.5, it differs by 5.929 % on GitHub's 26.7.3 runner (the
  same 29,823 pixels in two runs). The changed region is the panel from edge to
  edge, which is what a panel a few points shorter produces: changing its height
  by 4 pt on the recording host gives 5.345 %. It goes through
  `assertSystemDrawnSnapshot`, which is strict on the recording build. On any
  other build a mismatch of at most twice the tolerance is a **known issue naming
  both builds**, and a larger one still fails. So CI enforces these pixels only
  beyond 10 %. The download button's frame (at least 44x44 pt) is enforced on
  every host.

So the claim this section makes, and the only one it makes: committed pixels are
**enforced on the recording host, and skipped-with-a-named-known-issue
anywhere else**. `macos-15` is not a second opinion on the design, and it was
never going to be — before this, the strict refusal gave that lane no green path
at all, which is not "safe across two runner images", it is a lane waiting to
have its reference coverage deleted by whoever tires of the red first. What the
second runner image *does* enforce is `ReferencePixelClaimsTests` (§3b), which
decodes the committed bytes instead of rendering and therefore answers
identically on every host.

Raising the tolerance was never the alternative: a tolerance wide enough to
swallow a repainted background cannot catch the lost control the reference exists
for.

Read §3 before reading any rendered evidence here as the appearance of the
shipped app: the lane cannot show accessibility text sizes, and it draws the
AppKit substitutions of the semantic colour tokens rather than the iOS ones.

### 1. Pixel snapshots — design system only

`DesignSystemSnapshotTests` renders `DesignSystemGallery` (the full token +
component catalogue) and individual components to committed PNG references in
**light, dark and accessibility5** Dynamic Type, comparing at a 1 % per-pixel
tolerance (5 % for the SF-Symbol-heavy empty state, which anti-aliases
differently across hosts). The gallery is small, solid-token and deterministic,
so pixel comparison is safe here. Regenerate references with
`SNAPSHOT_RECORD=1 swift test --package-path Packages/DesignSystem`.

### 2. Render guards — every top screen

`*RenderGuardTests` render each real screen off-screen with `ImageRenderer`,
fed by the in-package preview fakes (no network, no live clock, no
random/UUID), and assert a non-empty bitmap is produced across the full matrix
(light / dark / XS / AX5 / SE / Pro Max / iPad / RTL). They commit **no
reference image**, so they cannot drift or flake across renderer versions or CI
hosts — yet they still catch layout traps, force-unwrap crashes,
`ContentUnavailableView` / `NavigationStack` regressions and infinite-layout
bugs the moment a screen stops rendering under any matrix cell.

**Why not pixel-snapshot the screens too?** Full screens pull in system
materials (`.glassEffect`, `.regularMaterial`), `ContentUnavailableView` and
navigation chrome whose exact pixels vary across OS point releases. Committing
those as references is a known CI-flake source (we spent hours killing two such
flakes before this task), and the project guardrail is explicit: *a flaky
snapshot is worse than none.* Render guards give regression protection with zero
flake risk; the design-system layer provides the pixel-diff safety net for the
shared visual vocabulary every screen is built from.

Snapshot suites pin every ambient input (fixed viewports, fixed fake data,
fixed locale/calendar/time zone/direction, animations frozen by
`ImageRenderer`). Stability is claimed only for what was run on the revision
that carries this paragraph — five consecutive local runs of these four
commands, all green, no flake, no ordering effect:

```
swift test --package-path Packages/DesignSystem      --filter DesignSystemSnapshotTests
swift test --package-path Packages/SocialFeature     --filter SafetyStateSnapshotTests
swift test --package-path Packages/SocialFeature     --filter ReferencePixelClaimsTests
swift test --package-path Packages/EngagementFeature --filter ReviewsHeroSnapshotTests
```

(Counts as the runner prints them, so a filter that selected nothing could not
pass as a run: 38 tests in 5 suites, 5 tests in 1 suite, 7 tests in 1 suite, and
4 tests in 1 suite respectively. The `SafetyStateSnapshotTests` and
`ReviewsHeroSnapshotTests` runs each report *1 known issue* — the Dynamic Type
sweep of §3a, which is the point of that sweep, not a wobble.)

"Deterministic" does not mean byte-identical, and the distinction matters
because a reviewer who assumes it will treat any re-record as a change.
Re-measured on this revision: two independent `SNAPSHOT_RECORD=1` runs of
`SafetyStateSnapshotTests` on one host produced `pairs-empty-states-light.png`
byte-for-byte identical, but `safety-delivery-stack-light.png` differing in 384
of 662,400 px and `safety-delivery-stack-dark.png` in 286 of 662,400 — every one
of them by *less than the gate's own per-pixel threshold* (a channel-sum delta
above `0.05 × 255 ≈ 12.75`), so the comparison the harness actually performs
counts **zero** changed pixels, not 384. The same holds against the committed
files themselves: a fresh recording differs from the committed
`safety-delivery-stack-light.png` in the same 384 sub-threshold pixels and in
none the gate can see. So the noise is under the per-pixel threshold, which is a
stronger statement than "inside the 2 % area tolerance" — but the bytes still
move, so do not read a committed PNG as a byte-stable artifact. Measured with
`scripts/sample-reference-pixel.py`'s decoder over both recordings.

### 3. What the `swift test` lane cannot prove

Two axes. Both have the same root cause — every package suite in this repository
runs on macOS — and the same close: running these suites on an iOS host.

#### 3a. Accessibility TEXT SIZES

Dynamic Type is an iOS behaviour. Every package suite in this repository runs on
macOS — three workflows reach them and all three are macOS hosts:
`.github/workflows/pr-v2.yml` (and the manual-only legacy fallback `.github/workflows/pr.yml`) run
every package's `swift test` on `macos-26`, and `.github/workflows/contract-drift.yml` runs
`Models`, `Networking` and `SocialFeature` on `macos-15`; the only simulator job
in the repository is `-only-testing:ChapterFlowUITests`, and `release.yml` runs
no tests (the full table is under "How the matrix is enforced in CI" above) —
and on macOS `\.dynamicTypeSize` still
*reaches* views that read it (so a layout that branches on the size class, e.g.
`CFEditorialSectionHeader.usesStackedLayout(for:)`, does respond), but **text is
laid out at the same size at `.large` and at `.accessibility5`**. Measured, not
assumed: `CFSnapshotRunner.hostAppliesDynamicType` lays a `.body` label out at
both sizes and compares heights; on this host they are equal.

Consequences, stated so nobody reads more into a green run than it earned:

- An `ax5` *reference image* recorded here would be a standard-size render
  wearing an accessibility name. Both snapshot entry points refuse
  `CFSnapshotVariant.accessibilityXXXL` on such a host rather than mint one.
- A sweep asking "does this state grow at accessibility5?" is **unanswerable**
  here. `CFSnapshotDynamicTypeEvidence` returns `.unmeasurableOnThisHost`, and
  the two suites that ask (`SafetyStateSnapshotTests`,
  `ReviewsHeroSnapshotTests`) record a **known issue naming every uncovered
  state** instead of passing. Earlier they asserted `!outcome.isDefect`, which
  is true both for a state that grew and for a host that measured nothing — a
  green tick over zero evidence.
- Text growth at accessibility sizes is therefore covered by the AX5 `#Preview`s
  and the simulator/device pass below, **not** by CI. Closing it in CI means
  running these two suites on an iOS host (e.g. `xcodebuild test` against the
  package scheme with an iOS Simulator destination); until that lane exists the
  known issue is the honest status.

#### 3b. Shipped COLOUR — the rendered images are AppKit token substitutions

The larger omission, and the one a reference PNG most invites a reviewer to read
into. Every semantic colour token in
`Packages/DesignSystem/Sources/DesignSystem/Color+CF.swift` is declared twice:
a `#if canImport(UIKit)` branch — **the branch users see** — and an AppKit
`#else` branch, which is the one that drew every committed reference and every
distinctness comparison in this repository.

| Token | iOS (ships) | macOS (renders these tests) |
|-------|-------------|------------------------------|
| `cfLabel` / `cfSecondaryLabel` / `cfTertiaryLabel` / `cfQuaternaryLabel` | `.label` … `.quaternaryLabel` | `.labelColor` … `.quaternaryLabelColor` |
| `cfBackground` | `.systemBackground` | `.windowBackgroundColor` |
| `cfSecondaryBackground` | `.secondarySystemBackground` | `.underPageBackgroundColor` |
| `cfTertiaryBackground` | `.tertiarySystemBackground` | `.controlBackgroundColor` |
| `cfGroupedBackground` | `.systemGroupedBackground` | `.windowBackgroundColor` |
| `cfFill` / `cfSecondaryFill` | `.systemFill` / `.secondarySystemFill` | `.controlColor` (both) |
| `cfSeparator` / `cfOpaqueSeparator` | `.separator` / `.opaqueSeparator` | `.separatorColor` (both) |
| `cfAccent` | dynamic `UIColor`, resolves per `userInterfaceStyle` | the **Light** value in both schemes |

Consequences, stated as plainly as the Dynamic Type ones:

- A committed reference pins **composition, symbols, spacing and copy layout —
  not shipped colour.** Two backgrounds make up ~96 % of
  `safety-delivery-stack-{light,dark}.png`; re-sampled from the committed files
  by the method in the next bullet, they are:

  | Region | Sample point | Token → AppKit colour | light | dark |
  |--------|--------------|-----------------------|-------|------|
  | panel behind the stack | `2,2` | `cfGroupedBackground` → `.windowBackgroundColor` | 255,255,255 | 30,30,30 |
  | banner card | `360,300` | `cfSecondaryBackground` → `.underPageBackgroundColor` | 161,161,161 | 40,40,40 |

  (`pairs-empty-states-light.png` has no card layer over that panel: 92.72 % of
  it is the same 255,255,255, and its largest other colour covers 2.42 %.) On
  the phone those two tokens are
  `systemGroupedBackground` and `secondarySystemBackground` instead, and what
  *that* pair looks like is something this lane has never rendered. So the
  contrast question the image most invites — "is that grey-on-grey readable?" —
  is **unanswerable from it**, in either direction.
- **How those numbers were sampled**, so the next reader re-derives them rather
  than trusting this table: `scripts/sample-reference-pixel.py` (stdlib Python,
  no Pillow, no toolchain) decodes the PNG and prints the stored RGBA at a pixel
  —

  ```
  scripts/sample-reference-pixel.py \
    Packages/SocialFeature/Tests/SocialFeatureTests/__Snapshots__/safety-delivery-stack-light.png \
    2,2 360,300
  ```

  Coordinates are **pixels, not points**: the references record at 2x, so the
  360x460 pt stack is a 720x920 px file. Walking column x=360 top to bottom, the
  card band of the middle (confirmed) banner runs y 228–343, so `360,300` lands
  inside it; y 0–31 is the panel above the first banner, which is what `2,2`
  samples. Run it with no coordinates for the area-ranked colour histogram the
  "~96 %" and "92.72 %" above come from. The files carry an sRGB IEC61966-2.1
  profile (`sips -g profile <file>`) and the script converts nothing, so the
  bytes it prints are sRGB components.
- The light card is a **composite, not the token's own value**, and any future
  correction of this table should not "fix" it back: under `.aqua`,
  `NSColor.underPageBackgroundColor.usingColorSpace(.sRGB)` (evaluated inside
  `NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance`) is
  150,150,150 at **alpha 0.898** — 150 at 89.8 % over the 255 panel is 160.7,
  which is the 161 in the file. Under `.darkAqua` the same colour is alpha 1.0,
  so 40,40,40 lands unmixed and `windowBackgroundColor` (255 / 30) is opaque in
  both. One more reason to read the file rather than the token name.
- **The numbers in that table are asserted, not just written down.**
  `ReferencePixelClaimsTests` (in `SocialFeatureTests`) decodes the committed
  PNGs and checks every value this section prints: both sample points in both
  files, the band structure that explains where those points came from
  (`y 0–31` panel, the middle card band `y 228–343`), the area shares
  (51.00 % / 45.13 % light, 50.64 % / 45.14 % dark, 92.72 % + 2.42 % for the
  pairs file), and the composite arithmetic in the next bullet — read out of the
  committed `recording-host.json` rather than retyped. It renders nothing, so it
  answers identically on every host, and a re-recording that moves any of these
  now fails until §3b is updated in the same commit. This section drifted from
  its files once; nothing in the repository noticed, which is the argument for
  the suite.
- Because the reference *is* that palette, the palette is committed next to it.
  `__Snapshots__/recording-host.json` records the sRGB resolution of every
  system colour the tokens alias, under both `.aqua` and `.darkAqua`, measured
  at record time — the same file the numbers in the table above can be read off.
  `CFSnapshotRunner` re-measures on every comparison that finds a pixel
  difference and refuses to attribute that difference to the design unless the
  two palettes agree. On the `macos-15` lane that refusal arrives as a **known
  issue naming the moved colour** rather than a "does not match its committed
  reference" that reads as a regression — and rather than a red that lane could
  never clear (see "How the matrix is enforced in CI"). Platform is part of the
  record, so an iOS host cannot silently compare against these macOS-drawn
  references either — that refusal is this whole section, enforced rather than
  declared.
- A regression confined to the `canImport(UIKit)` branch moves **zero pixels** in
  `deliveryStackMatchesReference` and `emptyStatesMatchReference`; both stay
  green. Approving a recorded reference in review is approving a picture the
  product never draws.
- Distinctness assertions inherit the same limit: they prove two states differ
  under the *macOS* resolution of the tokens. A difference made of symbol, copy,
  composition, or the presence of a control carries over to iOS unchanged; a
  difference that existed only in colour would not — one more reason status is
  never colour-only (AGENTS §14).
- What *is* owned today: `cfAccent` is asserted numerically, against the shipped
  sRGB components of both schemes, by `SpecTokenConformanceTests.accentContrast`
  — a value test, independent of the render host. Nothing equivalent exists for
  the system-derived tokens above.
- Closing it needs the same lane as 3a. A colour assertion guarded by
  `#if canImport(UIKit)` would compile out on every lane that exists today —
  a test nothing runs is not coverage, so this is declared rather than faked.

## Manual review (Xcode Previews / simulator)

Two axes cannot be injected through public `EnvironmentValues` writable
keys — **Increased Contrast** and **Reduce Transparency** are system-driven and
read-only. These are verified manually via Xcode Canvas variant overrides and
the simulator's *Settings ▸ Accessibility ▸ Display* toggles. Every top screen
ships light+dark+XXL `#Preview`s for this pass.

## Findings & fixes

| Screen | Finding | Fix |
|--------|---------|-----|
| Paywall CTAs (`PaywallView`) | Primary purchase / manage / win-back buttons used a hard `.frame(height: 52)`; long labels (e.g. "Subscribe for $49.99/year") wrap and clip vertically at AX5. | `.frame(height: 52)` → `.frame(minHeight: 52)` — keeps the 52 pt touch target at default sizes, grows only when the label needs it. |
| Book Detail primary CTA (`BookDetailView`) | Same hard `.frame(height: 50)` on the Start/Continue/Upgrade button — clips at large type. | `.frame(height: 50)` → `.frame(minHeight: 50)`. |

Both fixes are additive and leave the default-size layout byte-identical. No
view hierarchies were restructured.

## Checklist (Definition of Done)

- [x] Light + dark verified on every top screen (render guards + DS pixel
      snapshots). The *pixels* are the macOS resolution of the semantic colour
      tokens, not the iOS one — see 3b; shipped colour is covered by previews and
      the manual pass, plus the `cfAccent` value test.
- [x] Dynamic Type XS and AX5 *injected* on every top screen (render guards
      prove the layout survives the size class). Text **growth** at AX5 is not
      provable on the macOS `swift test` lane — see "What the `swift test` lane
      cannot prove" above; it is covered by previews and the manual pass.
- [x] Device sizes SE → Pro Max → iPad covered per screen.
- [x] RTL layout covered per screen.
- [x] High-contrast + reduce-transparency: DS components honour the tokens;
      verified via Xcode/simulator overrides (read-only env, not automatable).
- [x] Empty / loading / error / offline states covered (Library free-locked,
      Reader offline, Quiz passed/failed, Social errored, DS state panel).
- [x] Clipping / overflow issues found were fixed (Paywall + Book Detail CTAs).
- [x] Snapshot + render-guard tests added and green (design system + top 10 screens).
- [x] App target builds; all changed packages' `swift test` green; SwiftLint clean.
