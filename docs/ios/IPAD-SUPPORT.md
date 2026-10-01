# iPad support — what ChapterFlow claims, and what holds it up

`TARGETED_DEVICE_FAMILY = "1,2"`. The app ships **universal**, so every claim
below is one the product makes on the App Store and has to honour. This file
records the ones that are decided rather than incidental, and where each is
enforced. Owned by WP-IPAD-02; measured on **iPad Pro 11-inch (M5) / iOS 26.5**
unless stated otherwise.

Every measurement here names the **revision** it was taken at, because this file
has already carried numbers gathered before the commit that changed the code
they were cited for. [Provenance](#provenance--which-revision-each-number-here-was-taken-at)
at the end indexes every run cited below, with the clock time to check it
against. Statements without a revision are source reading, and say so.

## The shell at regular width

`TabView(.sidebarAdaptable)` publishes the same five tabs in two different
accessibility shapes:

| Device | Shape |
|---|---|
| iPhone (compact) | a `TabBar` containing the five tab buttons |
| iPad (regular) | a row of plain buttons beside a `Toggle sidebar` control — **no `TabBar` element at all** |

Any UI test that locates a tab as `app.tabBars.buttons[...]` is therefore
testing the iPhone layout, not the app's tabs. `JourneyRobot.primaryTabControl(_:)`
resolves the tab bar first and falls back to a **hittable** control carrying the
tab's label, so one journey runs on both. That helper lives in the harness every
committed journey suite shares — what that costs, and what was measured about
it, is [The shared harness](#the-shared-harness--the-part-of-this-package-that-is-not-ipad-only).

## Multiple scenes: NOT supported, and now declared that way

**Multiwindow is unsupported. This is a decision, not an omission**, and the app
now says so: `Config/Info.plist` declares `UIApplicationSceneManifest` by hand
with `UIApplicationSupportsMultipleScenes` set to `<false/>`, and
`INFOPLIST_KEY_UIApplicationSceneManifest_Generation` is set to `NO` in both the
Debug and Release app configurations so Xcode stops generating the manifest that
said `true`. (There is no `INFOPLIST_KEY_UIApplicationSupportsMultipleScenes`
setting in the project; the value ships from the hand-written plist.)

`ChapterFlowApp` holds one `AppBootstrapCoordinator` in the `App`'s `@State`,
which is process scope, and that coordinator publishes exactly one `AppModel`
— therefore exactly one `AppRouter`, which owns the selected tab and every
per-tab `NavigationPath`. A second scene of the `WindowGroup` renders a second
`AppRootView` over the *same* router, so two windows would be one window shown
twice: selecting Library in one changes the other, and pushing a book in one
pushes it in both.

The app previously declared `UIApplicationSupportsMultipleScenes = true` (the
value Xcode generates by default), so iPadOS offered "New Window" and a second
Stage Manager tile for a capability that does not exist. Declaring `NO` removes
the offer; it does not remove a working feature.

Enforced by `scripts/ipad-ui-lane.sh`, which reads the **built** app's merged
`Info.plist` after the lane and requires the declaration to be exactly `false`.
A missing plist and an absent key both fail too — an unread artifact is an unrun
check, not a passing one.

Positive control, measured at `bcf0c2f` (and **not** re-taken since — it reads
the built app's `Info.plist`, and neither `Config/Info.plist` nor the two
`INFOPLIST_KEY_…` settings have changed since: `git diff bcf0c2f..HEAD --
Config/Info.plist ChapterFlow.xcodeproj/project.pbxproj` is empty): with `Config/Info.plist`
and `INFOPLIST_KEY_UIApplicationSceneManifest_Generation` reverted to their
pre-WP-IPAD-02 values, the lane rebuilt, printed
`FAIL: the built app declares UIApplicationSupportsMultipleScenes = true` and
exited 1. So this gate is known to fire, not merely known to be green.

**Routed, not fixed here:** genuine multiwindow support is a composition-root
change (a per-scene `AppRouter` and per-scene feature models, with the session
scope still shared), which belongs with the WP-ARCH-02 line of work. Until it
lands, `NO` is the honest declaration.

## Hardware keyboard

**The app ships no ⌘ shortcuts.** `IPadKeyboardShortcutsView` defines ⌘1–⌘5
(primary tabs) and ⌘F (global search), and a `keyboardShortcut` only exists
while its view is in the hierarchy — so a view mounted nowhere registers
nothing. WP-IPAD-02 mounted it behind both tab shells; this re-gate **unmounted
it again**, because mounting it publishes six activatable duplicates of the tabs
to VoiceOver on every iOS idiom and no removal technique tried takes. The
measurements and the decision are in
[The ⌘ shortcuts: the host is unmounted](#the--shortcuts-the-host-is-unmounted-and-the-app-ships-none)
below. Do not cite the keyboard as working; there is nothing to press.

⌘F's *routing* is finished and kept: `AppRouter.showGlobalSearch()` opens
`LibraryRoute.globalSearch` and pops the Library stack first, so pressing a
shortcut twice would be one keypress twice, not two destinations. That is pinned
by `GlobalSearchShortcutTests` in AppFeature — a unit-level proof of the route,
not a proof that anything invokes it. Nothing in production does, while the host
is unmounted.

### `IPAD-KEYCOMMAND-UNPROVEN` — open, routed

Measured **while the host was mounted**, on iPad Pro 11-inch (M5) / iOS 26.5,
`-parallel-testing-enabled NO`. These are the numbers that made the shortcuts an
unproven benefit rather than a working feature — and so the numbers that lost
them the trade against a measured accessibility defect:

| Observation | Runs |
|---|---|
| ⌘F reached the Search screen | 2 |
| ⌘F timed out at 15 s | 3 (including a clean install) |
| ⌘2 reached the Library screen | 1 |
| ⌘2 timed out at 15 s with Home still `Selected` | 3 |
| ⌘L probe (letter key, same action as ⌘2) | timed out — the system's own ⌘-digit handling is not the explanation |

Two candidate causes, **not separated** by this package:

1. Key-command delivery from XCUI to this destination may itself be unreliable.
2. The stronger lead: an action whose *only* effect is writing `selectedTab`
   was seen not to change the displayed tab, while ⌘F — which writes the same
   `selectedTab` and **also** pushes a route — landed. If that holds it is the
   navigation owner's behaviour, not the shortcut host's, and it is **not
   keyboard-only**: every deep link that selects a tab without pushing a
   destination (`chapterflow://reviews`, `chapterflow://profile`, via
   `AppRouter.consumeNavigationRequest`) writes exactly the same way.

Treat (2) as a lead, not a diagnosis. Routed to the WP-NAV-02 / WP-ARCH-02 line
with that caveat attached.

What *is* certain is that the six shortcuts are inert by construction, before
WP-IPAD-02 and again now: the view is mounted nowhere. The journeys are
preserved verbatim behind
`IPadContextJourneyTests.runsJourneyBlockedByIntermittentTabSelection`, so
whoever hosts key commands without publishing controls inherits the assertions
rather than a rewrite.

> **Evidence hygiene.** An earlier round of measurements here was taken against
> a stale test bundle: `xcodebuild` recompiled the test file without
> reinstalling the runner, so the simulator kept running the previous binary
> (visible as failures reported at line numbers the current file does not have).
> `scripts/ipad-ui-lane.sh` now removes both bundles itself before the test
> phase and says which it actually removed, so a lane run is fresh by
> construction. A hand-run `xcodebuild test` is not, and needs:
> `xcrun simctl uninstall <udid> com.chapterflow.ios` and
> `… com.chapterflow.ios.uitests.xctrunner`. Earlier revisions of this file
> named `com.chapterflow.ios.ChapterFlowUITests.xctrunner` for the second one —
> **no such bundle exists**, so that command removed nothing and exited 0. See
> [the freshness bound](#3-it-cannot-report-a-scope-wider-than-it-covers) for
> which measurements in this file were taken before the correction.

### The catalog opens a book (`IPAD-JOURNEY-DETAIL-ENTRY`, closed)

**A tap on a book card in the Library catalog opens Book Detail on iPad.**
Enforced by `IPadContextJourneyTests.testTappingACatalogCardOpensBookDetail`,
which `scripts/ipad-ui-lane.sh` requires to execute. It taps the card's bookmark
and requires Book Detail to stay closed for 3 s, then taps the card and requires
Book Detail to open. It passed in that lane at `4ba2a51` on iPad Pro 13-inch (M5)
and on iPad Pro 11-inch (M5), iOS 26.5 ([Provenance](#provenance--which-revision-each-number-here-was-taken-at)).

**What it was.** `BookCardView` is a `.plain` button, and a plain button
hit-tests only what its label draws. Its `.contentShape(Rectangle())` sat
outside the button, which does not widen that. XCUI taps the centre of an
element, and at these widths the centre of a card is the empty run between the
text and the bookmark. Measured on iPhone 17 Pro Max (a 440 pt window, where the
centre falls in the same run) at `56ff789`, which does not have the fix: taps at
the centre and at 75 % of the card's width did not open the book, taps on the
cover and on the title did. W1-CATALOG-CONTRACT moved the content shape onto the
label (`cc202e9`).

The hypothesis table WP-IPAD-02 measured at `bcf0c2f` (iPad Pro 11-inch (M5),
4 runs, runner not verified fresh) stands as measured. It is consistent with the
cause: the tap was delivered to the resolved card, on a point the button did not
claim.

| Hypothesis | Result |
|---|---|
| The tap never landed | **Refuted.** The run log shows `Tap "Atomic Habits, by James Clear" Button`, then `Wait for com.chapterflow.ios to idle` returning. XCUI resolved the card, required it hittable, and synthesised the tap on it. |
| The app navigated somewhere else | **Refuted.** The dump at the failure (raised to 60 000 characters for the diagnosis) shows `NavigationBar identifier: 'Library'` with the same card under it at `{{0, 192}, {834, 94.5}}`. Nothing moved. |
| The catalog search overlay swallowed it | **Refuted.** With the search step removed entirely and the card tapped off the unfiltered catalog, identical. |
| The search field's keyboard focus ate the first tap | **Refuted.** Committing the filter with Return first (field no longer `Keyboard Focused`) — identical. |
| WP-IPAD-02's scene-manifest change caused it | **Refuted.** Reverting `Config/Info.plist` and `INFOPLIST_KEY_UIApplicationSceneManifest_Generation` reproduces it unchanged. Pre-existing. |
| It is iPad-specific | **WITHDRAWN — it reproduces on an iPhone.** This row read "Held" on one passing run on one iPhone (iPhone 17 Pro, `ReaderPositionPathsJourneyTests.testTurningPagesMovesTheReadersMeasuredPosition`, 14.7 s). On **iPhone 17 Pro Max** the same catalog tap fails to open the book in 9 runs of 9, including 3 at the branch base. See "The same catalog tap on iPhone 17 Pro Max" below. |

### `IPAD-ROTATION-UNDRIVEABLE` — open

Setting `XCUIDevice.shared.orientation = .landscapeLeft` did not turn this
simulator: the app's window stayed 834 pt wide for the full 30 s bound. Rotation
behaviour on iPad is therefore **UNEVALUABLE** on the lanes that exist — an
unturned device is an unrun experiment, not a pass.

Re-measured at the WP-IPAD-02 re-gate on `bcf0c2f` rather than inherited: with
the gate lifted, `testEveryPrimaryTabIsStillReachableAfterRotation` failed in
37.1 s with `the app to re-lay out in landscape — its window was 834 pt wide and
has not changed`. The blocker is real on the revision it is reported for.

### The ⌘ shortcuts: the host is unmounted, and the app ships none

**Decision: `IPadKeyboardShortcutsView` is mounted nowhere.** WP-IPAD-02 mounted
it — that was the fix for six shortcuts the app advertised and did not register
— and this re-gate reversed the mounting. The reasoning, in the order it was
measured:

Mounting the host puts its six buttons into the accessibility tree carrying the
five tab names plus "Search". `allowsHitTesting(false)` keeps a finger out, but
VoiceOver activation does not travel through hit testing, so they are reachable,
activatable duplicates of the tabs. The host is `#if os(iOS)` and sat behind
**both** tab shells, so this landed on iPhone users too.

Three removal techniques were tried on iPad Pro 11-inch (M5) / iOS 26.5 and
**none worked** — all six buttons stayed in the tree, laid out at ~(390, 600):

| Technique | Result |
|---|---|
| `.accessibilityHidden(true)` on each button | 6 still listed |
| `.accessibilityHidden(true)` on the group as well | 6 still listed |
| `.accessibilityElement(children: .ignore)` on the group, per-button hiding kept | 6 still listed |

An earlier revision of this file said the collapse *did* remove them. **That did
not reproduce and has been discarded** — it is the same shape as the stale-test-
bundle measurement already recorded in `IPadContextJourneyTests`.

A fourth attempt is worth recording because it is a trap: putting an
`accessibilityIdentifier` on the host's buttons so the lane could count them
exactly **puts them back into the tree** even under the collapse. A probe that
changes what it measures is not a probe; the check below uses touchability
instead.

So the trade is a **measured** accessibility defect on every idiom against
shortcuts **no lane presses** and whose delivery was never established
(`IPAD-KEYCOMMAND-UNPROVEN`; ⌘F passed 2 of 5 runs while mounted). An unproven
benefit does not buy a measured harm, so the host is off. It is kept in the
source, not deleted, because ⌘F's routing is finished and correct
(`GlobalSearchShortcutTests`); what is missing is a way to host key commands
without publishing controls.

Consequences, stated rather than hoped:

- **The app registers no ⌘ shortcuts.** ⌘1–⌘5 and ⌘F do nothing on an iPad
  keyboard. That is the same behaviour as before WP-IPAD-02, now deliberate and
  written down rather than accidental.
- `AppModel.showGlobalSearch()` has **no production caller** while the host is
  unmounted. Stated because an API nothing calls is a finding, not a detail.
- The state is covered rather than left `UNEVALUABLE`:
  `IPadContextJourneyTests.testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`
  fails if any button carrying one of those six names is in the tree and not
  hittable. It first requires a real tab to be hittable, so a query that
  returned nothing because the tree could not be read cannot pass as an absence.
  **It has been seen red**: with the host mounted and all three removal
  techniques applied, it failed on all six.
- That check runs on the **iPad** destination only, because that is the lane
  that exists (`requireIPad()`). The risk is not iPad-only; on iPhone it rests
  on the two shells sharing the same code.
- Whether VoiceOver on a **physical device** announces anything is still outside
  these lanes: that needs a signed device. The tree is what is asserted, and the
  tree is what a VoiceOver cursor walks.
- UI tests should still not locate a tab by label alone;
  `JourneyRobot.primaryTabControl(_:)` filters to a control that is actually
  hittable.

## Search at regular width

`.searchable` is not one control. On iPhone the field is inline and typeable; at
regular width iPadOS collapses it to a **Search button in the navigation bar**
and no field exists until that button is tapped. `JourneyRobot`'s catalog
helper opens it first (scoped to the navigation bar), so the same helper can
drive both idioms.

**What that is worth, exactly.** On iPhone it is measured: the seven journeys
that use it passed at `4487ccb` (see [The shared harness](#the-shared-harness--the-part-of-this-package-that-is-not-ipad-only)),
and the log shows the inline field taken directly without the collapsed branch.
On iPad it is measured too: at `4ba2a51` the lane's two sidebar journeys enter
through `robot.openBookFromCatalog()`, which taps the collapsed **Search** button,
types into the field and opens the filtered card (the lane log shows the
collapsed branch taken). The close journey executes on both iPad sizes.

## The reader at regular width

At regular width `ReaderView` shows the table of contents as a **300 pt
sidebar** beside the chapter instead of a sheet, and `ReaderControlSurface`
suppresses the sheet in the same condition, so the two presentations can never
both be up.

The sidebar has no Done button and no dismiss gesture, so it needs a control of
its own: the header carries a 44×44-point **Hide Contents** button, and the
reader's Contents control in the toolbar is a toggle
(`ChapterNavModel.toggleTableOfContents()`) rather than an opener. Before
WP-IPAD-02 it only ever wrote `true`, which on iPad meant the contents could not
be put away at all.

Both of those are **code facts read off the source, not lane results**: no test
lays this view out. What is enforced is the model method; see the ledger below.

Prose measure is capped by `ReaderBlockListView` at 680 pt
(`.frame(maxWidth: 680)`), so the reading column does not stretch to the full
1210 pt of a landscape iPad. The inference usually drawn from that — that
rotating between two widths which both exceed the cap cannot re-flow the chapter
— is **reasoning from the source, not a measurement**: no lane rotates the
device (`IPAD-ROTATION-UNDRIVEABLE`), so it is a reason to expect the reader to
hold its place, not evidence that it does. And it only covers *rotation*: the cap is 680 pt, and the widths a Split
View, a Stage Manager tile or the contents sidebar itself leave for the reading
column are **below** it. See `IPAD-READER-REFLOW-UNANCHORED` next.

### `IPAD-READER-REFLOW-UNANCHORED` — open, routed to ReaderFeature

**The reader is re-anchored across every context change except a change of
width.** `ReaderControlsModel.pendingScrollAnchor` — the one currency every seek
in the app speaks — has exactly four writers, and this is the whole list:

| Writer | Occasion |
|---|---|
| `ReaderModel.swift:465` | restoring the saved position when a chapter loads |
| `ReaderControlSurface.swift:109` | switching between scrolling and paginated reading |
| `ReaderControlSurface.swift:136`, `ReaderToolbar.swift:119` | the highlights list's jump to a note; the chapter scrubber |
| `ReaderControlsModel.swift:348` (`rebuildContent`) | a depth or tone switch |

None of them is a geometry change. The presentation switch re-seeks the new
presentation to the block the old one last measured — its comment is "Changing
how the chapter is presented must not change where in it the reader is" — and a
Split View resize, a Stage Manager tile drag, or opening the 300 pt contents
sidebar changes how the chapter is presented just as much, with nothing
equivalent behind it.

What follows from that, and what does not:

- Position is **measured from rendered frames** (`ReaderTopBlockProbe`) and a
  `ScrollView` keeps its content offset in points across a re-layout. Where the
  re-layout re-flows the text, the block at the top reading line afterwards is a
  different one — so the reader is moved *and* the durable record of where they
  were is overwritten with the new measurement.
- Whether it re-flows is bounded by the 680 pt prose cap. Two widths that both
  exceed the cap give the same measure, so 834 pt → 1210 pt (an iPad Pro 11-inch
  rotation) does **not** re-flow. Widths that put the reading column under the
  cap do: the contents sidebar (834 − 300 = 534 pt), a half-and-half Split View
  (~507 pt), Slide Over (~375 pt, also a size-class change).
- **Measured for the contents sidebar.** At `1fb4736`, on iPad Pro 11-inch
  (M5), `testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar` failed
  2 runs of 2: with the sidebar open (a 534 pt column) the measured position left
  "9 percent read" within 0.5 s. On iPad Pro 13-inch (M5) (a 732 pt column,
  above the cap) it passes, at `1fb4736` and at `4ba2a51`. The journey now skips,
  naming this defect, wherever the column would fall under the cap. Rotation is
  still unmeasured (`IPAD-ROTATION-UNDRIVEABLE`), and XCUITest cannot drive Split
  View or Slide Over at all.
- One half **is** width-invariant by construction, and that can be said without
  a lane: `ReaderPagination` splits a chapter on headings and takes no width
  argument at all, so a resize cannot re-paginate paginated reading. That is the
  page↔block map only; it says nothing about the scrolling presentation, which
  is the default.

**Routed, not fixed here — and here is the actual scope line, because the
earlier one was false.** This section used to say "WP-IPAD-02 does not edit
feature packages". It does. WP-IPAD-02 edits two, and each edit is an
iPad-specific escape or entry defect rather than reader-position work:

| Package | What this package changed, and why it is in scope |
|---|---|
| ReaderFeature | `ChapterNavModel.toggleTableOfContents()`, `ReaderToolbar.tocButton` rewired to it, and a 44×44 **Hide Contents** control in `TableOfContentsView` — the iPad-only trap where the contents *sidebar* (no Done button, no dismiss gesture) could be opened and never put away, because the toolbar control only ever wrote `true`. Plus `ChapterNavModelTests` |
| AppFeature | `AppRouter.showGlobalSearch()` / `AppModel.showGlobalSearch()` and the shortcut host's mounting in `AppRootView` / `AppRootView+TabContent` — ⌘F's destination, for the hardware keyboard the iPad has and the iPhone does not. Plus `GlobalSearchShortcutTests`. The host itself ends this package **unmounted**; see above |

Two packages, and one more thing that is not a package and matters as much:
this package edits the **shared XCUITest harness**, which every committed journey
suite runs through on iPhone. That is its own section —
[The shared harness](#the-shared-harness--the-part-of-this-package-that-is-not-ipad-only)
— because a scope line that lists only feature packages would be false again.

What is out of scope is **this** defect: re-anchoring the reader on a width
change touches `ReaderControlsModel.pendingScrollAnchor`, the currency every
seek in the app speaks on every idiom, and it belongs beside the
presentation-switch re-anchor in `ReaderControlSurface` on the WP-READER-SEEK
line rather than in an iPad package. The end-to-end check now exists: the
sidebar journey reaches the reader on iPad, is red where the column re-flows, and
skips there naming this defect until the fix lands.

## The shared harness — the part of this package that is not iPad-only

WP-IPAD-02 edits `ChapterFlowUITests/Journeys/JourneyRobot.swift` and
`JourneyRobot+Catalog.swift`. Neither is an iPad file. They are the harness
**every committed journey suite runs through**, so an iPad fix made here lands
underneath the iPhone suites too, and "it should be a no-op on iPhone" is a
prediction, not a result.

| Change | What it does | Who else runs it |
|---|---|---|
| `primaryTabControl(_:)` (new) | resolves the tab bar first, then falls back to a **hittable** button carrying the tab's label | `openBookFromCatalog` — so `CentralLoopJourneyTests`, `ExactResumeJourneyTests` and `ReaderPositionPathsJourneyTests` reach the Library tab through it |
| a second disjunct in `waitForShell` | accepts the regular-width tab row, where there is no `TabBar` element to wait for | every journey in all five suites — `ReviewLoopJourneyTests` and `ReviewGradeRefusedJourneyTests` too, which call it without opening a book |
| `activatedCatalogSearchField()` (new) | taps the collapsed navigation-bar Search control before typing, where the size class collapses `.searchable` | every journey that opens a book |

### One of them was weaker than what it replaced, and that is now fixed

`waitForShell` accepted `primaryTabControl("Library").exists`. `primaryTabControl`
falls back to `firstMatch` when nothing hittable carries the label, so **an
untouchable button satisfied the gate** — and this app has been measured
publishing six untouchable buttons carrying tab names from the zero-opacity
key-command host (see the accessibility check above). A gate that a phantom can
satisfy is weaker than the tab-bar gate it was added beside.

Not theoretical on iPhone, either. Measured at `8a90886` on iPhone 17 Pro /
iOS 26.5, 2026-08-14 04:27 local: `waitForShell` returned at t = 3.5 s against a
`"Library" Button` while `TabBar (First Match)` did not yet exist — an iPad
change altering when every iPhone journey believes the app has started.

Fixed at `4487ccb`: the tab bar is still tried first, so a device that publishes
one is gated exactly as before, and the fallback now requires **two** distinct
primary tabs, each resolving to a control the user could hit. Two tab names is a
shell signature; one is a label. The honest bound: that makes the set of screens
which can satisfy the gate by accident strictly smaller, it does not make it
provably empty, and no lane here proves emptiness.

### The iPhone lane, run on HEAD

A change to a shared harness is not covered by the lane that motivated it. The
full iPhone suite — the same invocation as `.github/workflows/pr.yml`'s "Run
XCUITest flows" step, `-only-testing:ChapterFlowUITests -parallel-testing-enabled
NO -test-timeouts-enabled YES`, with both bundles uninstalled and their removal
verified first — was run at **`89a568e`** on **iPhone 17 Pro / iOS 26.5 (23F77)**,
started **2026-08-14T09:22:42Z**, finished **09:33:28Z**:

```
Executed 50 tests, with 12 tests skipped and 1 failure   (xcresult: 37 passed,
                                                          1 failed, 12 skipped)
```

Run three times, on the three revisions that carry the harness fix — `4487ccb`
(08:08:25Z–08:18:44Z), `48bc751` (09:05:06Z–09:15:47Z) and `89a568e` — with the
**same** 37/1/12 every time, the same single failure, and the same twelve
skips.

All seven journeys that run through the shared harness passed (five classes in
four files) — `CentralLoopJourneyTests.testRepeatedStartTapsLandInOneWorkingReader`
(12.5 s), both `ExactResumeJourneyTests` (39.2 s, 46.3 s), both
`ReaderPositionPathsJourneyTests` (26.4 s, 15.2 s), `ReviewLoopJourneyTests`
(14.4 s) and `ReviewGradeRefusedJourneyTests` (14.5 s).

**Against the pre-change baseline** (WP-JOURNEY-01: 41 tests, 4 skipped, 0
failures), difference by difference:

| Difference | Whose |
|---|---|
| 41 → **50 tests** | WP-IPAD-02's. All nine are `IPadContextJourneyTests`, and all nine skip on an iPhone destination (`requireIPad()`) |
| non-iPad skips 4 → **3** | Not this package's: `575f6b5` (WP-READER-SEEK-01, in this package's base) re-routed `ExactResumeJourneyTests` off the drag path, so `READER-SCROLL-STALL` gated one journey rather than two. Verifiable: `git grep -c 'try skipBlockedByScrollStall(' 575f6b5^` vs `575f6b5`. (WP-READER-STALL-01 has since fixed that stall and renamed the skip after the quiz defect that now blocks the journey — AX-02-F6 — so the count is unchanged but the helper is `skipBlockedByAX02F6`.) |
| 12 skipped total | 9 iPad + 2 `SmokeLaneTests` (need `CF_REAL_API=1`) + 1 `CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz` (`READER-SCROLL-STALL`, open and routed elsewhere — not touched here) |
| 0 → **1 failure** | Not this package's. Measured below |

**So no new skip and no new failure is attributable to WP-IPAD-02** — with the
one failure attributed by measurement rather than by argument:

`BookArtworkFlowTests.testDelayedArtworkDoesNotBlockCatalogOrNavigation` fails on
`XCTAssertTrue failed - Navigation must remain usable after artwork replacement`.
Run at the **branch base `d9f92d0`**, which contains none of this package, on the
same device, 2026-08-14 08:20:44Z–08:31:52Z: **4 of 5 completed runs failed** (a
sixth was killed at 6 s and is not counted). It is pre-existing and intermittent.
It also uses `AppRobot`, not `JourneyRobot`, so no edit in this package is on its
path. **Routed, not fixed here** — it belongs to whoever owns the artwork-delay
flow.

### The same catalog tap on iPhone 17 Pro Max

Chasing the failure above turned up something bigger. On **iPhone 17 Pro Max**,
`CentralLoopJourneyTests.testRepeatedStartTapsLandInOneWorkingReader` fails at
`openBookFromCatalog` — XCUI resolves the card, requires it hittable,
synthesises the tap, and the `"Atomic Habits"` navigation bar never appears. That
is the *same signature* this file records for iPad, on a phone:

| Revision | Harness | Runs | Result |
|---|---|---|---|
| `8a90886` (HEAD before the fix) | as committed | 3 | 3 failed |
| `8a90886` | the three iPhone-visible harness edits reverted to their pre-WP-IPAD-02 form | 3 | 3 failed |
| `d9f92d0` (branch base, none of this package) | base | 3 | 3 failed |
| `4487ccb`, **iPhone 17 Pro** | as committed | 1 | **passed in 11.5 s** |

Two conclusions, and only these two. First, the harness edits are **not** the
cause: reverting them changes nothing and the base fails identically. Second, the
row in the hypothesis table above that read "**It is iPad-specific — Held**" is
**withdrawn**: it rested on one passing run on one iPhone, and a second iPhone
reproduces the defect 9 runs out of 9. The lead was geometry, and it held: the card's hit area,
described under "The catalog opens a book" above. At `4ba2a51`,
`CentralLoopJourneyTests` passes 3 runs of 3 on iPhone 17 Pro Max (2 tests each).

### A run that measured another session's revision

The first attempt at the iPhone lane, at `8a90886` on iPhone 17 Pro
(04:24:54–04:39 local), reported **97 tests, 67 passed, 14 failed, 16 skipped**,
twelve of the failures reading `Test crashed with signal kill`. It is void, and
the reason is worth more than the numbers: **47 of the 97 test names it ran do
not exist in this checkout** (`testAudioControlsAreCertified`,
`testAnUndersizedButtonIsFound`, …). Another session was driving the same
simulator; its runner carries the same bundle id, and it replaced this one's
*after* the purge — so the lane executed a different revision's test bundle and
would have reported it under this one's name.

Phase 3 cannot prevent that: it runs before the collision. `scripts/ipad-ui-lane.sh`
now checks it after the fact — every test name in the run log must be declared
under `ChapterFlowUITests` in the working tree, and a name that is not fails the
lane. **Seen red and green** on the two logs that produced the finding: the
contaminated one, 97 names seen / 50 declared / **47 foreign → fail**; the clean
one, 50 seen / 50 declared / 0 foreign → pass. Its bound is stated in the script:
it compares names, not bodies, so a foreign runner whose names are a subset of
ours is invisible to it.

The practical rule that follows, for anyone running these lanes on this machine:
**one session per simulator device.** Two sessions sharing a device share an
install.

### What guards the harness after this package

The committed CI lane, and nothing here. The "Run UI tests without rebuilding" step of the
App & UI job in `.github/workflows/pr-v2.yml` (CI — Required) runs exactly this selection on an
iPhone simulator whenever the plan selects UI tests, and any change under `ChapterFlowUITests/`
selects them, so a later edit to `JourneyRobot` that breaks an iPhone journey turns that step red.
(`.github/workflows/pr.yml`, the legacy manual fallback, runs the same selection only when someone
dispatches it by hand.) Two bounds on that, both worth knowing before relying on it:

- CI's step has **no freshness purge and no zero-executed floor** — the two
  guards `scripts/ipad-ui-lane.sh` grew (§2, §3). It runs on a fresh runner
  image, which is why the first has not bitten there; the second means a CI run
  in which everything skipped would still be green.
- It is an **iPhone** lane. Nothing in CI runs the iPad journeys, which is the
  whole reason `scripts/ipad-ui-lane.sh` exists and is run by hand.

## The lane

`scripts/ipad-ui-lane.sh` — an iPad destination for
`ChapterFlowUITests/IPadContextJourneyTests`. The committed CI XCUITest lane
(`pr-v2.yml`, and the manual-only legacy fallback `pr.yml`) runs on an **iPhone** simulator, so
nothing in CI exercises the iPad claim; this script is where it is exercised.

A lane is itself a claim, and it has to be unable to lie in the four ways a
lane can: by hanging instead of failing, by exiting 0 having certified nothing,
by reporting a scope wider than the one it actually covers, and by being cited
for a revision it never ran on. Each is addressed below, with what bounds it
named rather than implied.

### 1. It cannot hang — every phase, not one child

**This file used to overstate it.** It said the script "reaps the whole run at
its own wall-clock deadline", and the reaper was armed around the
`xcodebuild test` child *alone*. The `simctl list` device lookup,
`xcrun simctl boot`, `xcrun simctl bootstatus -b` and the post-run
`xcodebuild -showBuildSettings` all ran with **no bound at all** — and
`bootstatus -b` in particular waits on a boot that may never complete. A lane
that parks reports nothing, which is strictly worse than one that fails.

Every subprocess now runs through one helper, `run_bounded`, which backgrounds
the phase in its own process group (`set -m`), reaps the **group** with TERM
then KILL at the phase deadline, and returns 124. `timeout(1)` is deliberately
not used: macOS does not ship it, and a lane whose bound depends on an absent
binary is an unbounded lane. The uninstall phase added since (guard 3) went in
under the same helper for the same reason — `simctl` can wedge on a
CoreSimulator that has stopped answering whatever it was asked to do.

Thirteen bounded phases, in the order they run:

| Phase | Default bound | Env |
|---|---|---|
| the revision fingerprint, ×2 (start, end) | 60 s each | — |
| `simctl list` device lookup | 120 s | `CF_IPAD_LOOKUP_TIMEOUT` |
| `simctl boot` | 300 s | `CF_IPAD_BOOT_TIMEOUT` |
| `simctl bootstatus -b` | 300 s | `CF_IPAD_BOOT_TIMEOUT` |
| the bundle-identifier read, ×2 (app, UI-test target) | 120 s each | `CF_IPAD_UNINSTALL_TIMEOUT` |
| uninstall-and-verify, ×2 (app, XCTest runner) | 120 s each | `CF_IPAD_UNINSTALL_TIMEOUT` |
| `xcodebuild test` | 3600 s | `CF_IPAD_LANE_TIMEOUT` |
| `xcodebuild -showBuildSettings` | 300 s | `CF_IPAD_SETTINGS_TIMEOUT` |
| the multiwindow plist read | 300 s | `CF_IPAD_SETTINGS_TIMEOUT` |
| the runner-provenance check | 300 s | `CF_IPAD_SETTINGS_TIMEOUT` |
| the executed-tests check | 300 s | `CF_IPAD_SETTINGS_TIMEOUT` |

Each per-phase bound is additionally clamped to what remains of
`CF_IPAD_LANE_TIMEOUT`, so the phases cannot sum past the whole-lane budget, and
a phase that starts on a spent budget returns 124 without running.

What this bound is and is not: it is **wall-clock only**. It cannot tell a slow
phase from a wedged one, so a phase that would have finished one second after
its deadline is killed and reported as a failure. That is the safe direction for
a gate and it is the whole of the guarantee — nothing here detects a phase that
finishes quickly and wrongly.

`-test-timeouts-enabled YES` is still passed and is a *different* bound: it arms
each test's `executionTimeAllowance`, which is otherwise decoration. The two are
not substitutes. A simulator that never launches the runner starves the per-test
bound entirely, and that is exactly the case `run_bounded` covers.

**Seen fire, not assumed.** Measured by putting a probe `xcrun` / `xcodebuild` on
`PATH` that wedges exactly one phase (`exec sleep 100000`) and passes every other
invocation through to the real binary. Nothing in the script is modified to test
it. The revision column is the point: only the first row was re-taken after the
script last changed, and the rest are reported at the revision that produced
them.

| Wedged phase | Bound given | Result | Revision |
|---|---|---|---|
| `simctl list` | 10 s | exit **124** at 12 s — and reported as "whether the device exists is UNKNOWN, not absent", because a wedged host is not a missing simulator | **`2a06a43`**, 2026-08-14 08:42:54Z |
| `simctl boot` | 20 s | exit **124** at 21 s | `23c7ade` |
| `simctl bootstatus -b` | 20 s | exit **124** at 22 s | `23c7ade` |
| `simctl uninstall` (the phase-3 purge) | 15 s | exit **124** at 20 s — `FAIL: could not clear com.chapterflow.ios …`, so a purge that cannot finish stops the lane instead of letting it run over an install it could not remove | `8a90886` |
| every `xcodebuild` | 30 s whole-lane | exit **124** at 30 s: the test phase was clamped to the 21 s left in the budget after lookup, boot and purge, and both later phases refused to start on a spent one — so the multiwindow declaration was reported **UNCHECKED**, not passing | `23c7ade` |

Two more, without a probe, **both re-taken at `2a06a43`** (2026-08-14
08:42:36Z–08:43:06Z): `CF_IPAD_DEVICE='iPhone 17 Pro'` exits **1** naming the
device type it refused (see guard 2), and `CF_IPAD_DEVICE='iPad Nonexistent 99'`
exits **1** on a lookup that found nothing — an absent device is refused, not
waited on.

What the four un-re-taken rows rest on: `run_bounded` itself is unchanged since
they were measured (`git diff 23c7ade..HEAD -- scripts/ipad-ui-lane.sh` shows the
added phases, not an edited reaper), and the row that exercises the reaper on the
current script is the first one. That is an argument plus one measurement, not
five measurements, and it is written that way on purpose.

The gap between a bound and the exit (15 s bound, 20 s exit) is the reaper's own
TERM-then-KILL grace period. It is bounded too — 10 s — so an expiry cannot turn
into a hang while waiting for a wedged child to die.

After each one, `pgrep -fl 'sleep 100000'` found nothing: the kill goes to the
process group, so the phase's own children die with it rather than being
orphaned into the next run.

### 2. It cannot exit 0 having certified nothing

Every journey in `IPadContextJourneyTests` calls `requireIPad()` and **skips**
on a non-iPad destination. So `CF_IPAD_DEVICE='iPhone 17 Pro'` would build the
app, run nine tests, skip nine, and exit 0 — a green iPad lane containing no
iPad. Two guards close that:

- the resolved simulator's `deviceTypeIdentifier` must contain `iPad`, checked
  **before anything is built**. Re-taken at `2a06a43` (2026-08-14 08:42:36Z):
  `CF_IPAD_DEVICE='iPhone 17 Pro'` exits 1 in seconds, naming the device type it
  refused, with no build started;
- the run must have **executed** at least one test. The check reads the outcomes
  out of the run log (`Test Case '-[…]' passed|failed|skipped`) rather than
  trusting the exit status, because `xcodebuild` exits 0 for a run in which
  every test skipped. Zero executed tests fails, and so does an unreadable or
  empty log — a build failure or a reaped hang produces no `Test Case` lines and
  is not allowed to read as a pass.

**Seen fire, at `8a90886`.** Run against the one journey that always skips
(`-only-testing:…/testEveryPrimaryTabIsStillReachableAfterRotation`, gated by
`IPAD-ROTATION-UNDRIVEABLE`), `xcodebuild` printed `** TEST SUCCEEDED **` and
exited 0. The lane exited **1**:

```
FAIL: this run executed ZERO tests (1 skipped). A run that certified nothing is not a pass.
Executed 0 test(s), skipped 1, failed 0.
```

That is the exact shape of the failure mode — a green build, a green test run,
and nothing measured — and it is now a lane failure.

What bounds this guard, exactly: it is a **regex over the run log**,
`Test [Cc]ase '-[<suite> <name>]' (passed|failed|skipped)`. It therefore sees
only what `xcodebuild` printed in that form — it does not re-derive outcomes
from the `.xcresult` bundle, it would not recognise a future result line in a
different shape (which reads as zero executed tests, i.e. it fails closed), and
it cannot detect a test that executed and asserted nothing.

### 3. It cannot report a scope wider than it covers

A default run must EXECUTE every journey in `REQUIRED_EXECUTED_TESTS` — which is
exactly the iPad rows of the ledger below:

- `testEveryPrimaryTabIsReachableAtRegularWidth`
- `testTheIPadShellComesBackAtRegularWidthAfterRelaunch`
- `testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`

Delete one, rename one, or let one start skipping, and the lane fails naming it
instead of quietly narrowing to a smaller claim under the same green tick. A run
given an explicit `-only-testing:` filter is exempt from the list but not from
the "executed at least one test" floor.

**Seen fire, at `8a90886`.** `testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`
was renamed out of the test prefix (the change was reverted afterwards; the
committed file is unchanged) and the lane run — **no manual uninstall, because
the lane does its own now**. `xcodebuild` printed `** TEST SUCCEEDED **` and
exited 0 for the remaining eight tests. The lane exited **1** on the first
attempt:

```
Removing any previous install before the run:
  com.chapterflow.ios: was installed, removed
  com.chapterflow.ios.uitests.xctrunner: was installed, removed
...
FAIL: a default run must EXECUTE every journey this lane is documented to enforce,
      and these did not run: testTheKeyboardShortcutHostIsNotInTheAccessibilityTree.
Executed 2 test(s), skipped 6, failed 0.
```

**"On the first attempt" is the part that changed, and it is why the uninstall
is now the lane's job.** The check reads what the *runner* executed, and the
runner installed on the simulator can be stale. When this control was first run
at `bcf0c2f` — same rename, and a manual uninstall step that removed only the
app — `xcodebuild` compiled the renamed symbol (it is in that build log) and the
simulator went on running the **previous** test bundle: the lane reported all
three required journeys as executed, under a name that no longer existed in the
source, and exited 0. The remedy recorded at the time was a two-line uninstall,
and the second of those lines named a bundle that does not exist.

So this guard catches a journey that stopped running. On its own it does **not**
catch a runner that was never reinstalled — that is the same stale-bundle trap
already recorded for the ⌘-key measurements. **The lane now closes it itself**
rather than delegating it to whoever remembers the command: phase 3 removes both
bundles from the resolved device before the test phase, under `run_bounded` like
everything else, and prints which of them it actually removed:

```
Removing any previous install before the run:
  com.chapterflow.ios: was installed, removed
  com.chapterflow.ios.uitests.xctrunner: was installed, removed
```

`simctl uninstall` exits 0 for a bundle that was never installed, so its status
alone cannot tell *removed* from *matched nothing*. The lane therefore probes
with `simctl get_app_container` before and after, reports "was not installed"
when there was nothing there, and **fails** if a bundle survives its own
uninstall. The identifiers are read out of `ChapterFlow.xcodeproj/project.pbxproj`
(the `PRODUCT_BUNDLE_IDENTIFIER` of the `ChapterFlow` and `ChapterFlowUITests`
targets, `.xctrunner` appended to the second), and an id that cannot be resolved
to exactly one value fails the lane.

**Why it is read rather than typed.** Every earlier revision of this file, and
of `IPadContextJourneyTests`, gave the runner as
`com.chapterflow.ios.ChapterFlowUITests.xctrunner`. That bundle does not exist:
the UI-test target's `PRODUCT_BUNDLE_IDENTIFIER` is `com.chapterflow.ios.uitests`
(`project.pbxproj:1107`), so the installed runner is
`com.chapterflow.ios.uitests.xctrunner` — confirmed with `xcrun simctl listapps`
on both the iPad Pro 11-inch (M5) and iPhone 17 Pro simulators. The documented
command matched zero apps, exited 0, printed nothing and left the runner in
place. **An uninstall matching zero installed apps is a vacuous operation, and
it had been recorded as a completed hygiene step**, which is why this is now the
lane's job and why the ids come from the project file.

What that costs the measurements already in this file, stated rather than
quietly repaired:

| Measurement | Freshness on the record |
|---|---|
| The whole-lane result in "What the lane enforces today" | **Re-taken at `89a568e`** through the lane, so both bundles were genuinely removed first (the lane prints `was installed, removed` for each) |
| The `run_bounded` abuse cases in §1 | Taken at `23c7ade` / `8a90886` except the wedged lookup, **re-taken at `2a06a43`**; they exercise the script, not the test bundle, and the table there names each one's revision |
| The zero-executed control in §2, and the rename control above | Taken at `8a90886` through the lane. Not re-taken since; what changed in the script after them is phases 0, 6 and the runner-provenance check, none of which the two controls run through |
| The multiwindow positive control | Taken earlier, and **not affected**: it reads the built app's `Info.plist` out of `BUILT_PRODUCTS_DIR`, not anything installed on a simulator |
| `IPAD-KEYCOMMAND-UNPROVEN`'s run matrix, `IPAD-JOURNEY-DETAIL-ENTRY`'s four-run hypothesis table, `IPAD-ROTATION-UNDRIVEABLE` | Taken at `bcf0c2f` with the **app** uninstalled and a runner-uninstall command that was a no-op. Each of those runs did change behaviour in response to the source edit being tested, which is only possible with a re-installed runner — but that is an inference, not the discipline the lines claimed. Read them as "app uninstalled, runner not verified fresh" |

Hand-run `xcodebuild test` invocations are still on their own. The lane's
guarantee is scoped to the lane:

```
xcrun simctl uninstall <udid> com.chapterflow.ios
xcrun simctl uninstall <udid> com.chapterflow.ios.uitests.xctrunner
```

**And what the lane still does not reach, stated as a bound rather than left to
be assumed.** Even fully green it covers: **one** simulated device
(`CF_IPAD_DEVICE`, default iPad Pro 11-inch (M5) / iOS 26.5), in **one**
geometry (full-screen, portrait — it drives no rotation, Split View, Slide Over
or Stage Manager), requiring **four** journeys to execute (six executed at
`4ba2a51` on the 13-inch, five on the 11-inch) plus the multiwindow assertion on the
built app. Every other iPad claim in this file is enforced somewhere else or
is listed as not enforced.

The journeys skip with the idiom named when the destination is not an iPad.
That is applicability — on iPhone there is no sidebar and no regular width to
assert against — and not a defect waiver. One of them,
`testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`, covers a risk that
exists on both idioms and is still iPad-gated; that gap is listed as not
enforced below rather than glossed.

### 4. It cannot be cited for a revision it did not run on

**The failure this closes happened here.** The AppFeature evidence this file
carried — `swift test` counts, and the negative control on
`GlobalSearchShortcutTests` — was gathered on 2026-08-13 at 07:50 local. The
commit that changed those sources *and* those tests, `3fc9338` ("unmount the
shortcut host"), was made the same day at **23:02**. Fifteen hours earlier than
the code it was cited for: a green run of the previous revision, printed under
this one's name. The same applies to the whole-lane figure quoted below, which
was taken at 01:51 while the revision it was attached to, `8a90886`, was
committed at 02:46.

Nothing about a passing test detects this — the run really did pass, on the code
that existed while it ran. So the lane now writes the revision into its own log
(this is the real head and tail of the run quoted below):

```
Revision under test: 89a568e95add0ea187a5a267d84731e8524a330a
  committed:         2026-08-14T06:19:20-03:00
  lane started:      2026-08-14T09:19:25Z
...
  lane finished:     2026-08-14T09:22:22Z
This run certifies 89a568e95add0ea187a5a267d84731e8524a330a (clean tree, unchanged for the whole run).
```

Three things that line is, exactly:

- It is **read again at the end** and required to be identical, HEAD and
  modified-path count both. A checkout, an edit or a commit landing mid-run
  means the build, the test phase and the plist read did not all come from one
  revision, and the lane fails rather than reporting the later one.
- A **dirty tree is not a revision.** The lane says so in words ("it certifies
  no commit") instead of printing a SHA that describes only part of what ran.
- It says nothing about **freshness** — whether the binary on the simulator was
  built from those sources is phase 3's problem, not this one's. Two different
  failures with the same smell, and each needs its own guard.

What it cannot do is stop a *reader* re-citing an old log: it makes the check
possible (compare the log's revision line against `git show -s --format=%cI`),
it does not make it automatic. The measurements below therefore name their
revision inline, and the provenance table at the end of this file is the index.

## What the lane enforces today — the whole list

Every claim above is either in this table or is not enforced — **exhaustive over
this file, not over the app**, and each row names the lane that holds it up.
Two lanes and two package suites hold this table up, and all four were run on
the revisions named in [Provenance](#provenance--which-revision-each-number-here-was-taken-at):
the iPad lane, the full iPhone `ChapterFlowUITests` lane, and `swift test` for
AppFeature and ReaderFeature. The iPad-lane rows were re-run at `4ba2a51`; the
package-suite rows rest on the `89a568e` runs Provenance names, and describe that
revision.

`scripts/ipad-ui-lane.sh` at **`4ba2a51`** against iPad Pro 13-inch (M5) /
iOS 26.5, started **2026-09-30T19:36:34Z**, finished **19:39:56Z**: **10 tests,
6 executed, 4 skipped, 0 failures, exit 0**, plus the multiwindow assertion on
the built app and the runner-provenance check ("all 10 test name(s) in this run
are declared in ChapterFlowUITests"). The lane's figures, read back from its own
log:

```
Multiwindow declaration: UIApplicationSupportsMultipleScenes = false
Executed 6 test(s), skipped 4, failed 0.
  executed: testEveryPrimaryTabIsReachableAtRegularWidth,
            testTappingACatalogCardOpensBookDetail,
            testTheContentsSidebarCanBeClosedAgain,
            testTheIPadShellComesBackAtRegularWidthAfterRelaunch,
            testTheKeyboardShortcutHostIsNotInTheAccessibilityTree,
            testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar
  skipped:  testCommandFOpensTheSearchItIsNamedFor,
            testCommandNumberShortcutsReachThePrimaryTabs,
            testEveryPrimaryTabIsStillReachableAfterRotation,
            testTheReadersMeasuredPositionSurvivesRotation
```

The same revision on the lane's default device, iPad Pro 11-inch (M5), started
**2026-09-30T19:39:57Z**, finished **19:42:55Z**: **10 tests, 5 executed, 5 skipped,
0 failures, exit 0**. The sixth, the sidebar-position journey, skips there on
`IPAD-READER-REFLOW-UNANCHORED`.

Four of those journeys are **required** to execute (`REQUIRED_EXECUTED_TESTS`):
a skip of any of them fails the lane. The two sidebar journeys are not: a failure
in either fails the lane, a skip would not.

Phase 3's own two lines are deliberately **not** quoted as a property of the
revision, because which of its two branches prints is a fact about the machine: a
run that follows another run reports `com.chapterflow.ios: was installed,
removed`, and a run that follows one which already cleared the device reports
`was not installed`. Both branches have been observed; the run quoted here
printed the first for both bundles. That distinction is the whole point: the
one-line command this phase replaces printed nothing and exited 0 in both cases,
so it could not tell them apart, and neither could anyone reading a log for it.

Which of these rows have been **watched fail**, and at which revision — because
"it passed" and "it can fail" are different claims:

| Row | Seen red |
|---|---|
| `showGlobalSearch()` routing | **Re-taken at `2a06a43`**, 2026-08-14 08:47 UTC. With `LibraryRoute.notebook` pushed instead, exactly 3 of the suite's 4 tests fail (`⌘F routes to search…`, `Repeated ⌘F…`, `⌘F from a pushed book detail…`); the fourth is the guard proving path equality distinguishes two one-deep stacks, and it passes. Reverted: 4/4 green |
| The accessibility row | Seen red at `3fc9338`, when the host was mounted with all three removal techniques applied: it failed on all six phantoms. **Not re-taken since** — re-taking it means re-mounting the host, running the lane, and unmounting again. What can be checked instead, and is: `git diff 3fc9338..89a568e -- ChapterFlowUITests/Journeys/IPadContextJourneyTests.swift` changes exactly one line of code (`static let primaryTabs` now reads `JourneyRobot.primaryTabTitles`, the same five strings) and is otherwise comments and skip messages; `git diff 3fc9338..89a568e -- Packages/AppFeature/Sources/AppFeature/AppRootView*.swift` is empty, and W1-CATALOG-CONTRACT's later edits to the file do not touch this test or the labels it reads. So the assertion and the code it asserts on are byte-identical to the red run's, which is weaker than a re-run and is said here rather than implied |
| The runner-provenance row | **Re-taken at `2a06a43`**: 47 foreign names out of 97 in the contaminated log → fail; 0 out of 50 in the clean log → pass |
| The catalog-tap row | Not seen red on iPad in this form. The same tap was red at `bcf0c2f` on iPad Pro 11-inch (M5) (4 runs), and at `d615269` on iPhone 17 Pro Max (`CentralLoopJourneyTests` 0 of 2) |
| Every other row | Reported as passing. Not proven capable of failing |

| Enforced | By |
|---|---|
| The five primary tabs are present **and hittable** at regular width — asserted on `isHittable`, so a present-but-untouchable control fails | `testEveryPrimaryTabIsReachableAtRegularWidth` |
| The iPad shell comes back at regular width after the app is killed, with all five tabs reachable again | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` |
| A tap on a book card in the Library catalog opens Book Detail, and a tap on the card's bookmark does not | `testTappingACatalogCardOpensBookDetail` |
| The reader's contents sidebar opens from the reader's Contents control and closes again, once through its Hide Contents control and once through the Contents control. Executed, not required: a skip would not fail the lane | `testTheContentsSidebarCanBeClosedAgain` |
| The reader's measured position holds for 3 s after the sidebar opens, **where the sidebar leaves the column above the 680 pt cap** (iPad Pro 13-inch). Executed there, not required; it skips on the 11-inch (`IPAD-READER-REFLOW-UNANCHORED`) | `testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar` |
| The built app declares `UIApplicationSupportsMultipleScenes = false` | `scripts/ipad-ui-lane.sh`, `assert_single_scene_declaration` |
| The destination the lane ran on is an iPad — refused before the build, because every journey skips on anything else | `scripts/ipad-ui-lane.sh`, the `deviceTypeIdentifier` guard |
| The run executed at least one test, and a default run executed the four required journeys above | `scripts/ipad-ui-lane.sh`, `assert_the_run_certified_something` |
| No phase of the lane can outlast its bound — all thirteen phases run under `run_bounded`, each reaped at a wall-clock deadline and all clamped by `CF_IPAD_LANE_TIMEOUT` | `scripts/ipad-ui-lane.sh`, `run_bounded` |
| The run names the revision it measured — HEAD, its commit time and the working-tree state, printed at the start, re-read at the end and **required to be unchanged**; a dirty tree is reported as certifying no commit | `scripts/ipad-ui-lane.sh`, phase 0 and phase 6 |
| Neither the app nor the XCTest runner is left installed from a previous run when the test phase starts, with the identifiers read from `project.pbxproj` and each removal verified — so the executed-tests guard above reads a fresh runner rather than last run's | `scripts/ipad-ui-lane.sh`, `purge_bundle` |
| No button carrying a primary tab's name is in the accessibility tree without being hittable — the check that keeps `IPadKeyboardShortcutsView` unmounted, on the iPad destination | `testTheKeyboardShortcutHostIsNotInTheAccessibilityTree` |
| `ChapterNavModel.toggleTableOfContents()` flips `isToCPresented` both ways and keeps flipping. That the Contents control is wired to it is held on iPad only by the sidebar journey above | `ChapterNavToCPresentationTests` (ReaderFeature package test — not an iPad lane) |
| Calling `AppModel.showGlobalSearch()` selects the Library tab and leaves a stack holding exactly `LibraryRoute.globalSearch` — **not** that anything invokes it; nothing in production does | `GlobalSearchShortcutTests` (AppFeature package test — not an iPad lane) |

**NOT enforced by anything.** Stated here because a claim nobody checks is worth
less than an admission:

- That ⌘1–⌘5 or ⌘F do anything at all. They do not: the host is unmounted, and
  the journeys that press the keys are gated by `IPAD-KEYCOMMAND-UNPROVEN`.
  `GlobalSearchShortcutTests` calls the action directly; it does not press a key,
  and nothing in production calls it either.
- That the Contents control is wired to the toggle anywhere but the iPad
  lane. Reverting `tocButton` to `nav.isToCPresented = true` leaves all 293
  ReaderFeature tests green (**taken at `2a06a43`**); only the sidebar journey,
  run by hand on the iPad lane, would catch it.
- That the sidebar's Hide Contents control is 44×44 pt in a laid-out view. The
  close journey taps it; it does not measure it.
- That the reader keeps its measured position across a layout change that
  re-flows the chapter. It does not (`IPAD-READER-REFLOW-UNANCHORED`, measured
  on the 11-inch), and rotation cannot be driven (`IPAD-ROTATION-UNDRIVEABLE`).
- That the ⌘-host stays out of the accessibility tree on **iPhone**. The check
  above runs on the iPad destination only (`requireIPad()`); iPhone rests on the
  fact that it is the same `#if os(iOS)` view behind both shells.
- What VoiceOver on a **physical device** actually announces anywhere in the
  app. The lanes read the accessibility tree; they do not run VoiceOver.

## Context stability — the outcome, context by context

The reason this package exists: the app ships universal, so rotation, resize,
Split View, Stage Manager and relaunch must not lose the reader's position, the
open book, an in-flight action or unsaved work. Here is each of those, with what
is true of it at `4ba2a51` and what makes it true. **Three rows are measured on
iPad. The rest are not, and are labelled with what is missing rather than with a
reason to expect them to be fine.**

| Context change | Status on iPad | What that rests on |
|---|---|---|
| **Relaunch — the app shell** | **TRUE, measured at `4ba2a51`** (and at `89a568e`) | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` executed on iPad Pro 13-inch and 11-inch (M5) / iOS 26.5: after `relaunchApp()` the window is > 700 pt and all five tabs are hittable again |
| **Relaunch — the reader's place in a book** | **NOT PROVEN on iPad** | The journeys that prove it (`ExactResumeJourneyTests.testTheExactReadPositionSurvivesRelaunch`, `…testTheReadersOwnNoteSurvivesRelaunch`) run on the iPhone lane only; the iPad lane does not run them. The mechanism is covered off-device by `ReaderDurabilityTests` ("the reading position survives a force quit and restores on relaunch") — a package test, not an iPad run |
| **Rotation — the shell** | **UNEVALUABLE** | `IPAD-ROTATION-UNDRIVEABLE`: `XCUIDevice.orientation` did not turn this simulator, the window stayed 834 pt for the full 30 s bound. `testEveryPrimaryTabIsStillReachableAfterRotation` is written and gated |
| **Rotation — the reader's position** | **UNEVALUABLE** | `IPAD-ROTATION-UNDRIVEABLE`. Source reading says a rotation between 834 pt and 1210 pt cannot re-flow a column capped at 680 pt — a reason to expect it to hold, not evidence that it does |
| **Split View / Slide Over resize** | **UNEVALUABLE**, and the source says the position is unanchored | XCUITest cannot drive the system's window resizing at all. `IPAD-READER-REFLOW-UNANCHORED`: nothing re-anchors the reader on a width change, and both of those widths put the reading column under the 680 pt cap |
| **Stage Manager** | **UNEVALUABLE** as a resize; **the second tile is deliberately not offered** | Same harness gap. What *is* enforced is that the built app declares `UIApplicationSupportsMultipleScenes = false`, so iPadOS offers no "New Window" and no second tile for a capability the app does not have |
| **The contents sidebar opening beside the chapter** | **FALSE on iPad Pro 11-inch** (measured at `1fb4736`), **TRUE on iPad Pro 13-inch** (measured at `1fb4736` and `4ba2a51`) | `testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar`: on the 11-inch the 534 pt column re-flows and the position moves (2 of 2, `IPAD-READER-REFLOW-UNANCHORED`), so the journey skips there; on the 13-inch the column stays above the cap and it passes |
| **An in-flight action / unsaved work** | **NOT ASSERTED BY ANY iPad LANE** | Annotation and position writes are covered by `ReaderDurabilityTests` and `ReaderRepositoryDurabilityTests` in ReaderFeature, on no device. The sidebar journeys reach the reader on iPad and one adds a note, but none asserts that a write survives a context change |
| **Opening a book** | **TRUE, measured at `4ba2a51`** | `testTappingACatalogCardOpensBookDetail`, required by the iPad lane, on iPad Pro 13-inch and 11-inch (M5) |

So the one-line summary of the iPad outcome at `4ba2a51`: **the shell is stable
across a relaunch, a book opens from the catalog, and the contents sidebar opens
and closes. Opening the sidebar moves the reader wherever it re-flows the chapter
(`IPAD-READER-REFLOW-UNANCHORED`, the 11-inch), and rotation, Split View and
Stage Manager stay unmeasured.**

## Known gaps (measured, not estimated)

- **Split View / Slide Over / Stage Manager resizing** is `UNEVALUABLE` from
  XCUITest: the harness cannot drive the system's window resizing, and on this
  runtime it could not even drive a rotation (`IPAD-ROTATION-UNDRIVEABLE`). The
  size-class **branch itself is not exercised either**: the contents sheet ↔
  sidebar swap turns on `horizontalSizeClass` in `ReaderView.loadedView` and
  `ReaderControlSurface`, and no lane renders that view at two size classes.
  What is exercised is the `isToCPresented` **flag** both branches read
  (`ChapterNavToCPresentationTests`), which is a different and smaller claim.
- **Physical iPad, Apple Pencil and Magic Keyboard trackpad** need a signed
  device: `UNEVALUABLE` on the lanes that exist.

## Provenance — which revision each number here was taken at

Because this file has cited a run against code committed fifteen hours after it.
Every row names the revision, the clock time, and where the log is. A reader can
check any of them against `git show -s --format=%cI <revision>`: **a measurement
whose timestamp precedes the commit time of the revision it is attached to
certifies nothing about that revision.**

| Measurement | Revision | When (UTC) | Device |
|---|---|---|---|
| Full iPhone `ChapterFlowUITests`: 50 tests, 37 passed, 1 failed, 12 skipped | **`89a568e`** | 2026-08-14 09:22:42 → 09:33:28 | iPhone 17 Pro / iOS 26.5 (23F77) |
| The same, at the two earlier revisions carrying the fix, identical both times | `4487ccb`, `48bc751` | 2026-08-14 08:08:25 → 08:18:44, 09:05:06 → 09:15:47 | iPhone 17 Pro |
| iPad lane: 10 tests, 6 executed, 4 skipped, 0 failures, multiwindow `false`, runner provenance clean | **`4ba2a51`** | 2026-09-30T19:36:34Z → 19:39:56Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| iPad lane: 10 tests, 5 executed, 5 skipped, 0 failures | **`4ba2a51`** | 2026-09-30T19:39:57Z → 19:42:55Z | iPad Pro 11-inch (M5) / iOS 26.5 |
| Sidebar-position journey without its gate: failed 2 of 2 (position left 9 percent read), once in the lane and once alone | `1fb4736` | 2026-09-30 11:50:24 → 11:54:55, 11:57:51 → 11:59:20 | iPad Pro 11-inch (M5) |
| Catalog-card tap probe: centre and 75 % taps do not open the book, cover and title taps do | `56ff789` | 2026-09-30 10:47:52 → 10:49:19 | iPhone 17 Pro Max |
| `CentralLoopJourneyTests` 2 of 2, three runs | **`4ba2a51`** | 2026-09-30T19:30:13Z → 19:36:33Z | iPhone 17 Pro Max / iOS 26.5 |
| iPad lane: 9 tests, 3 executed, 6 skipped, 0 failures, multiwindow `false`, runner provenance clean | **`89a568e`** | 2026-08-14 09:19:25 → 09:22:22 | iPad Pro 11-inch (M5) / iOS 26.5 |
| The same, at the two earlier revisions, identical both times | `2a06a43`, `48bc751` | 2026-08-14 08:38:18 → 08:42:28, 08:57:54 → 09:00:36 | iPad Pro 11-inch (M5) |
| `swift test` AppFeature ×3: **174 tests in 33 suites**, all passed | **`89a568e`** | 2026-08-14 09:23 → 09:24 | macOS host |
| `swift test` ReaderFeature ×3: **293 tests in 34 suites**, all passed | **`89a568e`** | 2026-08-14 09:24 → 09:25 | macOS host |
| `swift build` AppFeature complete; `swiftlint --strict` 0 violations in 1021 files; `scripts/design-lint.sh` exit 0; `git diff --check` clean | **`89a568e`** | 2026-08-14 09:25 → 09:27:04 | macOS host |
| iPad lane abuse: non-iPad destination → exit 1 before the build; absent device → exit 1; `simctl list` wedged with a `PATH` probe, `CF_IPAD_LOOKUP_TIMEOUT=10` → **exit 124 after 12 s**, no orphaned children | `2a06a43` | 2026-08-14 08:42:36 → 08:43:06 | iPad Pro 11-inch (M5) |
| Negative control: `showGlobalSearch()` pushed to `.notebook` → 3 of 4 fail; reverted → 4/4 | `2a06a43` | 2026-08-14 08:47 | macOS host |
| Not-enforced control: `tocButton` reverted to `isToCPresented = true` → 293/293 still green | `2a06a43` | 2026-08-14 08:47:53 | macOS host |
| `BookArtworkFlowTests` at the branch base: 4 of 5 completed runs failed | `d9f92d0` | 2026-08-14 08:20:44 → 08:31:52 | iPhone 17 Pro |
| Detail-entry attribution: 3 runs each at HEAD, with the harness reverted, and at the base — 9 failures of 9 | `8a90886`, `8a90886`+revert, `d9f92d0` | 2026-08-14 07:44 → 08:06 | iPhone 17 Pro Max |
| Accessibility row seen red (host mounted, all three removal techniques) | `3fc9338` | 2026-08-13 ~23:00 local | iPad Pro 11-inch (M5) |
| `IPAD-KEYCOMMAND-UNPROVEN` run matrix; `IPAD-ROTATION-UNDRIVEABLE`; the detail-entry hypothesis table | `bcf0c2f` | 2026-08-13 | iPad Pro 11-inch (M5) |

**Why more than one revision appears, and what closes the gap.** Every lane in
the first block ran on `89a568e`, the last commit before this file's own. The
rows still dated `2a06a43` are the three that were not re-run — two source
mutations and the lane abuse cases — and the check that lets them stand is
`git diff --name-only 2a06a43..89a568e`: it lists this file and
`ChapterFlowUITests/Journeys/IPadContextJourneyTests.swift`, whose only change is
a shortened comment (`git diff 2a06a43..89a568e -- ChapterFlowUITests` is four
lines of comment and one `static let` initialiser reading the same five strings).
Neither the AppFeature nor the ReaderFeature sources those controls mutate moved
at all. Later waves changed code after `89a568e`, so every row dated `89a568e`
describes that revision and nothing later. The rows dated `4ba2a51` were taken by
W1-CATALOG-CONTRACT at that revision, its last code change; the one commit after
it on the branch changes this file only (`git diff --name-only 4ba2a51..HEAD`).
They replace the rows it first took at `ea4071b`, which predated its later search,
Spotlight, reader, Home, Library and book-card commits and so no longer described
the branch.

The rows dated 2026-08-13 are the ones **not** re-taken, and each says above what
that costs. They are kept rather than deleted because a measurement with a known
age is worth more than a gap — and less than a fresh one.
