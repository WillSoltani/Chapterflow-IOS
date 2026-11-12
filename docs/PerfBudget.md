# ChapterFlow iOS — Performance Budget

> Established by P10.4 (performance pass). Update whenever a measured regression is accepted or a budget is tightened.

---

## Two kinds of entry in this document

Everything below is one of exactly two things, and they must not be confused:

1. **Enforced budgets** — measured on a lane that exists, encoded as an assertion
   that FAILS when crossed. `scripts/perf-budget.sh` runs them. These are in
   [Enforced budgets (WP-PERF-01)](#enforced-budgets-wp-perf-01).
2. **Reference targets** — device figures nothing currently enforces. They are
   aspirations until a signed device lane measures them, and are labelled
   `UNEVALUABLE` where that is the honest status.

## Reference targets — NOT enforced (device reference: iPhone 15 Pro)

Per decision `D2-RUNTIME-ENVIRONMENT`, work that genuinely requires a signed
physical device is reported `UNEVALUABLE` rather than estimated. None of the
figures in this table has been measured on the reference device on a current
revision; they are the intended targets, and the "current" column says so.

| Metric | Target | Current measured value | Measurement method |
|---|---|---|---|
| Cold launch (process start → first interactive frame) | ≤ 1.5 s | `UNEVALUABLE` — needs a signed device lane; the fixed `OSSignposter` events from `WP-BOOT-01B` are in place to capture it | Instruments › Launch template, Time Profiler |
| Reader scroll hitch rate | < 5 ms/s (no hitches at 120 Hz) | `UNEVALUABLE` on device. The largest known contributor was measured and removed off-device — see budget **P-1** | Instruments › Hangs & Hitches + SwiftUI profiler |
| Memory — library + reader open (1 large book) | ≤ 120 MB | `UNEVALUABLE` on device. The one deliberate in-memory addition since is bounded, sized from the shelf geometry it renders, and released under memory pressure and on backgrounding — see budgets **P-2** and **P-7** | Instruments › Leaks + Allocations |
| Memory — 3 large books cached | ≤ 180 MB | `UNEVALUABLE` | same |
| SwiftData chapter fetch (cache hit) | ≤ 2 ms | `UNEVALUABLE` on device | OSLog + `Date()` bracket |
| Main-thread stall (any) | 0 stalls > 250 ms | `UNEVALUABLE` on device | Instruments › Hangs |

---

<a name="enforced-budgets-wp-perf-01"></a>
## Enforced budgets (WP-PERF-01)

Lane: `scripts/perf-budget.sh`. It runs the `PerfBudget` suites in
`LibraryFeature`, `SettingsFeature` and `ReaderFeature` under a hard deadline
(`PERF_BUDGET_DEADLINE_SECONDS`, default 1800) so the gate fails rather than
hangs.

**Why the budgets are ratios and counts, not milliseconds.** This lane runs on
machines of unknown and varying speed, frequently under load. An absolute
millisecond ceiling on such a lane is either loose enough to catch nothing or
tight enough to fail honest work. Every budget below is therefore a ratio
against a reference cost measured in the *same process and run*, or a count of
units of work — both of which mean the same thing on every machine. The
absolute numbers each was derived from are recorded here.

| ID | Scenario | Budget (enforced) | Measured on the lane |
|---|---|---|---|
| P-1 | Library list scroll — repeat cover request | repeat request ≤ 25% of one decode of the same payload at the same size | **0.001×** (6.3 µs vs a 5 955 µs decode) |
| P-2 | Decoded cover cache memory | never exceeds its declared byte ceiling; an oversized entry is skipped, not allowed to empty the cache; the on-screen working set recomputes from the grid's own constants (that many columns fit and one more does not; that many rows reach the bottom and one fewer does not); the ceiling holds a full screen of shelf covers at the largest phone geometry | holds; 2 columns × 4 rows on screen, ceiling **23.7 MB** = 12 × a measured 2 074 464-byte cover |
| P-3 | Storage screen — inventory passes per load | exactly **1** pass per screen load; ≤ 1 further pass per delete | 1 (was 2) |
| P-4 | Storage screen — one inventory pass | ≤ 40× the bare file-system probe floor it cannot go below | 1.71–1.86× across runs |
| P-5 | Reader open — main-actor pre-render work | ≤ 1× the chapter's JSON decode | 0.046× |
| P-6 | Chapter turn / depth switch | ≤ 3× the open path's resolve+build | 1.011× |
| P-7 | Decoded cover cache — release under memory pressure and on backgrounding | a memory warning **and** a move to the background each empty the decoded store; the pixel buffers are actually freed, not merely uncounted, on both purge and eviction; the next request still returns a correctly sized image with **no** new network request | empties to 0 bytes on both signals; buffers observed released; 1 request total per URL |
| P-8 | Chapter-open annotation fetch (`LiveAnnotationRepository.loadAnnotations`, main actor) | cost with 10,000 `LocalAnnotation` rows of other books ≤ 1.25× the same fetch with none, measured in the same process | **0.94–1.00×** with the schema-V9 (`bookId`, `chapterId`) index (W5-SYNC-RESILIENCE); 1.63–1.86× without it at the W3-NOTEBOOK head |

### Measurement environment

All numbers below were measured by the suites named above, on an Apple silicon
macOS host running the package suites, **while three other package builds were
running on the same machine**. Absolute microsecond figures are therefore
pessimistic and are recorded only as the evidence behind each ratio; the ratios
are what the lane enforces, and they are unaffected by that load.

---

## Measured changes (WP-PERF-01)

### P-1 — Repeated cover decode on the library scroll path

**Measurement first.** `BookArtworkLoader` cached only the *encoded* response
bytes. A shelf recycles cover views constantly, and every reappearance re-runs
`BookCoverView`'s `.task(id:)`, which asks the loader for the same URL at the
same pixel size again — paying a full JPEG decode + thumbnail resample each
time.

| | Repeat cover request | Reference: one raw decode + downsample |
|---|---|---|
| Before | **6 237.8 µs** | 6 172.3 µs |
| After | **6.8 µs** | 6 314.1 µs |

Fixture: a 177 KB book-cover JPEG downsampled to 468×702 px (a 156 pt shelf
cover at 3× scale). Ratio to a full decode: **1.011 → 0.001**, a 917× reduction
in the repeat path. At 120 Hz a frame is 8 333 µs, so *one* recycled cover was
consuming three quarters of a frame before the change.

**The change.** A bounded least-recently-used cache of decoded thumbnails inside
the loader actor, keyed by normalized URL **and** exact pixel bounds. Both halves
are part of the key: serving a thumbnail decoded for another size would render
an image the cover was never measured for, and one decoded for another URL would
put a different book's artwork in the row (AGENTS §15).

**What it costs.** Memory, deliberately: `decodedCacheCapacity` of decoded
pixels, bounded in *decoded bytes* rather than entry count, because bytes are
what actually occupy memory. Budget **P-2** enforces the ceiling and proves an
entry too large to fit is skipped instead of emptying the cache. This is the one
memory addition in this package and it is why the 120 MB device figure above is
called out as still unmeasured.

### P-2 — Where the 24 MB ceiling comes from, and how it is released

Two things were wrong with the first version of this cache and are fixed here.

**The number was not measured.** `decodedCacheCapacity` was `memoryCapacity`
copied — 24 MB with nothing behind it, in a package whose own doctrine is that
every change cites the measurement that motivated it. It is now built from two
kinds of number, and `DecodedCoverWorkingSet` keeps them apart, because a
derivation that does not compute is worse than an admitted guess: it invites
the reader to trust it.

**Derived — what is on screen.** Every input is a constant `EditorialShelfGrid`
actually lays out with, and the arithmetic really produces the result. All
figures below were recomputed on this lane.

| Step | Arithmetic | Result |
|---|---|---|
| Row width available | 440 − 2 × `Space.md` (16) | 408 pt |
| Columns `.adaptive(minimum:)` fits | ⌊(408 + 16) / (`shelfColumnMinimum` 156 + 16)⌋ = ⌊2.465⌋ | **2** |
| Cover width | (408 − 16) / 2 | **196 pt** |
| Cover height | 196 × `CFCoverMetrics.editorialAspect` (1.5) | **294 pt** |
| Rows with any part on screen | ⌈(956 + `Space.lg` 20) / (294 + 20)⌉ = ⌈3.11⌉ | **4** |
| Covers on screen | 2 × 4 | **8** |
| Decoded size at 3× | 588 × 882 px RGBA | **2 074 464 B**, measured from a real `CGImage` at that geometry, `bytesPerRow` padding included |

Two of those inputs are deliberately over-estimates. The 956 pt screen height is
used whole, without subtracting navigation or tab-bar chrome, and the row stride
uses the cover height alone even though a cell also carries a title and an
author. Both err towards *more* on-screen covers, which is the safe direction:
under-counting would let the cache evict inside one stationary screen, which is
exactly what P-1's repeat path must never do.

**Chosen — scroll-back retention.** Two further rows: 4 covers, 8 297 856 B
(7.9 MB). This number is a choice and is written as one — nothing in this
package measures how far a reader scrolls back before abandoning a shelf, so no
honest arithmetic produces it. It is enough that reversing direction mid-shelf
costs nothing, and small enough that the ceiling stays half again above the
screen rather than a multiple of it.

**Ceiling** = (8 + 4) × 2 074 464 = **24 893 568 B ≈ 23.7 MB**.

An earlier revision of this document derived the same 12 covers as "8 visible
(two columns by three rows) plus 4 scroll-ahead (one further screen)". Two by
three is six, and one further screen is another six; neither justification
produced its own constant. The covers and the ceiling are unchanged — 12 covers,
24 893 568 B, within 1% of the figure originally copied from `memoryCapacity` —
but the reasoning now computes, and `PerfBudgetMemoryTests` re-derives it as
properties of the layout rather than restating the arithmetic: that many columns
fit and one more does not, that many rows reach the bottom of the screen and one
fewer does not. Feed it the old "three rows" and it fails, because three rows
span 922 pt of a 956 pt screen.

The suite also asserts the per-cover byte figure against a real decoded image
rather than against the arithmetic that produced it, and asserts that a full
visible screen of covers actually fits.

*Honest limit:* this sizes the phone shelf, which is the surface P-1 was
measured on. A wide iPad layout puts more covers on screen than the ceiling
holds, so there the LRU evicts within a screen and scrolling back re-decodes.
That is a bounded, visible cost — a slower repeat, never a wrong image — and it
is recorded here rather than papered over with a larger number nothing measured.

**A bound is not a release path.** The decoded store sits *on top of*
`URLCache`, not instead of it. `URLCache`'s memory portion is evicted by the
system under pressure; a Swift `Dictionary` of `CGImage` is not — including
while the app is backgrounded and jetsam is choosing a victim. Before this
change the repository contained no `didReceiveMemoryWarning`, no `NSCache` and
no purge API anywhere: this was the app's first image cache iOS could not
reclaim, holding up to ~20% of the (still `UNEVALUABLE`) 120 MB figure above.

`BookArtworkLoader.purge()` empties the decoded store, and
`BookArtworkLoader.shared` — the one instance whose lifetime is the app's —
attaches itself to **two** signals at construction:

* `UIApplication.didReceiveMemoryWarningNotification` — the system asking.
* `UIApplication.didEnterBackgroundNotification` — because jetsam usually does
  not ask. While the app is backgrounded not one of these covers is on screen,
  so the entire decoded store is pure resident cost at exactly the moment the
  process is being scored by resident size. The cost of releasing it is one
  re-decode per cover on the next appearance, served from the encoded bytes
  still in `URLCache`: no network, no wrong image, and off the main actor.

**Why not `NSCache`.** `NSCache` would have supplied the reclaim and nothing
else. Its eviction is opaque and non-deterministic, so budget P-2 — the byte
ceiling and the guarantee that a full stationary screen fits inside it — would
become untestable, and the one thing this package can prove about the cost side
would be lost. The deterministic byte-bounded LRU is kept; the two release
signals supply the reclaim.

**Proving a release is a release.** A byte counter falling to zero says the
store stopped *counting* an image. It looks identical whether the memory went or
is still resident behind another reference — and "still resident" is the entire
failure being guarded against. P-7 therefore inserts images whose pixel buffer
reports its own deallocation (a `CGDataProvider` release callback) and asserts
the buffer is freed by both ways an entry leaves the store: `purge()` and
eviction under the ceiling. Red proof measured on this lane: with the store
dropping its dictionary entry while something else still held the image, the
byte-count assertion `purging the cache releases every decoded byte` **passed**
while both buffer assertions failed — which is precisely the gap the old
assertion could not see.

P-7 also posts each signal to a live loader, proves the store empties, and
proves the next request still returns a correctly sized image **without a new
network request** — a purge must drop decoded pixels, never the encoded bytes
already fetched. On the macOS package lane both notification names are
package-owned constants so the same tests exercise the same code path there; the
UIKit names are compiled and linked by the iOS app build.

**Also observed, not fixed (routed finding).** The first measurement ran against
a deliberately noise-dense 1 200×1 800 cover, and there the loader made **17
network requests for 17 displays of one cover**: `URLCache` declined to retain a
body that large against a 24 MB memory capacity, so the encoded bytes were not
there to decode from either. The decoded cache removes the repeat for a size
already produced, so the observable symptom is gone at every payload size. The
underlying question — whether `URLCache`'s effective per-entry limit is right for
the largest artwork the catalog can serve — was not changed here, because no
measurement of real catalog artwork sizes exists to justify a number. It is
recorded as a finding with the observation attached rather than fixed on a guess.

### P-3 / P-4 — The storage screen read the inventory twice

**Measurement first.** One inventory pass is `reconcileDownloads`, which
re-derives every download record from disk: two file-system probes per stored
segment, a SwiftData fetch per book, and a save.

| | Measured |
|---|---|
| One inventory pass, 12 books × 30 segments (360 segments) | **40 016 µs** |
| Bare file-system probe floor for the same segments | 21 514 µs (ratio 1.86×) |
| Passes per storage-screen load — before | **2** |
| Passes per storage-screen load — after | **1** |

Both `DownloadsSettingsModel.load()` and `SettingsModel.loadDownloads()` called
`storedDownloads` *and* `totalUsedBytes`, and each of those is a complete pass.

**The change.** The total is now summed from the rows the screen already
listed. This is exact, not an approximation: a record is left out of the list
only when it is not `downloaded` **and** owns zero bytes, so an omitted row
contributes nothing to the total.

**The coupling this depends on, and what pins it.** That exactness is an
*unstated coupling between two `DownloadInfoProviding` methods*:
`storedDownloads` lists `status == .downloaded || totalBytes > 0` while
`totalUsedBytes` sums every record. Narrow `storedDownloads` to
`status == .downloaded` — a change its own doc-comment openly debates — and the
storage screen silently stops reporting the bytes held by every partial and
failed transfer. Before the one-pass change that drift would at least have
surfaced as `total > sum(rows)`; summing the rows makes it invisible by
construction, which is the opposite of AGENTS §15.

`DownloadStorageTotalTests.listedDownloadsAccountForEveryStoredByte`
(LibraryFeatureTests) pins it by calling **both live methods** on a real
`DownloadManager` over a real store and file store, holding a finished
download, a partial transfer that owns bytes, and a refusal that wrote none. A
companion test repeats the identity for a library with *only* partial
transfers, the sharpest form of the drift. Narrowing the predicate fails both
(observed: listed 24 688 B against a 28 784 B total; the partial-only library
lists nothing while the device holds 2 048 B).

Red proof re-measured on this lane: narrowing the predicate to
`status == .downloaded` fails both tests — the mixed fixture lists 24 688 B
against a 28 784 B total, and the partial-only library lists nothing while the
device holds 2 048 B.

An earlier version of this document claimed the identity was pinned by
`PerfBudgetTests.listedDownloadsAccountForEveryStoredByte`. It was not: that
test re-implemented the list predicate locally and so asserted an expression
equals itself, and the SettingsFeature test double answers both methods from
one array. Both are still present — they pin the fixture shape and the pass
count respectively — and both now say in their own doc-comments what they do
*not* prove.

**And where the editor will actually be standing.** A test pins the invariant,
but nobody consults a test before tightening a filter. The coupling is therefore
also stated at the definition site: `DownloadManager.storedDownloads` and
`DownloadManager.totalUsedBytes` (`DownloadManager+Reporting.swift`) each carry
a doc-comment naming the other, naming budget P-3, spelling out what narrowing
the filter costs the user, and naming the test to run before changing either.

**Correctness, not only speed.** Two passes also sampled the disk at two
different moments, so a transfer that finished between them made the list and
the total disagree on the same screen. One pass cannot.

**Not changed:** the cost of a single pass. It is proportional to the bytes it
verifies (1.86× the bare probe floor), and it is the price of the screen never
reporting storage the device does not hold — an honest-state requirement, not
overhead. Budget **P-4** guards its shape; it is not an invitation to trim it.

### P-5 / P-6 — Reader open and chapter turn: measured, no change made

The reader was measured before anything was touched, and the suspected hotspot
did not appear.

| Scenario | Measured |
|---|---|
| Chapter JSON decode (144 KB chapter → 93 blocks), off the main actor | 671.3 µs |
| Main-actor `resolve` + `build` between bytes and first frame | **30.9 µs** (0.046× the decode) |
| Depth/tone switch `resolve` + `build`, no decode at all | 30.9 µs (1.011× the open path) |

`ReaderModel.performLoad` does construct `ReaderControlsModel` on the main
actor, so the resolve and block build genuinely block the chapter's first frame
— but at 31 µs that is 0.4% of a 120 Hz frame. **No change was made to the
reader.** The budgets are kept as regression guards so the day that work grows
into a real cost, the lane says so.

`ReaderContentView` — which rebuilt its block array in `init` and would have been
a per-body cost — was inspected and was reachable only from `#Preview`s. It has
since been deleted (W3-READER-LOOP, CL-159): the previews render the production
`ReaderBlockListView`, and the live reader renders `ReaderControlsModel.blocks`,
built once.

### P-8 — Chapter-open annotation fetch scans every annotation on the device (CL-139)

`loadAnnotations` and `toggleBookmark` filter `LocalAnnotation` on `bookId` + `chapterId`. Until schema V9
those columns had no index (`LocalAnnotation` declared only `@Attribute(.unique) annotationId`), so SQLite
scanned every annotation row to find one chapter's handful. V9 (W5-SYNC-RESILIENCE, V3-08) adds the
`#Index` on (`bookId`, `chapterId`); `SchemaFreezeTests` reads the index back from a migrated store. Suite: `Packages/ReaderFeature` `AnnotationLoadBudgetTests` (20 chapter rows;
median of 15 fetches after 3 warm-ups; in-memory store; Apple Silicon Mac, `swift test`).
`scripts/perf-budget.sh` runs it (`Packages/ReaderFeature:AnnotationLoadBudgetTests`).

| | no foreign rows | 10,000 foreign rows | ratio |
|---|---|---|---|
| wave-3 base `89faf85` (3 runs) | 0.62–0.70 ms | 1.09–1.21 ms | 1.55–1.90× |
| W3-NOTEBOOK head `e674cf8` | 0.674–0.716 ms | 1.098–1.196 ms | 1.63–1.86× |
| W5-SYNC-RESILIENCE, V9 index (3 runs) | 0.674–0.711 ms | 0.647–0.671 ms | 0.94–1.00× |

No fetch code changed; the index made the fetch independent of other books' rows. The ceiling is lowered from
4.0× to the W5 target, 1.25×: a fetch that scans again measured 1.55× or more and fails. It does not cover a
saturated machine: one run inside a full `swift test --parallel` at load average ~36 measured 6.52× (before the
index) and passed on rerun; rerun such a failure, never raise the ceiling.

### Not evaluated

- **Cold launch and first meaningful render on a device:** `UNEVALUABLE` per
  `D2-RUNTIME-ENVIRONMENT`. A simulator launch figure taken on a machine running
  three concurrent builds would not be evidence of anything, and is not reported
  as one. The fixed `OSSignposter` events from `WP-BOOT-01B` are what a signed
  device lane should capture.
- **On-device scroll hitch rate, memory and energy:** `UNEVALUABLE` for the same
  reason. P-1's before/after is off-device work removed from the scroll path, not
  a device hitch measurement, and is not presented as one.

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

## FIXED defect — `READER-SCROLL-STALL` (WP-JOURNEY-01 → WP-READER-STALL-01)

**Budget restored.** "Main-thread stall (any) — 0 stalls > 250 ms", and with it the
reader scroll-hitch target.

**Scope of that claim, stated before the evidence.** It covers the *drag*, which
is what this defect is. Fixing the drag left a second stall on the reader's
**exit** path, which the first pass of this package measured, failed on, and did
not report: see `READER-CLOSE-WEDGE` below, where that run is disclosed and the
mechanism measured. Both are fixed and both are stated with a run count. The
budget line above is claimed on the drag and the dismissal together and on
nothing else — no other reader path has been measured against it.

**What it was.** A sustained upward drag over the reading column stopped the app's
main thread and it did not come back. XCUI reported `App event loop idle
notification not received`, then `Failed to get matching snapshot: ... process
main thread busy for 30.0s`, and the journey died at its 5-minute allowance.

**What actually occupied the main thread, measured.** A DEBUG counter on the
reader's own bodies and on the per-block geometry probe, read out of `log stream`
once a second, plus `sample` of the app process — iPhone 17 Pro simulator /
iOS 26.5, `-parallel-testing-enabled NO`, clean install, driving
`CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz`.

> **Not reproducible from the committed tree.** The counters below — and the
> 8 578 852 → 9 747 comparison in the "Measured after" table — came from that
> DEBUG probe, which was a temporary instrument and was **deleted** with the rest
> of the package's probes. Nothing in the repository emits these numbers today.
> They are a recorded historical measurement, taken as described here; re-taking
> them means re-adding an equivalent probe. The `sample` stack below, and every
> lane result in this section, are reproducible.

| Counter, during the wedge | Value |
|---|---|
| `ReaderBlockListView.body` | **1** — the column was built once and never rebuilt |
| `ReaderScrollColumn.body` / `ReaderControlSurface.body` / `ReaderView.body` | 1 / 2 / 4 — frozen |
| `reportVisibleTopBlock` | 5 — frozen, on the second drag |
| per-block geometry evaluations | **8 578 852 and climbing ~27 000/s** |

So it was never an update storm: nothing was being re-evaluated, re-decoded or
rebuilt. `sample` says the same thing — 2 325 of 2 325 main-thread samples in one
stack, and its cost is all in one place:

```
RootGeometry.value.getter → _FlexFrameLayout.sizeThatFits (×2, the 680/∞ pair)
  → _PaddingLayout.sizeThatFits
    → ScrollViewLayoutComputer.Engine.sizeThatFits → ViewSizeCache.get
      → LazyLayoutComputer.Engine.sizeThatFits
        → LazyVStackLayout.sizeThatFits
          → LazyStack.measureEstimates(updatingPosition:index:minor:subviews:cache:)
            → _LazyLayout_Subviews.apply → ForEachList.applyNodes → … every realised block
```

`LazyStack.measureEstimates` is a **lazy** stack estimating the height of content
it has not laid out, from the blocks it has. The reader's blocks are wildly
uneven — a one-line bullet next to an eight-line takeaway card — so each estimate
disagreed with the last, the scroll view's content size moved under the estimate,
and the two never settled. Below about five blocks realised it converged; past
that it did not, which is exactly "wedges on the **second** drag, 2 runs of 2".

**The fix.** The reading column is a `VStack`, not a `LazyVStack`
(`ReaderBlockListView`). A chapter is a bounded, known list — the journey fixture
is ~25 blocks and the perf-budget fixture is 93 — so laying it out exactly costs
one pass and gives the scroll view a content size that does not move. All of
`measureEstimates` leaves the profile with it.

**How large a chapter is — measured (W3-READER-LOOP, CL-138).** `VStack` lays a
chapter out **eagerly**: every block of it is built and measured when the column
appears, not as it is scrolled to. That is what removes the estimation loop, and
it is also a cost that grows with the chapter, so the catalog's real chapters were
counted rather than assumed.

*Method.* Every chapter of the 140 `~/cf-wt/backend-ref/book-packages/*.v21.json`
(backend-ref `ef6f6a7ee`, read-only) was adapted by the deployed
`validateBookPackage` (`_lib/validate-book-package.ts` → `adaptV21ToV13`), shaped
as the chapter route's body (`chapters/[chapterNumber]/route.ts:59-83` over
`_lib/ingestion.ts:372-384`), decoded as `Chapter` with `JSONDecoder.chapterFlow`,
and built through `ChapterContentResolver` → `ReaderContentBuilder` — the reader's
own path — for every available variant and all three tones. "Characters" is every
string a built block carries. A throwaway harness did the counting; no catalog
prose entered this repository (OD-22).

