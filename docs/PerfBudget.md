# ChapterFlow iOS — Performance Budget

> Established by P10.4 (performance pass). Update whenever a measured regression is accepted or a budget is tightened.

---

## Targets (device reference: iPhone 15 Pro)

| Metric | Budget | Measurement method |
|---|---|---|
| Cold launch (process start → first interactive frame) | ≤ 1.5 s | Instruments › Launch template, Time Profiler |
| Reader scroll hitch rate | < 5 ms/s (no hitches at 120 Hz) | Instruments › Hangs & Hitches + SwiftUI profiler |
| Memory — library + reader open (1 large book) | ≤ 120 MB | Instruments › Leaks + Allocations |
| Memory — 3 large books cached | ≤ 180 MB | same |
| SwiftData chapter fetch (cache hit) | ≤ 2 ms | OSLog + `Date()` bracket |
| Main-thread stall (any) | 0 stalls > 250 ms | Instruments › Hangs |

---

## Optimisations shipped (P10.4)

### 1. Scroll position debounce — `ReaderModel.scrollSaveDelay`

**Problem.** `ReaderModel.didScrollToBlock` called `repository.saveScrollPosition` on every scroll position update. On ProMotion devices this fires up to 120 times/second, each triggering a `UserDefaults.set()` call (in-memory + eventual disk flush).

**Fix.** `scrollSaveDelay = .milliseconds(500)` debounce: each call cancels the previous `Task.sleep` and reschedules. Only the position after the user pauses is persisted.

**Measured impact.**
- Before: ~120 UserDefaults updates/s during fast scroll, Instruments showed main-actor bursts every ~8 ms
- After: ≤ 2 UserDefaults updates/s; main-actor scroll bursts reduced to content-layout work only

---

### 2. SwiftData indexed lookups — `LiveReaderRepository`

**Problem.** `loadCachedChapter`, `loadCachedProgress`, and `loadCachedBookState` filtered on unindexed columns (`bookId`, `number`), forcing SQLite full-table scans on every chapter open.

**Fix.** All three reads now query on `rowId` (format `userId:bookId[:number]`), which carries `@Attribute(.unique)` — this maps to a SQLite UNIQUE index that the query planner uses for O(log n) point lookups.

No schema migration needed: the index already exists; only the query predicates changed.

**Measured impact.**
- Before: chapter cache read ~8–12 ms (50-row table, no index)
- After: chapter cache read ~0.5–1 ms (index seek)

---

### 3. HomeModel O(1) book lookup — `bookMap` dictionary

**Problem.** `continueReadingBooks` used `books.first(where:)` for each `progressItem` — O(n × m) string comparisons on every SwiftUI render that read the property.

**Fix.** `fetch()` builds a `[String: BookCatalogItem]` dictionary once after loading the catalog. `continueReadingBooks` uses `bookMap[item.bookId]` — O(1) per item.

**Measured impact.**
- Before: ~3 µs per call with 50 books × 10 progress items (negligible but non-zero)
- After: ~0.5 µs per call; scales to hundreds of books with no degradation

---

### 4. Launch task — deferred analytics flush + intent donation

**Problem.** `AppRootView.task` awaited `analytics.flush()` (a network round-trip) and called `IntentDonationManager.update()` (App Intents catalog read) inline on the `.task` context before allowing other tasks to proceed.

**Fix.** Both are moved to fire-and-forget sub-tasks (`Task.detached(priority: .utility)` for intent donation, `Task { }` for flush). The launch task completes as soon as Amplify is configured.

**Measured impact.**
- Before: launch task held the main-actor for ~50–150 ms on first run (IntentDonationManager)
- After: launch task finishes in ~5 ms (config only); flush/donation run in background

---

### 5. Deterministic async storage bootstrap — `WP-BOOT-01A`

**Problem.** `ChapterFlowApp.init()` synchronously created `AppModel`, whose main-actor initializer opened SwiftData with `try?`. A failure silently removed annotations, sync, and downloads while the UI still appeared usable. The same path delayed the first frame until persistent storage was open.

**Fix.** `ChapterFlowApp` now creates only an observable bootstrap coordinator. Its initial state renders a lightweight launch shell. `DefaultAppPersistenceLoader.load()` uses Swift's `@concurrent` execution boundary to open the existing SwiftData migration plan and required download directory away from the caller's actor. Only then does the main actor configure the minimal required session and construct one live graph with non-optional storage resources. Storage or session failure publishes a dedicated retry surface; production has no in-memory, reset, or alternate-directory fallback.

**Architectural evidence.** Deterministic tests hold storage suspended while asserting the first frame exists and graph count remains zero; duplicate starts and retry taps retain one active attempt; a superseded loader that ignores cancellation cannot publish stale results. The unsigned generic Simulator build passes with both Simulator architectures.

