# ChapterFlow iOS — Accessibility Matrix (WP-AX-02)

A **revision-bound** certification of the accessibility of the central loop:
Discover, Book Detail, Reader, Ask, Quiz, Review and the audio controls.

This is a qualification, not a fix package. What the matrix finds in source is
routed to the package that owns it; the only thing WP-AX-02 changes is the
accessibility test layer itself.

---

## How to run it

```sh
scripts/accessibility-matrix.sh                # default settings
scripts/accessibility-matrix.sh --reduced      # reduce motion/transparency,
                                               # increase contrast, dark appearance
scripts/accessibility-matrix.sh --repeat 3     # stability: three consecutive runs
```

Certificates, logs and derived data are written **outside the checkout** (default
`../<checkout>-lane/accessibility-matrix`), so running the matrix never dirties
the working tree.

The lane refuses to produce a certificate it cannot bind:

| Binding | Mechanism | Failure mode it removes |
|---|---|---|
| Revision | `scripts/accessibility-matrix.sh` stamps `CF_AX_MATRIX_REVISION` from `git rev-parse HEAD`, suffixed `-dirty` when the tree is not clean. Without it the matrix **skips**, so it never certifies an unnamed build — and the script fails a run that emitted fewer than one certificate per certifying class, so the skip cannot become a silent hole. | A certificate that survives into a build it never measured; a green lane that certified nothing. |
| Environment | The script sets the accessibility settings and declares them; the test **reads the device** (`UIAccessibility`, `UITraitCollection`) and fails on any disagreement in either direction. | "Reduce Motion honoured" resting on a `simctl` command having been typed. |
| Dynamic Type | Both sizes are pinned by launch argument, and the AX5 pass must prove it took effect by laying out taller than the default pass. | "Certified through AX5" meaning "AX5 was asked for". |
| Routing | Every finding must match an exact `AccessibilityLedger` row (surface + rule + element). Rows that no longer reproduce fail the lane too. | A suppression list that grows into a green run over a broken app. |

---

## What is certified, and how

The matrix reads each surface's accessibility tree **once** through
`XCUIElementSnapshot`, then evaluates pure rules over the captured values
(`ChapterFlowUITests/Accessibility/`). Both halves matter: a single capture
removes the race between two live queries, and pure rules mean every rule is
proved to fail on a defect by `AccessibilityRuleSelfTests` — without an app, a
simulator or a lane.

### Rules

| Rule | Expectation |
|---|---|
| `unlabelled-control` | No enabled control is announced as nothing: it has a label, a value, a placeholder, or labelled content underneath it. |
| `machine-label` | No control announces an SF Symbol name (`chevron.right`) or a test identifier (`book-detail-primary-action`) in place of what it does. |
| `stateless-value` | Sliders, switches, toggles, progress and page indicators announce a **value**, not only a name. A toggle must say what it is set to; a progress control must say where it is. |
| `undersized-target` | Buttons, switches, toggles, check boxes, radio buttons and menu items measure at least 44×44 pt. |
| `horizontally-clipped` | Nothing extends past the side of the screen, **outside a horizontal rail** — content past the right edge of a chip row or a shelf is content the user scrolls to; anywhere else it is content they cannot reach. |
| `collapsed-element` | Nothing is still announced while measuring zero in either axis. |
| `focus-order-inversion` | VoiceOver's order matches reading order: inside a stack-like container, no element is read before one that is entirely above it or entirely to its left. |
| `control-lost-at-large-type` | Every control offered at the default type size **outside a scrolling container** is still present at AX5. |

### Deliberate scope limits

Stated because a claim of exhaustiveness has to be exhaustive.

- **Traits are certified through the element type XCUI resolves**, which iOS
  derives from the accessibility traits. The raw `UIAccessibilityTraits` bitmask
  is not exposed to XCUITest, so "has the header trait" is not directly
  assertable; "is announced as a button / slider / switch" is.