| 1 903 chapters, 17 127 builds | p50 | p99 | max |
|---|---|---|---|
| Blocks per build | 31 | 32 | **35** (`the-year-of-less` ch 5, easy) |
| Characters per build | 8 185 | 19 387 | **27 478** (`noise` ch 34, hard, 30 blocks) |
| Chapter JSON, all variants | 40 767 B | 71 929 B | 90 338 B |

The 93-block perf-budget fixture already exceeds the block maximum, but **not the
text**: it carries 18 439 characters, below the catalog's p99.

*What is bounded, and by which lane.* `ReaderFeature`'s `PerfBudget` suite, run by
`scripts/perf-budget.sh`, builds a second fixture sized to the measurement — 139
blocks and 28 471 characters in its smallest variant/tone, against 35 and 27 478 —
asserts it is at least the catalog maximum in both, and holds the pre-render
budget on it: main-actor resolve + build ≤ the chapter's own decode
(`budgetFixtureCoversTheCatalogMaximum`). First run (229 KB fixture, a shared
machine): decode 1 104.6 µs, resolve + build 48.6 µs, ratio 0.044. That is all
this lane bounds.

*What is not.* No lane measures the eager `VStack` **layout and render** of the
largest chapter: that was measured on device at 25 blocks (the journey fixture)
and no further. Nothing caps the size of a chapter a future book may ship; the
two constants in `PerfBudgetTests` describe today's catalog, and a book that
outgrows them needs this measurement re-run, not a lane to notice.

