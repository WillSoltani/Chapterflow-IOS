# iPad support — what ChapterFlow claims, and what holds it up

`TARGETED_DEVICE_FAMILY = "1,2"`. The app ships **universal**, so every claim
below is one the product makes on the App Store and has to honour. This file
records the ones that are decided rather than incidental, and where each is
enforced. Owned by WP-IPAD-02 and re-gated by W6-IPAD-LIBRARY (wave 6); measured
on **iPad Pro 11-inch (M5) / iOS 26.5** unless a row names another device. The
wave-6 measurements are on iPad Pro 13-inch (M5) and 11-inch (M5) / iOS 26.5, with
their logs and result bundles under `~/cf-wt/_scratch/W6-IPAD-LIBRARY/`.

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
| iPad (regular), landscape (13-inch, measured at `46ba9f7`) | a **sidebar** whose five tabs are **cells** beside a `Hide Sidebar` control — no button carries a tab's name |

Any UI test that locates a tab as `app.tabBars.buttons[...]` is therefore
testing the iPhone layout, not the app's tabs. `JourneyRobot.primaryTabControl(_:)`
resolves the tab bar first and falls back to a **hittable** control carrying the
tab's label, so one journey runs on both; in landscape the iPad journeys use
`JourneyRobot.shellTabControl(_:)`, which also resolves the sidebar's rows. That helper lives in the harness every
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

**⌘1–⌘5 select Home, Library, Reviews, Profile and Settings, and ⌘F opens
search** (OD-16, CL-173, W6-IPAD-LIBRARY). They are scene commands —
`AppCommands`, registered with `.commands` on `ChapterFlowApp`'s `WindowGroup` —
so they add **nothing** to the view or accessibility tree. They act on the
`AppCommandContext` that `AppRootView` publishes as a focused scene value where
it chooses the shell, for the signed-in and the guest shell alike (`nil`, so
disabled, on the auth flow and progress screens). Under the reader, or a modal
the shell itself owns (paywall, subscription, inbox, blocked people, the guest's
sign-in sheet, onboarding, Reauth — read from state), they are **drawn disabled**
in the Go menu and the ⌘ overlay, and refuse at the press. A modal a screen
presents on its own (its own sheet, an alert, a share popover) is recorded by no
shell state and nothing tells the published context when one appears, so under it
the commands are **drawn enabled** and **refused at the press** (`perform` checks
the key window for a presented controller then): they never navigate the hidden
shell, but the menu offers a command that does nothing. That remaining
enabled-but-inert state is an owner question in the W6-IPAD-LIBRARY report.
⌘F calls `AppModel.showGlobalSearch()`: Library root, then exactly one search
screen however often it is pressed, and `GlobalSearchView` gives its field
keyboard focus when it is shown with an empty query (PARENT RULING S26 (d)), so
the next keystrokes are the query. The zero-opacity `IPadKeyboardShortcutsView`
is deleted.

Pinned by `AppCommandsTests` (AppFeature: routing of all six; the guest shell;
"with a presented reader or modal the tab and search commands are disabled" —
refused at the press under the reader, a shell-owned modal and a screen-presented
one; and `drawnDisabledState` — drawn disabled with no shell, under the reader
and under a shell-owned modal, drawn enabled and refused under a screen-presented
modal, through the `AppCommands.isDrawnDisabled` rule every menu button uses) and
`GlobalSearchShortcutTests`, and on the lane by
`testCommandNumberShortcutsReachThePrimaryTabs` (⌘2, ⌘3, ⌘4, ⌘5, ⌘1) and
`testCommandFOpensTheSearchItIsNamedFor` (Search opens and its field holds
keyboard focus), each run in a fresh simulator boot (the next section says why).
Not shown by any lane: the drawn state of the Go menu and the ⌘ overlay on screen
(XCUITest does not read them; unit-tested only), the search field's focus on
iPhone (no iPhone journey opens Search), and the commands in the guest shell
(unit-tested only).

### `IPAD-KEYCOMMAND-UNPROVEN` — CLOSED (W6-IPAD-LIBRARY), with a measured simulator limit