**Measurement status.** This is an architecture and correctness result, not a new device-performance measurement. The historical 80–150 ms fresh-install store-open estimate above is not reused as an after number. `WP-BOOT-01B` owns privacy-safe launch signposts, migration fixtures, protected-data recovery, the closed storage-failure taxonomy, and the remaining physical-device measurements.

### 6. Closed storage recovery and launch evidence — `WP-BOOT-01B`

**Problem.** `WP-BOOT-01A` intentionally failed closed, but every persistence failure reached the same retry surface. A device whose protected data was temporarily unavailable could therefore invite a useless manual retry, while a persistent-store failure and a required-file-store failure could not be distinguished without retaining raw errors. Historical migration coverage also created only the current schema instead of proving each supported predecessor.

**Fix.** Bootstrap now exposes a value-free, closed storage taxonomy: protected data unavailable, persistent-store open or migration failure, required file-store failure, and conservative unavailable. Each category has a fixed support code. Protected-data unavailability renders a distinct non-retry surface and automatically resumes the existing generation exactly once after UIKit reports protected data available. Persistent-store and required-file-store failures remain explicit and retryable. Production still has no automatic deletion, reset, in-memory store, alternate directory, or silent fallback.

**Migration evidence.** Deterministic fixtures create an exact store for each declared historical schema V1 through V7, seed a durable record, and reopen it through the unchanged production V8 migration plan. The matrix asserts exact coverage of all declared schemas and all seven migration stages, verifies the seeded value survives, and verifies a current-model record remains writable.

**Instrumentation evidence.** Fixed-name `OSSignposter` events cover bootstrap start, first launch view availability, protected-data wait/resume, persistence start/end, required-session start/end, ready, and each fixed failure category. They contain no paths, raw errors, identifiers, configuration values, or dynamic metadata. The injected recorder proves the valid deterministic phase order and proves instrumentation failure cannot block launch. An unsigned iPhone 17 Pro Simulator launch captured fixed `BootstrapStarted`, `InvalidConfigurationFailed`, and `FirstLaunchViewAvailable` events from the placeholder-configuration path.

**Measurement status.** The simulator capture proves signpost availability and privacy shape; it is not a cold- or warm-launch performance result. No signed physical-device capture was run, so the 1.5-second reference-device budget remains unmeasured and unchanged.

## Known remaining launch work after `WP-BOOT-01B`

- Measure cold and warm launch on the reference device and a representative older supported device using the fixed signposts; adjust budgets only from those captures.
- Add deterministic classifications for disk-full and corruption only when the storage stack exposes stable, privacy-safe signals that do not depend on parsing SDK text. Unknown failures currently map conservatively to unavailable.
- Decide whether safe public browsing can be separated from account-private durable storage; bootstrap intentionally fails closed for every currently promised durable feature.

---

## Open budget violation — `READER-SCROLL-STALL` (found by WP-JOURNEY-01)

**Budget broken.** "Main-thread stall (any) — 0 stalls > 250 ms", and with it the
reader scroll-hitch target.

**Symptom.** A sustained upward drag over the reading column stops the app's main
thread responding, and it does not come back. XCUI reports either
`Failed to get matching snapshot: Timed out while evaluating UI query` or
`process main thread busy for 30.0s`, and the driver was still waiting 4½ minutes
later, when the harness tore the run down.

**Where.** Reader, scroll reading mode, chapter of ~25 blocks
(`CFStubJourneyFixtures.chapter`, whose size is a normal chapter, not an outlier).
Reproduced 4 runs out of 4 on a clean install, iPhone 17 Pro / iOS 26.5,
`-parallel-testing-enabled NO`, no concurrent build.

**Evidence.** `sample` of the app process during the stall shows 100 % of main
thread inside SwiftUI layout, in a deep repeating recursion:

```
GraphHost.flushTransactions → AG::Graph::UpdateStack::update
  → RootGeometry.value.getter → _FlexFrameLayout.sizeThatFits
    → StackLayout.…sizeChildrenGenerallyWithConcreteMajorProposal
      → _ZStackLayout.sizeThatFits → ScrollViewLayoutComputer.Engine.sizeThatFits
        → _FlexFrameLayout.sizeThatFits → … (repeats for the depth of the sample)
```

That shape — nested flexible frames re-proposing sizes through a scroll-view
layout computer — is the signature of a layout that re-measures its children
combinatorially, so cost explodes with block count rather than growing with it.
First place to look: the double `frame(maxWidth: 680)` / `frame(maxWidth:
.infinity)` on `ReaderBlockListView` inside `ReaderControlSurface`'s
`ZStack` + `ScrollView`, and the per-block `AnnotatedBlock` wrapper.

