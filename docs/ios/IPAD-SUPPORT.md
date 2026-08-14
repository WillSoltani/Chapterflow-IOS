# iPad support — what ChapterFlow claims, and what holds it up

`TARGETED_DEVICE_FAMILY = "1,2"`. The app ships **universal**, so every claim
below is one the product makes on the App Store and has to honour. This file
records the ones that are decided rather than incidental, and where each is
enforced. Owned by WP-IPAD-02; measured on **iPad Pro 11-inch (M5) / iOS 26.5**
unless stated otherwise.

## The shell at regular width

`TabView(.sidebarAdaptable)` publishes the same five tabs in two different
accessibility shapes:

| Device | Shape |
|---|---|
| iPhone (compact) | a `TabBar` containing the five tab buttons |
| iPad (regular) | a row of plain buttons beside a `Toggle sidebar` control — **no `TabBar` element at all** |

Any UI test that locates a tab as `app.tabBars.buttons[...]` is therefore
testing the iPhone layout, not the app's tabs. `JourneyRobot.primaryTabControl(_:)`
resolves the tab bar first and falls back to the button row, so one journey runs
on both.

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

Positive control, measured at the WP-IPAD-02 re-gate: with `Config/Info.plist`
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
> Uninstall both bundles before believing an iPad run:
> `xcrun simctl uninstall <udid> com.chapterflow.ios` and
> `… com.chapterflow.ios.ChapterFlowUITests.xctrunner`.

### `IPAD-JOURNEY-DETAIL-ENTRY` — open, and it is a PRODUCT defect

**On iPad, tapping a book card in the Library catalog does not open the book.**
This was filed as a harness gap when the lane was written. The WP-IPAD-02
re-gate measured it at `bcf0c2f` on iPad Pro 11-inch (M5) / iOS 26.5,
`-parallel-testing-enabled NO`, both bundles uninstalled first, 4 runs — and it
is not the harness:

| Hypothesis | Result |
|---|---|
| The tap never landed | **Refuted.** The run log shows `Tap "Atomic Habits, by James Clear" Button`, then `Wait for com.chapterflow.ios to idle` returning. XCUI resolved the card, required it hittable, and synthesised the tap on it. |
| The app navigated somewhere else | **Refuted.** The dump at the failure (raised to 60 000 characters for the diagnosis) shows `NavigationBar identifier: 'Library'` with the same card under it at `{{0, 192}, {834, 94.5}}`. Nothing moved. |
| The catalog search overlay swallowed it | **Refuted.** With the search step removed entirely and the card tapped off the unfiltered catalog, identical. |
| The search field's keyboard focus ate the first tap | **Refuted.** Committing the filter with Return first (field no longer `Keyboard Focused`) — identical. |
| WP-IPAD-02's scene-manifest change caused it | **Refuted.** Reverting `Config/Info.plist` and `INFOPLIST_KEY_UIApplicationSceneManifest_Generation` reproduces it unchanged. Pre-existing. |
| It is iPad-specific | **Held.** At the same revision, `ReaderPositionPathsJourneyTests.testTurningPagesMovesTheReadersMeasuredPosition` — which opens the book through the same `openBookFromCatalog` — passed on an iPhone destination in 14.7 s. |

Not diagnosed further here, and deliberately so: pushing onto the Library stack
does work on iPad (`AppRouter.showGlobalSearch()` pushes onto the same
`libraryRouter`), so the lead is the card's own action on the catalog surface.
**Routed to LibraryFeature / the WP-NAV-02 navigation line.**

Its consequence for this package is the whole reason to state it plainly: the
catalog is the top of every reading path ChapterFlow sells, so **no iPad journey
in this file has ever reached the reader.** Everything WP-IPAD-02 owes about
what the reader keeps across a layout change is blocked behind it, and the
contents-sidebar and reader-position claims rest on package tests
(`ChapterNavToCPresentationTests`) which are **not** a substitute for the
end-to-end proof.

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
helper opens it first (scoped to the navigation bar), which is why the catalog
journeys run on both idioms.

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
— is **reasoning from the source, not a measurement**: no lane has laid this
view out at two widths (`IPAD-ROTATION-UNDRIVEABLE`, `IPAD-JOURNEY-DETAIL-ENTRY`),
so it is a reason to expect the reader to hold its place, not evidence that it
does.

## The lane

`scripts/ipad-ui-lane.sh` — an iPad destination for
`ChapterFlowUITests/IPadContextJourneyTests`. Both committed CI XCUITest lanes
(`.github/workflows/pr.yml`, `pr-v2.yml`) run on an **iPhone** simulator, so
nothing in CI exercises the iPad claim; this script is where it is exercised.