- **Custom accessibility actions and the rotor are not visible to XCUITest.**
  What the matrix enforces instead is that every interactive element is reachable
  by a plain tap, i.e. no action requires a gesture a Switch Control or VoiceOver
  user cannot perform.
- **Truncation is not observable.** A truncated `Text` reports its full label, so
  "truncated to meaninglessness" cannot be measured from the accessibility tree.
  What IS measured at AX5: nothing clipped off the side, nothing collapsed to
  zero, and no control lost.
- **Sliders are exempt from the 44 pt rule.** A system slider is under 44 pt tall
  by construction and is adjustable from VoiceOver without a touch, so measuring
  it would file a finding about Apple's control. Asserted, so the exemption
  cannot silently widen.
- **Reading order is asserted left-to-right.** `knownRegions = (en, Base)`, so
  LTR is the shipping direction; the rule would need an RTL branch before an RTL
  locale ships.
- **Contrast ratios are not computed.** XCUITest exposes no rendered colour. The
  Increase Contrast pass proves the surfaces still certify with the setting on;
  it does not measure a ratio. Colour values are DesignSystem's contract
  (`SpecTokenConformanceTests`).
- **System bar items are exempt from the 44 pt rule.** A `ToolbarItem`'s height
  is UIKit's, not the app's. Narrow (inside a `navigationBar`/`tabBar`/`toolbar`
  subtree only), pinned by a self-test, and the values it exempts are listed
  under "Observed but not filed" rather than dropped.
- **The system keyboard is pruned from every capture.** Its internals
  (`UIKeyboardLayoutStar`, zero-sized `Padding-Left` spacers) are Apple's UI
  presented inside the app's window; measuring them filled the certificate with
  findings no ChapterFlow package could act on.
- **`control-lost-at-large-type` cannot see inside a scroller.** XCUITest reports
  the realized hierarchy, so a lazy row that has moved below the fold at AX5 is
  absent while remaining reachable by scrolling. The rule is therefore scoped to
  controls in fixed chrome, where there is nowhere to scroll to.
- **Physical-device VoiceOver is `UNEVALUABLE`** on every lane that exists here:
  it needs a signed device (D2-RUNTIME-ENVIRONMENT). No estimate is offered.

---

## Certified surfaces

| Surface | Reached by | States certified |
|---|---|---|
| Discover — Home | Home tab | populated (catalog, progress, streak from the hermetic stub) |
| Discover — Library catalog | Library tab | populated |
| Book Detail | catalog → filtered to a known title → open | populated, entitled, authoritative progress |
| Ask | Book Detail toolbar → "Ask the book a question" | opening state and input bar |
| Reader — scroll mode | Book Detail → primary action | populated, chapter loaded |
| Reader — paginated mode | reader's own reading-mode toggle | populated, first page measured |
| Reader — chapter end | paging to ≥ 85 % read | chapter-end CTA offered |
| Quiz — unanswered / answered | chapter-end CTA → answer both questions | populated, fully answered (default type size only — AX-02-F4) |
| Quiz — server-graded result | submit | **NOT CERTIFIED on this lane — see "The graded quiz result"** |
| Review — hub / question face / revealed face | Reviews tab with a due deck | populated, pre-reveal, post-reveal |
| **Audio controls** | — | **NOT CERTIFIED — see AX-02-F2** |

Every certified surface is captured at `UICTContentSizeCategoryL` and at
`UICTContentSizeCategoryAccessibilityXXXL` (AX5).

### States NOT certified by this matrix

Named rather than implied. The hermetic stub serves fixed routes, so these are
not reachable from the matrix lane and are `not run` here, not `passed`:

- **Ask, answered state.** `CFStubRoutes` serves no `/ask` route.
- **Loading / cached-partial / empty / error-retry / offline** on the certified
  surfaces. These are covered as render guards inside the owning packages
  (`LibraryRenderGuardTests`, `SearchStateRenderGuardTests`,
  `QuizRecoveryAffordanceTests`, `ReaderRenderGuardTests` and the DesignSystem
  state-component snapshots); the matrix certifies the semantics of the states
  it can bring on screen through the product's own controls.