**Measured after, same lane, same device, same journey:**

| | Before (LazyVStack) | After (VStack) |
|---|---|---|
| Journey outcome | wedged; killed at the 300 s allowance | **runs to the quiz**, 28.2 s (at the revision that fixed the stall; 25.4 s re-measured on the current one) |
| Geometry evaluations | 8 578 852, +27 000/s, unbounded | **9 747, stable** |
| `reportVisibleTopBlock` | frozen at 5 | 19 |
| Main thread | 100 % in SwiftUI layout | idle between drags |

**Two supporting changes, and what each is worth. One of them is worth
nothing, and is gone.**

- *The reader's position is observed by a progress header, not by the screen that
  builds the column.* `ReaderView` and `ReaderControlSurface` both read the
  measured position in `body`, so every block the reader crossed invalidated the
  screen that builds the reading column. Measured: it is a real waste and it is
  gone (`ReaderBlockListView.body` = 1 for a whole session), but on its own it did
  **not** clear the stall — the run above was taken with it already in place.
  ``ReaderProgressHeader`` and `ReaderPositionSignalTests` pin both halves.
- *A block's frame measured in the window, against the column's own frame.*
  **Tried, measured worthless, and reverted inside this same package.** The idea
  was that each block resolving a coordinate space named on the scroll view it is
  inside made the per-block hot path of a scroll depend on the geometry of the
  container being sized. Measured on its own it did not clear the stall (the
  `windowspace-centralloop` capture still wedged at 300.7 s), and keeping it cost
  two real defects: it is the direct cause of `READER-CLOSE-WEDGE` below, and it
  made the reading-line comparison **stale by one frame of column travel** — a
  live block frame minus a column frame captured when the list's body was last
  built. During a dismissal the column moves about 35 pt per frame, larger than
  the 24 pt reading-line inset, so blocks that are not on the line satisfy the
  rule and blocks that are do not — and `ReaderModel.didScrollToBlock` is flushed
  synchronously by `onDisappear`, so the last of those wrong reports is the one
  that becomes the reader's durable position. The block probe is back on the
  column's own named coordinate space, which resolves both sides in one layout
  pass and is therefore exact by construction however the column moves.

