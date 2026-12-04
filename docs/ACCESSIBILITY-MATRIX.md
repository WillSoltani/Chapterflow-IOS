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

scripts/accessibility-custom-actions.sh        # the worklist gate, run first by
                                               # the matrix and standalone in a second
scripts/accessibility-custom-actions.sh --patterns   # print the derivation it uses
```

Certificates, logs and derived data are written **outside the checkout** (default
`../<checkout>-lane/accessibility-matrix`), so running the matrix never dirties
the working tree.

`--repeat` takes a whole number of at least 1 and refuses anything else at parse
time, before a simulator or a build.

Every step that can block on something outside the lane's own shell runs under a
wall clock, and a step that exceeds its bound is killed and fails the lane. That
set is a **list, not the word "everything"**, and it is written here because a
bounded guarantee stated as a complete one is itself a defect:

| Bounded step | Wall clock | Default |
|---|---|---|
| The custom-action worklist gate | `CF_AX_WORKLIST_TIMEOUT` | 300 s |
| **Every** `xcrun simctl` call — enumerate, boot, `spawn defaults write`, `ui` | `CF_AX_SIMCTL_TIMEOUT` | 120 s |
| `simctl bootstatus -b` (waiting is what it is for, so it gets its own) | `CF_AX_BOOT_TIMEOUT` | 300 s |
| `xcodebuild build-for-testing` | `CF_AX_BUILD_TIMEOUT` | 2400 s |
| One `xcodebuild test-without-building` run | `CF_AX_RUN_TIMEOUT` | 3600 s |

Not bounded, deliberately, and none of it a wait: `git rev-parse` / `git diff` /
`git status` (which fail on a held `index.lock` rather than queue behind it),
`date`, `mkdir`, the `python3` that picks a device out of a string the script has
already captured, and the `grep`/`awk` over a log file already on disk. None of
them talks to CoreSimulator, Xcode or a network, which is what "can block" means
here. A bound that could never fire (`0`, empty, non-numeric) is refused before
any of this starts, and every bound above is printed in every certificate.

Why all of that is enforcement and not hygiene is in "The lane's own failure
modes" below.

The lane refuses to produce a certificate it cannot bind:

| Binding | Mechanism | Failure mode it removes |
|---|---|---|
| Revision | `scripts/accessibility-matrix.sh` stamps `CF_AX_MATRIX_REVISION` from `git rev-parse HEAD`, suffixed `-dirty` when the tree is not clean. Without it the matrix **skips**, so it never certifies an unnamed build — and the script fails a run that emitted fewer than one certificate per certifying class, so the skip cannot become a silent hole. | A certificate that survives into a build it never measured; a green lane that certified nothing. |
| Environment | The script sets the accessibility settings and declares them; the test **reads the device** (`UIAccessibility`, `UITraitCollection`) and fails on any disagreement in either direction. | "Reduce Motion honoured" resting on a `simctl` command having been typed. |
| Dynamic Type | Both sizes are pinned by launch argument, and the AX5 pass must prove it took effect by laying out taller than the default pass. | "Certified through AX5" meaning "AX5 was asked for". |
| Routing | Every finding must match an exact `AccessibilityLedger` row (surface + rule + element), and the element key is **unique inside the capture it came from**. Rows that no longer reproduce fail the lane too. | A suppression list that grows into a green run over a broken app; one row quietly absorbing a second control that merely shares an identifier. |
| Worklist | `scripts/accessibility-custom-actions.sh` runs **before** the build, fails the lane when the source's custom-action sites drift from the committed inventory in either direction, and its result is stamped into every certificate as `worklist:`. It is the *only* thing enforced about the actions a capture cannot see — see "Actions the matrix cannot see". | A hand-verification list that silently stops describing the app **for the mechanisms its patterns match, in the roots it scans, at the granularity of a declaration site**. Explicitly NOT removed: an action added inside a mechanism already recorded, a recorded component gaining a new surface, or a mechanism spelled in a form no pattern matches — see "What the gate derives, and what it cannot". |
| Liveness | Every argument is validated before any expensive work; every step that can block runs under a wall clock that kills it and fails — the worklist gate, **every** `simctl` call, `bootstatus`, the build and each test run, and no others (the table above is the whole list); and after the loop the lane asserts that it completed every run it was asked for and that each one certified (`scripts/lib/lane-guards.sh`). | A lane that hangs instead of failing, and a lane that exits 0 having certified nothing. Both were real: see red proofs **6**, **7** and **11**. Explicitly NOT removed: a step outside the bounded list going slow — but every such step is local and non-blocking, and the list is enumerated rather than described. |

### The lane's own failure modes

A lane is a claim, and a claim can fail in ways that are not "it went red".
Three were reachable in `scripts/accessibility-matrix.sh`. The first two came
from one line of argument parsing (`--repeat) REPEAT="${2:-1}"; shift 2`) and
were fixed at `bb6a9ec`; the third was the guarantee being wider than the
enforcement, and is fixed at this revision:

- **It could hang instead of failing.** `scripts/accessibility-matrix.sh --repeat`
  with the value omitted left one argument on the list; `shift 2` fails on a
  one-element list and does **not** shift, so the loop spun on the same argument
  forever — no output, no exit code, 100 % of a core. A hang is worse than a
  failure, because on a shared machine it reads as "still running" for as long
  as anyone will wait.
- **It could exit 0 having certified nothing.** `--repeat --reduced` consumed
  `--reduced` as the count. The count then reached `seq 1 --reduced`, which
  errors to an empty list, so the run loop executed **zero** times — after
  running the worklist gate, booting a simulator and building the whole app and
  test bundle. Exit status 0, no test executed, no certificate emitted, tree
  clean. That is the failure mode this entire package exists to prevent,
  present in the lane that enforces it.
- **It claimed a liveness guarantee wider than it enforced.** After the two
  fixes above, the script header said "IT CANNOT HANG" and this page closed
  "this lane has no state in which it stops reporting" — while **seven**
  `xcrun simctl` invocations ran with no bound at all: device enumeration
  (which runs *before* any bound in the script exists), `boot`, three
  `spawn defaults write` calls per mode, and two `ui` calls per mode. Only
  `bootstatus`, the build and each test run were bounded, which is what the
  Liveness row said and what the two summary sentences contradicted. A wedged
  `CoreSimulatorService` — the ordinary way `simctl` blocks on exactly the
  contended multi-simulator machine this lane runs on — would leave the
  worklist line printed and then nothing: no verdict, no exit code, no
  certificate. That is failure mode (a) again, inside the fix for failure mode
  (a). Both sides are corrected at this revision: every `simctl` call is now
  bounded, and the guarantee is stated as the enumerated set it is. See red
  proof **11**.

What is enforced now, in `scripts/lib/lane-guards.sh` and pinned by
`scripts/tests/test_ci_accessibility_lane.py` (45 tests, run in CI by the
existing `test_ci_*.py` step):

| Guard | What it makes impossible |
|---|---|
| `require_repeat_count` at the parse site, and again after parsing | A run count that is not a whole number ≥ 1. Empty, `0`, `-3`, `1.5`, `abc` and a following option are all exit 2, before a simulator or a build. |
| `bounded_run` around the worklist gate, **every** `xcrun simctl` call, `build-for-testing` and each test run | An unbounded wait on CoreSimulator, Xcode or the source scan. The step is killed at its bound and the lane fails with 124. The bounds are named in every certificate, and a bound that could never fire (`0`, empty, non-numeric) is itself refused. `test_every_simctl_call_in_the_lane_runs_under_a_wall_clock` and `test_the_lane_bounds_every_simctl_verb_it_uses` fail if a future edit adds an unbounded one back. |
| `simctl_bounded`, the single door every `simctl` call goes through | A `simctl` call whose *failure* is tolerated (it always was — the matrix measures the device and fails on disagreement) being confused with one that never returns. A call killed at its bound ends the lane with a verdict; a call that merely failed does not. |
| Bounded output is captured through a **file**, never `$(bounded_run …)` | A capture that outlives its own bound. `bounded_run` kills the child it started, not that child's descendants, and a surviving grandchild holds a command-substitution pipe open — measured at 25 s against a 2 s bound in red proof **11**. Pinned by `test_capturing_bounded_run_through_a_pipe_outlives_the_bound` and `test_bounded_run_output_is_never_captured_through_a_substitution`. |
| Every `CF_AX_*_TIMEOUT` the script reads is validated, named in `--help`, and named on this page | A bound added silently, or a guarantee written wider than the bounds behind it. `test_every_wall_clock_the_lane_reads_is_validated` and `test_the_liveness_claim_is_stated_as_the_bounded_set_it_is` derive the set from the script and check both texts against it. |
| `assert_lane_certified` after the loop | Exit 0 over fewer runs than were asked for, fewer certificates than runs × certifying classes, or no certificate at all — however a future edit reintroduces it. |
| The loop counts with shell arithmetic, not `seq` | A run count decided by BSD `seq`, which counts DOWN when the end is below the start and errors to an empty list otherwise. |

The positive case is not asserted from a unit test, because a unit test cannot
run the lane: it is the `--repeat 3` run reported under "Result at the certified
revision", which is the same parser accepting a real count.

### How an element is named

A ledger row is only exact if the key in it names one element. Both book cards'
save controls carry `accessibilityIdentifier("bookmark")`, so a key built from
the identifier alone named a *class* of controls: one row absorbed both, and a
third card with the same defect would have been routed in silence. Keys are
therefore made unique inside each capture (`AXNode.disambiguatedKeys()`), in the
order that keeps a row readable and stable for as long as it can be:

1. an identity nothing else in the capture shares — `label:All`;
2. otherwise the nearest ancestor that announces itself — `id:bookmark in
   "Atomic Habits, by James Clear"`. Where nothing closer is announced, that is
   the application element itself, hence `label:Saved in "ChapterFlow"`;
3. and where even that is shared, the index path — `id:bookmark at 0.1.2` —
   which is unique by construction.

`AccessibilityExactnessSelfTests` proves all three steps, proves that every key
in a capture is unique, and proves that a third control with an already-routed
defect is a NEW finding rather than an absorbed one.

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
| `unannounced-selection` | In a declared group of mutually exclusive controls, **exactly one** member reports itself selected — the other half of "a toggle must say what it is set to", for the controls that are `Button`s carrying the selected trait rather than switches carrying a value. |
| `unmeasurable-selection-group` | Every member of a declared selection group is on the surface. A declaration that stopped matching is reported, never skipped. |
| `undersized-target` | Buttons, switches, toggles, check boxes, radio buttons and menu items measure at least 44×44 pt. |
| `horizontally-clipped` | Nothing extends past the side of the screen, **outside a horizontal rail** — content past the right edge of a chip row or a shelf is content the user scrolls to; anywhere else it is content they cannot reach. |
| `collapsed-element` | Nothing is still announced while measuring zero in either axis. |
| `focus-order-inversion` | VoiceOver's order matches reading order: inside a stack-like container, no element is read before one that is entirely above it or entirely to its left. |
| `control-lost-at-large-type` | Every control offered at the default type size **outside a scrolling container** is still present at AX5. |

### Selection state, and why it is a claim about a group

`stateless-value` reaches the controls iOS resolves as a slider, switch, toggle,
progress or page indicator. On the certified surfaces that is **one element** —
the reader's `Chapter position` slider. Every other state-carrying control the
app ships on those surfaces is a `Button` that announces its state through the
selected trait: `LibraryView`'s category and Saved chips (`LibraryView.swift:349`,
`:368`), `ReaderToolbar`'s depth and tone chips (`ReaderToolbar.swift:252`,
`:288`), `QuizChoiceButton` (`:55`).

No rule that looks at one node can certify those, and the reason is worth
stating plainly: a chip that is simply *not* the current choice and a chip whose
`.accessibilityAddTraits(.isSelected)` was deleted produce the **identical**
node — same type, same label, same frame, `isSelected == false`. Strip the trait
from every chip in the app and every other rule on this page still passes. That
was true of this matrix until `unannounced-selection` existed: `AXNode` captured
`snapshot.isSelected` and no rule read it, so the brief's "a toggle must
announce its state" was unenforced for the app's actual toggles.

What a capture *can* prove is a claim about the group: across controls only one
of which can be the current choice, exactly one says so. That is the `traits`
half of AGENTS §14 ("VoiceOver names, values, hints, traits, order, focus"),
made falsifiable. The groups are named in
`AccessibilitySelectionGroups`, sharing their element keys with the routing
ledger's rows for the same controls so the two tables cannot drift:

| Surface(s) | Group | Members | Owner |
|---|---|---|---|
| Discover — Library catalog | the catalog filter chips | `label:All`, `label:Saved in "ChapterFlow"`, `label:Productivity in "ChapterFlow"` | `Packages/LibraryFeature` — `LibraryView.swift:332-368` |
| Reader — scroll / paginated / chapter end | the reader's depth chips | `label:Easy depth`, `label:Medium depth`, `label:Hard depth` | `Packages/ReaderFeature` — `ReaderToolbar.swift:220-253` |
| Reader — scroll / paginated / chapter end | the reader's tone chips | `label:Gentle tone`, `label:Direct tone`, `label:Competitive tone` | `Packages/ReaderFeature` — `ReaderToolbar.swift:271-289` |

Every certificate carries a `selectionGroups:` line naming the declarations that
run evaluated, because a passing selection claim is otherwise invisible: a
certificate with no `unannounced-selection` finding reads identically whether
the groups were measured and correct or no group was declared at all.

Declared rather than derived, because a rule that inferred the group from the
capture would go silent in exactly the case worth catching — the trait removed
from *every* member leaves nothing to infer a group from. A declaration is
falsifiable in both directions instead: no member selected fails the lane, and a
member that is no longer on the surface fails it too
(`unmeasurable-selection-group`) rather than certifying an empty claim.

### Deliberate scope limits

Stated because a claim of exhaustiveness has to be exhaustive.

- **Traits are certified through the element type XCUI resolves**, which iOS
  derives from the accessibility traits. The raw `UIAccessibilityTraits` bitmask
  is not exposed to XCUITest, so "has the header trait" is not directly
  assertable; "is announced as a button / slider / switch" is. The one trait
  that *is* exposed independently of the type is **selected**
  (`XCUIElementSnapshot.isSelected`), and it is certified — see "Selection
  state" above.
- **Selection is certified where a group can be named, and nowhere else.** The
  three groups above — seven declarations, because the reader's two are measured
  on each of the three reader surfaces — are on certified surfaces and have
  exactly one current choice in the state the matrix captures. Not covered, and
  each for a stated reason: the **quiz choices**, because unanswered none of them
  is chosen (so "exactly one" is false of the certified state) and answered the
  choice's own
  label carries the state — `QuizChoiceButton.accessibilityLabel` appends
  `", selected"`, which changes the element's key, so one key cannot name it in
  both states. What holds the quiz to it instead is
  `AccessibilityReadingMatrixTests.answerBothQuestions`, which advances only
  when the tapped choice announces `", selected"` — a navigation step, not a
  certification, and named here as such. Also not covered: the selected chips in
  `BookPreferencesSheet`, `ReadingAppearancePanel` and `BehaviorLoopView`, which
  are not on a certified surface — no journey in this matrix brings them on
  screen.
- **Custom accessibility actions, context menus and the rotor are not visible to
  XCUITest, and this matrix does not compensate for that.** The previous wording
  here claimed one — "what the matrix enforces instead is that every interactive
  element is reachable by a plain tap" — and no rule on this page measured
  anything of the sort. A blind spot with a fake compensation is worse than an
  admitted one, because it reads as covered.

  No rule *could* have measured it. An action offered only through
  `.contextMenu`, `.swipeActions`, `.accessibilityActions` or a raw gesture
  contributes **no node** to a capture: it is not an element until a long press,
  a swipe or the VoiceOver rotor brings it up. Every rule here is a pure
  function of a captured tree, so a control reachable only by a custom action is
  not a control any of them can fail on, however the rule is written — which is
  also why "add a rule that measures plain-tap reachability" was not the fix
  taken. The gap is uncompensated at runtime, it is not hypothetical
  (**AX-02-F7** is an action on a certified surface with no plain-tap control at
  all), and what covers it is a **hand check**. See "Actions the matrix cannot
  see" below for the worklist, the procedure, the one thing about it that a lane
  does enforce — and, under "What the gate derives, and what it cannot", the
  exact bound on that one thing, which is narrower than the worklist's own
  heading suggests.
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
- **Two captures are compared by identity-plus-container, not by key.** A key
  carries a qualifier only when its own capture needed one, so `base` and `AX5`
  are matched on `AXNode.scopedIdentity`. The residual limit, stated rather than
  papered over: two controls that share **both** an identity and a container
  cannot be told apart across captures, so one of that pair disappearing at AX5
  would not be reported. Nothing on the certified surfaces is such a pair.
- **`control-lost-at-large-type` cannot see inside a scroller.** XCUITest reports
  the realized hierarchy, so a lazy row that has moved below the fold at AX5 is
  absent while remaining reachable by scrolling. The rule is therefore scoped to
  controls in fixed chrome, where there is nowhere to scroll to.
- **Physical-device VoiceOver is `UNEVALUABLE`** on every lane that exists here:
  it needs a signed device (D2-RUNTIME-ENVIRONMENT). No estimate is offered.

---

## Actions the matrix cannot see

The uncompensated blind spot, written out: what is not measured, what a reader
must do instead, and the single narrow thing a lane keeps true about it.

### What is enforced — and it is only the worklist

`scripts/accessibility-custom-actions.sh` (run **first** by
`scripts/accessibility-matrix.sh`, so the matrix will not certify past it) scans
the packages that own a certified surface, plus the app host, for **eleven**
patterns, each one a mechanism family that creates an action a plain tap does
not perform. It requires the set of sites to equal
`scripts/accessibility-custom-actions-inventory.txt`
exactly. It fails in **both** directions: a site added, removed, moved between
files or multiplied inside one file all fail, and a scan root that no longer
exists or holds no Swift fails as `could not measure` (exit 2) rather than
matching nothing and reading as in sync.

Eleven, not the six this sentence named until this revision. The derivation was
widened at `bb6a9ec` and the sentence describing it was not, which is the same
class of error as an inventory that stops describing the source — so the split
between the patterns that find something and the patterns that find nothing is
now generated from the committed inventory rather than counted by hand:

<!-- BEGIN GENERATED: which patterns carry the worklist -->
```text
6 of 11 patterns match nothing in the scanned roots:
  list_edit_action
  long_press
  long_press_menu
  multi_tap
  raw_gesture
  uikit_interaction