It is bounded twice: `-test-timeouts-enabled YES` arms each test's
`executionTimeAllowance`, and the script reaps the whole run at its own
wall-clock deadline (`CF_IPAD_LANE_TIMEOUT`, default 3600 s) rather than relying
on `timeout(1)`, which macOS does not ship.

The journeys skip with the idiom named when the destination is not an iPad.
That is applicability — on iPhone there is no sidebar and no regular width to
assert against — and not a defect waiver. One of them,
`testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`, covers a risk that
exists on both idioms and is still iPad-gated; that gap is listed as not
enforced below rather than glossed.

## What the lane enforces today — the whole list

Every claim above is either in this table or is not enforced. Measured on the
revision this file ships with, `scripts/ipad-ui-lane.sh` against iPad Pro
11-inch (M5) / iOS 26.5, both bundles uninstalled first: **9 tests, 3 passed, 6
skipped, 0 failures, `** TEST SUCCEEDED **`, exit 0**, plus the multiwindow
assertion on the built app.

Two of these rows were watched fire during this re-gate, on this revision: the
accessibility row failed on all six phantoms with the host mounted, and the
`showGlobalSearch()` row failed on three of its four tests when the pushed route
was changed to `LibraryRoute.notebook`. The other rows are reported as passing,
not as proven to be capable of failing.

| Enforced | By |
|---|---|
| The five primary tabs are present **and hittable** at regular width — asserted on `isHittable`, so a present-but-untouchable control fails | `testEveryPrimaryTabIsReachableAtRegularWidth` |
| The iPad shell comes back at regular width after the app is killed, with all five tabs reachable again | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` |
| The built app declares `UIApplicationSupportsMultipleScenes = false` | `scripts/ipad-ui-lane.sh`, `assert_single_scene_declaration` |
| No button carrying a primary tab's name is in the accessibility tree without being hittable — the check that keeps `IPadKeyboardShortcutsView` unmounted, on the iPad destination | `testTheKeyboardShortcutHostIsNotInTheAccessibilityTree` |
| `ChapterNavModel.toggleTableOfContents()` flips `isToCPresented` both ways and keeps flipping — **that the reader's Contents control calls it is NOT enforced** | `ChapterNavToCPresentationTests` (ReaderFeature package test — not an iPad lane) |
| Calling `AppModel.showGlobalSearch()` selects the Library tab and leaves a stack holding exactly `LibraryRoute.globalSearch` — **not** that anything invokes it; nothing in production does | `GlobalSearchShortcutTests` (AppFeature package test — not an iPad lane) |

**NOT enforced by anything.** Stated here because a claim nobody checks is worth
less than an admission:

- That ⌘1–⌘5 or ⌘F do anything at all. They do not: the host is unmounted, and
  the journeys that press the keys are gated by `IPAD-KEYCOMMAND-UNPROVEN`.
  `GlobalSearchShortcutTests` calls the action directly; it does not press a key,
  and nothing in production calls it either.
- That `ReaderToolbar`'s Contents control is **wired** to
  `toggleTableOfContents()` at all. Nothing renders that toolbar: reverting
  `tocButton` to `nav.isToCPresented = true` — the exact regression that strands
  an iPad reader behind a sidebar with no Done button — leaves all 293
  ReaderFeature tests green, and the end-to-end journey that would catch it is
  blocked by `IPAD-JOURNEY-DETAIL-ENTRY`. There is no button-driving view
  harness in this repo (the render guards in other packages assert only that a
  bitmap comes out), so this is narrowed rather than fixed, and it is the
  strongest single reason to close `IPAD-JOURNEY-DETAIL-ENTRY`.
- That the sidebar can be closed on a real screen, or that its 44×44 **Hide
  Contents** button exists in a laid-out view — gated by
  `IPAD-JOURNEY-DETAIL-ENTRY`.
- That the reader keeps its measured position across **any** layout change on
  iPad — gated by `IPAD-JOURNEY-DETAIL-ENTRY` (opening the contents beside the
  chapter) and additionally by `IPAD-ROTATION-UNDRIVEABLE` (turning the device).
- That the ⌘-host stays out of the accessibility tree on **iPhone**. The check
  above runs on the iPad destination only (`requireIPad()`); iPhone rests on the
  fact that it is the same `#if os(iOS)` view behind both shells.
- What VoiceOver on a **physical device** actually announces anywhere in the
  app. The lanes read the accessibility tree; they do not run VoiceOver.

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