- **Authentication expiry, account A→sign-out→B, relaunch.** Owned by
  `WP-JOURNEY-01` and the AuthKit/SyncEngine suites as behavioural journeys; the
  matrix does not re-assert them (v05 AMEND-JOURNEY-01 delegates the reverse
  direction — Dynamic Type/VoiceOver — here, not the flow states there).

---

## Findings routed to their owning packages

Source defects the qualification found. **None of them is fixed here.**

### AX-02-F1 — `DiscoverView` is never presented

- **Surface:** Discover.
- **Owner:** `Packages/AppFeature` (composition) with `Packages/LibraryFeature`
  (owns the view).
- **Failing expectation:** the surface the work package names as "Discover" must
  be reachable in the shipping app.
- **Evidence:** `AppRootView+TabContent.swift` and `AppRootView.swift` build
  `HomeView` and `LibraryView` for the Home and Library tabs. `DiscoverView`
  (589 lines) and `DiscoverModel` (278 lines) are referenced nowhere outside
  `LibraryFeature`'s own previews and tests. A screen production never shows
  cannot be certified through a user journey, and a model API nothing calls in
  production is a finding (AGENTS §3).
- **Effect on this package:** the matrix certifies the two discovery surfaces the
  app actually presents (Home, Library catalog) and says so, rather than
  certifying `DiscoverView` in a preview and calling the product covered.

### AX-02-F2 — the audio controls have no in-app entry point

- **Surface:** audio controls (`MiniPlayerBar`, `NowPlayingView`,
  `SleepTimerSheet`, `SpeedPickerView`).
- **Owner:** `Packages/AppFeature` (composition) with `Packages/ReaderFeature`
  (`ReaderModel.onListen` never assigned).
- **Failing expectation:** a user can start narration from the app.
- **Evidence:** `AudioPlayerModel.play` has one production caller —
  `AppRootView.swift`'s `intentStore.pendingAudioPlay` handler, fed only by
  `StartAudioNarrationIntent` (Siri/Shortcuts). The one in-app affordance,
  `ChapterEndCTA`'s "Listen", is drawn only when `ReaderModel.onListen` is
  non-nil, and the sole host that builds the reader (`ReadingFlowView.swift`)
  assigns `onTakeQuiz` and nothing else.
- **Effect on this package:** the audio-control accessibility is `UNEVALUABLE` by
  user journey on every lane that exists. `AccessibilityAudioMatrixTests` keeps
  the journey whole and skips it with the defect named, in the shape this suite
  already uses for `READER-SCROLL-STALL`.

### AX-02-F3 — the reader's Ask and Reflect affordances are never drawn

- **Surface:** Reader — chapter end.
- **Owner:** `Packages/AppFeature` (`ReadingFlowView`), with
  `Packages/ReaderFeature` (`ReaderModel.onAsk`, `onReflect`).
- **Failing expectation:** `ChapterEndCTA`'s secondary actions are either wired
  or not shipped.
- **Evidence:** same as AX-02-F2 — `ReadingFlowView.swift:150` assigns
  `onTakeQuiz` only, so `onAsk` and `onReflect` stay nil and their buttons are
  never built. The guard is correct (no dead control reaches the screen), but
  three of the four chapter-end actions are unreachable.
- **Effect on this package:** the chapter-end surface is certified as it actually
  ships — one action, not four.

### AX-02-F4 — paginated reading does not advance at AX5

- **Surface:** Reader — paginated mode.
- **Owner:** `Packages/ReaderFeature` — `ReaderPaginatedView` / `ReaderModel`.
- **Failing expectation:** a horizontal swipe turns the page at every Dynamic
  Type size.