---

## FIXED defect — `READER-CLOSE-WEDGE` (caused, then fixed, by WP-READER-STALL-01)

**Disclosed first, because it was not.** This package's own first pass ran the
full XCUI lane twice on the fixed reader. One run passed. The other — started
2026-08-21 08:10:17, `_stall01-scratch/evidence/fulllane.xcodebuild.log`, on the
same binary as the `gutter-centralloop` capture — **failed**, and it failed in the
journey this package delivers to prove the drag:

```
t =  23.25s  Checking existence of `"Take the quiz for this chapter" Button`   ← the drag assertions passed
t =  26.30s  Tap "Close reader" Button
t =  86.78s  App event loop idle notification not received, will attempt to continue.
t = 117.81s  Checking existence of `"Chapter position" Slider` (retry 1)
t = 148.83s  Checking existence of `"Chapter position" Slider` (retry 2)
JourneyRobot+Reader.swift:261: error: … Failed to get matching snapshots: Timed out while evaluating UI query.
testReadingTheChapterByDraggingCarriesTheReaderToItsEnd failed (180.873 seconds)
```

Neither that pass's commit message nor this document mentioned it, and this
section's own budget line was written as restored while that log sat in the
package's retained evidence. Two of the three signatures this file lists for
`READER-SCROLL-STALL` are in it. Reporting the green of two runs and not the red
is the failure mode the evidence rule exists to prevent; the correction is below,
and it is a measurement, not a re-run until green.

**What it was.** After reading a whole chapter and tapping the reader's own Done
button, the app's main thread stopped servicing its event loop and did not come
back. It is `READER-SCROLL-STALL`'s cost moved from drag time to dismiss time, and
it lands on the path that matters most: `closeReader` is where the reader's
position, reading time and cursor are committed (`WP-READTIME-01`,
`WP-READER-SEEK-01`), so a wedge there can drop a claimed unit of user work.

**Reproduced in isolation, with counters.** iPhone 17 Pro simulator / iOS 26.5,
`-parallel-testing-enabled NO`, the same DEBUG body/geometry counters emitted from
a *background* queue once a second so they keep reporting while the main thread is
wedged, driving
`ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`.
**2 isolated runs of 2 failed** (175.7 s, 177.1 s) — so this is not a load-only
flake; the full lane's load is only what decides whether the loop below diverges
or happens to converge.

| Counter | In the second Done was tapped | 151 s later | Rate |
|---|---|---|---|
| `ReaderScrollColumn.body` | 116 | 32 178 | **+212/s** |
| `ReaderBlockListView.body` | 116 | 32 178 | **+212/s** |
| `ReaderControlSurface.body` | 2 | **2** | 0 — the parent never rebuilt |
| per-block geometry evaluations | 13 552 | 718 900 | **+4 671/s** |
| `reportVisibleTopBlock` | 136 | 32 197 | **+212/s** |

`sample` of the app 149 s after the tap: **2 037 of 2 037 main-thread samples** in

```
CA::Transaction::commit → CA::Layer::layout_and_display_if_needed
  → -[UIView(CALayerDelegate) layoutSublayersOfLayer:] → _UIHostingView.layoutSubviews
    → ViewGraphRootValueUpdater.render → GraphHost.flushTransactions
      → AG::Graph::UpdateStack::update → ViewBodyAccessor.updateBody
        → AnnotatedBlock.body.getter …
```

**The mechanism, and why the counters name it exactly.** `ReaderScrollColumn` held
the column's own frame in `@State`, written from `.onGeometryChange`, and passed it
down as a stored property of `ReaderBlockListView`. The doc on it claimed the value
"changes when the *column* moves … and not while the reader scrolls inside it, so
this is not a per-scroll write". True, and the wrong conclusion: a column move is
an *animation*, so it changes on every frame of one — and a `fullScreenCover`
dismissal moves the column a full screen in about 0.35 s. Each write rebuilt the
now deliberately **non-lazy** column: all N rows, each with its `AnnotatedBlock`
wrapper and its own `onGeometryChange`, and a content height that also moved
because the end gutter was derived from the same frame. Each rebuild re-armed N
geometry observers; each observer compared a live block frame against the
*previous* frame's column origin, so during the move it reported blocks that were
not on the reading line; each report drove `didScrollToBlock`, which invalidated
the progress header. The loop closes and does not converge.

The counters separate that from every other candidate: `ReaderControlSurface.body`
is frozen at 2 while its child `ReaderScrollColumn.body` runs 32 178 times, which
is a `@State` write *inside the column* and can be nothing else. The `body`
counters in this file's `READER-SCROLL-STALL` section were all read during a
**drag** — the one case where the column frame does not change — which is why the
first pass never saw it.

**The fix.** The column frame stops being observed at all. It was needed for
exactly two things and neither needs a body input:

- the reading-line comparison is back on the column's own **named coordinate
  space**, resolved in the same layout pass that placed the block, so it is exact
  while the column moves rather than one frame stale;
- the end gutter is sized by `containerRelativeFrame(.vertical)`, resolved against
  the enclosing scroll view at layout time, so a rotation or a dismissal resizes
  it with no state write and no row invalidation (`ReaderEndGutter`, composed
  into the last row by `ReaderLastRowLayout`).

**Measured after, same lane, same device, same journey:**

| | Before (column frame in `@State`) | After |
|---|---|---|
| Journey outcome | wedged; **2 isolated runs of 2 failed** at 175.7 s / 177.1 s | **passed, 7 runs of 7** — 24.9–26.6 s clean, 28.9 s with counters |
| Reader dismissed after Done | never | **1.3 s** (tap `t = 26.36s` → scrubber gone `t = 27.66s`) |
| `ReaderScrollColumn.body` at the tap → end | 116 → 32 178 | **1 → 1** |
| `ReaderBlockListView.body` at the tap → end | 116 → 32 178 | **1 → 1** |
| `reportVisibleTopBlock` for the session | 32 197 and climbing after dismissal | **21** — one per block crossed, 25-block chapter |
| Main thread after Done | 100 % CPU in SwiftUI layout, indefinitely | idle |

**What is still not measured, and why — checked, not assumed.** A *rotation* is
the other animated column move, and it is driveable on **no lane that exists**.
The two journeys that move a reader's column that way require an iPad
destination, so they skip on the iPhone lane; run on the iPad lane
(`scripts/ipad-ui-lane.sh`, iPad Pro 11-inch (M5), 2026-08-21 12:05, certifying
this revision) they skip there too, for two reasons that are neither this
package's nor fixable in it:

- `testTheReadersMeasuredPositionSurvivesRotation` — `IPAD-ROTATION-UNDRIVEABLE`:
  `XCUIDevice.orientation` does not turn that simulator; the app's window stayed
  834 pt wide for the full 30 s bound after the request;
- `…SurvivesOpeningTheContentsSidebar` — `IPAD-JOURNEY-DETAIL-ENTRY`, a product
  defect in the iPad detail entry path.

So the claim for a rotation is **structural, not measured**: there is no longer
any state written from the column's geometry, so there is nothing left to fire on
a column move of any kind. The dismissal — the same class of animated column move,
and the one this defect was observed on — *is* measured, above. Nothing here
claims a lane covers the rotation, because none does.

---

## FIXED defect — `READER-WASH-WEDGE` (caused, then fixed, by WP-READER-03)

**A re-entry of `READER-CLOSE-WEDGE`, through a door the guard could not see.**
WP-READER-03 gave the reader a citation-jump highlight wash. To find the washed
block, `ReaderScrollColumn.body` read `model.citationJump`:

```swift
let citation = model.citationJump                 // ← ReaderScrollColumn.swift:47
…
    washedBlockIndex: citation.washedBlockIndex   // :60
.accessibilityIdentifier(citation.columnAccessibilityIdentifier)  // :66
.task(id: citation.washToken)                     // :71
```

`citationJump` was a plain stored property of an `@Observable` model, and
`ReaderControlsModel.reportVisibleTopBlock(_:)` called
`citationJump.observe(measuredBlockIndex:)` on **every block the reader crossed**.

**The mechanism, measured rather than assumed** (Swift 6, macOS 26 host, four-case
probe):

| write | notifies observers? |
|---|---|
| assignment of an unchanged `Equatable` value | no |
| assignment of an unchanged non-`Equatable` value | yes |
| assignment of a changed value | yes |
| **in-place mutation (`_modify`), value unchanged** | **yes** |

A `mutating` call is an `_modify`. So `observe(measuredBlockIndex:)` republished
on every crossing report — including the overwhelming majority that return at the
method's first `guard let target else { return }` because no jump is open. Every
one of those invalidated `ReaderScrollColumn`, which builds the deliberately
non-lazy `ReaderBlockListView`: every row re-created, every `onGeometryChange`
probe re-armed, once per block, for as long as the reader read. That is exactly
the cost `WP-READER-STALL-01` measured and removed.

**Why nothing caught it.**

- `ReaderPositionSignalTests.readerScreenDoesNotObserveThePositionItBuildsTheColumnFrom`
  exists for this class of defect, and it is **structurally blind** to it: it
  walks `ReaderView.body`'s reflected tree looking for a `ReaderPosition`. The
  offending read was one level lower, in the column itself, and of a different
  type — and what it left in the tree was an `Int` (the wash token) and a
  `String` (the accessibility identifier), neither of which a type-directed walk
  can distinguish from anything else.
