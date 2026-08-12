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
| Memory — library + reader open (1 large book) | ≤ 120 MB | `UNEVALUABLE` on device. The one deliberate in-memory addition since is bounded and enforced — see budget **P-2** | Instruments › Leaks + Allocations |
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
| P-1 | Library list scroll — repeat cover request | repeat request ≤ 25% of one decode of the same payload at the same size | **0.001×** (6.8 µs vs a 6 314 µs decode) |
| P-2 | Decoded cover cache memory | never exceeds its declared byte ceiling; an oversized entry is skipped, not allowed to empty the cache | holds, ceiling 24 MB in production |
| P-3 | Storage screen — inventory passes per load | exactly **1** pass per screen load; ≤ 1 further pass per delete | 1 (was 2) |
| P-4 | Storage screen — one inventory pass | ≤ 40× the bare file-system probe floor it cannot go below | 1.86× |
| P-5 | Reader open — main-actor pre-render work | ≤ 1× the chapter's JSON decode | 0.046× |
| P-6 | Chapter turn / depth switch | ≤ 3× the open path's resolve+build | 1.011× |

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

**What it costs.** Memory, deliberately: `decodedCacheCapacity` = 24 MB of
decoded pixels, bounded in *decoded bytes* rather than entry count, because
bytes are what actually occupy memory. Budget **P-2** enforces the ceiling and
proves an entry too large to fit is skipped instead of emptying the cache. This
is the one memory addition in this package and it is why the 120 MB device
figure above is called out as still unmeasured.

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
contributes nothing to the total. `LibraryFeatureTests`'
`listedDownloadsAccountForEveryStoredByte` pins that identity so it cannot
drift.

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

`ReaderContentView` — which rebuilds its block array in `init` and would be a
per-body cost — was inspected and is reachable only from `#Preview`s. The live
reader renders `ReaderControlsModel.blocks`, built once. Nothing to fix.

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