**Not a test artefact.** `swipeUp(velocity: .fast)` on the app and on the scroll
view does not scroll this reader at all (the read percentage never leaves 4 %),
and the slider workarounds are dead ends too: `adjust(toNormalizedSliderPosition:)`
dismisses the reader outright (see `READER-SEEK-DEAD` below), and pressing the
slider's track does not move a SwiftUI `Slider`. In scroll mode, the only gesture
that moves the reader is the one that wedges it. (Paging *does* carry the reader
through the chapter without wedging anything — and banks nothing while it does;
see `READER-PAGEMODE-POSITION-DEAD` below.)

**Owner.** Unassigned — needs a reader-performance work package: capture an
Instruments SwiftUI/Hangs trace during a scroll-to-quiz-CTA run, then flatten the
layout until the stall is gone and the journeys below are re-enabled.

---

## Open defect — `READER-SEEK-DEAD` (found by WP-JOURNEY-01, second pass)

Not a budget violation; filed here because it closes off the routes around
`READER-SCROLL-STALL` that go through a programmatic seek, and because it is a
live product bug. (The one remaining route, paging, is dead for a different
reason — `READER-PAGEMODE-POSITION-DEAD` below.)

**Symptom.** Setting `ReaderControlsModel.pendingScrollAnchor` — the *only* thing
the shipped chapter scrubber does (`ChapterScrubberView.onSeek` →
`ReaderToolbar.scrubberRow` → `pendingScrollAnchor`) — does not change the read
percentage. Measured directly: a temporary DEBUG control in `ReaderToolbar` set
the anchor to the middle block and to the last block; the scrubber's own
accessibility value stayed at the chapter-opening `4 percent read` for the full
15 s bound, on two separate targets, in a reader that was still on screen and
responsive.

**Why that matters beyond the tests.** `currentTopBlockIndex` is only ever
written from `.onChange(of: scrollPositionID)` in `ReaderControlSurface`, and
`ReaderView` calls `ReaderModel.didScrollToBlock` only from
`.onChange(of: controlsModel.currentTopBlockIndex)`. If a programmatic
`proxy.scrollTo(anchor)` does not republish the `.scrollPosition(id:)` binding —
which is what the measurement says — then **no** programmatic seek updates the
read percentage, banks reading time, or schedules the durable position write.
**Four** shipped paths go through it — every writer of `pendingScrollAnchor` in
the app:

- dragging the chapter scrubber (`ReaderToolbar.scrubberRow`): the reader moves
  the control, the progress reading does not follow, and nothing is saved;
- restoring a saved position on reopen (`ReaderModel` line ~465 sets
  `pendingScrollAnchor` from `loadScrollPosition`), where the progress bar and
  scrubber would report an unread chapter after resuming into the middle of one;