5 of 11 carry the whole worklist:
  accessibility_action
  context_menu
  drag_and_drop
  pull_to_refresh
  swipe_actions
```
<!-- END GENERATED -->

**A zero there says no such control exists in the scanned roots. It does not say
the pattern is dead**, and the difference is the difference between a guard and
a decoration. Every one of the eleven is proved to fire against a source file
written to contain it — `test_every_pattern_in_the_derivation_produces_a_row`
in `scripts/tests/test_ci_accessibility_lane.py`, which also fails if a
mechanism is added to the gate without a sample that makes it match — so a
pattern nobody could trigger cannot sit in the list looking like coverage.
`accessibility_action` found nothing in the scanned roots until W3-READER-LOOP
added the reader column's two `accessibilityAction(named:)` sites
(`ReaderControlSurface.swift:130, :133`, CL-058); before that its zero was a
**scope** zero rather than an absence of the mechanism from the app, because it
already matched real shipping source one package over (`SocialFeature`'s
`PairsView.swift:273`), outside the scan roots. The six still at zero find
nothing anywhere under `Packages/` or `ChapterFlow/`, tests included:
at this revision the app declares no `Menu(primaryAction:)`, no `.onDelete` /
`.onMove`, no `onLongPressGesture` / `LongPressGesture(`, no
`.onTapGesture(count:)`, no `.gesture(` / `.simultaneousGesture(` /
`.highPriorityGesture(` (its last sites went with the Concept Graph, deferred
post-v1 under OD-09 and deleted by W2-AI-ASK) and no `UIContextMenuInteraction` /
`addGestureRecognizer(`. Those six are guards against one arriving; the whole
worklist below is carried by the five that do find something.

The record is `<path> <mechanism> <count>`, and `<count>` is **occurrences, not
lines that hold one** — which is the difference between that sentence being true
and being nearly true. The gate counted matching *lines* until this revision, so
a second `.contextMenu` chained onto the line that already carried one was
recorded as the same single site: an unverified destructive action could be
added to a certified surface with the gate green and every certificate still
reading `worklist: … in sync`. Red proof **5** below is that exact case, seen
green on the line-counting gate and red on this one. Line numbers are still not
part of the record — they churn on every unrelated edit above a site — so a site
that only moved within its file is not drift, while a site that appeared
anywhere in it is.

Its result is written into **every certificate** as a `worklist:` line, for the
same reason the `selectionGroups:` line exists: a certificate that does not
mention the worklist reads identically whether the gate ran and passed or was
never run at all.

So the guarantee is precisely: **the hand-verification worklist below is a
complete and current list of the places that declare one of the mechanisms in
the derivation below, in the roots it scans.** It is not a claim that any of
them was verified, that the actions are announced, that they are named in human
words, or that a plain tap reaches them. Nothing on this lane checks any of
that, and the gate would be green on an app whose every context menu was silent
to VoiceOver.

The qualifier in that sentence is not throat-clearing, and the previous revision
of this page did not carry it — it said "a complete and current list of the
places that need one", full stop. Widening the derivation at `bb6a9ec` added
**sixteen** places that "complete" list had never named: sixteen of the
thirty-three it now holds, three of them on certified surfaces. Nothing about
the app changed to produce them; only the derivation did. That is what an
unstated bound costs, so the bound is stated next, exactly.

### What the gate derives, and what it cannot

The gate does not read Swift. It matches a **closed list of literal patterns**
against `*.swift` under a **closed list of roots**, excluding `/Tests/` and
`/.build/`, and records one row per (file, mechanism) with a count of
occurrences. The patterns are printed by the gate itself
(`scripts/accessibility-custom-actions.sh --patterns`) and reproduced here
verbatim — `scripts/tests/test_ci_accessibility_lane.py` fails if these two ever
disagree, so this block cannot become a description of a derivation that is no
longer the one running:

<!-- BEGIN GENERATED: scripts/accessibility-custom-actions.sh --patterns -->
```text
context_menu \.contextMenu[ ({]
long_press_menu primaryAction: *\{
swipe_actions \.swipeActions[ ({]
list_edit_action \.onDelete\(|\.onMove\(
accessibility_action \.accessibilityActions?\(|\.accessibilityActions? *\{|accessibilityAdjustableAction|accessibilityCustomActions
long_press onLongPressGesture|LongPressGesture\(
drag_and_drop \.draggable\(|\.dropDestination\(|\.onDrag[ ({]|\.onDrop\(
raw_gesture \.gesture\(|\.simultaneousGesture\(|\.highPriorityGesture\(
multi_tap \.onTapGesture\(count:
pull_to_refresh \.refreshable[ ({]
uikit_interaction UIContextMenuInteraction|addGestureRecognizer\(
```
<!-- END GENERATED -->

What each pattern actually finds, because a pattern matching zero items is a
guard against a mechanism arriving and **not evidence that one is there** — the
distinction the rest of this page depends on. Checked against the committed
inventory by `test_ci_accessibility_lane.py`, so these numbers cannot drift from
the file they describe:

<!-- BEGIN GENERATED: inventory yield by mechanism -->
```text
accessibility_action rows=5 sites=6
context_menu rows=4 sites=4
drag_and_drop rows=2 sites=3
list_edit_action rows=0 sites=0
long_press rows=0 sites=0
long_press_menu rows=0 sites=0
multi_tap rows=0 sites=0
pull_to_refresh rows=16 sites=16
raw_gesture rows=0 sites=0
swipe_actions rows=2 sites=4
uikit_interaction rows=0 sites=0
TOTAL rows=29 sites=33
```
<!-- END GENERATED -->

Which patterns find nothing, and which carry the worklist, is the generated
split above — from this same file, so the two cannot disagree.

**Therefore, three things are outside the guarantee by construction, and a
reader has to find them by hand.**

1. **Granularity — the gate counts places that declare a mechanism, not actions
   and not surfaces.** A second `Button("Delete", role: .destructive)` added
   *inside* the `.contextMenu` already recorded at `LibraryView.swift:305` is
   not a new occurrence: the gate stays green and every certificate still reads
   `in sync`, over a destructive action nobody has verified on a certified
   surface. The same is true in the other direction: `BookCardView`'s menu is
   recorded once, and if the card were composed onto a third surface tomorrow
   the record would not change, though a hand-verifier would have a third place
   to visit. **This is the sharpest limit on the page**, sharper than any regex
   gap, because it is not a matter of writing a better pattern.
2. **Form — the patterns match text, so a mechanism spelled a way they do not
   match is invisible.** Split across lines, reached through a local wrapper
   whose name is the wrapper's rather than the mechanism's, expressed through a
   UIKit API not named above, or introduced to SwiftUI after this revision. The
   list is closed; nothing widens it automatically. (Matching text also means
   the patterns match inside comments and string literals — that direction
   shows up as drift and gets resolved by hand, so it costs attention rather
   than coverage.)
3. **Scope — five packages are not scanned.** `SocialFeature` (whose `PairsView`
   carries an `.accessibilityActions` block outside the scan, at
   `PairsView.swift:273`), `SettingsFeature`, `OnboardingFeature`,
   `PaywallFeature` and `NotificationsFeature`, because no surface in this
   matrix is theirs. A custom action added there is neither certified nor listed
   here. The eight roots that ARE scanned: `LibraryFeature`, `ReaderFeature`,
   `QuizFeature`, `AIFeature`, `EngagementFeature`, `AppFeature`, `DesignSystem`
   and the `ChapterFlow` app host.

And one thing that is inside the guarantee but not inside the record: the
`:305`-style line numbers in the table below are a courtesy to the reader, not
part of it and not enforced. They were read off the source at `bb6a9ec` and
a site that only moves within its file leaves them stale with the gate green.
What cannot go stale unnoticed is which file offers how many of which mechanism.

### The worklist, at the certified revision

Twenty-six (file, mechanism) rows, thirty sites — the two numbers the
gate itself prints, and since it counts occurrences the thirty is the
count it enforces, not a tally kept by hand alongside it. "Reaches a certified
surface" is read from the composition, not measured, except where a routed
ledger row proves the view was captured on that surface.

**Sixteen of these rows were added at `bb6a9ec`** — every `pull_to_refresh`
row. They were not added by a change to the app; they were added by widening the
derivation, and until that revision a page claiming a complete list did not name
one of them. None has been hand-verified. They are listed with the rest rather
than in a footnote, because a worklist that separates "the ones we knew about"
from "the ones we just found" is a worklist that invites finishing the first
half.

| Site | Mechanism | Offers | Reaches a certified surface |
|---|---|---|---|
| `LibraryFeature` — `BookCardView.swift:88` | `contextMenu` | Open Book, Save/Remove, **Share**, **Copy Title** | Yes — the card is measured on both Discover surfaces |
| `LibraryFeature` — `BookCardView.swift:93-94` | `draggable`, `dropDestination` | drag the book URL out; drop a book URL to save | Yes, same card |
| `LibraryFeature` — `BookCardView.swift:101` | `accessibilityActions` (×1, one named action) | **Save book** / **Remove from saved** on the card's open element — the named equivalent of the bookmark, calling the same `onSave`, offered only when the card has `onSave` (`saveActionTitle(isSaved:offersSave:)`). Added by W4-DESIGN-COPY (NL-codex-reconcile-10); `BookCardAccessibilityTests` pins the title, its absence without `onSave` and that the open element and the save control read the same decision, and nothing on any lane has driven it through VoiceOver | **Yes** — same card, on both certified Discover surfaces. Not hand-verified yet: the rotor check below is owed |
| `LibraryFeature` — `ShelfCoverCard.swift:62, :80` | `contextMenu`, `draggable` | Open Book, Save/Remove, **Share** | No — its only caller is `BookShelfView`, whose only caller is `DiscoverView`, which production never presents (AX-02-F1) |
| `ReaderFeature` — `AnnotatedBlock.swift:59` | `contextMenu` | highlight, note, ask-about-selection on a reading block | **Possibly, on every paragraph**: `ReaderBlockListView.blockRow` wraps every non-empty block whenever `ReaderModel.annotationModel` exists (`ReaderModel.swift:468-484`, when an annotation repository is supplied). Whether the lane's composition supplies one is not established here — the highest-value hand check on this list |
| `ReaderFeature` — `ReaderControlSurface.swift:130, :133` | `accessibilityAction(named:)` (×2) | **Enter / Exit focus mode** and **Show / Hide reader controls** on the reading column — the named equivalents of the coordinate tap (centre: immersion; side bands: the toolbar), calling the same `toggleFocusMode()` / `toggleToolbar()`; the column's value says the state ("Focus mode on", "Reader controls shown/hidden"). Added by W3-READER-LOOP (CL-058); `ReaderLoopSurfaceMountingTests` pins the names, the value and the methods, and nothing on any lane has driven them through VoiceOver | **Yes** — the reading column is on every reader surface the matrix certifies. Not hand-verified yet: the rotor check below is owed |
| `ReaderFeature` — `AnnotationsListView.swift:85, :159, :193` | `swipeActions` (×3) | **Delete** — destructive, and swipe-only | No — presented by the `isShowingAnnotationsList` sheet (`ReaderControlSurface.swift:127-140`), which no certified journey opens |
| `AIFeature` — `AskMessageView.swift:105` | `contextMenu` | Copy Answer, Share with Attribution (Save to Notebook only for a caller that passes it; the production sheet and Ask history do not — CL-055) | No — the matrix certifies Ask's opening state, which has no messages. The answered state and History are driven by `CentralLoopJourneyTests.testAskStreamsAnAnswerAfterConsent`, a journey, not a certificate |
| `EngagementFeature` — `NotebookView.swift:171` | `swipeActions` | **Delete** — destructive, full-swipe, and swipe-only | No — the notebook is not a certified surface |
| `LibraryFeature` — `HomeView.swift:148` | `refreshable`, named accessibility action | pull or choose **Refresh** to re-fetch the catalog | **Yes** — Discover — Home is certified |
| `LibraryFeature` — `LibraryView.swift:204` | `refreshable`, named accessibility action | pull or choose **Refresh** to re-fetch the catalog | **Yes** — Discover — Library catalog is certified |
| `EngagementFeature` — `ReviewsView.swift:66` | `refreshable`, named accessibility action | pull or choose **Refresh** to re-fetch the review deck | **Yes** — `AppRootView.swift:535` builds it for the Reviews tab, which is the certified Review — hub |
| `LibraryFeature` — `DiscoverView.swift:114` | `refreshable` | pull to re-fetch | No — `DiscoverView` is never presented (AX-02-F1) |
| `EngagementFeature` — `NotebookView.swift` | `refreshable` | pull to re-fetch the notebook | No — not a certified surface |
| `EngagementFeature` — `BadgesView`, `CommitmentsView`, `DailyGoalView`, `DashboardView`, `FlowPointsView`, `JourneyDetailView`, `JourneysListView`, `ScenariosView`, `SeasonalEventView`, `StreakView`, `TierView` | `refreshable` (one each, 11 rows) | pull to re-fetch that screen | No — none is a certified surface. Listed because the gate records them and the worklist must equal the record |

### What a reader must verify by hand

Per site above, on a device or simulator with the feature on screen. None of it
is on any lane; the revision it was last done at belongs in this section.

1. **VoiceOver, Actions rotor.** Focus the element, swipe up/down. Every action
   the site declares must be announced, and announced in words that say what it
   does — the rotor is where `.contextMenu` items surface, and it is the exact
   thing `machine-label` and `unlabelled-control` cannot reach.
2. **Switch Control.** The element must be selectable, and its actions reachable
   from the scanner's action menu without a long press held by hand.
3. **Plain-tap equivalence, decided rather than assumed.** For each action, is
   the same outcome reachable by a plain tap somewhere on the same surface? Where
   it is not, that is a product decision to take deliberately. Reading the source
   found one that was not: **AX-02-F7**.
4. **Drag and drop** (`BookCardView`, `ShelfCoverCard`): a drag is not
   performable by many of the users this matrix is for, so whatever it does must
   also be doable another way. Save-by-drop is; sharing-by-drag is the same
   question as 3.
5. **Pull to refresh** (the sixteen `refreshable` rows, three of them on
   certified surfaces): a pull is a gesture, not a tap. Under VoiceOver the
   refresh must be reachable — as an action on the scroll view or by an
   equivalent control — and under Switch Control it must be performable without
   holding a drag. Home, the Library catalog and the Review hub each expose
   **Refresh**. The W9 checklist covers all sixteen sites and records which
   actions each assistive technology can invoke.
6. **Inside each mechanism, not just at it.** The gate records that
   `LibraryView.swift:305` declares a context menu; it says nothing about how
   many items that menu holds or what they do. Re-read the items at each site
   above, because adding one is invisible to every lane on this page.

---

## Certified surfaces

This table describes the earlier audit. Wave 7 coverage and results appear below.

| Surface | Reached by | States certified |
|---|---|---|
| Discover — Home | Home tab | populated (catalog, progress, streak from the hermetic stub) |
| Discover — Library catalog | Library tab | populated |
| Book Detail | catalog → filtered to a known title → open | populated, entitled, authoritative progress |
| Ask | Book Detail toolbar → "Ask the book a question" | opening state: the input bar and the History and Done toolbar buttons. It opens first: the AI-processing disclosure appears only on a send, which the matrix never makes. A sheet that does not present its content **fails** the run (AX-02-F5) |
| Reader — scroll mode | Book Detail → primary action | populated, chapter loaded |
| Reader — paginated mode | reader's own reading-mode toggle | populated, first page measured |
| Reader — chapter end | paging to ≥ 85 % read | chapter-end CTA offered |
| Quiz — unanswered / answered | chapter-end CTA → answer both questions | populated, fully answered (default type size only — AX-02-F4) |
| Quiz — server-graded result | submit | **NOT CERTIFIED at the revision this table binds to — see AX-02-F6, which is closed at `c936214`; closing a finding is not running the lane, so this row is re-measured by the next matrix run** |
| Review — hub / question face / revealed face | Reviews tab with a due deck | populated, pre-reveal, post-reveal |
| **Audio controls** | Reader → Listen (Pro account) → in-reader transport → Now Playing → sleep timer, speed | playing (Pro account and narration plan served hermetically by `CF_STUB_AUDIO=1`): reader transport, Now Playing, sleep-timer sheet, speed picker. **Not certified at the revision this table binds to** (it was skipped there, AX-02-F2); measured `CERTIFIED`, 0 routed defects, on the wave-1 integration wiring tree, a `-dirty` run that binds no revision — see AX-02-F2 and the re-run under "Result at the certified revision" |

Every certified surface is captured at `UICTContentSizeCategoryL` and at
`UICTContentSizeCategoryAccessibilityXXXL` (AX5).

### States NOT certified by this matrix

Named rather than implied. The hermetic stub serves fixed routes, so these are
not reachable from the matrix lane and are `not run` here, not `passed`:

- **Ask — the AI-processing disclosure, the answered state and Ask history.**
  The hermetic server now serves the deployed Ask stream (`CFStubAskRoutes`), and
  `CentralLoopJourneyTests.testAskStreamsAnAnswerAfterConsent` drives all three,
  but no matrix class captures them, so none is certified here.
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

Source defects the qualification found, and — from **AX-02-F8** on — defects
found by a lane run to close one of them, filed here because this is where this
page's findings are routed and a defect a lane surfaced is not less real for
having been surfaced late. **None of them is fixed here.**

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

### AX-02-F2 — the audio controls had no reachable in-app entry point (closed at wave-1 integration)

- **Surface:** audio controls (`MiniPlayerBar`, `NowPlayingView`,
  `SleepTimerSheet`, `SpeedPickerView`).
- **Owner:** `Packages/AppFeature` (composition): `ReadingFlowView.swift`
  (W1-AUDIO-DOWNLOADS) and `AppRootView.swift` (the reader cover).
- **Failing expectation:** a user can start narration from the app.
- **Evidence, as found:** `AudioPlayerModel.play` had no in-app caller.
  `ChapterEndCTA`'s "Listen" is drawn only when `ReaderModel.onListen` is
  non-nil, and the sole host that builds the reader (`ReadingFlowView.swift`)
  assigned `onTakeQuiz` and nothing else. Siri and Shortcuts do not start
  narration either: the `intentStore.pendingAudioPlay` handler in
  `AppRootView.swift` has no producer in the app — every production write of
  `pendingAudioPlay` is `= nil`.
- **Partly fixed (W1-AUDIO-DOWNLOADS, CL-021):** `ReadingFlowView` now offers a
  Listen control for the chapter on screen and assigns `ReaderModel.onListen`,
  both through `AudioPlayerModel.play(bookId:chapterNumber:…)`, to an account
  whose Pro entitlement the server confirmed, and mounts an in-reader transport
  that opens Now Playing (which gained a Close control: it is a full-screen
  cover no swipe dismisses). All of it reads the player from the environment.
- **What remained after W1-AUDIO-DOWNLOADS (DEFERRED wiring):** the reader
  cover did not receive that environment value. `AppRootView` injects the
  player on the tab view INSIDE the reader's `.fullScreenCover` modifier
  (`AppRootView.swift:385`), and a presentation does not inherit a value set
  inside its own modifier — the XCUI journey `AudioListenJourneyTests` found no
  Listen control at `86c6be2`. One line in `AppRootView.swift`, which
  W1-AUDIO-DOWNLOADS could not edit that wave, completes it.
- **Closed at wave-1 integration (declared wiring, CL-021):** the integration
  commit appends `.environment(model.sessionCoordinator.audioPlayerModel)` to
  the `ReadingFlowView(…)` built inside that cover, flips
  `AccessibilityAudioMatrixTests.audioHasAnInAppEntryPoint` and
  `AudioListenJourneyTests.readerCoverReceivesThePlayer` to `true`, and sets
  `EXPECTED_CERTIFICATES` to 4 in `scripts/accessibility-matrix.sh`, so the lane
  now fails a run that does not certify the audio class. AppFeature's
  `ReadingFlowAudioEntryTests.readerCoverInheritsTheAudioPlayerEnvironment`
  fails if the line is removed. `AccessibilityAudioMatrixTests` holds the whole
  journey (Listen → transport → Now Playing → sleep timer → speed, at both type
  sizes, served hermetically by `CF_STUB_AUDIO=1`). What one run of it measured
  on that tree is stated under "Result at the certified revision"; that run was
  `-dirty`, so the audio row is not yet certified at a named revision.
- **Measured with the line, off this branch (W1-AUDIO-DOWNLOADS, stated as the
  bounded observation it is):** in a throwaway worktree at `86c6be2` plus that
  one `AppRootView` line and the flag flipped, `scripts/accessibility-matrix.sh`
  (defaults, one run, `-dirty` revision) first reported 36 unrouted
  `undersized-target` findings on the four audio surfaces: Now Playing's
  controls and the mini-player's play/pause glyph measured below 44×44 pt, and
  the reader's chips were re-reported under the transport surface. After
  `NowPlayingView`/`MiniPlayerBar` gained 44 pt hit shapes and the transport
  surface was captured as its own element, the same lane certified it:
  `AccessibilityAudioMatrixTests` `CERTIFIED`, 0 routed defects, surfaces
  `Audio — reader transport, Audio — Now Playing, Audio — sleep timer,
  Audio — playback speed`, 47 tests executed with 0 failures and 0 skipped,
  4 certificates. That run certified the throwaway revision, not that branch;
  the wave-1 integration commit above is the one that adds the line, flips the
  flag and sets `EXPECTED_CERTIFICATES` to 4.

### AX-02-F3 — the reader's Ask and Reflect affordances are never drawn

- **Surface:** Reader — chapter end.
- **Owner:** `Packages/AppFeature` (`ReadingFlowView`), with
  `Packages/ReaderFeature` (`ReaderModel.onAsk`, `onReflect`).
- **Failing expectation:** `ChapterEndCTA`'s secondary actions are either wired
  or not shipped.
- **Evidence:** `ReadingFlowView.swift` assigns `onTakeQuiz`, and — for an
  account whose Pro entitlement the server confirmed — `onListen` (CL-021,
  W1-AUDIO-DOWNLOADS). `onAsk` and `onReflect` stay nil and their buttons are
  never built. The guard is correct (no dead control reaches the screen), but
  two of the four chapter-end actions are unreachable, and Listen reaches the
  screen only for a Pro account, through the player the reader cover has
  received since the wave-1 integration wiring (AX-02-F2).
- **Effect on this package:** the chapter-end surface is certified as it actually
  ships to the matrix's Free account — one action, not four.

### AX-02-F4 — paginated reading does not advance at AX5

- **Surface:** Reader — paginated mode.
- **Owner:** `Packages/ReaderFeature` — `ReaderPaginatedView` / `ReaderModel`.
- **Failing expectation:** a horizontal swipe turns the page at every Dynamic
  Type size.
- **Evidence — stated as the bounded observation it is:** in the same lane run,
  at the default type size the reader pages from 4 % to the chapter-end CTA and
  the CTA appears. At AX5, **six consecutive forward swipes delivered to the
  reading column** (its frame is recorded in the certificate; it existed and was
  hittable each time), each given **8 s to commit**, leave the reader reporting
  **"Page 1 of 5"** and **"4 percent read"**.
- **What that does and does not establish.** It establishes that the pager does
  not advance under six swipes on the reading column at AX5 metrics, and it
  rules out the nearest alternative explanation: pagination did **not** collapse
  to a single page — the pager itself says there are five — so this is not
  "there was nowhere to turn to". It does **not** establish *why*. Whether the
  gesture reaches `TabView(.page)`'s own scroller at AX5, and whether a longer
  settle would eventually advance, are not observable from XCUITest and are the
  owning package's to answer (an Instruments trace, as with
  `READER-SCROLL-STALL`). The certificate states the measurement, not a cause.
- **Consequence:** `ChapterEndCTA` is gated on `readPercent >= 0.85`
  (`ReaderModel.quizCTAThreshold`), so at AX5 a reader who pages through the
  chapter does not reach the chapter-end actions or the quiz on this lane.
- **Effect on this package:** `Reader — chapter end`, `Quiz — unanswered`,
  `Quiz — answered` and `Quiz — server-graded result` are certified at the
  default type size and recorded as **not certified at AX5**, with the full
  measurement — turns, swipe target, settle, page **and page count**, percentage
  — in every certificate.

### AX-02-F5 — Book Detail's Ask sheet can present empty

**FIXED at `d490bec`** (W2-AI-ASK, CL-122). `BookDetailView` now presents Ask
with `.sheet(item: $askModel)`: the model is the sheet's identity, so no path can
present the sheet without it, and the boolean is gone. The race cannot be forced
to fire on demand, so the fix is pinned by construction
(`BookDetailAskPresentationTests` in `Packages/LibraryFeature`) and measured with
the ledger protocol at `d490bec` (the ledger's last row). From that revision the
matrix no longer records an empty Ask sheet and moves on: it **fails the run**,
and still names the miss in the certificate in the words the protocol counts.
The record below is kept whole.

- **Surface:** Ask.
- **Owner:** `Packages/LibraryFeature` — `BookDetailView`.
- **Failing expectation:** a control that appears to do something must actually
  do it (AGENTS §14): tapping Ask presents the Ask sheet.
- **Evidence:** `BookDetailView.swift:126-129` presents with
  `.sheet(isPresented: $showAskSheet)` whose content is `if let askModel { … }`,
  and `presentAskSheet` (`:500-501`) writes `askModel` and `showAskSheet` in the
  same tick. When SwiftUI evaluates the sheet body before it has observed the
  model write, the sheet presents with no content — no navigation bar, no input
  field — and does not recover.
- **Suggested shape of the fix (owner's call):** `.sheet(item: $askModel)`,
  which cannot present without its model.
- **Effect on this package (until `d490bec`):** the matrix bounded the wait and
  recorded `Ask: … did not present its content` in the certificate rather than
  retrying the tap (which would hide it) or failing the lane (which would report a
  LibraryFeature race as an accessibility regression). Since `d490bec` the same
  miss fails the run.

**Incidence — measured per revision, never carried forward.** A race that did
not fire is not a race that was fixed, and one that fired is not a regression:
`BookDetailView` has not changed across any revision below, so these are
repeated measurements of one defect and not a history of it. The ledger is the
**only** place on this page that states an incidence, and that is enforced.
Round 4 stated it in three places and two of them disagreed about the same
certified revision — the finding said "3 of 4" while the results section said
"2 of 4", because the finding's count had been carried forward from `38e1709`
and reworded as "again at the revision certified here". `IncidenceLedgerTests`
in `scripts/tests/test_ci_accessibility_lane.py` now fails on a second copy
anywhere on the page, and on any entry that does not name the revision it was
measured at.

<!-- BEGIN AX-02-F5 INCIDENCE LEDGER -->
| Revision | Incidence | Protocol |
|---|---|---|
| `da494cf` | 2 of 4 runs | `--repeat 3` then `--reduced` |
| `8b706ca` | 0 of 4 runs | `--repeat 3` then `--reduced` |
| `a55642a` | 0 of 4 runs | `--repeat 3` then `--reduced` |
| `e1126c6` | 3 of 4 runs | `--repeat 3` then `--reduced` |
| `38e1709` | 3 of 4 runs | `--repeat 3` then `--reduced` |
| `bb6a9ec` | 1 of 4 runs | `--repeat 3` then `--reduced` |
| `10fa4bf` | 2 of 4 runs | `--repeat 3` then `--reduced` |
| `6a9d644` | 1 of 1 run | `--reduced` only — the clean-tree confirmation |
| `cceb4f2` | 0 of 4 runs | `--repeat 3` then `--reduced` |
| `d490bec` | 0 of 4 runs | `--repeat 3` then `--reduced` — the fix revision (item-bound sheet) |
<!-- END AX-02-F5 INCIDENCE LEDGER -->

Rows are in commit order, and each is the number that revision's own results
section measured — not the number the finding carried, which is the copy that
went stale. `cceb4f2` is the page's certified revision. The last row, `d490bec`,
is the revision that made the sheet item-bound (W2-AI-ASK), measured with the same
protocol on a clean tree: iPhone 17 Pro / iOS 26.5, `--repeat 3` ended
`3/3 run(s), 12 certificate(s), exit 0` and `--reduced` ended
`1/1 run(s), 4 certificate(s), exit 0`, four certificate files with four blocks
each, none naming the miss; every catalog block read `surfaces: Discover — Home,
Discover — Library catalog, Book Detail, Ask` with `notCertified: 0`. A fixed race
is still a race that can only be shown not to fire, which is why the run now fails
if it ever does. The commit that added a row to this table is a documentation
commit and has no row, because a results section can only be committed after the
runs it reports.

**How a row is produced**, because a count with no command behind it is a
recollection:

```sh
OUT=…                                        # a directory holding only this
                                             # protocol's runs; the lane prints
                                             # it on every run line and
                                             # CF_AX_OUTPUT_DIR overrides it
CF_AX_OUTPUT_DIR="$OUT" scripts/accessibility-matrix.sh --repeat 3
CF_AX_OUTPUT_DIR="$OUT" scripts/accessibility-matrix.sh --reduced
# Both must have ended on their own post-condition line — 3/3 and 1/1, exit 0.
# That leaves FOUR certificate files, one per run, each holding one block per
# certifying class — three at every revision in the ledger above, four since the
# wave-1 CL-021 wiring added the audio class:
ls "$OUT"/certificate-*.txt | wc -l                       # 4
grep -c '^CF-AX-CERTIFICATE$' "$OUT"/certificate-*.txt    # 4 in each (3 above)
# Only the catalog class certifies Ask, so one file can name the miss at most
# once and the number of files naming it IS the number of runs that missed:
grep -l 'the Ask sheet did not present its content' "$OUT"/certificate-*.txt \
  | wc -l
```

Two ways to get a wrong row out of that, both of which have to be checked by
hand: an **aborted** protocol produces no row at all — a run whose certificates
are missing because the runner restarted has not measured Ask either way, and
counting only the files it did emit reads as "the race did not fire" — and an
output directory holding an **earlier** protocol's certificates counts those
too, which is why the commands above pin one directory to one protocol.

### AX-02-F6 — the hermetic stub serves a quiz session no client can submit

**CLOSED at `c936214`**, by the owner it was routed to. The record below is kept
whole rather than trimmed to the fix: the failing expectation, the cause and
both measurements that established it are unchanged, and the closure is
stated after them with a measurement of its own.

- **Surface:** Quiz — server-graded result.
- **Owner:** `ChapterFlow/TestSupport` — `CFStubRoutes.quiz`
  (`CFStubRoutes.swift:220`), with `Packages/QuizFeature` owning the behaviour
  the fixture is measured against.
- **Failing expectation:** on a lane that controls the server, an attempt
  reaches a submittable state at all — so an answered quiz can be submitted and
  the graded surface is reachable and certifiable. Widened from "an answered
  quiz can be submitted" when the unanswered half was measured too; see
  "Widened, not duplicated" below.
- **Evidence:** the stub's quiz payload carries `sessionId` and `questions` and
  **no `attemptNumber`, no `status` and no `nextAttemptNumber`**. `QuizModel`
  requires all three (`sessionCanSubmit`, `QuizModel.swift:468-476`), so
  `requiresSessionRefresh` — and therefore `requiresServerRefresh` — is true,
  and `QuizView.primaryAction` takes the `.refresh` branch
  (`QuizView.swift:439`), which is chosen **before** `isOnline`
  (`:440`). Measured: with both questions answered and confirmed selected, the
  sticky control still announced `Refresh quiz from the server` after a **20 s
  bounded wait** for an enabled `Submit Quiz`.
- **Not an environment excuse.** The lane is hermetic (`CF_STUB_SERVER=1`), so
  server truth here is the fixture's and is lane-controlled; and the branch that
  was taken is chosen before connectivity is consulted, so reachability is not
  what produced it. The earlier certificate blamed "server truth and
  connectivity, which this lane does not control" — that was a cause that had
  not been measured, and it was wrong on both halves.
- **Also affects:** `ChapterFlowUITests/Journeys/CentralLoopJourneyTests.swift`
  waits for an enabled `Submit Quiz` on this same fixture, and — one assertion
  earlier — for the sticky control to read `Submit — 0 of 2 answered` on a
  freshly loaded, unanswered attempt. Neither can hold: `.refresh` is chosen
  before the answers are consulted, so the attempt is never in a submittable
  state at all, answered or not. That journey was therefore **skipped under this
  finding's name** (`JourneyTestCase.skipBlockedByAX02F6`), having previously
  been skipped under `READER-SCROLL-STALL`, which WP-READER-STALL-01 fixed. At
  `c936214` the gate is gone: the journey runs unconditionally, and the helper
  and its constant were deleted with it rather than left behind as an API
  nothing calls (AGENTS §3).
- **Widened, not duplicated.** WP-READER-STALL-01 measured the unanswered half
  independently — iPhone 17 Pro / iOS 26.5, this lane, failing at **25.4 s** at
  `CentralLoopJourneyTests.swift:171` —
  and first filed it as a separate finding of its own with the owner unassigned.
  That entry has been withdrawn (see docs/PerfBudget.md, "WITHDRAWN duplicate")
  and its measurement folded in here, because it is this defect through this
  branch on this fixture. The failing expectation above is therefore the wider
  one: on a lane that controls the server, an attempt reaches a submittable
  state at all.
- **What closed it.** `CFStubRoutes.quiz` now emits what the deployed route
  emits. Read from the backend at `ef6f6a7ee`
  (`app/app/api/book/books/[bookId]/chapters/[chapterNumber]/quiz/route.ts`,
  which answers with `buildQuizClientSession`), a fresh unanswered attempt is
  `status: "ready"`, `attemptNumber: 1`, `nextAttemptNumber: 1`,
  `attemptsCount: 0`, `failureStreak: 0`, `cooldownSeconds: 0`,
  `nextAttemptAvailableAt: null`, `highestScorePercent: 0`,
  `unlockedNextChapter: false`, questions whose `selectedChoiceId` is `null`
  with the answer key withheld, `result: null` and an empty `history` — and no
  `sessionId`, `bookId` or `tone`, none of which that route sends and none of
  which the client reads. The fixture is the deployed shape, not the three
  fields that flip `sessionCanSubmit`: a payload carrying only those three
  would have kept lying about everything else, which is how this one drifted.
- **Proof, measured on this lane** — iPhone 17 Pro / iOS 26.5, hermetic,
  `-only-testing:ChapterFlowUITests -parallel-testing-enabled NO
  -test-timeouts-enabled YES`. On base `466ec5b`, with the skip lifted and
  nothing else changed — the fixture still the one described above —
  `CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz`
  failed at **27.3 s** on `CentralLoopJourneyTests.swift:195`, "An unanswered
  quiz must not offer a submittable action" — the same assertion, the same
  branch and the same fixture as the 25.4 s measurement above, reproduced on
  this tree before anything was changed. At `c936214` that test **passes in
  31.5 s**, having driven Discover → Book Detail → Reader → the whole chapter
  by dragging → the chapter-end CTA at 85 percent read → both questions
  answered → an enabled `Submit Quiz` → the server's graded summary,
  `Quiz passed. Score: 100 percent. 2 of 2 correct. Next chapter unlocked`.
- **The lane at `c936214` was run twice, and the first run failed.** Both runs
  drove the same built product — `c936214` built once by `build-for-testing`
  at 00:41 into one derived-data path, then `test-without-building` twice
  against it — under byte-identical command lines, `-only-testing:ChapterFlowUITests
  -parallel-testing-enabled NO -test-timeouts-enabled YES`, run alone.
  - **First run, started 00:41:48 — FAILED.** `** TEST EXECUTE FAILED **`,
    974.4 s wall, one failing test:
    `ReaderPositionPathsJourneyTests.testJumpingToANoteFromTheHighlightsListMovesTheReader()`,
    which the harness's 300 s `executionTimeAllowance` cut into first and
    whose own 240 s journey budget then failed it at **312 s** elapsed — and
    which took the runner with it: "Restarting after unexpected exit, crash,
    or test timeout; summary will include totals from previous launches."
  - **Second run, 01:00 — passed.** 98 tests, 83 passed, 15 skipped,
    0 failures, no runner restart, 630.7 s, exit 0 — and not one of those 15
    skips names this finding.
  - **The red run is not this finding's, and that is measured rather than
    argued.** `testDiscoverToDetailToReaderActionToGradedQuiz` — the journey
    this closure is about — **passed in both**: 27.917 s in the failed run,
    29.426 s in the passing one. What failed is a different journey, on the
    note editor, later in the same lane. It is filed as
    **AX-02-F8**, with its own owner and its own numbers, rather than absorbed
    into this entry or left out of the record.
  - **A third run, and it is this entry's own.** The lane rerun that
    revalidated the revision carrying this paragraph — same invocation, run
    alone, started 02:21 on 2026-08-25 against a `build-for-testing` of the
    tree this paragraph was written into — **passed**: 98 tests, 83 passed,
    15 skipped, 0 failures, no runner restart, 615.4 s,
    `** TEST EXECUTE SUCCEEDED **`. It changes no code, only this file, so it
    is reported as a third sample of the same binary rather than as a new
    result about the fix. The count behind this closure is therefore **three
    lane runs: one red, two green**.
  - **Why an earlier revision of this bullet reported only the green run, and
    why that is exactly the failure this page refuses.** The failed run's own
    closing summary reads `Executed 16 tests, with 2 tests skipped and 0
    failures (0 unexpected) in 153.863 (153.886) seconds` — the totals of the
    launch that came *after* the restart, not of the lane. A reader who takes
    a lane's counts from its last `Executed …` line is handed "0 failures" by
    a run that failed. When a restart is in the log, the lines that carry the
    result are `** TEST EXECUTE FAILED **` and the `Failing tests:` list under
    it; the counts above them are one launch's, not the lane's.
- **What the fix surfaced one step further on, and who owned that too.** The
  journey had never run past the submit, so nothing had ever read what the stub
  answers a submit with. `CFStubRoutes.quizResult` served the **flat legacy
  result shape** — `passed`, `scorePercent`, `questionResults`,
  `cooldownSeconds`, `nextEligibleAttemptAt`, `unlockedNextChapter` — which
  `QuizAttemptResult` still decodes, but which carries **no `correctCount` and
  no `totalQuestions`**. Both therefore defaulted to `0`, and
  `QuizResultView.scoreSummaryA11yLabel` announced a graded pass as
  `Quiz passed. Score: 100 percent. 0 of 0 correct. Next chapter unlocked` — a
  count nothing had measured, read out as though the server had sent it. The
  deployed submit route
  (`app/app/api/book/me/quiz/[bookId]/[chapterNumber]/submit/route.ts`, via
  `completeLearningLoop`) answers with the same `{quiz, progress}` envelope as
  the GET, re-projected over the stored attempt, and its `result` states
  `correctAnswers` and `totalQuestions` outright. Same owner
  (`ChapterFlow/TestSupport`), same defect class, same fixture file, so it was
  closed in the same change rather than filed as a successor.
- **Effect on this package:** the graded surface was recorded as not certified,
  with the measurement and this route, in every certificate at `cceb4f2`. Those
  certificates are unchanged and stay true of the revision they name. The
  surface is **not re-certified by this closure** — a matrix run is what
  certifies a surface, and none was run at `c936214`. Re-certification is
  `scripts/accessibility-matrix.sh` at or after `c936214`; see "Re-running and
  re-binding".

### AX-02-F7 — sharing a book is offered only inside a context menu

- **Surface:** Discover — Library catalog (and, conditionally, Discover — Home).
- **Owner:** `Packages/LibraryFeature` — `LibraryView.bookContextMenu`
  (`LibraryView.swift:437-467`) and `BookCardView.contextMenuItems`
  (`BookCardView.swift:115-141`).
- **Failing expectation:** an action a certified surface offers is reachable by
  a plain tap, or it is offered as a long-press extra deliberately and said so.
  A user who cannot long-press cannot share a book from the catalog at all.
- **Evidence — read from source, and named as such.** The matrix cannot measure
  this: a context-menu item is not an element until the menu is up (see "Actions
  the matrix cannot see"). Each catalog row is a `BookCardView` wrapped by a
  second `.contextMenu` at `LibraryView.swift:305`. Whichever of the two iOS
  presents, it offers **Share** — `BookCardView`'s items are Open Book / Save /
  Share (`ShareLink`, `:130`) / Copy Title, `LibraryView`'s are Save / Start Reading /
  Share (`UIActivityViewController`). The surface's plain-tap controls are the
  card itself (opens the book) and the save control — the matrix captured and
  routed both, on both Discover surfaces. `ShareLink` and `UIPasteboard` occur in
  `LibraryFeature` **only inside these menus** (`BookCardView.swift:130`, `:136`,
  `ShelfCoverCard.swift:74`, `LibraryView.swift:455-466`), so no plain-tap
  control in the package performs either action.
- **Conditionally on Home:** `HomeView` wraps its rows with its own
  `savedContextMenu` (`:409`, `:446`), whose two items — Save/Remove, Open Book
  — both have plain-tap equivalents on the card. Which of the two nested menus
  iOS presents is not established here, so Home is stated as conditional rather
  than guessed at either way.
- **Not asserted:** that VoiceOver users cannot reach Share. `.contextMenu`
  items surface in the rotor's Actions, which is exactly the thing no lane here
  can see — whether they are announced, and how they are named, is hand-check
  step 1. What IS established is that no plain tap on this surface performs
  them.
- **Effect on this package:** none of the rules changes; this is a routed
  source finding. It is also the reason the old "the matrix enforces plain-tap
  reachability instead" line had to go: it was not merely unmeasured, it was
  false at the revision that shipped it.

### AX-02-F8 — presenting the note editor leaves the app never idle, five 60 s waits in a row

- **Surface:** Reader — note editor (`Add Note`), presented over Reader —
  scroll.
- **Owner:** `Packages/ReaderFeature` — the reader's own column under the
  sheet presented over it. `ReaderControlSurface.swift:116-127` presents
  `NoteEditorView` as a `.sheet` with `.presentationDetents([.medium])`, so
  `ReaderScrollColumn` and its `AnnotatedBlock` rows stay mounted and laid out
  underneath it. Routed to the app, not to the journey, because the
  thing that failed to happen is the **application process** posting the
  animations-complete notification; XCUITest is the instrument reporting it,
  not the subject.
- **Failing expectation:** an app that has finished presenting a sheet comes to
  rest, and says so. Five consecutive 60 s idle waits that all expire is not a
  slow machine — it is an app that never came to rest while a sheet was up over
  the reader.
- **Measured** — iPhone 17 Pro / iOS 26.5, hermetic, `ChapterFlowUITests` run
  alone at `c936214`, `-parallel-testing-enabled NO -test-timeouts-enabled
  YES`, in
  `ReaderPositionPathsJourneyTests.testJumpingToANoteFromTheHighlightsListMovesTheReader`,
  every one of them ending `App animations complete notification not received,
  will attempt to continue`:

  | XCUI step | `Wait for com.chapterflow.ios to idle` | Spent |
  |---|---|---|
  | after `Tap "Add Note"` | t = 12.73 → 72.76 | 60.03 s |
  | `Tap TextView` — before the event | 73.00 → 133.03 | 60.03 s |
  | `Tap TextView` — after the event | 133.53 → 193.56 | 60.03 s |
  | `Type 'Journey note …'` — before | 193.57 → 253.60 | 60.03 s |
  | `Type 'Journey note …'` — after | 254.42 → 314.45 | 60.03 s |

  **300.2 s of the test's 312 s was that one wait, five times.** The journey's
  240 s budget could not fire inside any of them: `JourneyBudget` is checked
  *between* interactions by construction, which its own doc comment states as
  the reason `executionTimeAllowance` exists beside it. So the 300 s harness
  allowance fired first, the runner restarted, and the budget's own failure —
  `ReaderPositionPathsJourneyTests.swift:294`, "Journey exceeded its 240s
  budget (312s elapsed) at: the note editor's Save button to be hittable" —
  was recorded on the way out. That message names the step the journey was
  **about to** attempt. Nothing here establishes anything about the Save
  button: it was never waited on.
- **Not the machine, and not the lane's load — measured, not assumed.** Every
  other test in that failing lane ran within a few seconds of its duration in
  the passing lane; the largest deltas anywhere in it are
  `testReadingTheChapterByDraggingCarriesTheReaderToItsEnd` at 36.2 s vs
  30.7 s and `testTheExactReadPositionSurvivesRelaunch` at 44.1 s vs 39.7 s.
  This test was **312 s against 27.285 s in the passing lane and 28.203 s
  run isolated on the same build** — an 11× outlier inside a lane that was
  otherwise ordinary.
- **Intermittent, and the rate is part of the finding.** **1 of 3 full-lane
  runs and 0 of 1 isolated runs**, across two revisions differing only in this
  documentation file: red at `c936214` (312 s), then green at `c936214`
  (27.285 s) and green again on the revision that files this entry (25.787 s),
  with the isolated rerun at 28.203 s. Three measurements of ~26-28 s and one
  of 312 s, all on the same binary. That is a different shape from
  `READER-CLOSE-WEDGE` (`docs/PerfBudget.md`), which reproduced **2 of 2 in
  isolation** — but it is the same class: the reader's column live underneath,
  something animating over it, and a main thread that stops servicing its loop.
  That section's fix took the column frame out of `@State` on the **dismiss**
  path, and its counters were read on a drag and on a `fullScreenCover`
  dismissal. Nothing has ever been measured while a sheet is **presented over**
  the reader. This is not a claim that it is the same bug — only that it is the
  first place a measurement should go.
- **What is NOT established, said plainly so none of it is read as known.**
  - *The cause.* No counters and no `sample` were run against this stall. What
    exists is XCUI's report about the app, not a profile of it.
  - *Whether it pre-dates `c936214`.* The test, `JourneyRobot.addNote` and
    every reader and annotation source file on that path are byte-identical to
    base `466ec5b` — `git diff 466ec5b c936214` touches three files and none of
    them is on this path. What did change is the lane's **composition**: the
    journey this revision unblocked now runs ~28 s of live app earlier in the
    same lane instead of skipping in 0.0 s. That is a change in load
    and ordering, not in the code under test. **No lane was run at base to
    decide it**, so this finding does not claim either that the stall is new or
    that it is pre-existing.
  - *What was on screen.* `JourneyRobot.checkBudget` truncates
    `app.debugDescription` to 6000 characters, and in this incidence those
    6000 characters were spent on the Book Detail hierarchy the reader is
    presented **over**, ending mid-element before anything on top of it. The
    capture does not show that the reader or the sheet were gone; it shows that
    the dump ran out.
- **The measurements that would settle it, cheapest first.**
  1. `ReaderPositionPathsJourneyTests` alone, repeated N ≥ 10, for a rate
     instead of 1-of-3.
  2. The DEBUG body/geometry counters `READER-CLOSE-WEDGE` used, emitted from a
     background queue so they keep reporting while the main thread is wedged,
     plus `sample` of the app process during the stall — that pair is what
     named the mechanism last time.
  3. A full `ChapterFlowUITests` lane at base `466ec5b`, same invocation, which
     is the only thing that can call this pre-existing or new.
- **Effect on this package:** none of the rules changes and no certificate
  moves — `scripts/accessibility-matrix.sh` never drives the note editor, so
  nothing certified here was measured through this path. It is recorded here
  because the lane that closed AX-02-F6 is the lane that surfaced it, and a
  lane result is reported whole.

### Routed rule findings

Each row names an exact `AccessibilityLedger` entry. The matrix fails if a finding on a surface measured by that run stops reproducing. W7-A11Y-REACH removes the book-card save and
reader Contents entries alongside the enlarged controls.

| Surface(s) | Control | Measured | Owner |
|---|---|---|---|
| Discover — Library catalog | filter chips `label:All`, `label:Saved in "ChapterFlow"`, `label:Productivity in "ChapterFlow"` | 39.0×32.3, 88.3×32.3 and 94.3×32.3 pt at default (they do pass at AX5) | `Packages/LibraryFeature` — `LibraryView.swift:332-350` |
| Book Detail | `Download book for offline reading` | 195.3×20.0 pt | `Packages/LibraryFeature` — `BookDownloadButton.swift` |
| Auth — Log In | `id:eye` (`undersized-target`) | a button measures 24.0×24.0 pt, below the 44×44 minimum [ax5] / a button measures 24.0×24.0 pt, below the 44×44 minimum [standard] | AuthKit — AuthComponents password visibility control |
| Auth — Log In | `label:Forgot password?` (`undersized-target`) | a button measures 122.3×20.0 pt, below the 44×44 minimum [standard] | AuthKit — LogInView |
| Auth — Verify email | `label:Resend code` (`undersized-target`) | a button measures 89.3×20.0 pt, below the 44×44 minimum [standard] | AuthKit — VerifyEmailView |
| Auth — Verify email | `textField@0.0.0.0.0.0.1.0.0.0.0.2.2.0` (`unlabelled-control`) | an enabled textField at (201, 320, 1×24) has no label, value or placeholder, and nothing underneath it does either — VoiceOver announces nothing [standard] / an enabled textField at (201, 688, 1×71) has no label, value or placeholder, and nothing underneath it does either — VoiceOver announces nothing [ax5] | AuthKit — AuthComponents verification code input |
| Auth — Welcome | `label:Already have an account? Log in` (`undersized-target`) | a button measures 221.0×20.0 pt, below the 44×44 minimum [standard] | AuthKit — WelcomeView |
| Auth — Welcome | `label:Continue browsing without creating an account` (`undersized-target`) | a button measures 164.7×20.0 pt, below the 44×44 minimum [standard] | AuthKit — WelcomeView |
| Auth — Welcome with pending verification | `label:Already have an account? Log in` (`undersized-target`) | a button measures 221.0×20.0 pt, below the 44×44 minimum | AuthKit — WelcomeView |
| Auth — Welcome with pending verification | `label:Continue browsing without creating an account` (`undersized-target`) | a button measures 164.7×20.0 pt, below the 44×44 minimum | AuthKit — WelcomeView |
| Auth — Welcome with pending verification | `label:Dismiss the email verification reminder` (`undersized-target`) | a button measures 49.7×17.7 pt, below the 44×44 minimum | AuthKit — WelcomeView verification reminder |
| Auth — Welcome with pending verification | `label:Verify your email` (`undersized-target`) | a button measures 114.0×20.0 pt, below the 44×44 minimum | AuthKit — WelcomeView verification reminder |
| Notifications — inbox with Load More | `label:Streak milestone. Three days in a row.. 2 mos ago` (`focus-order-inversion`) | Accessibility traversal visits staticText label:Three days in a row. at (72, 288, 120×18) before staticText label:2 mos ago in "Streak milestone. Three days in a row.. 2 mos ago" at (326, 264, 60×16), which is entirely above it [standard] / Accessibility traversal visits staticText label:Three days in a row. at (72, 496, 135×116) before staticText label:2 mos ago in "Streak milestone. Three days in a row.. 2 mos ago" at (243, 428, 143×58), which is entirely above it [ax5] | NotificationsFeature — NotificationInboxView and its notification rows |
| Notifications — inbox with Load More | `label:Unread. Badge earned. You finished your first chapter.. 2 mos ago` (`focus-order-inversion`) | Accessibility traversal visits staticText label:You finished your first chapter. at (72, 220, 185×18) before staticText label:2 mos ago in "Unread. Badge earned. You finished your first chapter.. 2 mos ago" at (326, 196, 60×16), which is entirely above it [standard] / Accessibility traversal visits staticText label:You finished your first chapter. at (72, 288, 128×116) before staticText label:2 mos ago in "Unread. Badge earned. You finished your first chapter.. 2 mos ago" at (243, 219, 143×58), which is entirely above it [ax5] | NotificationsFeature — NotificationInboxView and its notification rows |
| Notifications — not-yet-synced notice with Retry | `label:Daily reading reminder on` (`focus-order-inversion`) | Accessibility traversal visits switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.17.1.0.0.0.1 at (309, 616, 63×28) before image id:book.fill at (32, 620, 24×19), which is entirely to the left of it [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `label:Email notifications on` (`focus-order-inversion`) | Accessibility traversal visits switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.12.1.0.0.0.1 at (309, 498, 63×28) before image id:envelope.fill at (31, 503, 26×18), which is entirely to the left of it | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `label:Push notifications on` (`focus-order-inversion`) | Accessibility traversal visits switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.11.1.0.0.0.1 at (309, 399, 63×28) before image id:bell.fill at (34, 402, 20×22), which is entirely to the left of it [standard] / Accessibility traversal visits switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.8.1.0.0.0.1 at (309, 450, 63×28) before image id:bell.fill at (47, 373, 39×43), which is entirely above it [ax5] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `label:Review reminders on this device on` (`focus-order-inversion`) | Accessibility traversal visits staticText label:On this device only at (32, 842, 108×16) before switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.22.1.0.0.0.3 at (309, 812, 63×28), which is entirely above it [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `label:Streak reminder on` (`focus-order-inversion`) | Accessibility traversal visits switch switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.20.1.0.0.0.1 at (309, 738, 63×28) before image id:flame.fill at (35, 740, 18×23), which is entirely to the left of it [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `label:Time Picker` (`undersized-target`) | a button measures 86.3×38.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.11.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.12.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.17.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.20.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.22.1.0.0.0.3` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [standard] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.8.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [ax5] | NotificationsFeature — NotificationSettingsView |
| Notifications — not-yet-synced notice with Retry | `switch@0.0.0.0.0.0.0.0.0.0.0.0.1.0.0.0.0.9.1.0.0.0.1` (`undersized-target`) | a switch measures 63.0×28.0 pt, below the 44×44 minimum [ax5] | NotificationsFeature — NotificationSettingsView |
| Paywall | `label:Privacy Policy` (`undersized-target`) | a button measures 80.7×16.3 pt, below the 44×44 minimum [standard] | W7-SCREENSHOTS-EULA — PaywallView footer links |
| Paywall | `label:Terms of Service` (`undersized-target`) | a button measures 97.3×16.3 pt, below the 44×44 minimum [standard] | W7-SCREENSHOTS-EULA — PaywallView footer links |
| Settings | `label:Dark` (`undersized-target`) | a button measures 113.0×32.0 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView+AppearanceSection |
| Settings | `label:Depth, Default reading depth` (`undersized-target`) | a button measures 338.0×38.3 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView |
| Settings | `label:Light` (`undersized-target`) | a button measures 113.0×32.0 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView+AppearanceSection |
| Settings | `label:Reader Theme, Reader visual theme` (`undersized-target`) | a button measures 338.0×38.3 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView |
| Settings | `label:System in "App appearance"` (`undersized-target`) | a button measures 112.0×32.0 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView+AppearanceSection |
| Settings | `label:Tone, Teaching tone` (`undersized-target`) | a button measures 338.0×38.3 pt, below the 44×44 minimum [standard] | SettingsFeature — SettingsView |
| Social — pairing consent and Code of Conduct | `label:Decline` (`undersized-target`) | a button measures 57.0×22.3 pt, below the 44×44 minimum [standard] | SocialFeature — PairingConsentView |

**Fixed, and out of the ledger (W3-READER-LOOP, NL-codex-reconcile-14).** The
reader's depth and tone chips measured 110.0×36.0 pt and were routed on all
three reader surfaces (18 rows). They now take `ReaderToolbar.chipMinHeight`,
44 pt, which `ReaderLoopSurfaceMountingTests` pins, and their rows are gone: a
routed row that stops reproducing fails the matrix, so the matrix is what says
they are fixed. `scripts/accessibility-matrix.sh` at `bd5ff4a` (one defaults
run, 47 tests, 0 failures) certified `AccessibilityReadingMatrixTests` with 3
routed defects — the `Table of Contents` chip on each reader surface, still
32.3 pt — and the 6 selection groups unchanged. The run table below records an
earlier revision and is not restated here.

**Observed but not filed:** three `ToolbarItem`s measure 36 pt tall — Home's
notification bell (39.3×36.0), the reader's `Close reader` (64.3×36.0) and the
review session's `Close review session` (67.0×36.0). They are excluded from the
touch-target rule because a navigation-bar item's height is UIKit's and no
feature code sets it; the system `BackButton` alongside them measures exactly
44×44. Recorded here rather than dropped, so the exemption is visible.

---

## Wave 7 matrix coverage

The Wave 7 matrix certified the clean product revision `bed599d4d44833d5526a8f954f6154f8f137ab4f`.
Any later product change voids a certificate for the earlier revision.

| Mode | Exit | Runs emitted | Certificate blocks | Tests passed / failed / skipped per run |
|---|---:|---:|---:|---|
| `--repeat 3` | 0 | 3/3 | 27 | 52 / 0 / 0, 52 / 0 / 0, 52 / 0 / 0 |
| `--reduced` | 0 | 1/1 | 9 | 52 / 0 / 0 |

| Matrix class | Surfaces measured in all four runs | Emitted verdict |
|---|---|---|
| `AccessibilityAccountMatrixTests` | Settings, Paywall, Profile, Social — pairing consent and Code of Conduct | `CERTIFIED_WITH_ROUTED_DEFECTS` |
| `AccessibilityAudioMatrixTests` | Audio — reader transport, Audio — Now Playing, Audio — sleep timer, Audio — playback speed | `CERTIFIED` |
| `AccessibilityCatalogMatrixTests` | Discover — Home, Discover — Library catalog, Book Detail, Ask | `CERTIFIED_WITH_ROUTED_DEFECTS` |
| `AccessibilityFirstRunMatrixTests` | Onboarding — first screen, Onboarding — Terms and Code of Conduct agreement, Onboarding — interests step with Back | `CERTIFIED` |
| `AccessibilityNotificationsMatrixTests` | Notifications — inbox with Load More, Notifications — not-yet-synced notice with Retry | `CERTIFIED_WITH_ROUTED_DEFECTS` |
| `AccessibilityReadingMatrixTests` | Reader — scroll mode, Reader — paginated mode | `CERTIFIED` |
| `AccessibilityReviewMatrixTests` | Review — hub, Review — question face, Review — revealed face | `CERTIFIED` |
| `AccessibilitySignedOutMatrixTests` | Auth — Welcome, Auth — Log In | `CERTIFIED_WITH_ROUTED_DEFECTS` |
| `AccessibilityVerifyMatrixTests` | Auth — Welcome with pending verification, Auth — Verify email | `CERTIFIED_WITH_ROUTED_DEFECTS` |

The emitted Wave 7 evidence recorded these exclusions.

- **Auth — Reauth** — no hermetic launch seam puts the session into .reauthRequired (ReauthView); the seams live in ChapterFlow/TestSupport, read-only for this package. W9 checklist
- **Auth — local auth degraded** — no hermetic launch seam produces LocalAuthDegradedView (CF_SESSION_DAMAGED_ACCOUNT_STORE drives the account-store recovery, not this screen); the seams live in ChapterFlow/TestSupport, read-only for this package. W9 checklist
- **Auth — provider-button line** — the hermetic configuration has no hosted UI, so Welcome and Log In draw no provider button by design (SignInFlowTests.testWelcomeOffersNoFederatedProviderUnderHermeticConfig); it needs a build with the Cognito hosted-UI values (wave-8 owner checklist). W9 checklist
- **Engagement — scenario consent and Code of Conduct steps** — reached only from a chapter's end (Reflect → Apply this chapter → submit a scenario); this matrix reaches the chapter end only by paging, which does not reach it at AX5 (AX-02-F4), so the steps cannot be captured at both type sizes here. W9 checklist
- **Notifications — Announcement pushes switch** — the switch measured 63×28 pt at standard and AX5 sizes. The focus-order rule reported the switch before the megaphone image, which is visually to the left at standard and above at AX5. NotificationSettingsView owns the control. W9 checks hit region and VoiceOver focus order at both sizes.
- **Notifications — settings with Announcement pushes** — the full scrolled form varied its unrelated AX5 switch keys across repeated captures. W9 checks focus order and reachability across the whole preferences form.
- **Quiz — answered** — reached only through the chapter-end CTA — the chapter end was not reached by paging: 6 forward turns (ceiling 50, stopped after 6 with no change), each swiped on the reading column at (0, 141, 402×733) and given 8 s to commit. The reader reports page 1 of 5 and "4 percent read". ChapterEndCTA is gated on readPercent ≥ 0.85 (ReaderModel.quizCTAThreshold), so the chapter-end surface and every surface behind it were not reachable on this pass. This is the bounded observation, not a diagnosis — see AX-02-F4
- **Quiz — server-graded result** — reached only through the chapter-end CTA — the chapter end was not reached by paging: 6 forward turns (ceiling 50, stopped after 6 with no change), each swiped on the reading column at (0, 141, 402×733) and given 8 s to commit. The reader reports page 1 of 5 and "4 percent read". ChapterEndCTA is gated on readPercent ≥ 0.85 (ReaderModel.quizCTAThreshold), so the chapter-end surface and every surface behind it were not reachable on this pass. This is the bounded observation, not a diagnosis — see AX-02-F4
- **Quiz — unanswered** — reached only through the chapter-end CTA — the chapter end was not reached by paging: 6 forward turns (ceiling 50, stopped after 6 with no change), each swiped on the reading column at (0, 141, 402×733) and given 8 s to commit. The reader reports page 1 of 5 and "4 percent read". ChapterEndCTA is gated on readPercent ≥ 0.85 (ReaderModel.quizCTAThreshold), so the chapter-end surface and every surface behind it were not reachable on this pass. This is the bounded observation, not a diagnosis — see AX-02-F4
- **Reader — chapter end** — the chapter end was not reached by paging: 6 forward turns (ceiling 50, stopped after 6 with no change), each swiped on the reading column at (0, 141, 402×733) and given 8 s to commit. The reader reports page 1 of 5 and "4 percent read". ChapterEndCTA is gated on readPercent ≥ 0.85 (ReaderModel.quizCTAThreshold), so the chapter-end surface and every surface behind it were not reachable on this pass. This is the bounded observation, not a diagnosis — see AX-02-F4

The table below records the audit paths declared in source.

<!-- BEGIN SURFACES: every certify and recordNotCertified call in the matrix source -->
| Surface | Matrix class | Source outcome |
|---|---|---|
| `Paywall` | `AccessibilityAccountMatrixTests` | certified |
| `Profile` | `AccessibilityAccountMatrixTests` | certified |
| `Settings` | `AccessibilityAccountMatrixTests` | certified |
| `Social — pairing consent and Code of Conduct` | `AccessibilityAccountMatrixTests` | certified |
| `Audio — Now Playing` | `AccessibilityAudioMatrixTests` | certified |
| `Audio — playback speed` | `AccessibilityAudioMatrixTests` | certified |
| `Audio — reader transport` | `AccessibilityAudioMatrixTests` | certified |
| `Audio — sleep timer` | `AccessibilityAudioMatrixTests` | certified |
| `Ask` | `AccessibilityCatalogMatrixTests` | certified or recorded not certified |
| `Book Detail` | `AccessibilityCatalogMatrixTests` | certified |
| `Discover — Home` | `AccessibilityCatalogMatrixTests` | certified |
| `Discover — Library catalog` | `AccessibilityCatalogMatrixTests` | certified |
| `Engagement — scenario consent and Code of Conduct steps` | `AccessibilityFirstRunMatrixTests` | not certified |
| `Onboarding — Terms and Code of Conduct agreement` | `AccessibilityFirstRunMatrixTests` | certified |
| `Onboarding — first screen` | `AccessibilityFirstRunMatrixTests` | certified |
| `Onboarding — interests step with Back` | `AccessibilityFirstRunMatrixTests` | certified |
| `Notifications — Announcement pushes switch` | `AccessibilityNotificationsMatrixTests` | not certified |
| `Notifications — inbox with Load More` | `AccessibilityNotificationsMatrixTests` | certified |
| `Notifications — not-yet-synced notice with Retry` | `AccessibilityNotificationsMatrixTests` | certified |
| `Notifications — settings with Announcement pushes` | `AccessibilityNotificationsMatrixTests` | not certified |
| `Quiz — answered` | `AccessibilityReadingMatrixTests` | certified or recorded not certified |
| `Quiz — server-graded result` | `AccessibilityReadingMatrixTests` | certified or recorded not certified |
| `Quiz — unanswered` | `AccessibilityReadingMatrixTests` | certified or recorded not certified |
| `Reader — chapter end` | `AccessibilityReadingMatrixTests` | certified or recorded not certified |
| `Reader — paginated mode` | `AccessibilityReadingMatrixTests` | certified |
| `Reader — scroll mode` | `AccessibilityReadingMatrixTests` | certified |
| `Review — hub` | `AccessibilityReviewMatrixTests` | certified |
| `Review — question face` | `AccessibilityReviewMatrixTests` | certified |
| `Review — revealed face` | `AccessibilityReviewMatrixTests` | certified |
| `Auth — Log In` | `AccessibilitySignedOutMatrixTests` | certified |
| `Auth — Welcome` | `AccessibilitySignedOutMatrixTests` | certified |
| `Auth — provider-button line` | `AccessibilitySignedOutMatrixTests` | not certified |
| `Auth — Reauth` | `AccessibilityVerifyMatrixTests` | not certified |
| `Auth — Verify email` | `AccessibilityVerifyMatrixTests` | certified |
| `Auth — Welcome with pending verification` | `AccessibilityVerifyMatrixTests` | certified |
| `Auth — local auth degraded` | `AccessibilityVerifyMatrixTests` | not certified |
<!-- END SURFACES -->

### W9 device checklist

- On Home, the Library catalog and the Review hub, run **Refresh** from
  VoiceOver's Actions rotor and Switch Control. Confirm each uses the same
  refresh behaviour as pulling. Check the other thirteen pull sites listed
  in the worklist and record the available equivalent or the blocker.
- Hear the sign-in error, queued change, capture receipt, purchase success,
  nudge confirmation and milestones once each. Confirm a sign-in error stays
  visible under VoiceOver until **Dismiss** or replacement.
- Hear reflection feedback arriving once, then hear an interrupted stream
  once. Confirm completion adds no announcement and **Try again** activates
  the retry under Voice Control.
- Measure Reauth, degraded local auth and the provider buttons with the
  corresponding signed-device state. Measure the scenario consent and
  Conduct steps after reaching the chapter-end scenario entry.
- At AX5, page to the reader's chapter end and check the chapter-end control
  and the unanswered, answered and server-graded quiz states it opens.
- On Notification Settings at standard and AX5 sizes, measure the
  **Announcement pushes** switch against the 44×44 pt minimum and check its
  focus order with VoiceOver. With Switch Control, traverse the full form from
  the first row to the footer.

## Result at the certified revision

This section records the earlier certificate and its protocol evidence.

Certified at **`cceb4f21ccdc0373f6794f88a7ab26c30ba86111`** — the revision all
four certificates name, with no `-dirty` suffix on any of them. Both passes ran
on a clean tree after that commit existed; nothing below is carried forward from
an earlier revision, and nothing below was measured with this file mid-edit.

**What this section does not claim.** The commit that carries this section is a
later one, because a results section can only be committed after the runs it
reports, and a documentation commit cannot certify itself without a further
commit to report that — which does not terminate. So the certified revision is
`cceb4f2` and the page says so instead of implying its own sha was certified.
The documentation commit that first recorded these runs changed only this
page relative to `cceb4f2`. **The matrix lane reads no documentation** — not the app, not the test bundle, not
`scripts/accessibility-matrix.sh`, not `scripts/lib/lane-guards.sh`, not the
inventory. The lanes that *do* read this file —
`scripts/tests/test_ci_accessibility_lane.py`, `scripts/design-lint.sh` and
`git diff --check` — were re-run after this commit existed, on a clean tree, and
that is stated with them below.

Measured on `iPhone 17 Pro / iOS 26.5`, `-parallel-testing-enabled NO`,
`-test-timeouts-enabled YES`, on a machine also running other packages' builds
(see the aborted protocol below, which is what that contention looks like when
it wins).

Every certificate at this revision carries
`worklist: accessibility custom-action inventory: in sync (28 rows, 33 sites;
derived by 11 patterns over 8 roots — places that declare a mechanism, not
actions and not surfaces)`: the gate over the actions no rule can see ran, on
this revision, before the build, and the line states its own bound rather than
leaving a reader to infer that "in sync" means "for every action the app
offers". Both numbers, because they are two different things and one word for
both is how a certificate once came to say "12 sites" over a source holding 17
of them: 28 is the length of the record, `(file, mechanism)` pairs, and 33 is
how many places the hand-verifier below has to visit. **Sixteen of those 33 were
added at `bb6a9ec`** — the commit that widened the derivation and is the only
one that has touched the inventory since
(`git log -- scripts/accessibility-custom-actions-inventory.txt`); `109dcb9`,
which this page named until now, is the documentation commit that reported it
and changed no row. **None of the sixteen has been hand-verified**, three of
them sit on certified surfaces, and that is unchanged by this revision — see
"The worklist, at the certified revision". The certified revision adds no row
and removes none; it changes what the page says about the gate, not what the
gate sees.

Every certificate also carries the whole bounded set —
`bounds: worklist 300s, simctl 120s (every call), boot 300s, build 2400s,
run 3600s`, followed by the sentence naming what is deliberately not bounded —
and the run and certificate tally the lane prints at the end —
`3/3 run(s), 9 certificate(s), exit 0` for the stability pass and
`1/1 run(s), 3 certificate(s), exit 0` for the reduced one. Those two lines are
the assertion, not a summary: a lane that ran fewer times than it was asked, or
emitted fewer certificates than runs × certifying classes, fails there.

| Test | Surfaces | Verdict | Routed | Selection groups | Not certified |
|---|---|---|---|---|---|
| `AccessibilityCatalogMatrixTests` | Discover — Home, Discover — Library catalog, Book Detail, Ask | `CERTIFIED_WITH_ROUTED_DEFECTS` | 20 | 1 (the catalog filter chips) | 0 in all four runs — Ask presented every time here (AX-02-F5, whose ledger is where the count for this revision is stated, did not fire) |
| `AccessibilityReadingMatrixTests` | Reader — scroll mode, Reader — paginated mode, Reader — chapter end, Quiz — unanswered, Quiz — answered | `CERTIFIED_WITH_ROUTED_DEFECTS` | 21 | 6 (the reader's depth and tone chips, on each of the three reader surfaces) | 4 — the chapter-end and quiz surfaces at AX5 (AX-02-F4) and the graded result (AX-02-F6) |
| `AccessibilityReviewMatrixTests` | Review — hub, Review — question face, Review — revealed face | `CERTIFIED` | 0 | 0 — none declared for these surfaces | 0 |
| `AccessibilityAudioMatrixTests` | audio controls | skipped, naming AX-02-F2 (at `47eb0fb`: the deferred reader-cover wiring); `CERTIFIED` on the wave-1 integration wiring tree, a `-dirty` run (see below) | 0 on that run | 0 — none declared for these surfaces | 0 on that run |
| `AccessibilityRuleSelfTests` | the ten rules | 32 tests, all passing | — | — | — |
| `AccessibilityExactnessSelfTests` | keys, the AX5 check, the ledger guards | 11 tests, all passing | — | — | — |

`scripts/accessibility-matrix.sh --repeat 3` exited `PASSED` on all three
consecutive runs, each emitting all 3 certificates and executing 47 tests with
1 skipped (`AccessibilityAudioMatrixTests`, naming AX-02-F2) and 0 failures
(196.7 s, 199.3 s, 195.9 s; 12 min 16 s wall including one cold build), with
identical verdicts, identical routed-defect counts, identical `selectionGroups`
lines, identical `worklist` lines and identical `bounds` lines. The `--reduced`
run then made four (187.5 s; 4 min 50 s wall), also 47 tests with 1 skipped and
0 failures. Both invocations ended on their own post-condition line:
`3/3 run(s), 9 certificate(s), exit 0` and `1/1 run(s), 3 certificate(s),
exit 0`. No run restarted its test runner.

**Re-run at `47eb0fb` (W1-AUDIO-DOWNLOADS; defaults only, one run — not the
stability or reduced passes above).** `scripts/accessibility-matrix.sh` on a
clean tree at `47eb0fb` executed 47 tests with 1 skipped
(`AccessibilityAudioMatrixTests`, now naming the remaining reason under
AX-02-F2: the reader cover does not yet receive the audio player) and 0
failures, and ended `1/1 run(s), 3 certificate(s), exit 0`. The three
certifying classes kept their verdicts and routed-defect counts (catalog 20,
reading 21 with 4 not certified, review 0). The commit after `47eb0fb` changes
this page only.

**Re-run on the wave-1 integration wiring tree (CL-021; defaults only, one run —
an observation, not a certified revision).** `scripts/accessibility-matrix.sh`
on iPhone 17 Pro / iOS 26.5, run on the integration head `72294e5` with the
wiring commit's code, flag and lane changes applied (its doc-comment edits and
this page came after the run), so every certificate reads `72294e547faa724a415cd7ec5d4ca36a61135a9f-dirty` and,
per "Re-running and re-binding", certifies no revision. It executed 47 tests
with 0 skipped and 0 failures and ended `1/1 run(s), 4 certificate(s), exit 0`,
with the worklist line `in sync (25 rows, 29 sites; …)`.
`AccessibilityAudioMatrixTests` read `CERTIFIED`, 0 routed defects,
0 not certified, surfaces `Audio — reader transport, Audio — Now Playing,
Audio — sleep timer, Audio — playback speed`. The three other certifying classes
kept their verdicts and routed-defect counts (catalog 20, reading 21 with 4 not
certified, review 0). Binding the audio row to a revision takes a clean run on
the commit that carries this paragraph or a later one.

The two abuse cases, re-run at this revision, still refuse before anything is
built: `--repeat` → exit 2 in 0 s, `--repeat --reduced` → exit 2 in 0 s,
`--repeat 0` → exit 2, and `CF_AX_SIMCTL_TIMEOUT=0` → exit 2, which is the new
bound refusing to be made unfireable.

The lanes around it, at `cceb4f2`:
`scripts/accessibility-custom-actions.sh` exit 0 (and `--updat` exit 2, the
typo that used to read as a regenerated inventory);
`scripts/tests/test_ci_accessibility_lane.py` 45 tests OK;
`swiftlint lint --strict --no-cache` 0 violations, 0 serious in **1027 files**
(the count is here because a lint over zero files is a vacuous pass);
`scripts/design-lint.sh` exit 0; `xcodebuild build` `** BUILD SUCCEEDED **`,
exit 0 (45 s against warm derived data); `git diff --check` clean; working tree
clean. `swift test` on an annotated package is **not reported**, because this
revision annotates no Swift package: a lane run over nothing is a vacuous pass
and is refused here rather than counted.

**The three lanes that read this file were re-run after the commit that carries
this section**, on a clean tree, because a documentation change is a real input
to them even though it is not one to the matrix:
`scripts/tests/test_ci_accessibility_lane.py` 45 tests OK,
`scripts/design-lint.sh` exit 0, `git diff --check` clean, `git status` empty.
Those three are the whole set of lanes whose result this commit could change.

**AX-02-F5 did not reproduce at this revision:** the Ask sheet presented its
content within the bounded 20 s in all three default runs and in the `--reduced`
run, and every catalog certificate reads `notCertified: 0`. **The count is
stated in the AX-02-F5 ledger and nowhere else** — including not here, because
this is the section that used to restate it and the two copies disagreed. A race
that did not fire is not a race that was fixed: `BookDetailView.swift:126-129`
is untouched, and the finding keeps its row.

**One aborted protocol, at `affcfe7`, kept here because a lane that reports its
aborts only when it has none is not reporting them.** Before the runs above, the
same two invocations were run on `affcfe7` and the `--repeat 3` pass failed:
each of the three runs restarted its test runner three times — `Restarting after
unexpected exit, crash, or test timeout`, no assertion failure — and each
emitted 1 certificate instead of 3, so the script failed each run with `expected
3 certificates, got 1` and the pass with `FATAL: 3 certificates emitted, 9
expected`, exit 65. Load average on that machine was **49** with another
package's `xcodebuild` running. The `--reduced` attempt minutes later completed
(`1/1 run(s), 3 certificate(s), exit 0`) but by then this file was mid-edit, so
its certificate reads `affcfe73d3b2c4b15bd2cf0d54213f956a2bd45b-dirty`.

Neither of those is a result, and neither is in the ledger: an aborted protocol
produces no row, and a `-dirty` certificate certifies no revision. They are
reported because the alternative — running until a protocol comes out clean and
publishing only that one — is how a flaky number becomes a certified one. The
logs are kept under the lane output directory alongside the runs that did count.

Between `109dcb9` and the certified revision the diff is this document,
`scripts/accessibility-matrix.sh`, `scripts/lib/lane-guards.sh` and
`scripts/tests/test_ci_accessibility_lane.py`. **No app source, no test source
and no inventory row changed**, which is why the verdicts, routed-defect counts,
`selectionGroups` lines and `worklist` lines reproduce exactly.

### Reduce Motion, Reduce Transparency, Increase Contrast, Dark

`scripts/accessibility-matrix.sh --reduced` sets all four on the simulator and
the matrix **measured them on the device** before certifying:
`reduce_motion=true reduce_transparency=true increase_contrast=true dark=true`.
Every certified surface certifies identically under them, with the same routed
defects (20 / 21 / 0) and the same `selectionGroups` lines — so nothing is lost,
hidden, unlabelled or pushed off screen when a user turns them on. At the
certified revision the reduced run is identical to all three default runs on
every line a certificate carries, including `notCertified`. That is a weaker
observation than it looks and is stated as such: AX-02-F5 fired in neither mode
here, so this run distinguishes nothing about it. What separates the race from a
property of the settings is the ledger across revisions — it has fired with the
settings on and with them off, on unchanged source.

What that does and does not prove, exactly: it proves the surfaces survive the
settings. It does **not** prove that a particular spring collapses to a
cross-fade — XCUITest cannot observe an animation curve. That obligation is met
one layer down and is already enforced: `Motion.resolved(_:reduceMotion:)` and
its `SpecTokenConformanceTests`, `CFInlineStateView.animatesStateChanges`,
`CFSkeleton`, `CFProgressRing`, `CFCard`/`CFToast`'s `accessibilityReduceTransparency`
branches, and `OnboardingFlowView.stepAnimation`.

### Red proof — the matrix seen failing, then passing

The rules have a permanent red proof in `AccessibilityRuleSelfTests` (32 tests,
each rule against a tree that violates it), and the machinery around them has
one in `AccessibilityExactnessSelfTests` (11 tests: keys, the AX5-took-effect
check on two identical captures, the stale-row guard in both directions). What
those cannot show is the **lane** going red, so every lane-level enforcement path
has been deliberately broken and run. The certified surfaces are not clean, so
only one perturbation had to invent anything: a routed row was removed for the
second, a row for a defect the app does not have was added for the third, and
the first deleted two real lines of shipping source.

**Which revision each was measured at, because a red proof is evidence and
evidence has a provenance.** Perturbations **1-3** were measured at
`a55642a2f271defcb5b2c567c9e253e69bb2aa00` and are NOT re-run here: they need a
rebuilt app or test bundle, and nothing between that revision and this one
touches either — the diff is this document, the two scripts, the inventory, the
guards library and its tests. Perturbation **5**, the worklist gate, was
measured in full at `38e1709660a9271db78de0d8c08dd5efe24b2391`, the revision at
which that gate's counting changed. Perturbations **6-10** are new here and were
measured at `bb6a9ec8a792be2a923c85d2c87754f3a08e830b` — the lane's first two
failure modes, the tests that pin them, and the bound on the worklist claim.
Perturbations **11-13** are new at this revision and were measured here: the
lane's third failure mode (a liveness guarantee wider than its enforcement),
the tests that pin it against `109dcb9`, and the reason bounded output is
captured through a file. None of 5-13 needs a build, which is the point of
running the cheap enforcement first.

Each of 1-3's build is recorded relinking
`ChapterFlowUITests.xctest`/`ChapterFlow.app`, and each result is the one the
rebuilt bundle produced — see the trap below.

**1. A control that stops announcing its state fails the lane.** This is the
one the matrix could not see before `unannounced-selection` existed. Deleted the
two real lines that make the catalog's filter chips announce the current filter
— `.accessibilityAddTraits(isSelected ? .isSelected : [])` in
`LibraryView.categoryChip` and `.accessibilityAddTraits(model.showSavedOnly ? …)`
in `LibraryView.savedChip` — rebuilt, ran `AccessibilityCatalogMatrixTests`:

```
AccessibilityMatrixTests.swift:53: error: … testDiscoveryDetailAndAskAreCertified :
failed - 2 accessibility defect(s) on certified surfaces, none of them routed:

  - [Discover — Library catalog] unannounced-selection — group:the catalog filter chips: the catalog
    filter chips is 3 mutually exclusive controls (label:All, label:Saved in "ChapterFlow",
    label:Productivity in "ChapterFlow") and not one of them announces itself as selected, so
    VoiceOver reads the current choice exactly as it reads the ones the user did not choose.
    Owner: Packages/LibraryFeature — LibraryView category/saved chips [at standard type size]
  - [Discover — Library catalog] unannounced-selection — group:the catalog filter chips: … [at ax5 type size]

  revision: a55642a2f271defcb5b2c567c9e253e69bb2aa00-dirty
  selectionGroups: 1 (the catalog filter chips)
  verdict: NOT_CERTIFIED
  routedDefects: 22
```

**What that run also shows about the matrix before this rule**, stated as the
arithmetic it is rather than as a run that was made: `routedDefects: 22` is the
20 findings of the green catalog run plus exactly these two. Every other rule
produced, on the perturbed source, precisely what it produces on the clean tree
— because none of them reads the selected trait, and a chip that lost it is
identical in the tree to a chip that is merely not the current choice. Without
`unannounced-selection` this run would have had 20 routed findings and nothing
unrouted, which is `CERTIFIED_WITH_ROUTED_DEFECTS`: green, over a catalog whose
filter no longer tells a VoiceOver user what it is set to.

**2. An unrouted defect fails the lane.** Removed the ledger row for the Deep
Work card's save control (`AccessibilityLedger.bookCardSaveControl`), rebuilt,
ran `AccessibilityCatalogMatrixTests`:

```
AccessibilityMatrixTests.swift:53: error: … testDiscoveryDetailAndAskAreCertified :
failed - 4 accessibility defect(s) on certified surfaces, none of them routed:

  - [Discover — Home] undersized-target — id:bookmark in "Deep Work, by Cal Newport": a button measures 11.3×18.0 pt, below the 44×44 minimum [at standard type size]
  - [Discover — Library catalog] undersized-target — id:bookmark in "Deep Work, by Cal Newport": … [at standard type size]
  - [Discover — Home] undersized-target — id:bookmark in "Deep Work, by Cal Newport": a button measures 35.0×55.7 pt … [at ax5 type size]
  - [Discover — Library catalog] undersized-target — id:bookmark in "Deep Work, by Cal Newport": … [at ax5 type size]

  revision: a55642a2f271defcb5b2c567c9e253e69bb2aa00-dirty
  selectionGroups: 1 (the catalog filter chips)
  verdict: NOT_CERTIFIED
```

Note what this also proves: **before** the keys were made unique, one row
covered both cards, so removing "the Deep Work row" would not have been possible
— there was no such row, and a second defective card was invisible.

**3. A row that no longer reproduces fails the lane.** Restored that row, added
a fabricated one (`Book Detail | undersized-target | label:A control this app
does not have`), rebuilt, ran the same class:

```
AccessibilityMatrixTests.swift:53: error: … testDiscoveryDetailAndAskAreCertified :
failed - Stale routing ledger row: Book Detail|undersized-target|label:A control this app does not have
owned by RED PROOF — a fabricated row, reverted immediately after

The matrix certified Book Detail and did not reproduce this defect. Remove the row —
a ledger that outlives its defect makes the certificate claim damage the app no longer has.

  revision: a55642a2f271defcb5b2c567c9e253e69bb2aa00-dirty
```

**4. Green again.** All perturbations reverted, the four lane runs reported at
the top of this section are that green: `PASSED`,
`revision: cceb4f21ccdc0373f6794f88a7ab26c30ba86111` with no `-dirty` suffix on
any of the four, `CERTIFIED_WITH_ROUTED_DEFECTS` / `CERTIFIED`,
`routedDefects: 20 / 21 / 0`, `worklist: … in sync (28 rows, 33 sites; …)`, and
the post-condition lines `3/3 run(s), 9 certificate(s), exit 0` and
`1/1 run(s), 3 certificate(s), exit 0`.

**5. A worklist that stopped describing the source fails the lane.** Measured at
`38e1709`. This is the enforcement that replaced the compensating control
this matrix used to claim for custom actions and never had — and note what it
does *not* do: it does not measure an action, because no rule over a capture
can. Five perturbations, each reverted immediately after.

*A second site on a line that already had one.* This is the case the gate was
counting wrong until this revision, so it is shown twice: once against the
line-counting gate as it stood at `a103671` and once against the gate as it
stands now. Chained a destructive second `.contextMenu` onto
`LibraryView.swift:305`, the line that already carries one:

The old gate has to be run from `scripts/` — it derives the repo root from its
own path — so it was restored as `scripts/.probe-old-gate.sh` and deleted after:

```
$ git show a103671:scripts/accessibility-custom-actions.sh > scripts/.probe-old-gate.sh
$ bash scripts/.probe-old-gate.sh
accessibility custom-action inventory: in sync (12 sites)          # exit 0

$ scripts/accessibility-custom-actions.sh
FAILED: the custom-action inventory no longer describes the source.
  committed, not in source:  …/LibraryView.swift context_menu 1
  in source, not committed:  …/LibraryView.swift context_menu 2    # exit 1
```

The green one is the finding: a `Button("Delete", role: .destructive)` reachable
only by long press, on a surface this matrix certifies, added with the worklist
unchanged and every certificate still reading `worklist: … in sync`. Drift of
either kind now stops `scripts/accessibility-matrix.sh` before it boots a
simulator or builds anything — re-measured at this revision by deleting the
sixteen `pull_to_refresh` rows from the committed inventory (exit 1, no
simulator, no build, inventory restored immediately):

```
FAILED: the custom-action inventory no longer describes the source.
  in source, not committed:  …/EngagementFeature/Badges/BadgesView.swift pull_to_refresh 1
  … 15 more
FATAL: the custom-action worklist does not describe the source, or its
       scan exceeded its 300s bound and was killed.
       The matrix will not certify against a stale hand-verification list.
       See <output-dir>/worklist.txt.                                   # exit 1
```

*The same, across two different mechanisms of one family.* Chained an extra
`.dropDestination(` onto `BookCardView.swift:81`'s `.draggable(` line — a
mechanism whose regex is an alternation, so this also proves the count is of
matches and not of alternatives:

```
$ bash scripts/.probe-old-gate.sh
accessibility custom-action inventory: in sync (12 sites)          # exit 0

$ scripts/accessibility-custom-actions.sh
  committed, not in source:  …/BookCardView.swift drag_and_drop 2
  in source, not committed:  …/BookCardView.swift drag_and_drop 3  # exit 1
```

*A site appears on its own line.* The case the old gate did catch, re-measured
against the new one so the whole of proof 5 came from one revision: a second
`.contextMenu` added below `LibraryView.swift:305`, `context_menu 1` → `2`,
exit 1.

*A site the worklist names is gone.* Source reverted; added
`…/BookDetailView.swift context_menu 1` to the inventory:

```
  committed, not in source:  …/BookDetailView.swift context_menu 1
```

A site MOVED between files is those two failures at once, which is why the
record is keyed on the path and not only on a count.

*The scan stops measuring.* Pointed one scan root at a path that does not exist:

```
FATAL: scan root Packages/QuizFeature/SourcesMoved does not exist — the gate cannot measure.
```

exit 2 — not the vacuous "in sync" that a scan matching nothing against an
inventory of nothing would otherwise report. The gate now also refuses the case
where every root is intact and the scan still matches nothing:
`FATAL: the scan matched no custom-action site anywhere in 8 roots … Refusing to
report a vacuous 'in sync'`, proved on a synthetic tree by
`test_a_tree_with_no_site_at_all_is_refused_not_reported_in_sync`.

**6. The lane seen hanging, then failing.** Measured at `bb6a9ec`, both
halves. Against the parser as it stood at `5f1e9ab`:

```
$ perl -e 'alarm 25; exec @ARGV' bash scripts/accessibility-matrix.sh --repeat
# exit=142 (SIGALRM), elapsed 25s, 0 bytes of output
$ ps -o %cpu,stat -p <pid>          # while it ran
  99.6 RN
```

No output, no exit, one core busy — for as long as anyone waits. The same
argument now:

```
$ scripts/accessibility-matrix.sh --repeat
FATAL: --repeat needs a count, e.g. --repeat 3.
# exit=2, elapsed 0s
```

**7. The lane seen exiting 0 having certified nothing.** Also `5f1e9ab`, and
this is the worse of the two because it is indistinguishable from a pass. The
value-omitted form consumes the next option as its count:

```
$ scripts/accessibility-matrix.sh --repeat --reduced
── accessibility custom-action inventory: in sync (12 rows, 17 sites)
── building for testing (log …/build-for-testing.log)
seq: invalid floating point argument: --reduced
EXIT=0
```

The worklist gate ran, a simulator booted, the whole app and test bundle built —
and then zero runs, zero certificates, exit 0, tree clean. The same argument
now, and every neighbouring abuse of it, refused in under a second and before
anything is built:

```
$ scripts/accessibility-matrix.sh --repeat --reduced
FATAL: --repeat needs a whole number, got '--reduced'.
       A lane asked for zero — or for an unparsable number of — runs
       certifies nothing. It must fail here rather than build, run no
       tests, emit no certificate and exit 0.
# exit=2, elapsed 0s      (likewise --repeat 0, --repeat -1, --repeat abc, --repeat=0)
```

**8. The tests that pin 6 and 7, seen red against the unfixed lane.** A guard
with a test that would pass without it is not a pin. `scripts/accessibility-matrix.sh`
was replaced with its `5f1e9ab` content and `test_ci_accessibility_lane.py`'s
argument tests were run against it — 5 tests, 9 failures, headed by:

```
AssertionError: `accessibility-matrix.sh --repeat` did not terminate within 90s.
A gate that hangs reports nothing; it must fail instead.
```

Reverted immediately after; the same tests are green on the lane as it stands,
together with the rest of the file (45 tests at this revision, 40 at `6a9d644`,
34 at `109dcb9`).
`bounded_run` is pinned the same way, by running it over a command that outlives
its bound (`bounded_run 2 probe sleep 600` → 124 in ~2 s) and over one that exits
143 on its own (→ 143, not 124, because the kill is recorded rather than
inferred).

**9. The bound on the worklist, seen green — which is the finding.** The claim
this page now makes is that the worklist lists the places that *declare* a
mechanism. To show what that does and does not cover, a fourth item was added
**inside** the `.contextMenu` already recorded at `LibraryView.swift:305` — a
`Button(role: .destructive)` labelled "Delete every saved book", reachable only
by long press, on a certified surface:

```
$ scripts/accessibility-custom-actions.sh
accessibility custom-action inventory: in sync (28 rows, 33 sites; derived by 11
patterns over 8 roots — places that declare a mechanism, not actions and not
surfaces)          # exit 0
```

Green, and correctly so: no new occurrence of any pattern exists. That is the
bound, demonstrated rather than asserted, and it is why the guarantee is worded
the way it is and why hand-check step 6 exists. Probe reverted immediately.

**10. The old derivation, seen missing sixteen places.** Widening the pattern
list at `bb6a9ec` and re-running the gate against the inventory the revision
before it committed:

```
$ scripts/accessibility-custom-actions.sh
FAILED: the custom-action inventory no longer describes the source.
  in source, not committed:  …/EngagementFeature/Reviews/ReviewsView.swift pull_to_refresh 1
  in source, not committed:  …/LibraryFeature/Views/HomeView.swift pull_to_refresh 1
  in source, not committed:  …/LibraryFeature/Views/LibraryView.swift pull_to_refresh 1
  … 13 more                                                         # exit 1
```

Sixteen `.refreshable` sites, three of them on certified surfaces, in a list the
previous revision of this page called complete. Nothing about the app changed to
produce them. This is the strongest available evidence for why an unstated bound
is a defect rather than a style point, and it is also a caution about the fix:
the widened list is still finite, so it is still bounded, and the bound is now
written down instead of discovered.

**11. The lane seen hanging on a wedged simulator, then failing.** The two fixes
above closed the argument-parsing hang, and the page then claimed the lane
"cannot hang" — with seven `xcrun simctl` calls still unbounded. CoreSimulator
was not wedged for real; `xcrun` was replaced on `PATH` by a stand-in that never
returns, which is what a wedged `CoreSimulatorService` looks like from inside
this script. Against `scripts/accessibility-matrix.sh` as it stood at `109dcb9`:

```
$ PATH=<stub-first> perl -e 'alarm 40; exec @ARGV' bash scripts/accessibility-matrix.sh
── accessibility custom-action inventory: in sync (28 rows, 33 sites; …)
# exit=142 (SIGALRM, killed from outside), elapsed 40s
```

The worklist line, then nothing: no verdict, no exit code, no certificate, and
"still running" for as long as anyone waits — failure mode (a), in the lane
whose previous finding was failure mode (a). It reproduces at `simctl ui` too
(stub answering `boot`/`bootstatus`, wedging on `ui`): exit 142 at 30 s, same
silence. The same stubs against the lane as it stands, with
`CF_AX_SIMCTL_TIMEOUT=5`:

```
$ … bash scripts/accessibility-matrix.sh                    # enumeration wedged
FATAL: simctl list devices exceeded its 5s bound and was killed.
FATAL: enumerating simulators failed, or exceeded its 5s bound.
# exit=2, elapsed 6s

$ CF_AX_SIMULATOR=<udid> …                                  # boot wedged
FATAL: simctl boot exceeded its 5s bound and was killed.
       CoreSimulator is not answering. …                    # exit=2, elapsed 6s

$ CF_AX_SIMULATOR=<udid> …                                  # spawn wedged
FATAL: simctl spawn defaults write ReduceMotionEnabled exceeded its 5s bound …
                                                            # exit=2, elapsed 6s
$ CF_AX_SIMULATOR=<udid> …                                  # ui wedged
FATAL: simctl ui increase_contrast disabled exceeded its 5s bound …
                                                            # exit=2, elapsed 6s
```

Four wedged call sites, four verdicts, four exit codes, in six seconds each.
Note the third and fourth: their bound fires inside a step whose own output is
sent to `/dev/null`, which is why the lane holds its stderr open separately on
fd 9 — otherwise the message that turns the hang into a failure would be
discarded with the noise.

**12. The tests that pin 11, seen red against `109dcb9`.**
`scripts/accessibility-matrix.sh`, `scripts/lib/lane-guards.sh` and this page
were replaced with their `109dcb9` content and the whole test file run against
them: **13 failures and 2 errors of 40**, naming every unbounded site:

```
FAIL: test_every_simctl_call_in_the_lane_runs_under_a_wall_clock (call='SIMULATOR="$(xcrun simctl list devices available -j |')
FAIL: … (call='xcrun simctl boot "$SIMULATOR" >/dev/null 2>&1')
FAIL: … (call='xcrun simctl spawn "$SIMULATOR" defaults write com.apple.Accessibility "$1" -int "$2"  >/dev/null 2>&1')
FAIL: … (call='xcrun simctl ui "$SIMULATOR" increase_contrast enabled >/dev/null 2>&1')      # and 3 more ui calls
FAIL: test_the_lane_bounds_every_simctl_verb_it_uses (verb='list' / 'boot' / 'spawn' / 'ui')
      AssertionError: 'ui' not found in {'bootstatus'} : simctl ui runs unbounded
FAIL: test_help_describes_the_bounds_it_actually_applies
FAIL: test_the_liveness_claim_is_stated_as_the_bounded_set_it_is
ERROR: test_an_unfireable_wall_clock_is_refused (variable='CF_AX_SIMCTL_TIMEOUT' / 'CF_AX_WORKLIST_TIMEOUT')
       subprocess.TimeoutExpired after 90 s — the old lane ignored the bound
       and started building instead of refusing it
```

`{'bootstatus'}` is the whole set of bounded `simctl` verbs at `109dcb9`, which
is the finding in one line. All three files restored immediately afterwards and
byte-compared against the copies taken before the revert.

**13. Why bounded output is captured through a file.** `bounded_run` kills the
process it started, not that process's descendants, and a surviving grandchild
holds every inherited file descriptor open — including a command-substitution
pipe. Measured by `test_capturing_bounded_run_through_a_pipe_outlives_the_bound`,
timing taken inside the shell so the harness's own pipe cannot confound it:

```
OUT="$(bounded_run 2 probe bash -c 'sleep 25; echo late')"   → status 124 after 25 s
bounded_run 2 probe bash -c 'sleep 25; echo late' >file      → status 124 after  2 s
```

Same bound, same 124, a factor of twelve in when it arrives — a capture that
outlives its own bound is a hang wearing a bound's clothes. Both the worklist
gate and simulator enumeration therefore redirect to a file and read it back,
and `test_bounded_run_output_is_never_captured_through_a_substitution` fails if
any lane script reintroduces `$(bounded_run …)`.

> **Trap, recorded because it cost a wrong result once.** In this derived-data
> tree a `test-without-building` run immediately after a `build-for-testing` was
> observed executing the *previous* test bundle: the first two runs with a row
> removed passed, and the same source rebuilt failed. Every red result above is
> therefore from a run whose build log shows the perturbed target relinked
> (`Ld …/ChapterFlowUITests.xctest/ChapterFlowUITests`, and `…/ChapterFlow.app`
> for the source perturbation in **1**) and whose failure text names the exact
> perturbation. Read a single post-build run with suspicion.

**14. The page's own arithmetic, seen red against the page as it stood.** These
are the only red proofs here that need no build, because what they check is this
document. All five were run against `affcfe7` — this file exactly as it was
before this revision — by restoring that content and running the new tests over
it. Five failures, one per guard:

- `test_no_prose_in_the_document_states_a_different_pattern_count` reported the
  number the page then put in front of the word (the one in the heading of this
  section's complaint) as not being in `{'11', 'eleven'}`, and named the gate's
  count in the message.
- `test_the_document_names_which_patterns_carry_the_worklist` — no such block
  existed, so nothing said which patterns find nothing.
- the three `IncidenceLedgerTests` — no AX-02-F5 ledger existed, so every
  measured count on the page was unguarded.

The duplicate guard was seen red in the other direction too, on the way to this
revision: with the ledger in place but the two old sentences still standing,
`test_an_incidence_is_stated_in_exactly_one_place` failed with a two-element
list naming each surviving copy — its line number and the exact words it held,
at what were then lines 877 (the verdict table's *Not certified* cell) and 923
(the results section) — against an expected empty list. That is precisely the
state the round-4 page shipped in, and precisely the thing no reader is now
required to notice.

**Every failure above is described rather than pasted, and that is a property of
the guards, not squeamishness.** Both match **anywhere in the file, fenced code
included**, so a verbatim paste of either failure would re-introduce the exact
text it objects to and turn the page red. The alternative — exempting fenced
blocks — would leave a hole precisely where certificate output gets quoted,
which is where these numbers live. The cost is that this one section paraphrases
its own evidence; the two commands that reproduce it are
`git show affcfe7:docs/ACCESSIBILITY-MATRIX.md > docs/ACCESSIBILITY-MATRIX.md`
and `python3 -m unittest scripts.tests.test_ci_accessibility_lane`, followed by
restoring the file.

### The graded quiz result

`QuizView`'s sticky control is one button with four identities
(`QuizView.primaryAction`). The matrix waits **20 s for the only one that can
produce a grade** — an enabled `Submit Quiz` — and records what it settled on
instead when that never arrives. On this lane it settles on `Refresh quiz from
the server`, for the reason measured and routed as **AX-02-F6**: the hermetic
stub's session carries no `attemptNumber`, `status` or `nextAttemptNumber`. It
is not asserted away, it is not silently skipped, and it is no longer blamed on
connectivity the lane never measured.

That paragraph describes the run at `cceb4f2`, and it is left as it was
measured. The cause it names is **closed at `c936214`** — `CFStubRoutes.quiz`
now carries the deployed session's `attemptNumber`, `status` and
`nextAttemptNumber`, and the journey that could never get past the submit runs
end to end. What that does **not** do is certify the surface: the sentence
above states what a matrix run settled on, and only another matrix run can
replace it.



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

Read the last line the script prints as well — `N/N run(s), M certificate(s),
exit 0`. It is the lane asserting its own post-condition, and it is the line
that distinguishes a pass from a run that never happened. If the lane exceeds a
wall clock it says so and fails; if it is handed a run count it cannot use it
refuses before building anything. Neither of those is a hang.

Stated exactly, because the previous revision of this page stated it too widely:
**every step of this lane that can block on CoreSimulator, on Xcode or on a scan
of the source runs under a wall clock that kills it** — the five bounds in the
table near the top of this page, which is the whole list, printed in every
certificate. The steps outside that list are local `git`, `date`, `mkdir`,
`python3` over an already-captured string, and `grep`/`awk` over a log already on
disk; they are not bounded, and none of them waits on anything. If you want the
guarantee as one sentence, that is the sentence — not "it cannot hang".