- **Evidence (measured, every run):** in the same lane run, at the default type
  size the reader pages from 4 % to the chapter-end CTA and the CTA appears; at
  AX5 three consecutive swipes leave the reader reporting **page 1** and
  **"4 percent read"**, and the loop stops on the reader's own stall signal.
  Both signals are read — the pager's "Page n of m" and the model's percentage —
  so this is "the page did not turn", not "the page turned and the percentage
  did not follow".
- **Consequence:** `ChapterEndCTA` is gated on `readPercent >= 0.85`
  (`ReaderModel.quizCTAThreshold`), so at AX5 a reader who pages through the
  chapter never reaches the chapter-end actions or the quiz.
- **Effect on this package:** `Reader — chapter end`, `Quiz — unanswered`,
  `Quiz — answered` and `Quiz — server-graded result` are certified at the
  default type size and recorded as **not certified at AX5**, with this reason,
  in every certificate.

### AX-02-F5 — Book Detail's Ask sheet can present empty

- **Surface:** Ask.
- **Owner:** `Packages/LibraryFeature` — `BookDetailView`.
- **Failing expectation:** a control that appears to do something must actually
  do it (AGENTS §14): tapping Ask presents the Ask sheet.
- **Evidence:** `BookDetailView.swift:126-129` presents with
  `.sheet(isPresented: $showAskSheet)` whose content is `if let askModel { … }`,
  and `presentAskSheet` (`:500-501`) writes `askModel` and `showAskSheet` in the
  same tick. When SwiftUI evaluates the sheet body before it has observed the
  model write, the sheet presents with no content — no navigation bar, no input
  field — and does not recover. Intermittent, and measured as such at the
  certified revision: it reproduced in **1 of the 3** `--repeat 3` runs and in
  the `--reduced` run — 2 of 4 runs — from a tap XCUITest confirms landed each
  time.
  Earlier runs of the same code presented the sheet correctly, so this is a race,
  not a dead control.