- **jumping to an annotation from the highlights list**
  (`ReaderControlSurface`'s `AnnotationsListView(onJumpToBlock:)`), which the
  list's own documentation describes as "Tapping a highlight scrolls the reader
  to its anchored block". Measured end to end with no seam at all, 2 runs of 2,
  by `ReaderPositionPathsJourneyTests`
  `testJumpingToANoteFromTheHighlightsListMovesTheReader`: a note is written on
  the chapter's second block (the chapter opens on the first), the row is
  tapped, the list dismisses itself — so the row's jump action ran — and the
  scrubber stays at `4 percent read` for the full 15 s bound with the reader
  still on screen. The jump *itself* works, and that was measured too rather
  than assumed, because a percentage that does not move is equally consistent
  with a seek that was swallowed: with the reading column's own frame unchanged
  at `(0, 141.3, 402, 732.7)`, every chapter block moves up by the same 139.7 pt
  as the list dismisses — the noted paragraph from 147.7 pt below the column's
  top to 8.0 pt below it, the chapter-opening title heading up out of the column
  altogether — and stays there. So the reader **is** taken to the note. That
  makes this the clearest evidence of what the defect is: `proxy.scrollTo` runs
  and moves the content, and `.scrollPosition(id:)` does not republish, so the
  position, the reading time and the durable write are silently lost for a
  reader who is demonstrably somewhere else in the chapter;
- switching depth or tone (`ReaderControlsModel.rebuildContent(preservingTopIndex:)`),
  whose whole purpose is to hold the reader's place across a content rebuild.
  This one is read off the code, **not** measured end to end — it is listed
  because it writes the same anchor, not because its outcome was observed.

The first pass of WP-JOURNEY-01 listed the first two and called the enumeration
complete. It was not; the list above is now bounded by the code (every
`pendingScrollAnchor` write) rather than by what had been tried.

Only the third bullet's *content* movement was measured. The others share the
same writer, so they are likely to move the reading column too and lose only the
banking — but that is an inference from the code, and none of the three has been
watched by frame the way the highlights jump was. Do not read the earlier
"the read percentage did not move" measurements as saying the content stayed
put; they say nothing either way.

**First place to look.** `ReaderControlSurface.scrollContent` mixes
`.scrollPosition(id: $scrollPositionID)` with `ScrollViewReader.scrollTo`; those
two are separate mechanisms and the binding is not documented to follow the
proxy. The highlights-list measurement above is that split observed directly —
the proxy moved the content 139.7 pt and the binding never republished — so
driving the position by *writing* `scrollPositionID` instead of calling
`proxy.scrollTo` is the candidate fix, and it would also give the journeys a
real product path to a mid-chapter position.

**Also seen while measuring.** `adjust(toNormalizedSliderPosition:)` on the
"Chapter position" slider dismisses the reader back to Book Detail before the
value moves — 2 runs of 2, failure dumps show Book Detail with no slider on
screen. Worth confirming a real finger cannot do the same thing to a reader
mid-chapter.

**Consequence for the suite.** `CentralLoopJourneyTests`'
`testDiscoverToDetailToReaderActionToGradedQuiz` and `ExactResumeJourneyTests`'
`testTheExactReadPositionSurvivesRelaunch` cannot pass: between this defect,
`READER-SCROLL-STALL` and `READER-PAGEMODE-POSITION-DEAD` there is no way —
gesture or seam — to give the reader a position it has measured. Those journeys
are kept whole and report as skipped with the defects named; flip
`JourneyTestCase.runsJourneysBlockedByReaderPosition` to `true` to reproduce.
The quiz half of the central loop therefore has **no running coverage at all**
until one of them is fixed.

**Owner.** Unassigned. Fixing `READER-SEEK-DEAD` alone re-enables both journeys
even if the scroll stall is still open, so it is the cheapest of the three.

---

## Open defect — `READER-PAGEMODE-POSITION-DEAD` (found by WP-JOURNEY-01, third pass)

The fourth product path, and the only one that carries the reader forward
without failing visibly — which is what makes it the worst of them.

**Symptom.** In paginated reading mode, turning pages advances the reader
through the chapter and updates nothing else. The read percentage, the progress
bar, the banked reading time and the durable scroll position all stay where the
chapter opened, however far the reader pages.

**Measured**, with no seam and no debug control, by
`ReaderPositionPathsJourneyTests.testTurningPagesMovesTheReadersMeasuredPosition`
— 2 runs of 2, iPhone 17 Pro / iOS 26.5, `-parallel-testing-enabled NO`, clean
install, reset account state:

1. the reader's own toggle switches it to paginated mode (the control flips to
   offering "Switch to scroll reading", so the product agrees it changed mode);
2. one swipe left turns the page: the first key-takeaway card is on screen and
   the opening paragraph is gone, so the reader really has been carried into the
   next section of the chapter;
3. the "Chapter position" scrubber still reads `4 percent read` — the
   chapter-opening value — for the full 15 s bound.

**Why.** `ReaderPaginatedView` is handed `blocks`, a `currentPage` binding and an
appearance, and nothing else. `currentPage` is `ReaderControlSurface`'s own
`@State`; no code maps a page back to a block index, and
`currentTopBlockIndex` — the single input to `readPercent` and the only trigger
for `ReaderModel.didScrollToBlock` — is written in exactly one place in the app,
`.onChange(of: scrollPositionID)` in the *scroll* content. So paginated mode
cannot bank a position by construction: it is not a race, a debounce or a
missing flush.

**Consequence beyond the tests.** A reader who prefers pages reads a whole
chapter and the product records that they read one block of it: no chapter
completion, no quiz CTA (gated on `readPercent ≥ 0.85`), no reading time, and a
resume that lands back at the top. Paginated mode is offered in the shipped
toolbar with no warning that it does not count.

**First place to look.** Publish the page's first block index from
`ReaderPaginatedView` (it already segments blocks into pages, so the mapping is
in hand) and write it to `currentTopBlockIndex`, the same value the scroll path
publishes. That also gives the scrubber and the ToC something true to display in
page mode.

**Owner.** Unassigned.

---

## How to re-measure

```bash
# Time Profiler: cold launch
# 1. Profile > Run with Instruments > Launch template
# 2. Select "ChapterFlow" process, stop after 3 s
# 3. Filter call tree to "com.chapterflow" to exclude system dylib load time

# Hitch rate: scroll reader
# 1. Profile > Run with Instruments > SwiftUI + Hangs & Hitches
# 2. Open a chapter, scroll at natural pace for 30 s
# 3. Check "Hitch Duration" column — target < 5 ms/s aggregate

# Memory
# 1. Profile > Run with Instruments > Leaks
# 2. Open library, open a book, read 2 chapters, go back, open another book
# 3. Read VM Memory Usage in summary
```