- `scripts/perf-budget.sh` measures decode, resolve and build. It is blind by
  scope, and it passed.

**The fix.** The open request — the cited block and its report budget, the parts
that move per report — is `@ObservationIgnored` on the model. What is published
is `ReaderCitationJump.Wash`: block index and arm token, `Equatable`, assigned
(never mutated in place) and only when it has changed. The view layer never sees
the request. And the two reads that remain moved out of the column's body into
leaves — `ReaderCitationWashState` (a 1 pt overlay carrying the accessibility
identifier and the wash's two-second clock) and `CitationWashLayer` (the tint,
one per row, behind one block) — so even arming a wash re-creates a `Color.clear`
rather than a chapter.

**The guard that replaces the blind one.** `ReaderColumnObservationTests` does not
read the view tree. It evaluates the column's `body` inside
`withObservationTracking` and asks the framework what that body registered, which
is the actual question; a read the body performs is a read it catches, whatever
its type and however it is spelled.

That required a structural change to make the question askable at all:
`ScrollViewReader`'s content closure is `@escaping`, so **nothing** written
inside it is evaluated when `ReaderScrollColumn.body` runs, and a tracking
assertion against that body is green by construction. The column's content is now
`ReaderScrollColumnContent`, a child that takes the one capability it needs from
the proxy (`carryColumn`) as a closure, so a test can build it and run the body
that ships. The suite carries a **positive control** —
`theColumnObservesTheSeekAnchor` — which fails if the tracking registers nothing,
so the negative assertions cannot go quietly vacuous. The first version of this
guard was written against `ReaderScrollColumn.body` and its positive control
failed immediately, which is how the escaping-closure blindness was found.

**Red proof, measured in this worktree.** Restoring the read in the column's
body makes `ReaderColumnObservationTests.theColumnDoesNotObserveTheCitationWash`
red; removing `@ObservationIgnored` from the request makes
`ReaderCraftTests.theCitationRequestIsNotObservable` red (observed:
`(requestPublished.withLock { $0 } → true) == false`). Green after: 355 of 355
in `ReaderFeature`.

**And a correction to this section, because the second half of that proof used to
name a different test and was false.** It read "removing `@ObservationIgnored`
from the request makes `ReaderCraftTests.anOrdinaryScrollDoesNotPublishTheWash`
red". Re-measured on the shipped tree — both tests run under one filter, so the
count is visible and neither result is inferred: 2 tests ran, only the new one
failed, and `anOrdinaryScrollDoesNotPublishTheWash` stayed **green** without the
attribute. Observation registers and invalidates **per keypath** — that test
reads only `citationWash`, and an `_modify` on the distinct `citationRequest`
keypath cannot invalidate an observer that never touched `citationRequest`. So what actually held that test was the property
split, and the attribute shipped with no check standing under it: the production
behaviour was right, one of the two sentences claiming to have proved it was not.

`theCitationRequestIsNotObservable` is the check that was missing. It reads the
**request** — what a view reaching past the wash for the target or the report
budget would do — inside `withObservationTracking`, then drives the noisiest
sequence the request has: a chapter crossed block by block, a jump opened on it,
a landing arming a wash on it. Non-vacuity is self-contained rather than borrowed
from a separate control: the test requires that the tracked value demonstrably
moved (`citationRequest.washedBlockIndex == target`) inside that window, so green
can only mean "the read registered nothing", never "nothing changed". The
attribute is now also named at its definition site, with what does and does not
hold it.

---

## FIXED defect — `READER-CHAPTER-TAIL-UNREACHABLE` (found by WP-READER-STALL-01)

**Found by fixing the stall**, i.e. by being able to drive the drag for the first
time. It is not a budget violation; it is filed here because the stall hid it.

**Symptom.** Reading a chapter to its very end left the reader recorded at
**45 percent read**, and stuck there: three further drags moved nothing. The
chapter-end CTA is gated on 85 %, so on this chapter it could not be reached by
reading at all, and a reader who had finished the chapter would resume in the
middle of it.

**Cause.** The reader's position is the block on the column's top reading line
(WP-READER-SEEK-01, and still is). The column stops scrolling once the last
block's bottom edge is on screen — so every block still *below* the reading line
at that moment can never be measured. The tail of this chapter is a dense run of
short prompts (recap, activation, three self-checks, three reflections), so
fourteen of twenty-five blocks were below the line when scrolling ran out.

**Fix.** `ReaderBlockListView` ends the reading column with a gutter
(`ReaderEndGutter`), so any block — including the last — can be brought to the
reading line. The position rule is untouched. The gutter is zero for lists that
are not the reader's own scrolling column, so a paginated page does not grow a
screen of blank space.

**The size is a decision, and the first one was wrong.** Sized as a full column
height — "the bound that holds for a block of any height" — maximum scroll puts
the last block's *bottom* edge on the column's *top* edge: the last words of the
chapter are off screen above and the reader is left looking at an entirely blank
column, a full screen of nothing at the end of every chapter in scroll mode. The
mitigation claimed for it ("the chapter-end CTA is drawn over it") does not hold
where it matters: `ChapterEndCTA` is gated on `showQuizCTA && !isLoopComplete`, so
it is gone exactly once the reader has completed the loop. DESIGN_LANGUAGE_SPEC
G-3 is binding and nothing recorded a decision.

The gutter is therefore close to the **minimum** the guarantee needs —
`columnHeight − 2 × columnTopInset + readingLineMargin`, applied as a minimum
height for the last *row* rather than as padding after it. It is a minimum, so a
last block taller than the column keeps its own height and is never clipped.

**And the second size was wrong too, in a way nothing could fail on.** Without
`readingLineMargin` that arithmetic lands the last block's top edge *exactly* on
the reading line, so the position rule — `frame.minY <= columnTopInset` — admitted
it only through `<=` holding at **exact equality**. Measured at rest on device,
before the margin (iPhone 17 Pro / iOS 26.5, this lane, instrumented run):

| At the column's maximum scroll | Measured |
|---|---|
| last block's top, below the reading column element's top (XCUI) | **28.0 pt** |
| last block's height | **20.3 pt** (one line of prompt text) |
| reading column element's height (XCUI) | **751.0 pt** |
| what the reader reported | **100 percent read** |

The 4 pt between the 28.0 pt XCUI reads and the 24 pt reading line is an offset
between the XCUI scroll-view element's frame and the SwiftUI coordinate space the
rule runs in — which XCUI cannot read directly. It is inferred, and the inference
is falsifiable: the alternative reading (the block resting 4 pt *below* the line,
with the 100 percent coming from the over-scroll bounce) requires the
second-to-last block to be on the line at rest and to never report itself, and it
does report — so at rest that reading would show 96, not 100. The measurement
therefore says the last block came to rest **on** the line. Either way the margin
was zero or negative, and nothing in any lane would have failed if it had gone
the other way.

`readingLineMargin` is `columnTopInset / 2` = **12 pt**: the last block's resting
top edge has to be `<= columnTopInset` to be measurable and `>= 0` to be on
screen, so it has a 24 pt window and half an inset is the midpoint — the point
furthest from both walls. That buys 12 pt of slack against content below the last
block shrinking and 12 pt against it growing.

**The height range each half holds for, stated.** The gutter is a minimum, so
past its own height the last block *is* the row and its resting top edge is
`columnHeight − columnTopInset − lastBlockHeight`, which slides up the column as
the block grows. In this geometry (column 732.7, inset 24, margin 12, gutter
696.7) that splits the guarantee three ways, and only one part is unconditional:

| Property | Holds for | Past it |
|---|---|---|
| **measurable** (the half the gutter exists for) | a last block of **any** height above the margin (the lower bound stated in the next paragraph) | — no upper bound: the bottom edge rests at `columnHeight − columnTopInset`, the top edge is never below the line, so `isAtTopReadingLine` holds throughout |
| **one margin above the line** | `lastBlockHeight ≤ 696.7` | still reaches the line, but rests higher up: at 708.7 the top edge is on the column's top edge, at 732.7 it is at **−24 pt** |
| **fully visible** | `lastBlockHeight ≤ 708.7` (the visible column) | cannot hold at any offset; the block keeps its own height rather than being clipped, and its **end** is what is on screen |

Round 4, the upper bounds: `ReaderEndGutter`'s own documentation claimed all
three "for a last block of any height, including one taller than the column", and
the only lane that could have failed on that —
`lastBlockIsVisibleWhenItReachesTheLine` — was parameterized `[24, 44, 120, 380]`,
dropping exactly the two heights at which it breaks. Both are corrected: the
sentence now names the range, and that test runs
`[24, 44, 120, 380, 732.7, 1 100]` (red first at 732.7 and 1 100 —
`top → −24.0` and `top → −391.3` against `inset − margin`), with
`theTwoHeightBoundsOnTheRestingPositionAreWhereTheyAreDocumented` pinning a case
either side of each bound.

**The bound the margin has, stated — and, from round 4, checked.** A block is at
the reading line when it *straddles* it, so the last block must also be **taller
than the margin**. Below that it comes to rest wholly above the line, is never
reported, and the chapter's tail is unreachable again — the same defect, missed
from the opposite side. This is a *narrowing the margin introduced*: the
zero-margin form rested the last block on the line and so admitted a block of any
positive height. Measured: the shortest block the journey fixture ends in is
**20.3 pt** against a margin of 12.

Round 4 found the narrowing carried only in prose. The reachability lane was
parameterized `[24, 44, 120, 380, 732.7, 1 100]` — every height two margins or
more above the bound — so a chapter whose last block was shorter than the margin
would have failed to reach its tail with nothing going red. Three things now
hold it, and each states its own bound:

| What holds it | What it grades | Its bound |
|---|---|---|
| `ReaderEndGutterTests.lastBlockReachesTheReadingLine`, now over `[6, 12, 13, 24, 44, 120, 380, 732.7, 1 100]` | the production rule `ReaderTopBlockProbe.isAtTopReadingLine` at 6 pt **below** the bound, 12 pt **on** it and 13 pt above | grades the rule; knows nothing about what any chapter ships |
| `ReaderEndGutterTests.aLastBlockShorterThanTheMarginIsTheStatedBound` | the bound as a bound, at `margin / 2` and `margin + 1` | same |
| `ReaderPositionPathsJourneyTests` assertion 5 | the **shipped chapter**: the last block it renders must measure more than `JourneyRobot.readingLineMarginPoints` | one chapter — the journey fixture, not the catalog. XCUI measures the text element while the rule measures the padded row, so the height read is a **lower bound** on the one the probe sees: it cannot pass while the real block is under the margin, and it can fail conservatively |

The two expectations either side of the branch are unconditional and hold at
every height, 6 pt included: a short last block does travel far enough, and what
it loses is only the straddle. That is asserted (`top + lastBlockHeight <=
columnTopInset`) rather than left out, so the two ways a block can miss the line
are never confused.

**What this bound is really about.** No line of body text renders below 12 pt, so
short text is not the realistic violator — a **zero-height** last block is: a
`ReaderBlock` case added to the model without a matching arm in
`ReaderBlockListView.blockView(for:)` falls through to `EmptyView()` and renders
nothing. Ending a chapter on one makes its tail unreachable, and only assertion 5
would say so.

**Red first, both new checks, on this revision.** Perturbations applied to
production, run, and reverted:

| Perturbation | What went red |
|---|---|
| `height(forColumnHeight:)` → `+ readingLineMargin / 3` (an effective margin of 4 while the documented one stays 12) | the two **new** arguments, on the branch that is new: `lastBlockHeight → 6.0` and `→ 12.0`, `(reachesTheLine → true) == false` and `(top + lastBlockHeight → 26.0 / 32.0) <= (Self.inset → 24.0)`. 23 issues in the suite in total |
| `readingLineMargin` → `columnTopInset / 8` | **only** `theMarginIsTheNumberTheJourneyChecksAgainst`: `(ReaderEndGutter.readingLineMargin → 3.0) == (12 → 12.0)`, 1 issue in the suite. Every other expectation in the file is relative to the constant and stays green — which is exactly why the interlock with the UI-test literal has to be an absolute pin |
| `JourneyRobot.readingLineMarginPoints` 12 → 40 — the check's own bound, because no *content* violator can be authored: no line of body text renders under 12 pt | assertion 5 on device, run alone: `XCTAssertGreaterThan failed: ("20.333333333333258") is not greater than ("40.0")`, `TEST FAILED` after 32.4 s. The height in that message is the fixture's real last block, and it is the **20.3 pt** recorded in the table above — measured again here, by the check itself |

Green after each, restored: **16 of 16**.

**NOT reviewed against DESIGN_LANGUAGE_SPEC — CLOSED by WP-READER-03.** As
shipped by WP-READER-STALL-01 the gutter was a visible change to the reading
surface that nobody had designed: every chapter in scroll mode ended with roughly
a column of empty page below its last block, sized by the reachability argument
above and by nothing else. Disclosed rather than settled, and the disclosure is
kept here because it is what the fix was owed.

WP-READER-03 paid it. The space now carries `ReaderChapterEndMark` — an asterism
over a short rule, in the active reading theme's own tones, which is the
typographic convention for the end of a text (DESIGN_LANGUAGE_SPEC §Reader,
§Identity: chrome is monochrome plus one accent, and the chapter-end call to
action stays the only affordance). It **cannot touch the row's height**: it is a
third subview of `ReaderLastRowLayout`, and that layout computes the row from the
gutter and the block *by index*, so the mark is not an input to `sizeThatFits` at
all. The row's height is still
`ReaderEndGutter.lastRowHeight(gutterHeight:lastBlockHeight:)` over
`height(forColumnHeight:)`, the last block is placed exactly where it was, and
every number in this section is unchanged. `ReaderEndGutterTests` and
`ReaderPositionPathsJourneyTests` were not touched and both still hold.

**Corrected once, on review — `READER-ENDMARK-OVER-PROSE`.** WP-READER-03 first
shipped the mark as `.overlay { ReaderChapterEndMark() }` on `ReaderEndGutter`,
centred in the gutter's own frame. `ReaderLastRowLayout` places the gutter and
the last block **both at the row's top edge**, so that centre landed roughly
`height(forColumnHeight:) / 2` below the last block's *top* — not below the
block. Whenever the last block was taller than about half a column the asterism
and its rule fell inside the block's own vertical extent; subview order draws the
gutter first, and blocks carry no opaque background (the page colour is on the
column), so the mark showed through **between the lines of the closing
paragraph**. On a ~600 pt reading column the threshold is ~282 pt of last block,
which a nine-line closing paragraph at an accessibility text size clears
comfortably — against an acceptance that names AX3 and "no clipped/overlapping
text".

Nothing covered it: `ReaderEndGutterTests` grades the size rules at last-block
heights of 6, 12 and 13 pt and renders nothing, and the chapter-tail render lane
used a single short `Text` at the default size in a 300x480 frame.

The mark is placed by the layout now, from the block height the layout has
already measured, at
`ReaderEndGutter.markTop(rowHeight:lastBlockHeight:markHeight:)`: a clearance of
`cfSpacing48` below the block's bottom edge as an inviolable floor, a 180 pt
reserve at the row's foot for `ChapterEndCTA` as a ceiling that gives way when
the two conflict, and the golden section of the band between them as the resting
place — which for a short last block is within a few points of where the centred
overlay put it, so a short chapter's tail is unchanged. Past
`lastBlockHeight >= height(forColumnHeight:)` the row *is* the block, there is no
blank tail to mark, and the rule names a position past the row's bottom edge, so
the mark is laid out beyond the end of the scroll view's content and is simply
not seen.

Two lanes, neither sufficient alone.
`ReaderChapterEndMarkPlacementTests` runs the production rule over ten
last-block heights from 12 pt to 1,100 pt, pins the monotonicity (the mark may
only ever move *down* as the block grows), and asserts as a fact that the old
centred position was inside a 380 pt block — so the sweep cannot pass on a rule
with nothing to fix. `ReaderCraftSnapshotTests.theEndMarkStaysOffTheProseOfATallLastBlock`
is the rendered half: it crops to the prose band of a 300 pt last block and
requires the shipped composition to differ from the overlay composition it
replaced. Red proof, both measured in this worktree: substituting the overlay
composition back into the shipped case makes the two renders **bit-identical
(0.000 %)**; reverting `markTop` to a centred position makes the placement sweep
red at 380, 500, 696.7, 732.7 and 1,100 pt.

There is still **no committed pixel reference**, deliberately: there is no
owner-approved image to pin against, and the reader's layout moves across OS
releases, which is the surface SNAPSHOT-01 says a bitmap must not fix. What
covers it instead is a pair of self-consistency lanes in
`ReaderCraftSnapshotTests`, compared in-process with nothing committed —
`chapterTailIsDesignedRatherThanBlank` renders the shipped composition against
the same composition with the mark left out, reserving the identical height and
drawing nothing in it (that comparison measured **0.000 %** before the mark
existed), `theEndMarkHasRealInk` grades the mark itself at the harness's standard
bar, and the two tall-last-block lanes described under
`READER-ENDMARK-OVER-PROSE` above cover where it is drawn.

**What holds each half, stated as what each lane actually runs.**

- `ReaderEndGutterTests` grades the **size decision**, in one number — where the
  last block's top edge comes to rest at maximum scroll. It is red on the
  full-column form (`aFullColumnTrailingGutterHidesTheLastBlock`) and on no
  gutter at all (`withoutTheGutterTheTailIsUnreachable`). It renders nothing:
  two of its three inputs are the production rules
  (`ReaderEndGutter.height(forColumnHeight:)`,
  `ReaderEndGutter.lastRowHeight(gutterHeight:lastBlockHeight:)`) and the third
  is `ReadingColumnLayoutModel`, a declared **model** of how the list stacks the
  row into a column. A change to the composition around those rules — which is
  exactly what shipped the blank column the first time — leaves this suite
  green. It is not a pin on the shipped layout and does not claim to be.
- `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`
  is the pin on the **shipped composition**, on device. Four assertions, of which
  the last two are only here:
  - *reachable, as the product states it* — the reader's own measured position
    must reach the chapter's **last** block: `100 percent read`, at rest, with
    the column at its maximum scroll. This is the guarantee itself, run through
    the production probe, in the production coordinate space, against the
    production layout. The 85 % gate does **not** imply it — measured: with the
    list's bottom padding removed this reader came to rest at **90 percent
    read**, past the gate and short of the last block, with every other
    assertion in the journey still green.
  - *visible* — the chapter's last block ("Atomic journey reflection three.")
    must still be wholly inside the reading column when it gets there. Written as
    trailing padding after the last block, this one goes red.
  - *the precondition, against shipped content* (round 4) — that last block must
    measure more than the 12 pt reading-line margin, or it comes to rest wholly
    above the line and can never be reported. Bounded: one chapter, and an XCUI
    text height that is a lower bound on the row the probe measures.