- **Suggested shape of the fix (owner's call):** `.sheet(item: $askModel)`,
  which cannot present without its model.
- **Effect on this package:** the matrix bounds the wait and records
  `Ask: … did not present its content` in the certificate rather than retrying
  the tap (which would hide it) or failing the lane (which would report a
  LibraryFeature race as an accessibility regression).

### Routed rule findings

Every row below is an exact `AccessibilityLedger` entry: the matrix reproduces
it on every run, and would fail if it stopped reproducing. All of them are
`undersized-target` or `focus-order-inversion`, and none is fixed here.

| Surface(s) | Control | Measured | Owner |
|---|---|---|---|
| Discover — Home, Discover — Library catalog | book-card save control (`id:bookmark`) | 11.3×18.0 pt at default, 35.0×55.7 pt at AX5 | `Packages/LibraryFeature` — `BookCardView.swift:61-68` |
| Discover — Library catalog | filter chips `All`, `Saved`, `Productivity` | 32.3 pt tall at default (they do pass at AX5) | `Packages/LibraryFeature` — `LibraryView.swift:332-350` |
| Book Detail | `Download book for offline reading` | 195.3×20.0 pt | `Packages/LibraryFeature` — `BookDownloadButton.swift` |
| Reader — scroll / paginated / chapter end | depth chips (`Easy/Medium/Hard depth`), tone chips (`Gentle/Direct/Competitive tone`) | 110.0×36.0 pt | `Packages/ReaderFeature` — `ReaderToolbar.swift` |
| Reader — scroll / paginated / chapter end | `Table of Contents` | 96.0×32.3 pt | `Packages/ReaderFeature` — `ReaderToolbar.swift:165-182` |
| Discover — Home, Discover — Library catalog | book card focus order | the save control is laid out above the title/author/category and announced after them, at both type sizes | `Packages/LibraryFeature` — `BookCardView` layout order |

**Observed but not filed:** three `ToolbarItem`s measure 36 pt tall — Home's
notification bell (39.3×36.0), the reader's `Close reader` (64.3×36.0) and the
review session's `Close review session` (67.0×36.0). They are excluded from the
touch-target rule because a navigation-bar item's height is UIKit's and no
feature code sets it; the system `BackButton` alongside them measures exactly
44×44. Recorded here rather than dropped, so the exemption is visible.

---

## Result at the certified revision

Certified at **`da494cf63bc90fcf11540d884e5fa65642a034e3`** — the revision the
certificates name. Everything below comes from four lane runs on that exact
revision with a clean tree (`--repeat 3`, then `--reduced`); the only change
after it is this results section.

Measured on `iPhone 17 Pro / iOS 26.5`, `-parallel-testing-enabled NO`,
`-test-timeouts-enabled YES`.

| Test | Surfaces | Verdict | Routed | Not certified |
|---|---|---|---|---|
| `AccessibilityCatalogMatrixTests` | Discover — Home, Discover — Library catalog, Book Detail, Ask | `CERTIFIED_WITH_ROUTED_DEFECTS` | 20 | Ask (AX-02-F5) in 1 of the 3 default runs and in the `--reduced` run; 0 in the other two |
| `AccessibilityReadingMatrixTests` | Reader — scroll mode, Reader — paginated mode, Reader — chapter end, Quiz — unanswered, Quiz — answered | `CERTIFIED_WITH_ROUTED_DEFECTS` | 21 | 4 — the chapter-end and quiz surfaces at AX5 (AX-02-F4) and the graded result |
| `AccessibilityReviewMatrixTests` | Review — hub, Review — question face, Review — revealed face | `CERTIFIED` | 0 | 0 |
| `AccessibilityAudioMatrixTests` | audio controls | skipped, naming AX-02-F2 | — | — |
| `AccessibilityRuleSelfTests` | the rules themselves | 24 tests, all passing | — | — |

`scripts/accessibility-matrix.sh --repeat 3` exited `PASSED` on all three
consecutive runs, each emitting all 3 certificates, with identical verdicts and
identical routed-defect counts. The only variation across runs is AX-02-F5,
which is intermittent by nature and is recorded rather than smoothed over.

### Reduce Motion, Reduce Transparency, Increase Contrast, Dark

`scripts/accessibility-matrix.sh --reduced` sets all four on the simulator and
the matrix **measured them on the device** before certifying:
`reduce_motion=true reduce_transparency=true increase_contrast=true dark=true`.
Every certified surface certifies identically under them, with the same routed
defects — so nothing is lost, hidden, unlabelled or pushed off screen when a
user turns them on.

What that does and does not prove, exactly: it proves the surfaces survive the
settings. It does **not** prove that a particular spring collapses to a
cross-fade — XCUITest cannot observe an animation curve. That obligation is met
one layer down and is already enforced: `Motion.resolved(_:reduceMotion:)` and
its `SpecTokenConformanceTests`, `CFInlineStateView.animatesStateChanges`,
`CFSkeleton`, `CFProgressRing`, `CFCard`/`CFToast`'s `accessibilityReduceTransparency`
branches, and `OnboardingFlowView.stepAnimation`.

### The graded quiz result

`QuizView`'s sticky control is one button with four identities chosen from
server truth and connectivity (`QuizView.primaryAction`). On this lane it
resolved to **`Refresh quiz from the server`** (`requiresServerRefresh`), so no
submission could be requested and `Quiz — server-graded result` is recorded as
not certified with that exact reason. It is not asserted away and it is not
silently skipped.



---

## Re-running and re-binding

A certificate is a statement about one revision. To re-certify after any change
to a certified surface:

```sh
scripts/accessibility-matrix.sh --repeat 3
scripts/accessibility-matrix.sh --reduced
```

and read the `revision:` line of the emitted certificates. A certificate whose
revision is not the revision under review proves nothing about it, and a
`-dirty` suffix means the tree did not match any commit when the lane ran.