**Proved by `testCommandNumberShortcutsReachThePrimaryTabs` and
`testCommandFOpensTheSearchItIsNamedFor`**, both executed and green in every
default lane at `9cb322f`: three on iPad Pro 13-inch (M5) (`D1`, `D2`, `D3`) and
one on iPad Pro 11-inch (M5) (`E1`); and again at `af6a94e` (`L1`, `L2`, `L3` on
the 13-inch, `L4` on the 11-inch), where the ⌘F journey also requires the search
field to hold keyboard focus (red without the `GlobalSearchView` hunk:
`R1-red-cmdF-13`, timed out waiting for focus; green with it: `R2-green-cmdF-13`). Each journey presses the keys through
`XCUIApplication.typeKey` and passes only when the app shows the screen the
command names.

**The simulator limit, measured.** In one simulator **boot**, only the first app
launch that presses a key receives key events. After that launch is terminated,
backboardd resolves `keyboardFocus` to SpringBoard for every later launch, and a
later ⌘ press never reaches the app (the app's command never runs). So the lane
runs each key-pressing journey as the first key-pressing launch of its own boot
(`KEY_PRESSING_TESTS` in `scripts/ipad-ui-lane.sh`: the main pass skips them, then
each runs alone after a bounded shutdown and boot). Nothing in the journeys was
weakened, and both stay in `REQUIRED_EXECUTED_TESTS`, which is checked over all
passes together.

| Observation | Evidence |
|---|---|
| A `selectedTab`-only write changes the displayed tab — the router lead recorded before does **not** reproduce | Lead probe at `46ba9f7`: `chapterflow://review` 10 of 10. Probe P3: ⌘2, ⌘3, ⌘4, ⌘5, ⌘1 in one launch, every one displayed |
| When a press fails, the app's command never runs, and the press went to SpringBoard | P1–P7 app log (no `CF_CMD action` line); simulator log at P6 and `I2-default-13`: `KCMD: … keyboardFocus` resolved in SpringBoard's pid |
| The first key-pressing launch of a boot receives keys; every later launch in that boot does not | Every run `I1`–`I3`, P1–P10, and probes `C1`, `C2` at `4ffd550` plus an uncommitted probe (certify nothing): `C1` 1 of 5, `C2` 1 of 5 — only the first launch's ⌘2 arrived |
| A second `xcodebuild test` in the **same boot** does not reset it | Probe `C3`, right after `C2` without a shutdown: its first (and only) launch's ⌘2 did not arrive |
| Not restored in a later launch by: a 3 s wait, a tap, `activate()`, Home and return, Home before teardown, a focused search field with the software keyboard up, a rotation, a relaunch from the Home Screen icon | P1–P10; `C1` (a touch on the navigation bar); `C2` (search field focused, keyboard shown; rotation; Home Screen icon) |
| A fresh boot restores it, every time | The first launch of every run above; the per-boot passes of `D1`–`D3` and `E1` (both journeys green in all four) |

What this does not show: how a **physical** iPad behaves after an app relaunch
with a keyboard attached (a W9 device-checklist line), and that the limit is the
simulator's rather than something the app could change — no app-side cause was
found, and the app's own command never ran on a missed press.

> **Evidence hygiene.** `scripts/ipad-ui-lane.sh` removes both bundles itself
> before the test phase, so a lane run is fresh by construction. A hand-run
> `xcodebuild test` is not, and needs:
> `xcrun simctl uninstall <udid> com.chapterflow.ios` and
> `… com.chapterflow.ios.uitests.xctrunner`.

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

### `IPAD-ROTATION-UNDRIVEABLE` — CLOSED

Re-measured by W6-IPAD-LIBRARY's lead at `46ba9f7` on iPad Pro 13-inch (M5):
`XCUIDevice.shared.orientation = .landscapeLeft` **did** turn the simulator (the
window went from 1032 to 1376 pt). `testTheReadersMeasuredPositionSurvivesRotation`
passed; `testEveryPrimaryTabIsStillReachableAfterRotation` failed at its landscape
wait because in landscape `.sidebarAdaptable` shows a sidebar whose tabs are
**cells**, and the locator only looked for buttons — the locator, not the shell
(the dump shows all five rows hittable). It now resolves the rows
(`shellTabControl`) and proves one by selecting Library through it. Both rotation
journeys are ungated and passed on the 13-inch and on the 11-inch in the lane runs
`I2-default-13` and `I3-default-11` at `0bec308`, and again in `D1`–`D3` (13-inch)
and `E1` (11-inch) at `9cb322f`. (The 2026-08 measurement — the
11-inch window stayed 834 pt at `bcf0c2f` — did not reproduce.)

### The old ⌘ host: deleted

`IPadKeyboardShortcutsView` — six zero-opacity `Button`s with `keyboardShortcut`s —
put activatable duplicates of the five tabs and "Search" into the accessibility
tree on every idiom, and none of three removal techniques took (measured at
`3fc9338`, iPad Pro 11-inch (M5) / iOS 26.5):

| Technique | Result |
|---|---|
| `.accessibilityHidden(true)` on each button | 6 still listed |
| `.accessibilityHidden(true)` on the group as well | 6 still listed |
| `.accessibilityElement(children: .ignore)` on the group, per-button hiding kept | 6 still listed |

W6-IPAD-LIBRARY deleted it; the shortcuts are scene commands now (above).
`IPadContextJourneyTests.testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`
still fails if any button carrying one of those six names is in the tree and not
hittable, and first requires a real tab to be hittable, so an unreadable tree
cannot pass as an absence. It runs on the iPad destination only; whether VoiceOver
on a physical device announces anything is outside these lanes.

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
1210 pt of a landscape iPad. Rotation is now measured: the reader's position held across a turn to landscape
on both iPad sizes (`testTheReadersMeasuredPositionSurvivesRotation`, lane runs
at `0bec308`). And it only covers *rotation*: the cap is 680 pt, and the widths a Split
View, a Stage Manager tile or the contents sidebar itself leave for the reading
column are **below** it. See `IPAD-READER-REFLOW-UNANCHORED` next.

### `IPAD-READER-REFLOW-UNANCHORED` — CLOSED (W6-IPAD-LIBRARY)

**A width change re-anchors the reader to the block measured before it**, through
`ReaderControlsModel.pendingScrollAnchor`, the one currency every seek speaks.
`ReaderView` hands the contents sidebar's change to the controls
(`columnWidthWillChange()`) **before** the layout that re-flows the chapter, and
`ReaderControlSurface` reports every measured width change of the reading column
(`columnWidthDidChange(from:to:)`: rotation, a resized window). Crossings of the
reading line while the column re-flows are held, not published as reading; once
the layout has settled (0.5 s, longer than the sidebar's 0.3 s spring) the reader
is seeked to the held block once more and the hold ends.

| Measurement | Result |
|---|---|
| Base `46ba9f7`, 11-inch, the journey's 680 pt skip guard flipped | failed 2 of 2: the position left 9 percent read within 0.5 s (lead `C2`) |
| `82659ac` (one seek, no settle), 11-inch, lane `I3-default-11` at `0bec308` | **failed**: moved at 0.4 s — the column kept re-flowing after the first seek |
| `9774532` (settle seek), 11-inch, probe P8 | passed 2 of 2 |
| 13-inch, `0bec308` (`I2-default-13`) | passed |
| `9cb322f`, 11-inch (`E1-default-11`) and 13-inch (`D1`–`D3`) | passed in all four lanes |

Pinned off-device by `ReaderWidthChangeAnchorTests` (the hold, the settle seek, the
geometry path, a seek in flight kept, and that both views call the model). The
680 pt skip guard is removed: the journey runs on both iPad sizes. Split View,
Slide Over and Stage Manager resizing still cannot be driven by XCUITest.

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

A default run must EXECUTE every journey in `REQUIRED_EXECUTED_TESTS` — all twelve
journeys of `IPadContextJourneyTests`, which are exactly the iPad rows of the ledger
below. The run is several passes over one build (the main pass, then each
key-pressing journey alone in a fresh boot, see `IPAD-KEYCOMMAND-UNPROVEN`); the
log of every pass is read together, so a journey that skips or is lost in any
pass fails the lane.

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
geometry (full-screen, starting portrait; it drives one rotation to landscape and
no Split View, Slide Over or Stage Manager), requiring **every** journey in
`IPadContextJourneyTests` — twelve — to execute (`REQUIRED_EXECUTED_TESTS`), plus
the multiwindow assertion on the built app. Every other iPad claim in this file is enforced somewhere else or
is listed as not enforced.

The journeys skip with the idiom named when the destination is not an iPad.
That is applicability — on iPhone there is no sidebar and no regular width to
assert against — and not a defect waiver. One of them,
`testTheKeyboardShortcutHostIsNotInTheAccessibilityTree`, covers a risk that
existed on both idioms and is still iPad-gated; that gap is listed as not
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

**The full iPad lanes at `af6a94e` are green** (W6-IPAD-LIBRARY remediation round 1;
counts read from the result bundles — each default run is three bundles: the main
pass and one per key-pressing journey; logs and bundles under
`~/cf-wt/_scratch/W6-IPAD-LIBRARY/remediation-r1/`). The `9cb322f` runs below them
are the earlier certification (`~/cf-wt/_scratch/W6-IPAD-LIBRARY/implementer/`).

| Run | Device | Started → finished (UTC) | Bundles (12 tests) |
|---|---|---|---|
| `L1-default-13` at `af6a94e` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T15:54:11Z → 16:01:43Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `L2-default-13` at `af6a94e` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T16:01:45Z → 16:09:15Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `L3-default-13` at `af6a94e` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T16:09:16Z → 16:16:41Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `L4-default-11` at `af6a94e` | iPad Pro 11-inch (M5) / iOS 26.5 | 2026-11-12T16:16:43Z → 16:24:32Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `V2-catalog10-13` at `af6a94e` (`-test-iterations 10`) | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T16:25:45Z → 16:29:47Z | `testTappingACatalogCardOpensBookDetail` 10 of 10 passed |
| `D1-default-13` at `9cb322f` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T09:41:02Z → 09:48:33Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `D2-default-13` at `9cb322f` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T09:49:23Z → 09:56:46Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `D3-default-13` at `9cb322f` | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T09:56:48Z → 10:04:13Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `E1-default-11` at `9cb322f` | iPad Pro 11-inch (M5) / iOS 26.5 | 2026-11-12T10:04:15Z → 10:11:49Z | 10 + 1 + 1 executed, 0 skipped, 12 passed, 0 failed |
| `V1-catalog10-13` at `9cb322f` (`-test-iterations 10`) | iPad Pro 13-inch (M5) / iOS 26.5 | 2026-11-12T10:11:50Z → 10:15:52Z | `testTappingACatalogCardOpensBookDetail` 10 of 10 passed |

Each run printed "This run certifies <its revision>… (clean tree, unchanged for the
whole run)". `af6a94e` is the last commit that changes code or the lane; the commit
after it changes this file only (`git diff --name-only af6a94e HEAD`).

All twelve journeys are **required** to execute (`REQUIRED_EXECUTED_TESTS`), so a
skip of any one fails the lane, and so does a failure. Each lane run also checks
the multiwindow declaration and the runner provenance.

Which rows have been **watched fail**, and at which revision:

| Row | Seen red |
|---|---|
| The ⌘ journeys | At base `46ba9f7` with their gate flipped (lead `A2`): ⌘2 and ⌘F both timed out — no commands were registered. At `0bec308` (`I1`–`I3`), in one pass: the second key-pressing launch timed out. The ⌘F focus requirement at `4a91806` plus the assertion (`R1-red-cmdF-13`): Search opened, then "Timed out after 20s waiting for: the search field to hold keyboard focus" |
| Rotation — the tabs | At base `46ba9f7` (lead `A2`): the landscape wait timed out on the button-only locator |
| The sidebar position | At base `46ba9f7` with the skip guard flipped, 11-inch, 2 of 2 (lead `C2`); and at `0bec308` on the 11-inch (`I3`); green at `9cb322f` (`E1`) |
| The Share journey | At `0bec308` on the 11-inch (`I3`), the control in "More" |
| The accessibility row | At `3fc9338`, with the old host mounted; **not re-taken** (the host is deleted; re-taking means re-creating it in a scratch copy) |
| The catalog-card tap | Not seen red on iPad in this form; 10 of 10 + 3 default lanes passed at `46ba9f7`, and again at `9cb322f` (`V1-catalog10-13` 10 of 10, `D1`–`D3`) — V1-09 not reproduced |
| Discover from Home | Not seen red on the lane; the routing pins in `DiscoverBannerHonestyTests` are |

| Enforced | By |
|---|---|
| The five primary tabs are present **and hittable** at regular width | `testEveryPrimaryTabIsReachableAtRegularWidth` |
| The iPad shell comes back at regular width after the app is killed, with all five tabs reachable | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` |
| A tap on a Library catalog card opens Book Detail, and a tap on its bookmark does not | `testTappingACatalogCardOpensBookDetail` |
| After a turn to landscape the five tabs are hittable (as sidebar rows) and Library opens through its row | `testEveryPrimaryTabIsStillReachableAfterRotation` |
| The reader's measured position holds across a turn to landscape | `testTheReadersMeasuredPositionSurvivesRotation` |
| The reader's measured position holds for 3 s after the contents sidebar opens, on both iPad sizes | `testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar` |
| The contents sidebar opens and closes, through Hide Contents and through the Contents control | `testTheContentsSidebarCanBeClosedAgain` |
| ⌘2, ⌘3, ⌘4, ⌘5, ⌘1 reach their tabs; ⌘F opens Search with its field holding keyboard focus | `testCommandNumberShortcutsReachThePrimaryTabs`, `testCommandFOpensTheSearchItIsNamedFor`, each the first key-pressing launch of its own simulator boot (`KEY_PRESSING_TESTS`) |
| One tap on Home's Discover control opens Discover on Home's stack; a book opens there and Back returns to Discover | `testDiscoverOpensFromHomeWithOneTap` |
| One tap on Book Detail's Share shows the share sheet | `testBookDetailSharesWithOneTap` |
| No button carrying a primary tab's name is in the accessibility tree without being hittable | `testTheKeyboardShortcutHostIsNotInTheAccessibilityTree` |
| The built app declares `UIApplicationSupportsMultipleScenes = false` | `scripts/ipad-ui-lane.sh`, `assert_single_scene_declaration` |
| The destination is an iPad — refused before the build otherwise | `scripts/ipad-ui-lane.sh`, the `deviceTypeIdentifier` guard |
| A default run executed every journey above, over all its passes | `scripts/ipad-ui-lane.sh`, `assert_the_run_certified_something` with `REQUIRED_EXECUTED_TESTS` |
| No phase of the lane can outlast its bound | `scripts/ipad-ui-lane.sh`, `run_bounded` |
| The run names the revision it measured, unchanged start to end; a dirty tree certifies no commit | `scripts/ipad-ui-lane.sh`, phase 0 and phase 6 |
| Neither the app nor the runner is left installed from a previous run | `scripts/ipad-ui-lane.sh`, `purge_bundle` |
| The command routing; drawn disabled with no shell, under the reader and under a shell-owned modal; refused at the press under any presented modal; the guest shell | `AppCommandsTests`, `GlobalSearchShortcutTests` (AppFeature package tests — not an iPad lane) |
| The width-change re-anchor | `ReaderWidthChangeAnchorTests` (ReaderFeature package test — not an iPad lane) |
| `ChapterNavModel.toggleTableOfContents()` flips both ways | `ChapterNavToCPresentationTests` (ReaderFeature package test — not an iPad lane) |

**NOT enforced by anything.**

- That a ⌘ press reaches the app in a launch that is not the first key-pressing launch of its simulator boot (the measured simulator limit, `IPAD-KEYCOMMAND-UNPROVEN`), or anything about a physical keyboard on a physical iPad (W9).
- That the Go menu and the ⌘ overlay draw the commands disabled under a modal a screen presents on its own: they do not — there they are drawn enabled and only refused at the press (owner question). Nor is the drawn state checked on screen at all (unit-tested only).
- That the search field takes focus on iPhone (no iPhone journey opens Search).
- That the commands work in the **guest** shell on a device (unit-tested only).
- That the sidebar's Hide Contents control is 44×44 pt in a laid-out view.
- That the ⌘-host check holds on **iPhone** (iPad destination only).
- Split View, Slide Over and Stage Manager resizing (XCUITest cannot drive them).
- What VoiceOver on a **physical device** announces.

## Context stability — the outcome, context by context

The app ships universal, so rotation, resize, Split View, Stage Manager and
relaunch must not lose the reader's position, the open book, an in-flight action
or unsaved work. Status at `af6a94e` (lanes `L1`–`L3` on the 13-inch, `L4` on the 11-inch;
first measured at `9cb322f`, lanes `D1`–`D3` and `E1`; "at `9cb322f`" below holds at both).

| Context change | Status on iPad | What that rests on |
|---|---|---|
| **Relaunch — the app shell** | **TRUE, measured** on both sizes at `9cb322f` | `testTheIPadShellComesBackAtRegularWidthAfterRelaunch` |
| **Relaunch — the reader's place in a book** | **NOT PROVEN on iPad** | `ExactResumeJourneyTests` run on the iPhone lane only; `ReaderDurabilityTests` off-device |
| **Rotation — the shell** | **TRUE, measured** on both sizes at `9cb322f` | `testEveryPrimaryTabIsStillReachableAfterRotation` (landscape tabs are sidebar rows) |
| **Rotation — the reader's position** | **TRUE, measured** on both sizes at `9cb322f` | `testTheReadersMeasuredPositionSurvivesRotation` |
| **The contents sidebar opening beside the chapter** | **TRUE, measured** on both sizes at `9cb322f` (it was FALSE on the 11-inch at `0bec308`, before the settle seek of `9774532`) | `testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar`, `ReaderWidthChangeAnchorTests` |
| **Split View / Slide Over resize** | **UNEVALUABLE** | XCUITest cannot drive it; the re-anchor now covers every measured width change of the column (`columnWidthDidChange`), which no lane exercises at these widths |
| **Stage Manager** | **UNEVALUABLE** as a resize; **the second tile is deliberately not offered** | `UIApplicationSupportsMultipleScenes = false`, enforced on the built app |
| **An in-flight action / unsaved work** | **NOT ASSERTED BY ANY iPad LANE** | `ReaderDurabilityTests`, `ReaderRepositoryDurabilityTests` off-device |
| **Opening a book** | **TRUE, measured** on both sizes at `9cb322f` | `testTappingACatalogCardOpensBookDetail` |

## Known gaps (measured, not estimated)

- **Split View / Slide Over / Stage Manager resizing** is `UNEVALUABLE` from
  XCUITest: the harness cannot drive the system's window resizing (rotation it
  can, since the W6-IPAD-LIBRARY re-measurement). The
  size-class **branch itself is not exercised either**: the contents sheet ↔
  sidebar swap turns on `horizontalSizeClass` in `ReaderView.loadedView` and
  `ReaderControlSurface`, and no lane renders that view at two size classes.
  What is exercised is the `isToCPresented` **flag** both branches read
  (`ChapterNavToCPresentationTests`), which is a different and smaller claim.
- **Physical iPad, Apple Pencil, Magic Keyboard trackpad, and ⌘ key delivery on a
  physical keyboard** need a signed device: `UNEVALUABLE` on the lanes that exist
  (W9 device checklist).

## Provenance — which revision each number here was taken at

Because this file has cited a run against code committed fifteen hours after it.
Every row names the revision, the clock time, and where the log is. A reader can
check any of them against `git show -s --format=%cI <revision>`: **a measurement
whose timestamp precedes the commit time of the revision it is attached to
certifies nothing about that revision.**

| Measurement | Revision | When (UTC) | Device |
|---|---|---|---|
| W6 remediation lanes `L1`, `L2`, `L3` (13-inch) and `L4` (11-inch): each 12 executed (10 + 1 + 1 over three bundles), 0 skipped, 0 failed | **`af6a94e`** | 2026-11-12T15:54:11Z → 16:24:32Z | iPad Pro 13-inch / 11-inch (M5) / iOS 26.5 |
| W6 remediation `V2-catalog10-13`: `testTappingACatalogCardOpensBookDetail` 10 of 10 | **`af6a94e`** | 2026-11-12T16:25:45Z → 16:29:47Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| W6 remediation `swift test` LibraryFeature 543 / AppFeature 540, all passed | **`af6a94e`** | 2026-11-12T15:45:57Z → 15:54:10Z | macOS host |
| W6 remediation ⌘F focus proof: `R1-red-cmdF-13` (`4a91806` + the focus assertion, `GlobalSearchView` at `4a91806`): 1 executed, 1 failed at the focus wait; `R2-green-cmdF-13` (the same plus the hunk): 1 executed, 1 passed — uncommitted trees, certify no commit | `4a91806` + edits | 2026-11-12T15:36:32Z → 15:44:50Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| W6 lanes `D1`, `D2`, `D3` (13-inch) and `E1` (11-inch): each 12 executed (10 + 1 + 1 over three bundles), 0 skipped, 0 failed | **`9cb322f`** | 2026-11-12T09:41:02Z → 10:11:49Z | iPad Pro 13-inch / 11-inch (M5) / iOS 26.5 |
| W6 `V1-catalog10-13`: `testTappingACatalogCardOpensBookDetail` 10 of 10 | **`9cb322f`** | 2026-11-12T10:11:50Z → 10:15:52Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| W6 full iPhone `ChapterFlowUITests` (`F1-iphone-full`, the shared harness): 151 tests, 133 passed, 0 failed, 18 skipped (the 12 iPad journeys skip on iPhone by idiom); `swift test` LibraryFeature 543 / ReaderFeature 458 / AppFeature 539, all passed; Debug and Release simulator builds and the Release `generic/platform=iOS` build succeeded | **`9cb322f`** | 2026-11-12T10:16:41Z → 11:04:13Z | iPhone 17 Pro / iOS 26.5; macOS host |
| W6 probes `C1`, `C2` (key delivery per launch; 1 of 5 each) and `C3` (second `xcodebuild test` in the same boot: 0 of 1) — uncommitted probe tests, certify nothing | `4ffd550` + probe | 2026-11-12T09:22:12Z → 09:38:14Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| W6 lane `I3-default-11`: 12 executed, 9 passed, 3 failed (⌘2, Share, sidebar position) | **`0bec308`** | 2026-11-12T08:28:33Z → 08:34:23Z | iPad Pro 11-inch (M5) / iOS 26.5 |
| W6 lane `I2-default-13`: 12 executed, 11 passed, 1 failed (⌘2) | **`0bec308`** | 2026-11-12T08:23:05Z → 08:28:32Z | iPad Pro 13-inch (M5) / iOS 26.5 |
| W6 lane `I1-default-13`: 12 executed, 11 passed, 1 failed (⌘2) | `f393794` | 2026-11-12T07:27:39Z → 07:37:48Z | iPad Pro 13-inch (M5) |
| W6 probes P1–P10 (command delivery; uncommitted diagnostics, certify nothing) and P8 (Share 2/2, sidebar 2/2 on the 11-inch) | `f393794`–`2de3e41` + probes | 2026-11-12 07:45 → 08:50 | iPad Pro 13-inch / 11-inch (M5) |
| W6 lead red proofs: default lane 6 executed / 4 skipped (`A1`, `D1`, `D2`); router probe 10/10; rotation driveable; catalog 10/10 (V1-09 not reproduced); sidebar guard flipped 2/2 red | `46ba9f7` | 2026-11-12 (lead `CHECKPOINT.md`) | iPad Pro 13-inch / 11-inch (M5) |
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