The two are stated together everywhere either is claimed, because neither is
sufficient alone — **measured every way**, iPhone 17 Pro / iOS 26.5,
`-parallel-testing-enabled NO`, one `xcodebuild` at a time:

| Composition of the last row | `ReaderEndGutterTests` | the journey |
|---|---|---|
| shipped (`ReaderLastRowLayout`, gutter as the row's minimum height, with `readingLineMargin`) | **16 of 16 passed** (14 of 14 when this table was first written; round 4 added the upper-bound test and the margin's absolute pin, and widened the reachability arguments from 6 heights to 9) | passed, **30.3 s** re-measured on the revision that carries this row, in a full `ChapterFlowUITests` lane run alone — 98 tests, 16 skipped, 0 failures, 583.3 s, `TEST SUCCEEDED`; 30.1 s and 31.8 s at the two earlier revisions |
| the first fix's form (one full column height as trailing padding *after* the last block) | **10 of 10 passed** (at that revision) | **failed at 38.1 s**, on the last-block assertion and on nothing else — the 85 % gate and the chapter-end CTA both still passed |
| **the list's bottom padding removed** — `.padding(.vertical, columnTopInset)` → `.padding(.top, …)`, nothing else changed | **14 of 14 passed** (at that revision) | **failed at 41.3 s**: "The column came to rest reporting **90 percent read**". Assertions 1–3 — the 85 % gate, the chapter-end CTA, and the last block wholly inside the column — all still passed |

Rows two and three are the whole reason the last two assertions exist. A unit
suite built on a *model* of the layout cannot see either regression: the model
knows `ReaderEndGutter`'s arithmetic and nothing about the padding, the spacing
or the safe area that the resting position is equally made of. Row three is the
margin's own falsification test — the perturbation was applied, both lanes were
run at that revision, and the padding was restored.

**One definition, not two.** The row's height that ships is a *call* to
`ReaderEndGutter.lastRowHeight(gutterHeight:lastBlockHeight:)`, made from
`ReaderLastRowLayout.sizeThatFits` — a `Layout` rather than the `ZStack` this
replaced, precisely so the height is stated once instead of emerging as a side
effect of stacking that the tests could only re-derive by hand.

**Measured after:** the same journey now drags to the chapter end, the reader's
measured position passes the 85 % gate, the chapter-end CTA appears, and the
reader's measured position reaches the chapter's **last block** at
`100 percent read` — all asserted, unconditionally, by
`ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`.

---

## What WP-READER-STALL-01 does NOT deliver

Kept as a heading of its own so it cannot be read as a footnote to a fixed
defect.

**The headline journey is still skipped.**
`CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz` — Discover
→ Detail → Reader → a real reader action → Quiz → a server-graded pass — does not
run. It is blocked one step later than it was: at the **quiz**, by **AX-02-F6**,
not at the reader. Half of that journey is delivered and the other half is not,
and the halves have different owners:

- the **reader** half is delivered and is asserted *unconditionally*, in the same
  lane, by
  `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`:
  a real drag through a whole chapter, to the chapter-end CTA and on to the last
  block of the chapter. Nothing about that is skipped and nothing about it is
  seam-driven;
- the **quiz** half is not this package's. It is AX-02-F6, owned by
  `ChapterFlow/TestSupport` (see the withdrawn-duplicate note below), and it is
  unfixed.

"the reader is fixed" is therefore true, and "the central loop runs end to end"
is not.

**One further open item** is stated where it belongs rather than here: no lane
bounds how large a chapter the now-eager column may be asked to lay out (see
`READER-SCROLL-STALL`, "OPEN RISK").

