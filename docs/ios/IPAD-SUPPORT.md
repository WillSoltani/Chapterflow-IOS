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

`INFOPLIST_KEY_UIApplicationSupportsMultipleScenes = NO`.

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
`Info.plist` after the lane and fails if the declaration comes back `true`.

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
construction on a real iPad keyboard. `IPadContextJourneyTests` presses the keys
on an iPad simulator and requires the destination — but that journey does not
yet pass dependably, and is gated; see `IPAD-KEYCOMMAND-UNPROVEN` below before
citing the keyboard as working.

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

### `IPAD-JOURNEY-DETAIL-ENTRY` — open

`JourneyRobot.openBookFromCatalog` cannot reach Book Detail on iPad. After the
catalog filters to one book and its card is tapped,
`navigationBars["Atomic Habits"]` never appears within 20 s (3 runs of 3,
including a clean install), while the same helper reaches Book Detail on
iPhone. Two iPhone-only assumptions upstream of it were found and fixed here
(the tab locator, and the collapsed search field); this is a third and it is
**not yet measured** — the failure dump truncates at 6000 characters, so it does
not say whether the tap landed on the card, on the search overlay, or nowhere.

Until it is closed, the reader journeys below it are skipped with it named, and
the contents-sidebar and reader-position claims rest on package tests
(`ChapterNavToCPresentationTests`) which are **not** a substitute for the
end-to-end proof.

### `IPAD-ROTATION-UNDRIVEABLE` — open

Setting `XCUIDevice.shared.orientation = .landscapeLeft` did not turn this
simulator: the app's window stayed 834 pt wide for the full 30 s bound. Rotation
behaviour on iPad is therefore **UNEVALUABLE** on the lanes that exist — an
unturned device is an unrun experiment, not a pass.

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
- Whether VoiceOver announces them on a physical iPad is **UNEVALUABLE** here —
  it needs a signed device with VoiceOver, which the lanes that exist cannot
  provide. It is a real risk, not a dismissed one, and is routed with the
  keyboard-shortcut work.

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

Prose measure is capped by `ReaderBlockListView` at 680 pt, so the reading
column does not stretch to the full 1210 pt of a landscape iPad, and rotation
between two widths that both exceed the cap does not re-flow the chapter.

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

## Known gaps (measured, not estimated)

- **Split View / Slide Over / Stage Manager resizing** is `UNEVALUABLE` from
  XCUITest: the harness can rotate a device but cannot drive the system's window
  resizing. The size-class *branch* is exercised (the contents sheet ↔ sidebar
  swap), the live resize is not.
- **Physical iPad, Apple Pencil and Magic Keyboard trackpad** need a signed
  device: `UNEVALUABLE` on the lanes that exist.
