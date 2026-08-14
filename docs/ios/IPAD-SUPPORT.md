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

`IPadKeyboardShortcutsView` registers ⌘1–⌘5 (primary tabs) and ⌘F (global
search). It is mounted behind both tab shells — the signed-in one in
`AppRootView.mainTabView` and the guest one in `AppRootView+TabContent.guestTabShell`.

A `keyboardShortcut` only exists while its view is in the hierarchy, and this
view was mounted nowhere until WP-IPAD-02: all six shortcuts were inert by
construction on a real iPad keyboard.

**No lane presses these keys today.** `IPadContextJourneyTests` contains the two
journeys that would, and both are gated off by `IPAD-KEYCOMMAND-UNPROVEN` below,
so the mounting is held by review rather than by a check — and unmounting it
again would not turn anything red. Do not cite the keyboard as working.

⌘F opens `LibraryRoute.globalSearch` through `AppRouter.showGlobalSearch()`,
which pops the Library stack first: pressing a keyboard shortcut twice is one
keypress twice, not two destinations. That routing is pinned by
`GlobalSearchShortcutTests` in AppFeature, which is a unit-level proof of the
route and not a proof that the key reaches it.

### `IPAD-KEYCOMMAND-UNPROVEN` — open, routed

The host is mounted; the shortcuts are **not proven to work**. Measured on iPad
Pro 11-inch (M5) / iOS 26.5, `-parallel-testing-enabled NO`:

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

What *is* certain is the starting point: the view was mounted nowhere, so every
one of the six shortcuts was inert by construction. Mounting it is strictly
better than dead code, and the journeys are preserved verbatim behind
`IPadContextJourneyTests.runsJourneyBlockedByIntermittentTabSelection`.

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

### Accessibility of the shortcut host — a measured trade, not an oversight

The host's buttons carry the tabs' own names, and `accessibilityHidden` —
applied to the group *or* to each button — does **not** take them out of the
tree: XCUI still lists six zero-opacity buttons labelled Home/Library/Reviews/
Profile/Settings/Search.

`accessibilityElement(children: .ignore)` does remove them, and ⌘F failed on the
run immediately after that change. Given `IPAD-KEYCOMMAND-UNPROVEN`, one run is
not enough to attribute the failure to the collapse, so the change was reverted
rather than kept on a coin-flip: the group is left hidden but uncollapsed, and
the residue is documented instead of traded away silently.

Consequences, stated rather than hoped:

- UI tests must not locate a tab by label alone; `JourneyRobot.primaryTabControl(_:)`
  filters to a control that is actually hittable, which the phantoms are not
  (`allowsHitTesting(false)`).
- Whether VoiceOver announces them on a physical device is **UNEVALUABLE** here
  — it needs a signed device with VoiceOver, which the lanes that exist cannot
  provide. It is a real risk, not a dismissed one, and is routed with the
  keyboard-shortcut work.
- The risk is **not iPad-only**, and this file is the wrong place to imply it
  is: `IPadKeyboardShortcutsView` is `#if os(iOS)` and is mounted behind both tab
  shells, so an iPhone VoiceOver user carries the same six phantoms. The name of
  the type is about who the shortcuts are *for*, not about where it is mounted.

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
That is applicability — on iPhone there is no sidebar, no regular width and no
⌘-shortcut host to assert against — and not a defect waiver.

## What the lane enforces today — the whole list

Every claim above is either in this table or is not enforced. Measured on the
revision this file ships with, `scripts/ipad-ui-lane.sh` against iPad Pro
11-inch (M5) / iOS 26.5:

| Enforced | By |
|---|---|
| The five primary tabs are present **and hittable** at regular width — which is also what keeps the ⌘-host's six zero-opacity phantoms from ever satisfying a tab locator | `testEveryPrimaryTabIsReachableAtRegularWidth` |
| The iPad shell comes back at regular width after the app is killed, with all five tabs reachable again | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` |
| The built app declares `UIApplicationSupportsMultipleScenes = false` | `scripts/ipad-ui-lane.sh`, `assert_single_scene_declaration` |
| The reader's Contents control toggles rather than only opening | `ChapterNavToCPresentationTests` (ReaderFeature package test — not an iPad lane) |
| ⌘F routes to `LibraryRoute.globalSearch`, idempotently | `GlobalSearchShortcutTests` (AppFeature package test — not an iPad lane) |

**NOT enforced by anything.** Stated here because a claim nobody checks is worth
less than an admission:

- That ⌘1–⌘5 or ⌘F reach anything **when pressed on an iPad** — the journeys are
  gated by `IPAD-KEYCOMMAND-UNPROVEN`, and unmounting `IPadKeyboardShortcutsView`
  would not turn a lane red.
- That the Contents control is **wired** to the sidebar on iPad, or that the
  sidebar can be closed on a real screen — gated by `IPAD-JOURNEY-DETAIL-ENTRY`.
- That the reader keeps its measured position across **any** layout change on
  iPad — gated by `IPAD-JOURNEY-DETAIL-ENTRY` (opening the contents beside the
  chapter) and additionally by `IPAD-ROTATION-UNDRIVEABLE` (turning the device).
- That VoiceOver does not announce the ⌘-host's six phantom buttons. They are in
  the accessibility tree on **every iOS idiom**, iPhone included — the host is
  `#if os(iOS)` and mounted behind both tab shells — and the tree dumps above
  show all six. This is a live accessibility risk on the shipped app, not an
  iPad-only one.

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