The second one — the end-of-chapter gutter being a visible change no designer had
reviewed — was **closed by WP-READER-03**, which gave the space a designed mark
without moving any number in this document (see
`READER-CHAPTER-TAIL-UNREACHABLE`, "NOT reviewed against DESIGN_LANGUAGE_SPEC —
CLOSED by WP-READER-03").

---

## WITHDRAWN duplicate — `QUIZ-SUBMIT-STATE-LABEL` was **AX-02-F6**

**This heading is kept as a redirect, not as a finding.** WP-READER-STALL-01
filed `QUIZ-SUBMIT-STATE-LABEL` here as a new defect, owner "unassigned — a
QuizFeature work package", on the symptom it happened to meet. It is the same
defect as **AX-02-F6**, "the hermetic stub serves a quiz session no client can
submit", already measured and filed by WP-AX-02 in
[docs/ACCESSIBILITY-MATRIX.md](ACCESSIBILITY-MATRIX.md) under "Findings routed to
their owning packages" — same fixture, same branch, and an owner that was already
named. Two entries for one defect are worse than none: both read as actionable
and neither is authoritative, and the second one had the owner wrong.

**The owner, corrected.** `ChapterFlow/TestSupport` — `CFStubRoutes.quiz`
(`CFStubRoutes.swift:220`), with `Packages/QuizFeature` owning the behaviour the
fixture is measured against. Not QuizFeature's alone, and not unassigned.

**The cause, which covers both symptoms.** The stub's quiz payload carries
`sessionId` and `questions` and **no `attemptNumber`, no `status` and no
`nextAttemptNumber`**. `QuizModel.sessionCanSubmit` requires all three
(`QuizModel.swift:468-476`), so `requiresSessionRefresh` — and therefore
`requiresServerRefresh` — is true, and `QuizView.primaryAction` takes the
`.refresh` branch (`QuizView.swift:439`), which is chosen **before** the answers
and before `isOnline`. The sticky control therefore offers `Refresh quiz from the
server` in *every* state of the attempt, answered or not.

**What this package contributed, kept because it is evidence for AX-02-F6 and
not a second finding.** With the reader fixed,
`CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz` reads
the whole chapter by dragging, reaches the chapter-end CTA at 85 % read, opens
the quiz and loads its questions — and fails at **25.4 s** on "An unanswered quiz
must not offer a submittable action" (`CentralLoopJourneyTests.swift:171`), i.e.
one assertion *earlier* than WP-AX-02's 20 s wait for an enabled `Submit Quiz`,
on the same branch. Re-measured on the current revision with
`runsJourneysBlockedByAX02F6 = true`, so it is this tree's number; the first
measurement of it, at an earlier revision of this package, was 28.2 s. That
widens AX-02-F6 from "an answered quiz cannot be submitted" to "the attempt is
never in a submittable state at all"; it does not make it a different defect.

**The journey** is kept whole and reports as skipped with AX-02-F6 named
(`JourneyTestCase.skipBlockedByAX02F6`); the reader half of it is not skipped
with it, because the drag is read end to end by
`ReaderPositionPathsJourneyTests` in the same lane. To reproduce: set
`runsJourneysBlockedByAX02F6 = true` in `JourneyTestCase.swift` and run that
test.

---

## FIXED defect — `READER-SEEK-DEAD` (WP-JOURNEY-01 → WP-READER-SEEK-01)

**Fix.** The reader no longer infers its position from `.scrollPosition(id:)`.
Every block in the reading column watches its own rendered frame in the column's
coordinate space (`ReaderTopBlockProbe`) and reports itself when it comes to
occupy the column's top reading line; that report is the single input to
`ReaderControlsModel.reportVisibleTopBlock(_:)`, now the only writer of
`currentTopBlockIndex`. A rendered frame is the *result* of a scroll, so it
follows a gesture, a programmatic `scrollTo` and a position restore identically,
and all four writers of `pendingScrollAnchor` bank a position again. Seeking is
still `ScrollViewReader.scrollTo` — the mechanism the measurements below proved
moves the content — and it now runs from `.task(id:)` rather than `.onChange`,
which also fixes the restore path: the saved anchor is set while the chapter is
still loading, so an `onChange` observer never fired for it at all.

**Proof, with no seam.** `ReaderPositionPathsJourneyTests` runs in the committed
XCUITest lane instead of reporting as skipped, and both journeys pass on iPhone
17 Pro / iOS 26.5: the highlights list's jump-to-note moves the read percentage
off the chapter-opening value (26.3 s), and paging moves it and brings it back
(14.1 s). `ExactResumeJourneyTests.testTheExactReadPositionSurvivesRelaunch` —
the restore half, and the only lane that covers it — now runs too: re-routed off
the drag that `READER-SCROLL-STALL` wedges and onto the jump-to-note path, it
reaches a mid-chapter position, is killed, relaunched, and comes back to exactly
that position (37.3 s). Full lane on the fixed reader: **41 tests, 3 skipped, 0
failures** in 494.2 s — the three being the two real-API smokes and the one
journey `READER-SCROLL-STALL` blocked at the time (see WP-READER-STALL-01
above: that stall is fixed, and the journey is now blocked by a quiz defect
instead). Unit-level pins that fail fast are in
`Packages/ReaderFeature/Tests/ReaderFeatureTests/ReaderPositionSignalTests.swift`,
including the exact geometry this defect turned on (a seek that leaves an 8 pt
sliver of the previous block on screen must still report the block seeked to).

**Red-team: each mechanism reverted on its own, and what went red.** Each row was
run — package rows with `swift test --package-path Packages/ReaderFeature
--parallel`, XCUITest rows on iPhone 17 Pro / iOS 26.5 — against the fixed tree
with only the named line changed, and restored before the next:

| Reverted | Lane that fails | Fails as |
|---|---|---|
| `reportVisibleTopBlock` stores the index as given (clamp + `private(set)` dropped) | package tests | "a position outside the chapter is clamped, never stored as given" — stores 9 999 and −3 |
| `ReaderTopBlockProbe.isAtTopReadingLine` → "topmost visible block" (`maxY > 0`) | package tests | 4 tests, including the 8 pt-sliver case this defect turned on, and "contiguous blocks name exactly one block at the reading line" (5 claim it) |
| `ReaderPagination` publishes page indices as block indices | package tests | "every page reports the block it starts on…" (`[0, 1, 2]` ≠ `[0, 2, 5]`) and the clamp test |
| `ReaderScrollColumn`'s `.task(id:)` seek → `.onChange` | XCUITest | `testTheExactReadPositionSurvivesRelaunch` fails at 86.5 s: `Timed out after 40s waiting for: the reader to resume at exactly 9 percent read` — the relaunched reader is back at the top of a chapter it was 9 % into, which is the restore the `onChange` observer never sees |
| `ReaderControlSurface.reportPageOnScreen` made a no-op (the sink both the swipe and the rendered page land in) | package tests | 3 tests: "turning a page moves the reader's measured position", "the page on screen reports the block it starts on", "a seek in paginated reading asks for the anchor's page and reports the page that renders" |
| `seekPaginatedReadingToPendingAnchor()` publishes its own ask again (writes through `pageSelection`) | package tests | "a seek in paginated reading asks…" at "a seek published its own intent as the reader's position, before any page rendered" (`currentTopBlockIndex → 4` ≠ `openedAt → 0`) |
| `.reportsVisiblePage(…)` deleted from `ReaderPaginatedView` | XCUITest | `testTurningPagesMovesTheReadersMeasuredPosition` fails at 33.4 s: `Timed out after 20s waiting for: the reader to report the page it has measured on screen` — the pager pages perfectly and measures nothing |
| `ReaderVisiblePageProbe.isPageOnScreen` → every laid-out page claims the reader (`page.width > 0`) | package tests | 3 tests, including "contiguous pages name exactly one page on screen, at every point of a swipe" (4 claim it) |
| `ReaderView` observes `currentTopBlockIndex` again instead of `measuredPosition` | package tests | "the reader screen observes the whole position, not just the block index" — no `ReaderPosition` anywhere in the view tree the reader builds |

That red-team is why the paging and restore rows exist at all. As first shipped,
reverting either turned **nothing** red: the paginated pin called the sink
directly instead of writing the page, and the only test that could have caught
the `.task(id:)` regression was skipped. Both are now covered — paging by pins
that go through the production write path and are not `#if os(iOS)` (the
committed `swift test` lane runs the packages on macOS, and the committed
XCUITest lane runs only `ChapterFlowUITests`, so an iOS-gated test inside a
package is not a lane at all), by the page-on-screen rule itself, and by a
journey that pages **back** and requires the reader to keep naming the page in
front of them; and the restore path by the re-routed resume journey.

The original finding follows, unedited.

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

**Consequence for the suite** *(as filed)*. `CentralLoopJourneyTests`'
`testDiscoverToDetailToReaderActionToGradedQuiz` and `ExactResumeJourneyTests`'
`testTheExactReadPositionSurvivesRelaunch` cannot pass: between this defect,
`READER-SCROLL-STALL` and `READER-PAGEMODE-POSITION-DEAD` there is no way —
gesture or seam — to give the reader a position it has measured.

*Update after the fix.* Both journeys reached their mid-chapter position by
**dragging**, so fixing the position signal did not on its own re-enable either
— the gesture they used is the one that wedges, and the expectation in the line
below was wrong about that. What it re-enabled directly is
`ReaderPositionPathsJourneyTests`, which drives the two product paths a UI test
can reach without dragging.

*Update after the red-team.* `testTheExactReadPositionSurvivesRelaunch` runs too
now. It does not need the drag — only a mid-chapter position — so it takes the
jump-to-note path the journeys above proved, and it is the only lane that
exercises a *restore*. One journey was still skipped at that point and named
`READER-SCROLL-STALL`:
`CentralLoopJourneyTests.testDiscoverToDetailToReaderActionToGradedQuiz`, which
has to read all the way to the chapter-end quiz CTA.

*Update after WP-READER-STALL-01.* That stall is fixed, and the drag is driven
through a whole chapter by
`ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`.
The central-loop journey is still skipped, but by a **quiz** defect now
(**AX-02-F6**, see the withdrawn-duplicate note above), not by anything in
the reader.

**Owner.** Fixed by WP-READER-SEEK-01. *(Filed as: "Fixing `READER-SEEK-DEAD`
alone re-enables both journeys even if the scroll stall is still open, so it is
the cheapest of the three." — half true: it was the cheapest, and it re-enabled
the two journeys that do not drag.)*

---

## FIXED defect — `READER-PAGEMODE-POSITION-DEAD` (WP-JOURNEY-01 → WP-READER-SEEK-01)

**Fix.** `ReaderPagination` is now the one mapping between blocks and pages, held
next to `blocks` on `ReaderControlsModel` and rebuilt with them, and the block a
page reports is that page's **first** block: the top of what the page turn
actually brought on screen, a floor the reader has demonstrably reached rather
than an estimate of how much of a scrolling page they went on to read.

Two things report a page, and both of them are pages that have already rendered:

- **A swipe** is `TabView` writing its own selection *after* the turn, through
  `ReaderControlSurface.pageSelection`.
- **The page on screen**, however the pager got to it, measured from that page's
  own rendered frame (`ReaderVisiblePageProbe`, the pager's axis of the same rule
  `ReaderTopBlockProbe` applies to the scrolling column) and reported through
  `ReaderControlSurface.reportPageOnScreen`.

The second is what carries a **seek**.
`seekPaginatedReadingToPendingAnchor()` writes the pager's selection and reports
nothing: `TabView` does not write a programmatic selection back, and is not
obliged to adopt one (a selection written in the same update the pager is first
built — the saved-position restore — or written during a swipe can be ignored).
Reporting it anyway would publish a position off a page turn that may not have
happened, which is the one thing `reportVisibleTopBlock` documents it will not
accept. So a reader who switches presentation mid-chapter keeps their place in
both directions, and keeps it because the page they asked for is the page in
front of them rather than because the app assumed it was.

The reader's page indicator is driven by the same measurement, and is absent
until a page has been measured — which is also what makes the mechanism visible
to a lane with no debug seam.

**Measured while building it:** `TabView(.page)` hosts each page separately, so
a coordinate space *named on the pager* is not resolvable from inside a page.
Written that way the probe reported nothing at all and the journey below failed
at 20 s. The pager's own frame is therefore measured where the pager is built and
compared against each page's frame in the **window**, the one space both can be
measured in. The failure mode was chosen deliberately either way: a page that
cannot tell where it is reports nothing rather than claiming the reader.

**Proof.** `ReaderPositionPathsJourneyTests.testTurningPagesMovesTheReadersMeasuredPosition`
runs with no seam and now pages **back** as well as forward: the position has to
follow the reader in both directions, and the page indicator has to name the page
the reader is on at each step — a pager that renders perfectly and measures
nothing cannot satisfy that, and neither can one that lets every laid-out page
claim the reader. The block/page mapping, the page-on-screen rule and the
"a seek asks, and reports only what renders" contract are pinned by
`ReaderPositionSignalTests`.

The original finding follows, unedited.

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

**Owner.** Fixed by WP-READER-SEEK-01, along the line above.

---

## FIXED defect — `READER-PROGRESS-STALE-ON-SWITCH` (found reviewing WP-READER-SEEK-01)

Not a budget violation. Filed here because it is the same defect class as the
two above — a number on screen that stopped following the reader — and because
it was found on a line the seek fix had already edited.

**Symptom.** The reader carried **two** read percentages, on one screen, and a
depth or tone switch made them disagree. `ReaderControlsModel.readPercent` is
derived live (`currentTopBlockIndex / blocks.count`) and drives the chapter
scrubber and the ToC sheet. `ReaderModel.readPercent` was a cached copy, and the
only thing that refreshed it was `ReaderView`'s
`.onChange(of: controlsModel.currentTopBlockIndex)`; it drives `ReadingProgressBar`,
the iPad ToC sidebar, and the `showQuizCTA` / `isAtChapterEnd` gates.

A depth or tone switch — one of the four writers of `pendingScrollAnchor` this
package exists to make honest — rebuilds `blocks` while `rebuildContent`
deliberately **preserves** `currentTopBlockIndex`. The index does not change, so
the observer never fired, and the re-measurement could not rescue it either:
`reportVisibleTopBlock` returns early when the measured block is the one it
already holds.

**Consequence.** A reader at block 34 of a 100-block `hard` variant (35 %) who
switches to `easy` (40 blocks) is at 87 % of what they are now reading. The
scrubber says 87 %, the progress bar keeps saying 35 %, and `showQuizCTA` —
gated at 0.85 — stays false, so the chapter-end quiz CTA never appears for a
reader who has effectively reached the end of the variant in front of them. The
inverse switch strands the CTA on screen a third of the way through a chapter.

**Fix.** A position is a block index *and* the chapter length it is an index
into, so it travels as one value: `ReaderControlsModel.measuredPosition`
(`ReaderPosition`). `ReaderView` observes that pair, and a rebuild that changes
the denominator moves the reader's progress exactly as a scroll that changes the
numerator does — through the same single call into
`ReaderModel.didScrollToBlock`, so there is still one path and no second owner.

**Proof.** `ReaderPositionSignalTests` — "the reader screen observes the whole
position, not just the block index" reads the view tree the reader actually
builds and requires the observed value to be the whole position (narrow it back
to the index and the value is not in the tree at all), and "a rebuilt chapter
moves the reader's position even when the block index does not" pins the model
side.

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
