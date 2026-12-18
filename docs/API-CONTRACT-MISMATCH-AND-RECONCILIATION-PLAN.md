# ChapterFlow — iOS ↔ Backend API Contract Mismatch: Findings & Reconciliation Plan

| | |
|---|---|
| **Status** | WP-CONTRACT-01 merged through iOS PR #120; WP-CONTRACT-01F MERGED as PR #122 (5df81f7722e856130854add1590585acddb9d6e7, 2026-07-14), ancestry verified by W0-RECONCILE on 2026-09-27. (The earlier status said WP-CONTRACT-01F remained unmerged pending exact-head draft-PR workflows.) |
| **Severity** | was P0 for native launch (the app could not load *any* real data from production) |
| **Date** | 2026-07-10 analysis and tolerant-client repair; backend-owned contract work finalized from merged source 2026-07-14 |
| **Discovered** | First on-device run against production, during Phase 0 device bring-up |
| **Scope** | iOS client (`Chapterflow-IOS`) ↔ current backend source (`ChapterFlow`); deployed compatibility is recorded separately and is not inferred from source main |
| **Owner decision required** | None for fixture generation. Product/security decisions and deployment verification remain explicit blockers where listed. |

> This document is self-contained. It explains the bug, the root cause, why it went undetected,
> the full verified scope, the trade-off analysis, and the phased plan. §0–§13 preserve the original
> analysis as explicitly historical context; the **Implementation Record** below documents what was actually
> built, what the analysis missed, and what remains.

## WP-CONTRACT-01 control plane and WP-CONTRACT-01F follow-up (2026-07-14)

### Final merged-backend checkpoint

Backend PR #402 was squash-merged into backend `main` as
`6a792cf2572f585e56ce5dbb181307955c1896a8`. The squash commit has sole parent
`968ff67ecafbed7e8e1d4c7b77badf507cfc5aee`, has the same tree as the former PR head
`0ee789788c155505e039651b19483e37b41d28ff`, and is the latest commit on backend `main` that
changes `contracts/native-ios/v1/contract-bundle.json`. Backend push-to-main CI run
`29300772440` completed successfully with all 11 jobs passing. This establishes merged source
provenance only; it is not evidence of deployment or deployed-backend compatibility.

iOS PR #120 merged through real merge commit
`72d4a1a90a6f360479dfccfda5cafd7f193af7b5`, whose parents are prior iOS `main`
`16d9b17c2743f40656ac9617af13eece51e1afc4` and PR head
`04781abf338928003682e1fa2754e50490c5db25`. The merge commit and PR head share tree
`c6319d52967d3e2fa97e12b4c7aecb7b6c58deb0`; this was neither a squash nor an inferred
integration. The prepared source snapshot remains
`8fec3a3a2ae21af87a799334949491fd90d9af72`, including scanner remediation
`7f9080fb503c3ad9a0010af0f7744cfd21cd288e`; the separate manifest commit is
`5dec724e77f04e91aecf321c60280bdbbf71a083`. The historical scanner suite remains **66/66**
canaries, including both alternate-normal-return reproductions.

The final iOS overlay is generated from a clean detached backend checkout at the squash commit
with `sourceRevisionPhase: "merged_backend"` and trusted ref `refs/remotes/origin/main`:

| Evidence | Final value |
|---|---|
| Backend source and trusted-main revision | `6a792cf2572f585e56ce5dbb181307955c1896a8` |
| Overlay SHA-256 | `c004d42cdcb0e60e4acc5f0d94c0fb349bef6261a029348ccf952edf993dfd5f` |
| Backend committed-input-tree SHA-256 | `2f9caf4485a4f7af52dcbeaebe0b00100a458bdcfcfa285d839955a916c5bf98` |
| Generator-tree SHA-256 | `50c49dff44d58fc2cc0c36cd58826987e5370953a6db4f9c388a92b563d4b056` |
| iOS manifest SHA-256 | `03a2b3295fc6dd97dc4f06c6a1189c6b70924424cb056157adf4839ee1b0fd05` |
| Operation-key SHA-256 | `b24a9ad2861744ad127ce1aca976c13b621fdb7460fc8cd9b9d5669ec9468174` |
| Producer-variant SHA-256 | `6c52d6b0f465d50f0e68d5a98cca273f90c8611c3b962f1d8f7d36d1f292ba20` |
| Producer-identity SHA-256 | `9f1c75e50035022d7b46da7be173fec2f265a58110f77504c9e7d247bd8ea453` |
| Relational-record SHA-256 | `03103dcada4b7ae3ed2763372dda873aa504a75c18ae4553e91cc71f17007a78` |
| iOS source-input-tree SHA-256 | `9f1b7285c945cee0f457535066fd7be664b7d28973ffb71b13ac67889c97377e` |

Inventory and coverage remain exactly **83 operations / 93 producers / 29 matrix rows / 93
relations**, **0 full / 60 partial / 23 blocked**, **6/93** exact request-factory proof, and
**24/60** production success-decoder/cache proof. The four source-proven request corrections remain:

1. public book detail and download manifest use unauthenticated `GET`;
2. the retained `postTier` factory sends `GET` without a body;
3. both audio-plan factories send ordered `mode=plan`;
4. the retained `postOnboardingProgress` factory sends `PATCH`.

The 23 blockers and their closed owners remain unchanged. `quiz-submit.post` remains
blocked/unproven and fail-closed; no `/passed`, `/scorePercent`, or `/unlockedNextChapter` success
fixture was invented. No backend deployment, production call, physical-device session, real-API
test, release action, or deployed-backend compatibility claim is part of this checkpoint.

### Independent assessment and reproduced pre-fix failures

The independent verifier returned **FAIL** on the previous backend and iOS heads: two P1 integrity
failures, three P2 contract-evidence/semantic failures, and additional P3-class evidence and
regression-test gaps. This remediation does **not** claim that independent verification now passes;
a fresh verifier must inspect the new heads.

All ten reported defects were reproduced before the proof model was changed:

1. `committed_backend_branch` accepted a stale ancestor that lacked the generator and bundle.
2. Dirty relevant route/serializer bytes were hashed while provenance still named clean `HEAD`.
3. An unmerged PR head could be labeled `merged_backend`.
4. Swapping analytics track/beacon producer evidence preserved the flattened digest and passed.
5. Moving `commitment.get` between matrix rows preserved the global sets and passed.
6. Replacing matrix-summary membership while retaining operation and row names passed.
7. `account-delete.post` and `export.get` were misclassified as
   `recent_auth_active_user`.
8. All 23 blockers lacked an explicit closed resolution owner.
9. The broad iOS authority-pointer test passed through a test-local helper instead of production
   decoding/mapping.
10. The positive provenance canary itself accepted an unmerged branch head as `merged_backend`.

The remediation adds committed negative canaries for these bypasses, including constant-count
producer reassignment, operation-to-row reassignment, duplicate/missing relations, method/route
drift, producer symbol/path drift, stale and dirty sources, false merged provenance, and valid
branch, normal-merge, and squash-merge cases.

A subsequent fresh review found additional raw-substring and dead-witness risks in the iOS source
scanner. The final scanner now lexes comments/strings, balances complete function signatures,
requires terminal factory return expressions, binds direct endpoints through their real function,
variable, and transport callsites, binds analytics constants through the sent URLRequest, and
rejects shadowing/reassignment. Its 35 canaries include the reproduced comment, string, default
closure, dead closure, wrong transport, shadowing, and request-reassignment mutations.

A final cross-repository review then reproduced the same raw-text witness class in the backend
route-method fence: a comment or string containing an old exported method could satisfy the fence
after the executable handler changed. Backend commits
`7d3de18d34f34ef95aa48a767cc4bb4184a19867` and
`b34efa4a04478c02af55976c69cab7ca84c9f3a5` replace that regular expression with a fail-closed
TypeScript AST check for a runnable, top-level, named exported function. Committed canaries cover
line/block comments, string/template literals, real method drift, declaration-only functions,
default exports, and the valid named-export case.

### Independent iOS inventory authority

iOS is now the sole generator authority for
`contracts/native-ios/v1/ios-source-inventory-manifest.json`. The backend consumes and validates a
byte-identical copy; it does not generate the iOS authority that it is checking. The dependency
sequence is:

- I1 `3bc162719cebda98744b05d261242bd5868841c6`: add the iOS-owned mapping, generator, and
  relational canaries.
- I2 `d65d7268c937ac9c571dd7bf165f701f9e8b7549`: pin the generated manifest.
- I3 `ff13d4b3f0f9495ab2f3fa673d205c216f1d2629`: harden cross-repository provenance checks.
- I4 `121864285c460fb911dba72ca720a989b97e5d53`: structurally bind source expressions and
  correct analytics producer identities.
- I5 `5a349bd27e7f47994c7509a71754bc3c93d7619d`: repin that structural inventory.
- I6 `0b0f6bc8399b18e0abd75c0a444af9cf6fe98d40`: bind evidence to terminal/live callsites and
  close shadowing/reassignment paths.
- I7 `e15db4bd81d5b3604767fbdc672bdf524f1ed182`: repin the final reviewed inventory.
- I8 `93fa4e7950d0fde26b166575cd2bf2d0480c468d`: pin the reviewed backend overlay and validator
  output without changing the iOS-owned inventory provenance established by I6/I7.
- I9 `c8cc60b6cc8e287234c9330629a5489d6f797456`: apply the SwiftLint-only formatting correction in
  the inventory canary suite.
- I10 `2ee007fb65a046d4fe88af64b07ffb4fcb63e18b`: repin the overlay after backend method-fence
  hardening. The following documentation-only commit records I10 and does not change either
  generated artifact; its SHA is reported in the draft PR because a commit cannot embed its own
  final object ID.

The manifest proves 83 operations, 93 production producers, 29 matrix rows, and 93 relational
records. Each record has exactly 11 fields: operation ID, method, route template, matrix-row ID,
operation-variant ID, producer kind, producer symbol, producer source path, stable variant suffix,
source method expression, and source path expression. Its provenance hashes exactly 584 Git-object
inputs: all 582 production Swift source files plus the mapping and generator. Those hashes prove
the committed historical artifact from its pinned revision; they are not a requirement that an
ongoing development worktree remain byte-identical to that older revision.

The pinned manifest SHA-256 is
`03a2b3295fc6dd97dc4f06c6a1189c6b70924424cb056157adf4839ee1b0fd05`; the relational-record
SHA-256 is `03103dcada4b7ae3ed2763372dda873aa504a75c18ae4553e91cc71f17007a78`, and the 584-input
Git-object tree SHA-256 is `9f1b7285c945cee0f457535066fd7be664b7d28973ffb71b13ac67889c97377e`.
Backend validation requires one exact registry match per manifest relation and derives matrix
membership from those records instead of trusting flattened counts or summary sets.

### Ongoing incremental drift verification

The unmerged WP-CONTRACT-01F branch is intended to keep the committed manifest and backend copy
unchanged while separating two proofs:

1. Historical provenance executes the generator and mapping from the manifest's exact
   `iosSourceRevision` in a clean detached checkout, reads the pinned Git objects, and requires an
   exact byte reproduction of the committed manifest.
2. Current-worktree drift scans every production Swift source, validates the same 83 operations,
   93 producers, 29 matrix rows, and 93 canonical relations, and compares request method, route,
   query, authentication, body wire identity, producer identity, source path, and matrix ownership.
   Comments, views, models, design tokens, computed properties that neither expose/produce
   `Endpoint` nor alter request wire identity, and other non-contract bytes do not require a
   manifest or backend repin.

The current verifier has its own content-addressed policy lock in
`contracts/native-ios/v1/incremental-drift-policy.json`. Changing verifier logic, the historical
generator, or the source mapping fails closed until the corresponding evidence is deliberately
regenerated and reviewed.

The pre-remediation P1 was reproduced exactly with
`typealias Factory<T> = @Sendable () -> T` and a stored `Factory<Endpoint>`: the focused test failed
with `AssertionError: DriftError not raised` (`1 test in 58.653s`). The branch now contains a
bounded masked-source type parser and recursive alias resolver with positional generic
substitution, lexical/module ownership and shadowing, alias chains, and cycle, arity, depth, node,
token, ambiguity, and incomplete-proof diagnostics. File/type-scope functions, subscripts,
computed properties, and stored closure/function initializers are discovered independently of
their declared spelling. Unsupported Endpoint-bearing aliases and unresolved escaping flows fail
closed; a proven local, nonescaping, direct-call-only value may pass.

The initial implementation passed all 132 then-current incremental canaries, and the unchanged
historical generator/scanner passed all 66 canaries. Two authorized remediation passes expanded the
incremental suite to 153 canaries and fixed the original alias bypass plus independently found
type-erasure, trailing-closure, namespace-metatype, attributed/access-level import, concrete
carrier, and shadowing variants. The final independent review nevertheless found one P2 false
positive: in `return send(make())`, where local `make = Endpoints.getBooks`, the verifier treats
the direct-call-only local factory as escaped merely because its name occurs in a return
expression. The valid sample typechecked, but semantic comparison rejected `debug` as an
unexpected producer. The full final 153-canary run was therefore stopped and no draft PR or
exact-head GitHub CI conclusion exists. WP-CONTRACT-01F is not complete or merge-ready.

The backend manifest byte-identity check, merged-backend provenance, canonical bundle generation,
**0 full / 60 partial / 23 blocked** coverage state, and all 23 blockers remain unchanged. This
follow-up changes development drift verification only; it provides no deployment or
deployed-backend claim.

#### Owner-authorized final local-use classification correction

The preceding **NOT MERGE READY** paragraph is retained as the exact historical checkpoint that
triggered this final cycle. The owner subsequently superseded the two-pass remediation ceiling and
narrowed the architecture: a function-local reference such as
`let make = Endpoints.getBooks` is consuming dataflow, not an independent producer. Each occurrence
is a direct invocation only when the identifier is the immediate syntactic callee, including
`send(make())`, `return try await send(make())`, and `(make)()`. Bare return, bare argument,
assignment/storage, collection/tuple placement, captured closure use, and unsupported ambiguity
remain fail-closed escapes. Producer status still comes from a file/type stored value, an enclosing
declared or resolved Endpoint-carrying result, direct Endpoint/native-wire construction, or an
existing mapped analytics transport.

The exact pre-fix Swift sample typechecked, while the focused verifier canary rejected
`debug() async throws -> Response` as an unexpected producer (`1 test in 21.542 seconds`). The
bounded immediate-use-role classifier replaced the ancestor-`return` heuristic without adding a
general Swift parser. The exact canary then passed (`1 test in 22.935 seconds`; 23.08 seconds wall
time). Five pure structural classifier tests cover direct, nested, parenthesized, repeated and
branched invocation plus bare return/argument/storage/collection/tuple/capture/ambiguous escapes;
they complete in 0.001 seconds. A separate local Endpoint value retains its prior result-flow proof
and is not processed as a function value.

Final local evidence on verifier digest
`20fac4a9dc26736612e5a96b1de84e57c58d7aa1d4a45435f1c5749fdfb59c58` is:

- complete incremental suite: **162/162** in 2,680.016 seconds;
- unchanged historical generator/scanner: **66/66** in 50.254 seconds;
- production verifier: **83 operations / 93 producers / 29 matrix rows / 93 relations** in 26.11
  seconds, with exact reproduction from 584 pinned Git-object inputs;
- merged-backend provenance and `refresh-fixtures.sh --check`: pass against clean backend revision
  `6a792cf2572f585e56ce5dbb181307955c1896a8`; all 53 backend contract tests passed and two generated
  overlays were byte-identical;
- policy schema v2 and stale-digest canary: pass; unsupported or ambiguous local uses remain
  fail-closed;
- shellcheck, Bash syntax, actionlint, changed-YAML parse, strict SwiftLint (0 violations in 742
  files), and diff/conflict guards: pass.

The single fresh scope-frozen read-only review returned **CLEAR** with no valid P0/P1/P2 finding.
Its novel exhaustive enum-switch `Response` consumer, using both `builder()` and `(builder)()`, was
accepted; its bare `return builder` counterpart was rejected as an unmapped Endpoint factory
producer and independently classified as an escape. The reviewer also rechecked mapped method
drift, an unrelated generic `Endpoint` alias producer, stale policy digest, historical provenance,
current production semantics, workflow triggers and unconditional fail-closed steps.

The historical manifest, bundle, backend manifest copy, mapping, generator, generator tests and all
production Swift remain unchanged. This local record deliberately does not preclaim a draft-PR URL
or GitHub workflow conclusion; exact-head workflow evidence remains required before the final merge
verdict and does not make WP-CONTRACT-01F merged.

### Exact backend provenance and artifacts

The backend's checked-in canonical bundle intentionally remains self-reference-safe with
`sourceRevision: null`, `sourceRevisionPhase: "uncommitted_backend"`, and
`committedInputTree: null`. The iOS bundle is a generated overlay over the actual backend squash
commit `6a792cf2572f585e56ce5dbb181307955c1896a8`, using trusted backend-main ref
`refs/remotes/origin/main` at that same revision and phase `merged_backend`.

The overlay SHA-256 is
`c004d42cdcb0e60e4acc5f0d94c0fb349bef6261a029348ccf952edf993dfd5f`; its committed input-tree
SHA-256 is `2f9caf4485a4f7af52dcbeaebe0b00100a458bdcfcfa285d839955a916c5bf98`.
Provenance binds 120 present inputs and seven expected-missing route paths to exact Git-object
bytes, then requires matching worktree bytes. It also requires a full source commit equal to
`HEAD`, a non-shallow repository, an explicit trusted main ref, the latest contract-changing
revision, and phase-correct integration evidence. Consequently, stale ancestors, dirty/staged or
unexpected untracked inputs, absent required blobs, false merged revisions, missing trusted refs,
and already-integrated branch-phase revisions all fail closed. `merged_backend` requires the exact
source revision to be reachable from the trusted main ref; branch integration additionally handles
normal and squash histories through exact ancestry/blob-history checks.

### Authentication, blocker ownership, and authority evidence

`account-delete.post` and `export.get` now use the closed class `recent_auth_user`: a Cognito
`id_token`, `requireUser`, and `requireRecentAuth` are required, while the active-account guard is
intentionally bypassed. Exact source evidence is pinned by merged backend revision
`6a792cf2572f585e56ce5dbb181307955c1896a8`; the behavior-source baseline remains
`968ff67ecafbed7e8e1d4c7b77badf507cfc5aee`:

- `app/app/api/book/me/account/delete/route.ts:31-40` — `POST` calls `requireUser` and then
  `requireRecentAuth`; lines 42-55 enforce the `{confirm:"DELETE"}` body.
- `app/app/api/book/me/export/route.ts:337-340` — `GET` calls `requireUser` and then
  `requireRecentAuth`.
- `app/app/api/_lib/auth.ts:131-199` — Cognito `id_token` verification/identity mapping and the
  `requireRecentAuth` implementation.
- `app/app/api/book/_lib/account-guard.ts:13-27` — documents the intentional active-account-guard
  bypass for delete and export.

Account deletion remains an iOS-owned request mismatch. No runtime route or account behavior
changed.

All 23 blockers now have a closed resolution owner, rationale, concrete evidence, dependency where
known, and decision status:

| Owner | Count |
|---|---:|
| `backend` | 3 |
| `coordinated` | 7 |
| `ios` | 6 |
| `product_or_security_decision` | 7 |

Authority evidence is no longer conflated:

- 51 operations have structural synthetic-fixture authority proof.
- Four have deletion tests through production iOS decoders/mappers:
  `models.chapter-progress.authority-deletion`, `models.quiz-progress.authority-deletion`,
  `models.entitlement.authority-deletion`, and
  `social.own-profile-identity.authority-deletion`.
- One is blocked/unproven: `quiz-submit.post`. No success fixture is invented; `/passed`,
  `/scorePercent`, and `/unlockedNextChapter` remain unproven, owned by iOS under `WP-SYNC-02`.

Structural fixture presence is not represented as production-consumer proof. Partial operations
without an executed production deletion test retain an explicit `native_authority_consumer_proof`
gap with an owner and dependency.

### Deterministic refresh, CI, and honest limits

The iOS refresh flow never copies a manifest from the backend. It independently regenerates the
iOS manifest from exact Git inputs, compares it byte-for-byte with the backend-consumed copy, runs
the backend Git-graph and exact-byte verifier, checks the canonical bundle, generates the overlay
twice, requires byte-stable output, and copies or checks only that overlay. The separate contract
drift workflow uses full Git history, an explicit trusted main ref, relational canaries, Models,
Networking, and SocialFeature authority consumers, plus secret/PII and deterministic-output checks.

Coverage remains deliberately honest: **0 full / 60 partial / 23 blocked**. Only 24 of 60 partial
operations execute the canonical success payload through a production decoder plus cache
round-trip, and only six of 93 producers have exact runtime factory tests. `reflection.post` and
`gift-claim.post` retain structural/native authority-consumer gaps. Route-specific error coverage
is not exhaustive, source fences are selected direct evidence rather than a transitive dependency
closure, and no physical-device, deployed-backend, production-runtime, or release claim is made.
These remain explicit P2/P3 limitations, not evidence of full coverage.
This remediation changed proof tooling, fixtures, tests, CI, and documentation only: it added no
runtime route, changed no product behavior, performed no deployment, and touched no release,
App Store, TestFlight, StoreKit, or signing state.

---

## Historical Implementation Record (2026-07-10; operationally superseded)

The evidence below records the earlier reconciliation work at its dated revision. Any workflow,
credential, deployment, or production-probe instruction in this historical record is not a current
WP-CONTRACT-01 action or attestation; the current static provenance limits in the preceding section
control.

**Direction taken: Option A (client-side tolerant reconciliation), implemented on
`feat/api-contract-reconcile`.** All 17 packages pass (2,065+ tests) and the app builds for the
iOS 26 simulator. Highlights, including findings BEYOND the original analysis:

### I.1 Ground truth used
- **Deployed commit identified:** production runs sha `19b44fac` (the B1 squash-merge, deployed
  2026-07-02, per the deploy.yml run history) — NOT current web `main`. All authed shapes were
  derived from that exact commit's serializers (a detached worktree), with file:line provenance
  in the new test suites. B1 IS live (probe: garbage Bearer → `401 invalid_token`).
- **Verbatim public captures** now live as contract fixtures:
  `Packages/Models/Tests/ModelsTests/Resources/prod_{catalog,search_index,book_detail}.json`
  (110-book catalog, captured 2026-07-10).

### I.2 What the analysis under-scoped (found during implementation)
- `GET /book/me/progress` → `{summary, books:[…]}` envelope (not `{progress:[…]}`), items carry
  `completedChapters` array / `lastOpenedAt` / NO `totalChapters`.
- `GET /book/books/{id}` → wrapped `{book:{…}}`; manifest chapters send `minutes` + `id`+`chapterId`.
- Chapter/quiz routes send a TRIMMED `progress` (no `bestScoreByChapter`) → reader/quiz decode failed.
- `POST /quiz/submit` returns `{quiz: <session>, progress}` — the grade lives in `quiz.result`
  (`correctAnswers`, `nextAttemptAvailableAt` renames) → adapter derives the flat `QuizAttemptResult`.
- `/me/streak` → flat + `shieldsHeld`/`lastActiveDate` renames; `consistencyScore` is a number.
- `/me/dashboard` → the WEB homepage aggregate (no `dashboard` key) → synthesizer maps
  `insightPointsBalance`→flowPoints, progress count→booksStarted; other counters overlaid by their
  dedicated endpoints.
- `/me/notifications` items carry `readAt: string|null` (no `isRead`) → whole inbox silently empty.
- `/me/badges` → `{awards:[{badgeId, earnedAt, tier}]}` (no display fields).
- `/me/flow-points` → `{summary:{balance}, recentTransactions:[{transactionId, direction, …}]}`.
- `/events/active` → `{events:[…]}` list (not `{event}`); participation object implies joined.
- `/me/commitments` items: `commitmentId`, `ifThenPlan` (single string), `chapterNumber` (no
  `chapterId` → derived `"<bookId>-chNN"`, matching the manifest scheme).
- `…/scenarios` → `{mySubmissions, approvedScenarios}` (+ `submissionId` rename).
- `/me/notebook` entries keyed `id`, no `updatedAt`.
- `/me/tier` → FLAT spread + `tiers` catalog (no `tier` wrapper).
- `/me/profile` → `{profile:<settings>|null, identity:{sub,…}}` — no stats → synthesized OwnProfile.
- `/me/pairs` → SINGLE `{pair, partner}` (not a list) + status `"ended"` (mapped → `.expired`).
- **Confirmed canonical (no change needed):** chapter payload itself, entitlements+paywall,
  book state envelope, notifications envelope, notebook envelope, FSRS card fields, reviews
  `count` (already tolerated).

### I.3 The pattern implemented
`Packages/Models/Sources/Models/Common/TolerantDecoding.swift` — `decodeFirst(_:keys:)` /
`decodeRequiredFirst` (alternate-key, canonical-first) + `LossyArray`. Every reconciled model:
exactly one required identity field; alternates for every deployed spelling; defaults for the
rest; **always encodes canonical** (so SwiftData caches written before OR after this change decode).
Wrapper-or-bare envelope adapters where the deployed route nests/flattens/lists differently.

### I.4 Red-team pass (adversarial review of the diff)
- **Confirmed fail-closed:** no default can grant access — `unlockedThroughChapterNumber ?? 1`
  never exceeds the server floor; quiz `passed`/`unlockedNextChapter` default false; `isPro`
  untouched (plan+proStatus still required from the server); chapter content is server-fetched so
  client-side unlock state cannot bypass anything.
- **Fixed from the red team:** `BlockedUser` now accepts `id`/`blockedUserId` identity spellings
  (a rename must never silently empty the safety-critical blocklist); `DiscoverModel` sort got a
  stable `bookId` tie-break; a `Commitment` with an unparseable `followUpDate` degrades to
  `.distantFuture` instead of being dropped (user-authored data); `Chapter`'s no-active-variant
  content fallback made deterministic.

### I.5 Historical Phase 5 safety net (superseded)
This section described the earlier deployed-fixture workflow; it is retained only as historical
context. The current WP-CONTRACT-01 refresh is a static, Git-provenance-checked generation path:
it does not call a deployed backend, does not use `CF_CI_TOKEN`, and does not provide weekly
production-drift evidence. Runtime/deployed verification remains explicitly blocked until a
separately authorized environment probe is supplied.

- Historical behavior: `scripts/refresh-fixtures.sh` captured public endpoints and optionally
  captured authenticated endpoints with `CF_CI_TOKEN`.
- Historical behavior: `.github/workflows/contract-drift.yml` scheduled that public capture.
- New always-on PR coverage: `RealContractTests` (verbatim captures) +
  `DeployedShapeContractTests` (serializer-derived authed shapes, Models + SocialFeature) run in
  the normal package suites.

### I.6 Remaining / follow-ups
1. **Audio is deployment-blocked, not contract-blocked:** deployed prod (19b44fac) STREAMS a
   stitched MP3 from the audio route; the `?mode=plan` JSON manifest (PR #385) merged AFTER the
   deployed sha. The iOS narration player needs a **web deploy** — no client change can fix it.
2. **`GET /book/config/ios` (B4) 404s in prod** for the same reason (merged `d276ab244`, not
   deployed) — force-update/kill-switch is inert until the next web deploy.
3. A future deployed-contract probe requires separate owner authorization and an approved
   credential strategy; WP-CONTRACT-01 does not accept or consume `CF_CI_TOKEN`.
4. Dashboard/tier/profile synthesized values are placeholders (0/reader) by design — the UI
   overlays real values from the dedicated endpoints; if any screen shows a zero it shouldn't,
   check whether it reads the aggregate instead of the dedicated endpoint.
5. A future web deploy needs a separately authorized deployed-contract check; the current static
   workflow cannot attest to production behavior.

---

## Historical analysis and plan (preserved; not current operating guidance)

Everything from this point through the appendices is the original pre-WP-CONTRACT-01 diagnosis and
proposal. References to production capture, `CF_CI_TOKEN`, weekly jobs, deployment, or owner decisions
are retained as historical context only and are superseded by the current static contract workflow
and its explicit limitations above.

## Table of contents

0. [TL;DR](#0-tldr)
1. [Symptom](#1-symptom)
2. [How the app talks to the backend](#2-how-the-app-talks-to-the-backend)
3. [Root cause](#3-root-cause)
4. [Why this wasn't caught earlier](#4-why-this-wasnt-caught-earlier)
5. [Full scope of the mismatch](#5-full-scope-of-the-mismatch)
6. [Impact / blast radius](#6-impact--blast-radius)
7. [The decisive question: are the missing fields load-bearing?](#7-the-decisive-question-are-the-missing-fields-load-bearing)
8. [Solution options analysed](#8-solution-options-analysed)
9. [Recommended solution — phased plan](#9-recommended-solution--phased-plan)
10. [Effort estimate & sequencing](#10-effort-estimate--sequencing)
11. [Immediate tactical unblock](#11-immediate-tactical-unblock)
12. [Decisions needed from the owner](#12-decisions-needed-from-the-owner)
13. [Risks & mitigations](#13-risks--mitigations)
- [Appendix A — Full response-model field inventory](#appendix-a--full-response-model-field-inventory)
- [Appendix B — Evidence & file references](#appendix-b--evidence--file-references)
- [Appendix C — The reference tolerant-decoding pattern](#appendix-c--the-reference-tolerant-decoding-pattern)

---

## 0. TL;DR

On first launch on a real device against production, the app **signs in successfully** (Cognito auth
works) but **every data screen fails** with *"We received something unexpected. Please try again."*

The cause is a **client ↔ server contract mismatch**: the iOS Codable models expect one JSON shape,
and the deployed backend serves a different one. Concretely, the iOS `BookCatalogItem` requires
`bookId` / `status` / `latestVersion` / `updatedAt`, but the deployed `GET /book/books` returns `id`
(not `bookId`) and `publishedVersion` (not `latestVersion`), and omits `status` and `updatedAt`
entirely. Because the iOS decoder does **exact key matching with no tolerance for missing required
fields**, the *entire* response fails to decode → the whole screen shows the generic error.

Four findings shape the fix:

1. **It is the backend that drifted from the documented contract**, not the iOS client. `docs/PLAN.md §3`
   documents `BookCatalogItem = { bookId, …, status, latestVersion, currentPublishedVersion, updatedAt }`.
   The iOS models implement that faithfully; the deployed web endpoints diverge from it.
2. **The mismatch is systemic** (every endpoint hand-projects its own shape server-side, inconsistently)
   but **bounded and pattern-based** on the client (~10–15 high-risk models).
3. **The dropped fields are decode-required but logic-dead** — `status`, `latestVersion`, and
   `updatedAt` are not used for sync, gating, versioning, or correctness anywhere in the app. Making
   them optional removes the mismatch with *zero* behavioural change.
4. **The safety net that should have caught this was never switched on** — a fixture-capture + decode
   drift check exists in design (`contract-drift.yml`) but skips without a secret that was never set,
   and the hand-authored fixtures encode the *documented* shape, so tests validated the models against
   themselves, never against reality.

**Recommendation:** fix **client-side** with the existing RF2 tolerant-decoding pattern, driven by
**real captured fixtures** and a red/green decode-test loop; change the **backend only** if the full
authed-endpoint diff turns up a genuinely load-bearing dropped field (none found so far); and **turn on
the drift safety net** so this never recurs. This avoids a risky backend reshape/redeploy and is
lossless because the missing fields are dead. Estimated effort: days, parallelizable.

---

## 1. Symptom

- The app builds, installs, and launches on a physical device (Phase 0 succeeded).
- Sign-in works — the user reaches the authenticated app shell. **This proves Cognito auth + the
  Bearer-id_token transport are functioning.** Auth is a *separate* concern from the data API (auth
  uses Cognito directly via the `COGNITO_*` config; data uses `API_BASE_URL`).
- Every content screen (library, home, reader, dashboard, …) shows:
  > **"Couldn't load — We received something unexpected. Please try again."**

That exact string is the user-facing description of exactly **one** internal error case (see §2), which
is what makes the diagnosis precise.

---

## 2. How the app talks to the backend

**Base URL is correct.** `Secrets.xcconfig` sets `API_BASE_URL = https://app.chapterflow.ca/app/api`
(the production API, correctly accounting for the double-nested `/app/api` path). iOS endpoint paths
like `/book/books` compose to `https://app.chapterflow.ca/app/api/book/books`, which returns **HTTP 200
`application/json`** when probed directly. So the mismatch is *not* a URL/config error — the app reaches
the right endpoint and gets a real JSON body back.

**The decode path is strict.** In `APIClient`, every response is decoded via
`JSONCoding.decoder.decode(T.self, …)` with:

- **No `keyDecodingStrategy`** — JSON keys must match Swift property names **exactly**
  (`id` ≠ `bookId`, `publishedVersion` ≠ `latestVersion`).
- **Only date parsing is tolerant** — everything else is standard synthesized `Decodable`.
- Success bodies are decoded **directly into the model** — there is no generic envelope wrapper, and
  `Endpoint` carries no return type; the model is bound at the repository's `send` call site.

**Error mapping.** When decoding throws, the client produces `AppError.decoding(Error)`. Its
user-facing description is:

```
AppError.swift:60
case .decoding:
    return "We received something unexpected. Please try again."
```

So the message the user sees is a **decode failure**, categorically — not a 401 ("You're signed out…"),
not offline ("You're offline…"), not a server error envelope. The app received JSON it could not parse
into the expected Swift type.

**Consequence:** any single required (non-optional, no-default) field that the server omits, or any key
the server names differently, throws and **fails the entire response** — the whole screen, not just one
field.

---

## 3. Root cause

### 3.1 The concrete mismatch (catalog)

**iOS model** — `Packages/Models/Sources/Models/Catalog/BookCatalogItem.swift:4`
(synthesized `Codable`, **no `CodingKeys`, no custom `init(from:)`**):

Required (non-optional, no default):
`bookId, title, author, categories, tags, variantFamily, status, latestVersion, updatedAt`
Optional: `cover`, `currentPublishedVersion`.

**Deployed response** — `GET https://app.chapterflow.ca/app/api/book/books` returns, per book:

```json
{
  "id": "seven-powers",
  "title": "7 Powers: The Foundations of Business Strategy",
  "author": "Hamilton Helmer",
  "icon": "♟️",
  "coverImage": "https://…/covers/seven-powers.webp",
  "category": "Business",
  "categories": ["Business", "Strategy"],
  "difficulty": "Hard",
  "estimatedMinutes": 108,
  "chapterCount": 9,
  "pages": 240,
  "publishedVersion": 3,
  "synopsis": "…",
  "tags": [ … ],
  "variantFamily": "…"
}
```

**The diffs that break decoding:**

| iOS expects (required) | Deployed returns | Result |
|---|---|---|
| `bookId` | `id` | key mismatch → missing `bookId` → **throw** |
| `latestVersion` | `publishedVersion` | key mismatch → missing `latestVersion` → **throw** |
| `status` | *(absent)* | missing required → **throw** |
| `updatedAt` | *(absent)* | missing required → **throw** |

Any one of these fails the decode; all four are present. `CatalogResponse` wraps the list with
`decodeLossy` (drop-bad-elements), so the failure is **silent** — *every* book is dropped and the
library renders empty rather than erroring loudly. Other screens error loudly (see §5.2).

### 3.2 It is the backend that drifted from the documented contract

This is not "the iOS models are wrong." The **documented** contract in `docs/PLAN.md §3` (the
prose API reference; lines ~956 and ~2144) specifies:

```
BookCatalogItem = { bookId, …, status, latestVersion:Int, currentPublishedVersion:Int?, updatedAt:String }
```

The iOS models implement the documented contract faithfully. The **deployed web backend diverges from
its own documented contract**. Server-side, each route hand-projects its response instead of serializing
the canonical shape:

- `app/app/api/book/_lib/library-catalog.ts`
  - line ~77: `id: catalog.bookId` — **renames** `bookId` → `id`
  - line ~96: `publishedVersion: catalog.currentPublishedVersion ?? catalog.latestVersion` — **renames**
    `latestVersion` → `publishedVersion`
  - **drops** `status` and `updatedAt`, replaces `cover` with `icon`/`coverImage`, re-derives
    `category`/`difficulty`/`estimatedMinutes`.
- The **canonical** type still exists and carries the right fields:
  `app/app/api/book/_lib/types.ts:279-294` — `BookCatalogItem { bookId, latestVersion,
  currentPublishedVersion, status, updatedAt, … }`, and is returned raw by
  `repo.ts:listPublishedCatalogItems()` / `getCatalogBook()`. The catalog *builder* discards it in
  favour of a web-UI-friendly shape consumed by `app/book/_lib/library-data.ts` (`LibraryCatalogBook`).

There is **no shared serializer** — every `app/app/api/book/**` route builds its own JSON inline
(via `bookOk(...)` from `_lib/http.ts:125`), so field naming is **inconsistent route-to-route**
(the catalog emits `id`; `GET /me/progress` keeps `bookId` and `updatedAt`). There is therefore **no
single canonical wire shape** the iOS Codable models can target uniformly — the "web-shaped,
hand-projected" habit is the systemic root.

There is **no native content-negotiation**: the recently added Bearer-id_token path
(commit `c31fa695d`) only changes *authentication* (which token to verify, whether to skip CSRF); the
"native-ness" of a request is never propagated into any route body, and no `Accept`/`Accept-Version`/
`?client=`/header switch shapes responses. There is no versioned API surface (`/v1/`, `/native/`).

### 3.3 Why the *whole* response fails (not just one field)

The app's decode-tolerance strategy is **array-level, not field-level**:

- Most **list** envelopes use `decodeLossy` — they drop a bad element and keep the rest
  (catalog, search, badges, journeys, scenarios, commitments, notebook, notifications, reviews).
- **Single-object** responses have **no net at all** — one missing/renamed required field throws and
  fails the entire response (`BookManifest`, `Chapter`, `Dashboard`, `Entitlement`, `SeasonalEvent`).
- Two list envelopes are **not** lossy and behave like single-objects (`PairsListResponse`,
  `BlockedUsersResponse`).

Enum values are **not** a source of failure — `VariantFamily`, `EdgeType`, `Entitlement.Plan`, etc. all
map unknown wire strings to `.unknown` and never throw. **Missing/renamed keys are the failure mode.**

---

## 4. Why this wasn't caught earlier

The app was **built and CI-tested entirely against fixtures and stubs that were authored to match the
models** — it never exercised the real API. The intended safety net exists in design but was never
effective:

1. **`contract-drift.yml` (iOS repo, `.github/workflows/contract-drift.yml`)** is designed to capture
   live API responses (`scripts/refresh-fixtures.sh` using `CF_CI_TOKEN` + `CF_API_BASE_URL`) and run
   RF2 decode tests against them. But it:
   - **Skips entirely if `CF_CI_TOKEN` is unset** — and it was never set (`echo "Contract-drift check
     is SKIPPED"`).
   - Runs only **weekly** (`cron: '0 2 * * 0'`), not on PRs.
   - (Note: the *implementation* of the capture/compare job lives on the iOS side; the web repo has no
     such workflow. The check was described in the runbook as a P0.17 task and is effectively dormant.)
2. **The fixtures encode the *documented* shape, not captured-from-prod** (`Packages/Fixtures/…`), so the
   decode tests validated the models against a copy of themselves — a closed loop that could never
   detect divergence from the real server.
3. **`EvolutionTests` test the wrong failure mode** — they verify tolerance to *extra/unknown* fields
   and *bad enum* values (both of which Swift `Codable` already tolerates), but **not missing required
   fields**, which is exactly what happens in production.
4. **XCUITest flows** run against a `URLProtocol` stub (`CFStubRoutes`) fed by the same
   model-shaped fixtures — deterministic, but blind to the real contract.

Net: there was no point in the pipeline where iOS-decodes-real-server was ever exercised — until the
first on-device run against prod. (This is precisely the value of the INT on-device checkpoints.)

---

## 5. Full scope of the mismatch

### 5.1 Endpoint → response-model map (verified first-hand)

Auth flag from `Endpoint.swift`; model bound at the repository `send` call site. `⚠️` = model carries
canonical/DB-shaped required fields and/or strict decode → high mismatch risk.

| Method · Path | Auth | Decoded model |
|---|---|---|
| GET `/book/books` | ❌ | `CatalogResponse{books:[⚠️ BookCatalogItem]}` — **confirmed broken** |
| GET `/book/search-index` | ❌ | `SearchIndexResponse{books:[SearchIndexBook]}` — prod returns a **bare array** |
| GET `/book/books/{id}` | ✅ | `⚠️ BookManifest` (single-object, not lossy) |
| GET `/book/books/{id}/chapters/{n}` | ✅ | `ChapterResponse{chapter:Chapter, progress:BookProgress}` |
| GET `.../chapters/{n}/quiz` | ✅ | `QuizResponse{quiz:QuizClientSession, progress:BookProgress}` |
| GET `/book/me/entitlements` | ✅ | `EntitlementResponse{entitlement:Entitlement, paywall?}` |
| GET `/book/me/progress` | ✅ | `ProgressOverviewResponse{progress:[…]}` (lossy) |
| GET/POST `/book/me/saved` | ✅ | `SavedBooksResponse{savedBookIds:[String]}` |
| GET `/book/me/books/{id}/state` | ✅ | `BookStateResponse` **and** `BookStateResponseEnvelope` (two models, one path) |
| POST `.../start`, PATCH `.../state` | ✅ | `BookStateResponse` |
| GET `/book/me/dashboard` | ✅ | `⚠️ DashboardResponse{dashboard:Dashboard}` |
| GET `/book/me/streak` | ✅ | `StreakResponse` |
| GET `/book/me/flow-points` | ✅ | `FlowPointsResponse` (lossy) |
| GET `/book/me/shop` | ✅ | `ShopResponse{items:[ShopItem]}` (lossy) |
| GET `/book/me/badges` | ✅ | `BadgesResponse` (lossy) |
| GET `/book/me/reviews` | ✅ | `ReviewsResponse` (lossy) |
| GET `/book/me/dashboard`, `/tier`, `/profile` | ✅ | `DashboardResponse` / `TierResponse` / `OwnProfileResponse` |
| GET `/book/config/ios` | ❌ | `IOSAppConfig` — **fully tolerant; the reference pattern to copy** |
| GET `/auth/session` | ✅ | `getSession()` defined but **never decoded in live code** (tests only) — dead |
| events, journeys, commitments, pairs, gifts, notebook, settings, reflections, referrals, scenarios, safety, onboarding, devices, ask, concept-graph, audio | ✅ | see [Appendix A](#appendix-a--full-response-model-field-inventory) |

### 5.2 The structural insight

Because tolerance is **array-level not field-level**, the blast radius concentrates in **single-object
responses** and the **two non-lossy lists**. These fail *loudly* (whole screen errors). The lossy lists
fail *quietly* (empty screen). Both are broken; the quiet ones are arguably worse because they look like
"no data" rather than an error.

### 5.3 Highest-risk models (fix these first)

Ranked by required-field count × no-tolerance × canonical-shaped names × blast radius:

1. **`BookManifest`** (`Catalog/BookManifest.swift:4`) — 10 required incl. `status`/`latestVersion`/
   `updatedAt` + `chapters`; **single-object, not lossy**. Book detail + reader + offline download
   seeding. **Highest risk.**
2. **`Chapter`** (`Content/Chapter.swift:10`) — 9 required incl. `activeVariant`, `content`,
   `contentVariants`, `examples`. The reader fails entirely.
3. **`Dashboard`** (`Engagement/Dashboard.swift:4`) — 9 required counters. A serializer that omits a
   zero-valued stat throws the whole dashboard.
4. **`Entitlement`** (`Entitlement/Entitlement.swift:5`) — 5 required; **paywall gating** critical path.
5. **`SeasonalEvent`** (`Engagement/SeasonalEvent.swift:9`) — 9 required inside an optional wrapper.
6. **`BookCatalogItem`** (`Catalog/BookCatalogItem.swift:4`) — **confirmed**; fails *quietly* → empty
   library.
7. **`UserScenario`** (`Engagement/Scenario.swift:99`) — 10 required, DB-row shape.
8. **`Commitment`** (`Engagement/Commitment.swift:103`) — 8 required, DB-row shape.
9. **`QuizAttemptResult`** (`Quiz/QuizAttemptResult.swift:5`) — 7 required; blocks quiz completion.
10. **`OwnProfile`** (`SocialFeature/…/OwnProfile.swift:6`) / **`ChapterReflection`**
    (`SocialFeature/…/ChapterReflection.swift:10`, strict `Date` `createdAt`).

### 5.4 Traps to watch

- **`PairsListResponse`, `BlockedUsersResponse`** — the only two list envelopes that are **not** lossy;
  a single bad element fails the whole list.
- **`ChapterReflection.createdAt`** — strict `Date`; throws if the server sends epoch-millis or a
  non-ISO string.
- **`PrivacySettings`** — all 6 Bools are required despite having `.default` values; a partial settings
  object throws.
- **Same path → two models**: `/book/me/books/{id}/state` decodes as both `BookStateResponse` and
  `BookStateResponseEnvelope`; `/book/me/settings` decodes as three different models across features.
- **`AudioSegment.url`** is a `URL` (throws on a non-URL string), and `ChapterReflection`/others use
  strict `Date`.

### 5.5 Live-probe evidence (unauthenticated, first-hand)

| Endpoint | HTTP | Shape observed | iOS expectation | Verdict |
|---|---|---|---|---|
| `/app/api/book/books` | 200 JSON | `{books:[{id, publishedVersion, …}]}` | `{books:[{bookId, latestVersion, status, updatedAt, …}]}` | **mismatch** |
| `/app/api/book/search-index` | 200 JSON | **bare array** `[{id, type, bookId, bookTitle, author, …}]` | `{books:[…]}` object | **mismatch (envelope + fields)** |
| `/app/api/book/books/{id}` | 200 JSON | `{book:{…}}` | `BookManifest` | needs field check |
| `/app/api/auth/session` | 200 JSON | `{loggedIn}` | `{loggedIn, user}` (but model is dead) | n/a |
| `/app/api/book/me/progress` | 401 JSON | clean 401 (no auth) | — | endpoint exists, behaves correctly |

Authenticated endpoints (`/me/*`) return correct 401 JSON without a token, confirming they exist; their
**response shapes are unverified** because probing them requires a valid token (see §12).

---

## 6. Impact / blast radius

- **The entire authenticated experience is non-functional against production**: library is empty
  (quiet), and book detail, reader, quiz, dashboard, paywall, engagement, social all error loudly.
- **Auth is fine.** Sign-in, token handling, and CSRF-skip-for-Bearer all work.
- **Offline / sync (INT-3), push (INT-9), IAP-sandbox** on-device checklists are **blocked** until data
  loads, because they all begin by loading a book.
- **This is prod-only.** All fixture/stub-based tests remain green because they never touch the real
  contract — so CI will *not* flag this and cannot be relied on to verify the fix (see §9 Phase 2).

---

## 7. The decisive question: are the missing fields load-bearing?

This determines whether the client can simply drop/optionalize the fields, or whether the backend
**must** be changed to provide them. Verified by grepping every package for reads of the catalog fields:

| Field | Reads found | Verdict |
|---|---|---|
| `BookCatalogItem.status` / `BookManifest.status` | **Zero** functional reads (all `.status ==` hits are unrelated types: commitments, pairs, `NWPath.status`, download status, `AVPlayerItem.status`) | **Dead** |
| `.latestVersion` (catalog/manifest) | **Zero** reads (the only `.latestVersion` reads are on `IOSAppConfig`/`CoreKit.IOSConfig` — app-store version gating, a *different* type). Write-only on catalog items. | **Dead** |
| `.updatedAt` (catalog) | **One** read — `DiscoverModel.newBooks` sorts the "New & Updated" shelf by `updatedAt` (`LibraryFeature/Model/DiscoverModel.swift:46`), lexicographic on the ISO string. **Cosmetic ordering only.** Offline cache-invalidation uses a *local* `CachedKeyValue.updatedAt` (`LiveLibraryRepository:56/66/144`), **not** this field. | **Cosmetic** |

**Bottom line:** none of `status`, `latestVersion`, `updatedAt` feed sync, version comparison, offline
reconciliation, gating, or cache invalidation. Their **only** harm today is that, being non-optional
with no default and no tolerant `init`, their absence throws and fails the whole decode. **Making them
optional (and `updatedAt` a nil-safe `String?`) removes the mismatch with zero logic changes.** The
remaining real work is the key renames (`id`→`bookId`, `publishedVersion`→`currentPublishedVersion`) via
`CodingKeys` or a tolerant `init(from:)`.

The two models to *watch* for a genuinely load-bearing dropped field — because they gate real behaviour —
are **`Entitlement`** (paywall) and **`BookUserBookState`** (offline sync). These are behind auth and
unverified; the real-fixture capture in Phase 1 will settle them.

---

## 8. Solution options analysed

### Option A — Client-side tolerant reconciliation **(RECOMMENDED)**

Adapt the iOS models to decode the **actual deployed shapes**, using the RF2 tolerant-decoding pattern
the codebase already uses for `IOSAppConfig` (custom `init(from:)`, optional/defaulted fields, cannot
throw) plus `CodingKeys` for renames.

- **Pros:** no backend change, no deploy, zero risk to the web UI; lossless (the mismatched fields are
  dead); hardens the client against *future* drift (RF2's whole purpose); fully within the iOS repo.
- **Cons:** couples iOS models to the current web-UI shapes (mitigated by Phase 5 drift check); requires
  touching ~10–15 models; cannot recover a field that is genuinely load-bearing *and* absent
  server-side (none found so far — would fall back to Option B/C for just that field).

### Option B — Backend content-negotiation (serve canonical to native clients)

Branch each route's serializer on a "native" signal (the existing `isHeaderAuthenticatedRequest` Bearer
detector, or a new `Accept-Version`/`X-CF-Client` header) to emit the canonical shape.

- **Pros:** iOS models stay as-designed (matching the documented contract); one canonical shape.
- **Cons:** **no serialization chokepoint** — must edit ~10–20 route/`_lib` builders individually;
  **CDN cache-poisoning risk** — `/books` sets `Cache-Control: public` and a per-client body would need
  correct `Vary` or the native branch pollutes the shared cache; two shapes per route to maintain
  forever; requires a prod deploy. **Unjustified given the fields aren't load-bearing.**

### Option C — Dedicated native API surface (`/app/api/book/native/**` or `/v1/**`)

A parallel route tree that reuses the canonical `repo.ts` accessors and serializes canonical shapes
directly; iOS points at it.

- **Pros:** cleanest long-term separation; isolates the native contract from web-UI churn; no
  cache-poisoning; single stable shape the iOS models own.
- **Cons:** most backend work (a whole new route tree) + a prod deploy + an iOS base-path change;
  over-engineering for a non-load-bearing mismatch. **Revisit only if the native and web contracts must
  diverge hard later.**

### Comparison

| | A. Client-side | B. Content-negotiation | C. Native surface |
|---|---|---|---|
| Backend change | none | ~10–20 routes | new route tree |
| Prod deploy | no | yes | yes |
| Risk to web UI | none | medium (cache/Vary) | low |
| Time to working app | fastest | medium | slowest |
| Loses functionality | no (fields dead) | no | no |
| Guards future drift | yes (RF2) | partial | yes |
| **Verdict** | **Recommended** | Only for a load-bearing field | Long-term, not now |

---

## 9. Recommended solution — phased plan

**Client-side tolerant reconciliation, real-fixture-driven, backend-additive only for a proven
load-bearing gap, plus turning on the drift safety net.**

### Phase 1 — Capture reality (make it precise)
- Set `CF_CI_TOKEN` + `CF_API_BASE_URL` (production) and run `scripts/refresh-fixtures.sh` against real
  prod, so the capture covers the authed `/me/*` endpoints too.
- **Replace the hand-authored fixtures** in `Packages/Fixtures/` with the captured ones. Now every
  fixture reflects the *actual* deployed shape.
- *If no token can be supplied:* start with the public endpoints (`/book/books`, `/book/search-index`,
  `/book/books/{id}`, `/book/books/{id}/chapters/{n}`) which already cover the core browse→read loop;
  capture the authed ones later.

### Phase 2 — Make it test-driven (expose every mismatch)
- The current `EvolutionTests` test the *wrong* failure mode (extra/unknown fields, bad enums). Add
  **decode tests over the real fixtures** for every model. They will **fail loudly on exactly the models
  that mismatch** — that failing list *is* the punch-list. No guessing.

### Phase 3 — Reconcile client-side with the RF2 tolerant pattern
For each failing model, apply the `IOSAppConfig` reference pattern
(see [Appendix C](#appendix-c--the-reference-tolerant-decoding-pattern)):
- **`CodingKeys`** for renames (`id`→`bookId`, `publishedVersion`→`currentPublishedVersion`, and the
  search-index / any others surfaced in Phase 2).
- **Optionalize the dead fields** (`status`, `latestVersion`); `updatedAt` → `String?` (keep the
  `DiscoverModel` shelf sort nil-safe).
- **Custom `init(from:)`** so a missing *optional* never throws; render "only complete sub-objects" per
  the RF2 policy.
- **Handle envelope shape differences** where they exist (e.g. `search-index` returns a bare array →
  decode `[SearchIndexBook]` directly or wrap).
- **Fix the traps**: make the two non-lossy lists lossy where appropriate; make strict `Date` fields
  tolerant of epoch/ISO variants; relax `PrivacySettings` to defaulted Bools.

This unblocks the app against the **existing** prod, with no deploy and no web-UI risk.

### Phase 4 — Backend additive fixes, only for a proven load-bearing gap
If Phase 2 reveals an endpoint dropping a field that *is* load-bearing (watch `Entitlement`,
`BookUserBookState`), fix **that field** on the backend by **adding** it to the response (additive →
non-breaking for the web UI) + deploy. Based on the catalog evidence this is expected to be small or
zero.

### Phase 5 — Close the process hole (so this never recurs)
- Wire the fixture-capture + real-decode tests into **CI on every run** (not the dormant weekly job),
  gated on the token, with a **loud** skip if the token is ever removed.
- Keep fixtures **captured-from-prod**, never doc-authored.
- Extend `EvolutionTests` to assert on **missing-required** fields, not just extra/unknown ones.

---

## 10. Effort estimate & sequencing

- **Not** ~40 bespoke rewrites. The fix is **one pattern** applied to ~10–15 high-risk models, plus
  `CodingKeys` for renames — most list envelopes already have `decodeLossy`, and many small models are
  already tolerant.
- With real fixtures + a red/green loop, the reconciliation is mechanical and **parallelizable across
  feature packages** (Catalog/Content, Engagement, Social, Quiz, …).
- **Rough estimate: a few focused work-sessions (days), not weeks.**
- Suggested order: Phase 1 → 2 (get the exact punch-list) → 3 on the **§11 tactical subset first**
  (browse→read→quiz), then the rest → 4 (only if needed) → 5 (safety net).

---

## 11. Immediate tactical unblock

To get the **core loop working on-device fastest**, fix just the models on the browse → read → quiz
path — this needs **no token** (the first three are public):

1. `BookCatalogItem` (library grid)
2. `SearchIndexBook` / `SearchIndexResponse` (search + envelope-array shape)
3. `BookManifest` (book detail)
4. `Chapter` + `BookProgress` (reader)
5. `QuizClientSession` / `QuizResponse` + `QuizAttemptResult` (quiz)

With these decoding real prod, a user can browse the library, open a book, read chapters, and take a
quiz on-device — enough to start the INT-3 offline walkthrough. The authed engagement/social/dashboard
tail follows in the full reconciliation (needs a token for capture).

---

## 12. Decisions needed from the owner

1. **Direction** — proceed with **Option A (client-side)** per this plan? (Recommended.)
2. **Token** — can you supply a `CF_CI_TOKEN` (a service/CI credential that can read the authed `/me/*`
   endpoints) so Phase 1 captures the *complete* real contract? If not, we start with the public subset
   (§11) and capture the authed shapes once a token exists.
3. **Backend appetite** — if Phase 2 surfaces a genuinely load-bearing dropped field (e.g. on
   `Entitlement`/`BookUserBookState`), do you want the **additive backend fix + deploy** for that field,
   or should the client degrade gracefully without it?
4. **Longer-term** — do you eventually want the clean **native API surface (Option C)** as a follow-up,
   or is the hardened client contract sufficient? (Not needed now.)

---

## 13. Risks & mitigations

| Risk | Mitigation |
|---|---|
| Client "fix" masks a truly load-bearing missing field | Phase 2's real-fixture decode tests + the §7 load-bearing analysis flag any field that's actually read; those go to Phase 4 (backend-additive). |
| The web UI shape changes later and re-breaks iOS | Phase 5 turns on the drift check on every CI run → caught immediately, not in production. |
| Making fields optional hides a future *required* field | Tolerant `init(from:)` renders "only complete sub-objects" (RF2) — partial data degrades visibly rather than crashing, and drift tests assert shape. |
| Authed endpoints have worse mismatches than the catalog | Capture them in Phase 1 with a token before committing to scope; the punch-list is empirical, not assumed. |
| Two-models-one-path / non-lossy-list traps missed | Enumerated in §5.4; covered explicitly in Phase 3. |

---

## Appendix A — Full response-model field inventory

`#req` = non-optional stored properties with no default (must be present or decode throws). ⚠️ = carries
canonical/DB-shaped required fields. "lossy" = list envelope drops bad elements; "single-object" = no
net.

### Models package — envelopes (`Responses.swift`)
| Type | line | #req | Required | Notes |
|---|---|---|---|---|
| CatalogResponse | 6 | 1 | books | **lossy** |
| ProgressOverviewItem | 21 | 4 | bookId, currentChapterNumber, totalChapters, completedChapterCount | synth |
| ProgressOverviewResponse | 55 | 1 | progress | **lossy** |
| SavedBooksResponse | 72 | 1 | savedBookIds | synth |
| ChapterResponse | 80 | 2 | chapter, progress | synth |
| QuizResponse | 90 | 2 | quiz, progress | synth |
| EntitlementResponse | 100 | 1 | entitlement | synth |
| BookStateResponseEnvelope | 110 | 1 | state | alt wrapper |
| ShopResponse | 120 | 1 | items | **lossy** |
| JourneysListResponse | 140 | 1 | journeys | **lossy** |
| RedeemFlowPointsResponse | 167 | 1 | balance | synth |

### Models — catalog / content
| Type | line | #req | Required | Notes |
|---|---|---|---|---|
| ⚠️ BookCatalogItem | Catalog/BookCatalogItem.swift:4 | 9 | bookId, title, author, categories, tags, variantFamily, **status, latestVersion, updatedAt** | synth; **confirmed broken** |
| Cover | :49 | 0 | — | synth |
| ⚠️ BookManifest | Catalog/BookManifest.swift:4 | 10 | bookId, title, author, categories, tags, variantFamily, **status, latestVersion, updatedAt**, chapters | **single-object** |
| BookManifestChapter | :63 | 4 | chapterId, number, title, readingTimeMinutes | synth |
| Chapter | Content/Chapter.swift:10 | 9 | chapterId, number, title, readingTimeMinutes, activeVariant, availableVariants, content, contentVariants, examples | **single-object** |
| ChapterVariantContent | :5 | 0 | — | synth |
| Example | Content/Example.swift:6 | 3 | scenario, whatToDo, whyItMatters | union types |
| ConceptGraph / ConceptNode / ConceptEdge | Content/ConceptGraph.swift | 2/2/3 | concepts,edges / id,label / from,to,edgeType | edgeType→`type`, tolerant |

### Models — progress / quiz / entitlement / auth / audio / notification
| Type | line | #req | Required | Notes |
|---|---|---|---|---|
| BookProgress | Progress/BookProgress.swift:5 | 4 | currentChapterNumber, unlockedThroughChapterNumber, completedChapters, bestScoreByChapter | synth |
| ⚠️ BookUserBookState | Progress/BookUserBookState.swift:5 | 4 | completedChapterIds, unlockedChapterIds, chapterScores, chapterCompletedAt | id-keyed maps |
| QuizClientSession | Quiz/QuizClientSession.swift:5 | 1 | questions | rest optional |
| QuizQuestion | :31 | 3 | questionId, choices, prompt(or `stem` legacy) | CodingKeys + init |
| QuizChoice | :70 | 2 | choiceId, text | synth |
| QuizAttemptResult | Quiz/QuizAttemptResult.swift:5 | 7 | passed, scorePercent, correctCount, totalQuestions, cooldownSeconds, unlockedNextChapter, questionResults | synth |
| Entitlement | Entitlement/Entitlement.swift:5 | 5 | plan, freeBookSlots, unlockedBookIds, unlockedBooksCount, remainingFreeStarts | Plan tolerant; **paywall gate** |
| Paywall | Entitlement/Paywall.swift:4 | 3 | price, pricingTiers, benefits | synth |
| UserProfile | Auth/UserProfile.swift:5 | 2 | userId, email | synth |
| AudioSegment | Audio/AudioNarrationPlan.swift:40 | 3 | segmentId, kind, **url(URL)** | url throws on non-URL |
| AudioNarrationPlan | :67 | 3 | bookId, chapterNumber, segments | synth |
| AppNotification | Notification/AppNotification.swift:59 | 6 | notificationId, type, title, body, isRead, createdAt | list-lossy |
| NotificationsResponse | :94 | 2 | notifications, unreadCount | **lossy** |

### Models — engagement
| Type | line | #req | Required | Notes |
|---|---|---|---|---|
| ⚠️ Dashboard | Dashboard.swift:4 | 9 | currentStreak, longestStreak, todayReadingMinutes, weeklyGoalMinutes, weeklyReadMinutes, booksStarted, booksCompleted, flowPoints, dueReviewCount | **single-object** |
| DashboardBookEntry | :48 | 3 | bookId, title, lastChapterNumber | synth |
| StreakState / StreakDay / StreakResponse | StreakState.swift | 3/2/1 | … | synth |
| BadgeItem / BadgesResponse | BadgeItem.swift | 5/1 | badgeId,name,description,category,isEarned / badges | **lossy** |
| FlowPointsState / FlowPointsResponse | FlowPointsState.swift | 1/1 | balance | **lossy** ledger |
| FlowLedgerEntry | FlowLedgerEntry.swift:6 | 5 | id, type, amount, description, createdAt | type tolerant |
| ShopItem | ShopItem.swift:6 | 5 | id, kind, name, description, cost | kind tolerant |
| TierState / TierResponse | TierState.swift | 2/1 | currentTier, overallProgress / tier | synth |
| JourneyCatalogItem / UserJourney | Journey.swift | 5/4 | … | synth |
| ⚠️ UserScenario | Scenario.swift:99 | 10 | id, bookId, chapterNumber, title, scenario, whatToDo, whyItMatters, scope, status, createdAt | array lossy |
| CommunityScenario / ScenariosResponse | Scenario.swift | 7/2 | … / scenarios,community | **lossy** |
| ⚠️ SeasonalEvent | SeasonalEvent.swift:9 | 9 | eventId, title, startsAt, endsAt, targetChapters, dailyTarget, bonusIp, isActive, hasJoined | **single-object** (optional wrapper) |
| EventProgress | :64 | 4 | eventId, chaptersCompleted, dailyChaptersCompleted, isCompleted | synth |
| FsrsCard | FsrsCard.swift:66 | 4 | cardId, bookId, front, back | 11 sched optional |
| ReviewsResponse | FsrsCard.swift:148 | 2 | cards, dueCount | **lossy** |
| ⚠️ Commitment | Commitment.swift:103 | 8 | id, bookId, chapterId, ifStatement, thenStatement, followUpDate, status, createdAt | status tolerant |
| CommitmentsResponse | :147 | 1 | commitments | **lossy** |
| ⚠️ NotebookEntry | NotebookEntry.swift:64 | 5 | entryId, bookId, type, createdAt, updatedAt | type tolerant |
| NotebookResponse | :123 | 1 | entries | **lossy** |
| SearchIndexBook | Search/SearchIndex.swift:27 | 3 | bookId, title, author | init defaults categories/tags/chapters |
| SearchIndexResponse | :8 | 1 | books | **lossy**; prod returns **bare array** |

### SocialFeature
| Type | line | #req | Required | Notes |
|---|---|---|---|---|
| ⚠️ ChapterReflection | ChapterReflection.swift:10 | 5 | reflectionId, bookId, chapterN, text, **createdAt(Date)** | strict Date |
| ReflectionsResponse | :60 | 1 | reflections | **lossy** |
| Gift / *Response | Gift.swift | 3/1 | code, giftType, status / gift | status tolerant |
| ⚠️ OwnProfile | OwnProfile.swift:6 | 7 | userId, tier, currentStreak, longestStreak, booksFinished, flowPoints, badgeCount | 5 raw counters |
| PrivacySettings | PrivacySettings.swift:10 | 6 | showStreak, showBooksFinished, showProgress, useDisplayName, leaderboardOptIn, discoverabilityOptIn | **trap: all 6 required despite defaults** |
| PublicProfile | PublicProfile.swift:5 | 3 | userId, tier, badgeCount | softer than OwnProfile (shapes disagree) |
| ⚠️ ReadingPair | ReadingPair.swift:54 | 5 | partnerId, partnerTier, partnerCurrentStreak, partnerBooksFinished, status | counters required (disagree w/ PublicProfile) |
| PairsListResponse | :118 | 1 | pairs | **NOT lossy (trap)** |
| ReferralProfile | ReferralProfile.swift:118 | 2 | code, stats | tolerant init |
| BlockedUsersResponse | SafetyModels.swift:101 | 1 | blockedUsers | **NOT lossy (trap)** |

### AIFeature / thin wrappers
| Type | line | #req | Notes |
|---|---|---|---|
| BookAskResponse | AIFeature/Models/BookAskResponse.swift:7 | 2 | answer, citations |
| IOSAppConfig | Networking/Endpoint+Config.swift:83 | 0 | **fully tolerant — the reference pattern** |
| ReadingSettingsResponse / UserReadingSettings | SettingsFeature | 0 | tolerant, decodeIfPresent |
| NotificationPreferences | NotificationsFeature | 0 | tolerant, decodeIfPresent ?? default |
| DeviceRegistrationResponse / *Ack | various | 0 | empty acks |

**Not Codable / excluded:** `PushPayload` (hand-parsed from APNs userInfo), `SubscriptionStatus`
(local StoreKit enum), request bodies, `@Model` caches, view models, outbox/pending types,
bundle-loaded WhatsNew models.

---

## Appendix B — Evidence & file references

**iOS (`/Users/radinsoltani/Chapterflow-IOS`)**
- Decode path & error: `Packages/Networking/Sources/Networking/APIClient.swift`;
  `Packages/CoreKit/Sources/CoreKit/AppError.swift:60` (`.decoding` → "We received something unexpected").
- Confirmed model: `Packages/Models/Sources/Models/Catalog/BookCatalogItem.swift:4`.
- Load-bearing evidence: `Packages/LibraryFeature/Sources/LibraryFeature/Model/DiscoverModel.swift:46`
  (only `updatedAt` read); `LiveLibraryRepository.swift:56/66/144` (local cache TTL, not the field).
- Base URL: `Secrets.xcconfig` → `API_BASE_URL = https://app.chapterflow.ca/app/api`.
- Documented contract: `docs/PLAN.md §3` (≈ lines 956, 2144) — specifies the `bookId/status/latestVersion/
  currentPublishedVersion/updatedAt` shape the iOS models implement.
- Dormant safety net: `.github/workflows/contract-drift.yml` (skips without `CF_CI_TOKEN`, weekly cron);
  `scripts/refresh-fixtures.sh`; `Packages/Fixtures/…`; `Packages/Models/Tests/ModelsTests/EvolutionTests.swift`
  (tests extra/unknown + enums, not missing-required).
- Reference tolerant model: `Packages/Networking/Sources/Networking/Endpoint+Config.swift:83` (`IOSAppConfig`).

**Web backend (`/Users/radinsoltani/ChapterFlow`, branch `web/native-bearer-auth`)**
- Catalog serializer (the rename/drop): `app/app/api/book/_lib/library-catalog.ts:77` (`id: catalog.bookId`),
  `:96` (`publishedVersion: … ?? latestVersion`).
- Canonical types: `app/app/api/book/_lib/types.ts:279-294` (`BookCatalogItem`).
- Canonical accessors: `app/app/api/book/_lib/repo.ts:260 listPublishedCatalogItems`, `:301 getCatalogBook`.
- Per-route JSON builder (no shared serializer): `app/app/api/book/_lib/http.ts:125 bookOk`.
- Web-UI presentation types: `app/book/_lib/library-data.ts:15-32 (LibraryCatalogBook)`.
- Bearer/auth path (auth-only, no serialization branch): commit `c31fa695d`;
  `app/app/api/book/_lib/auth-credential-core.ts`, `_lib/auth.ts:149-150`.
- Inconsistency example: `app/app/api/book/me/progress/route.ts:44-54` keeps `bookId`/`updatedAt`.
- `/books` cache header (cache-poisoning consideration for Option B): `app/app/api/book/books/route.ts:18`
  (`Cache-Control: public`).

**Live probes (production, 2026-07-10):**
- `GET /app/api/book/books` → 200 `application/json`, books with `id`/`publishedVersion`, no `status`/`updatedAt`.
- `GET /app/api/book/search-index` → 200, **bare array**, items keyed `id/type/bookId/bookTitle/author/text`.
- `GET /app/api/book/books/seven-powers` → 200 `{book:…}`.
- `GET /app/api/auth/session` → 200 `{loggedIn}`.
- `GET /app/api/book/me/progress` (no auth) → 401 `application/json` (correct).

---

## Appendix C — The reference tolerant-decoding pattern

`IOSAppConfig` (`Packages/Networking/Sources/Networking/Endpoint+Config.swift:83`) is the pattern to
replicate: a custom `init(from:)` that reads every field with `decodeIfPresent` and a default, so the
model **cannot throw** on missing/renamed/extra fields. Applied to a mismatching model, the shape is:

```swift
public struct BookCatalogItem: Codable, Sendable, Identifiable, Equatable {
    public let bookId: String
    public let title: String
    public let author: String
    public let categories: [String]
    public let tags: [String]
    public let cover: Cover?
    public let variantFamily: VariantFamily
    // Formerly required; now optional/defaulted — logic-dead per §7:
    public let status: String?
    public let latestVersion: Int?
    public let currentPublishedVersion: Int?
    public let updatedAt: String?     // DiscoverModel sort is nil-safe

    private enum CodingKeys: String, CodingKey {
        case bookId = "id"                       // server sends `id`
        case latestVersion = "publishedVersion"  // server sends `publishedVersion`
        case currentPublishedVersion
        case title, author, categories, tags, cover, variantFamily, status, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookId       = try c.decode(String.self, forKey: .bookId)   // still required — the id
        title        = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        author       = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        categories   = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
        tags         = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        cover        = try c.decodeIfPresent(Cover.self, forKey: .cover)
        variantFamily = try c.decodeIfPresent(VariantFamily.self, forKey: .variantFamily) ?? .unknown
        status       = try c.decodeIfPresent(String.self, forKey: .status)
        latestVersion = try c.decodeIfPresent(Int.self, forKey: .latestVersion)
        currentPublishedVersion = try c.decodeIfPresent(Int.self, forKey: .currentPublishedVersion)
        updatedAt    = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
    public var id: String { bookId }
}
```

> Illustrative, not final — the exact per-model shape comes from the Phase-2 real-fixture tests. The
> principle: **exactly one truly-required identity field; everything else optional/defaulted; renames via
> `CodingKeys`; cannot throw on partial data (render only complete sub-objects, per RF2).**

---

*End of document. No code changes have been made. Awaiting the §12 decisions before implementing.*

---

## Addendum — `POST /book/me/reading-sessions` drift (WP-READER-02, 2026-07-29)

**Status:** superseded in part by WP-READTIME-01 (see the next addendum). The diagnosis below
still holds; four of its "what changed on iOS" bullets describe an intermediate shape that the
WP-CONTRACT-03 merge replaced, and are marked inline. No backend change was made or requested.

### What was wrong

iOS sent `{event, bookId, chapterId, sessionId}` from
`Endpoints.postReadingSessionEvent` for start / heartbeat / end. The deployed route
(`app/app/api/book/me/reading-sessions/route.ts`, backend checkout `ef6f6a7ee`) reads only
`bookId`, `deltaMs` and `occurredAt`, and validates with
`requireInteger(body.deltaMs, "deltaMs", { min: 1, max: 3_600_000 })`, which raises
`BookApiError(400, "invalid_input")` when the value is absent. `deltaMs` appeared nowhere in
the iOS tree, so **every** reading-session event 400'd and no reading time was ever recorded.
The route also never returns a `sessionId`, so the client's `ReadingSessionResponse.sessionId`
decoded to `nil` for every request and each heartbeat carried `sessionId: nil`.

Evidence class: static, from deployed-revision backend source plus iOS source. Not a runtime
probe — no network call was made from this work package.

### What changed on iOS

- `Endpoints.postReadingSessionEvent` (`Networking`) was **repaired in place** to send
  `{bookId, deltaMs, occurredAt}`. It is the single producer for this route: no second
  package-local factory was minted, so the native-contract producer set is unchanged.
  `ReadingSessionResponse` is deleted; nothing decodes a session id the server never issues.
- ~~`ReaderRepository` no longer models start / heartbeat / end. It exposes
  `reportReadingTime(bookId:deltaMs:occurredAt:) -> Int`~~ — **superseded by WP-READTIME-01.**
  The protocol models `startReadingSession` / `postReadingHeartbeat` / `endReadingSession` /
  `enqueueUnpostedReadingSession` again, as *client-side* lifecycle over the same increment sink.
- `ReadingSessionController` accounts active reading time locally against an injectable clock
  and reports deltas. Each millisecond is claimed before the write and only the confirmed part is
  deducted, which is what makes a retry, a repeated `onDisappear`, or a background/foreground
  round trip non-double-counting.
- ~~A row written by an older build … fails to decode, and is quarantined as
  `malformed_payload`~~ — **superseded by WP-READTIME-01.** `ReadingSessionPayload` keeps
  `{event, bookId, chapterId, sessionId}` and makes `deltaMs` / `occurredAt` optional, so a legacy
  row DECODES and is quarantined as `missing_required_field`. Throwing at decode made an
  unreadable row indistinguishable from a corrupt one; the SYNC-03 quarantine design wants the
  specific reason. `MutationKind.readingSession` IS enqueued in production now — see the next
  addendum.

### What is still drifted (not in scope here)

| Producer | Body it sends | Consequence |
|---|---|---|
| `Endpoints.postAudioSessionEvent` (`Networking`) | `{event, bookId, chapterNumber, sessionId, listeningSeconds, source}` | no `deltaMs` → `400 invalid_input`; listening time is never recorded |

~~`ReadingSessionController` still does **not** queue an unrecorded reading-time delta through the
SYNC-03 outbox~~ — **superseded by WP-READTIME-01.** It does, under a deterministic
`mutationId` that a replay cannot duplicate. The unresolved half is the server's: the route reads
no `Idempotency-Key`, so a response lost *after* the server committed it is still
indistinguishable from a rejection. That is now recorded as an OPEN drift
(`reading-sessions.post`, dimension `idempotency`) rather than as a reason to drop measured time.

### Native contract gate — one re-pin still owed (outside this work package)

`scripts/contracts/verify_ios_incremental_contract_drift.py --layer worktree` compares every
producer's request semantics with `contracts/native-ios/v1/ios-source-inventory-manifest.json`,
so **any** correct body for this route — a new factory or a repaired one — is drift by
construction. Measured on this branch:

- producer set: **identical** to the committed mapping (`missing=[] unexpected=[]`);
- request semantics: exactly one delta, `reading-session.post:postreadingsessionevent`;
- pinned counts in `.github/workflows/pr-v2.yml` (`83 / 92 / 29 / 92`) remain correct, because no
  producer, operation, matrix row or relation was added or removed.

Independently of this work package, base `d8ca29c` **already fails the same lane** with
`generic request body call-site set changed for updateSettings` — `SyncDispatch.dispatchReadingSettings`
is a call site the pinned inventory does not know about. One coordinated regeneration of the
manifest (`scripts/contracts/generate_ios_native_inventory.py`) at the integrated revision closes
both. That file is owned by the contract/integration lane, not by a feature branch: re-pinning it
here would pin this branch's revision and be invalidated by every sibling branch.

### Registry note

The backend contract registry marks `reading-session.post` as `matched()` with no
`client_drift` flag and cites `postReadingSessionEvent@Endpoint.swift:181` as a producer. The
producer citation is still right; the `matched()` verdict was wrong before this change and should
be re-derived from the repaired body when the audio producer is reconciled.


---

## Addendum — reconciling WP-READER-02 with WP-CONTRACT-03 (WP-READTIME-01, 2026-08-10)

**Status:** merged. No backend change was made or requested. Evidence class: static, from the
deployed-revision backend source at `ef6f6a7ee` plus iOS source and package tests.

### The fork

Two branches repaired the same route from opposite ends and made mutually exclusive claims.

| | WP-READER-02 | WP-CONTRACT-03 |
|---|---|---|
| Reading-time owner | `ReadingSessionController` (session boundaries, permit re-validation, teardown writes) | `ReaderModel` + `ReadingSessionAccrual` + `ReadingTimeHandOff` (measurement, durability, wire) |
| Notebook mutations | no `/book/me/notebook` mutation route exists → fail closed on all of them | the COLLECTION route serves POST/PATCH/DELETE |
| Legacy reading-session row | throws at decode → `malformed_payload` | decodes with `deltaMs == nil` → `missing_required_field` |

Running both reading-time owners double-counts: the deployed route performs an unconditional
`ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`) and reads no
`Idempotency-Key`, so two owners measuring the same wall clock bill the reader twice.

### How it was resolved

1. **Notebook — the deployed collection route wins.** `app/app/api/book/me/notebook/route.ts`
   exports GET/POST/PATCH/DELETE (192-253): POST answers `{entry}` 201, PATCH reads `highlightId`
   from the BODY, DELETE reads the id from the QUERY (`?id=` / `?highlightId=`). WP-NOTE-02's
   `NotebookEntryRouteAvailability` / `NotebookRouteAvailability` gates and the
   `route_unavailable` quarantine were built on the opposite premise and are retired. Refusal is
   now scoped to writes the contract genuinely cannot represent — a note's `content`/`tags` (no
   update route), a non-highlight create, a create with no derivable integer `chapterNumber`, and
   a delete aimed at a derived note/bookmark/commitment entry. Those are quarantined with
   `unrepresentable_on_deployed_contract` and surfaced as a count; everything the route accepts
   now actually lands, including a highlight delete from the notebook screen.
2. **Reading time — one owner, built on the accrual.** `ReadingSessionController` remains the
   sole owner of the session lifecycle and is re-implemented on `ReadingSessionAccrual`
   (wall-clock measurement, deployed-range bounds, single-flight so an interval is handed to one
   sender at a time) and `ReadingTimeHandOff` (claimed intervals carried BY VALUE to the
   repository and the SYNC-03 outbox, so teardown completes after its owner is released).
   `ReaderModel` keeps no accrual, no heartbeat loop and no hand-off of its own.
3. **Legacy reading-session row — decode and quarantine.** `ReadingSessionPayload` keeps its
   correlation fields and makes the increment optional; dispatch holds a row with no `deltaMs` as
   `missing_required_field` rather than inventing a duration or throwing at decode.

### Cancellation policy, stated

`LiveReaderRepository.postReadingIncrement` treats a request cancelled **in flight** as *possibly
recorded* and retires the interval; a cancellation observed **before** anything was sent answers
"not accepted" so the time stays owed. On a route with no idempotency key, re-sending a window
the server may already have committed is how 30 s of reading gets billed as 60 s. Losing the tail
of one window is the smaller lie, and it is the only place measured time is deliberately dropped.

### Still routed

- `notebook.post` request body: the annotation journal stores an opaque string `chapterId`, and
  the deployed create requires an integer `chapterNumber`. Reader highlight creates are therefore
  still refused before transport and never acquire a `serverEntryId`.
- No backend route creates a note/bookmark or updates a note's text, so `AskTheBookModel`'s
  "Save to Notebook" and the notebook editor cannot converge until one exists.
- A requeue path for rows quarantined as `unrepresentable_on_deployed_contract`: quarantined rows
  are excluded from automatic drains and will not replay on their own.
- `reading-sessions.post` server-side dedupe (ledger dimension `idempotency`).

---

## Addendum — user safety has no backend at all (WP-SAFE-02, 2026-08-12)

**Status:** ROUTED TO A BACKEND PACKAGE. Nothing here is an iOS defect and nothing here blocks
the iOS package; the client is complete and honest against a server that does not answer.
Evidence class: static, from the deployed-revision backend source at `ef6f6a7ee` plus iOS source
and package tests. No backend change was made or requested by WP-SAFE-02.

### The finding

None of the four routes the safety feature is built on exists on the deployed backend.
`app/app/api/book/me/` contains no `blocks` directory, and there is no `book/moderation/reports`
route — the only moderation routes present are `book/admin/moderation` and
`admin/metrics/moderation`, and neither accepts a report from a user.

### Routes and payloads the backend owes

Defined client-side in `Packages/Networking/Sources/Networking/Endpoint+Safety.swift`. Each is
sent by the shared mutation dispatcher with the journal row's stable id as `Idempotency-Key`, so
a retry after an ambiguous failure must not place a second block or file a second report.

| Route | Request | Success response |
|---|---|---|
| `POST /book/me/blocks` | `{ "userId": "<string>" }` | 200 `{ "success": true }` |
| `DELETE /book/me/blocks/{userId}` | no body | 200 `{ "success": true }` |
| `GET /book/me/blocks` | — | 200 `{ "blockedUsers": [{ "userId": "<string>", "blockedAt": "<iso8601>" }] }` |
| `POST /book/moderation/reports` | `{ "targetUserId": <string\|null>, "contentId": <string\|null>, "contentType": <string\|null>, "reason": "<string>", "details": <string\|null> }` — at least one of `targetUserId` / `contentId` is always present; the client refuses a report naming nobody before transport | 201 `{ "reportId": "<string>", "status": "received" }`; 429 uses the standard `{ "error": { "code": "rate_limited", … } }` envelope |

`reason` is one of the `ReportReason` cases; `contentType` is a client-supplied surface tag. Every
tag the client ships, exhaustively: `"public_profile"` (`PublicProfileModel.swift:166`),
`"reading_pair"` (`PairsModel.swift:285`) and — added by WP-SAFE-03 — `"gift"`
(`GiftModel.swift:266`, `contentId` = the gift code). A tag added on a new surface belongs in this
list; an enumeration that claims to be complete has to stay complete.

### Consequence today

Every `safetyBlock` and `safetyReport` row 404s, is retried to
`SyncStore.defaultTerminalRetryCeiling`, and quarantines. The client is built to survive exactly
this and says so: the block holds locally and durably, `SafetyDeliveryBanner` reads
"Block couldn't be sent" / "Report couldn't be sent", and **Try Again** genuinely re-arms the held
row. What is unreachable in production is the `.confirmed` branch — "Our safety team has it and
will review it" — because nothing can record a server answer that never comes. **No report reaches
a moderator.** The App Store UGC obligation that a report reach a human is not met by the client
alone; it is met when these routes are deployed.

### The push-filtering consequence (backend-only; the client cannot do this)

A block is enforced on the acting user's device: `PairsModel` filters blocked partners out of
every fetch and `PairDetailView` withdraws every partner-directed control. Push notifications are
not on that path and cannot be put on it.

- The server decides who receives a notification. `POST /book/me/pairs/{partnerId}/nudge`
  (`Endpoints.nudgePartner`) is delivered as a `partnerNudge` push, and a server that has never
  been told about a block will keep delivering nudges from the person the user blocked.
- The client cannot filter them on arrival. The APNs payload carries `type`, `bookId`,
  `chapterNumber`, `targetId` and `deepLink` (`PushNotificationHandler`); **no field identifies
  the sender**, so neither `NotificationServiceExtension` nor `PushNotificationHandler` can tell
  that a `partnerNudge` came from a blocked user. Adding a sender id to the payload would only
  move the failure — the notification has already been delivered by then, and a blocked person
  being able to make the target's phone buzz is the harm.
- Therefore the fan-out filter is a server obligation in both directions: once
  `POST /book/me/blocks` exists, the backend must (a) refuse a nudge, pair invite or any other
  directed action between a blocked pair, and (b) exclude blocked recipients from push fan-out.

### Still routed

- The four routes above, with idempotency honoured on `POST /book/me/blocks` and
  `POST /book/moderation/reports`.
- Server-side enforcement of a block on directed actions, and push-fan-out filtering.
- A moderation queue a human actually reads, so `status: "received"` means something.
- Two iOS user-content surfaces still have no report/block affordance — `GiftClaimView` and
  `AcceptInviteView`. That is an iOS follow-up, not backend work, and is routed separately.
  **Closed by WP-SAFE-03 (below), except for the three items it routes there.**

---

## Addendum — the gift preview names a sender it will not identify (WP-SAFE-03, 2026-08-24)

**Status:** THREE ITEMS ROUTED — one backend response field, one backend `contentType` tag, and one
**iOS** response-shape reconciliation that this WP found and did not take. The two safety surfaces
are closed and honest about what they know; the gift surface additionally cannot render at all
against the deployed response shape, which is stated in full under "Consequence today" rather than
papered over. Evidence class: static, from the deployed-revision backend source at `ef6f6a7ee`
(`app/app/api/book/me/gifts/[code]/route.ts`, `app/app/api/book/_lib/http.ts`), this repo's
backend-owned `contracts/native-ios/v1/contract-bundle.json`, plus iOS source and package tests.

### What WP-SAFE-03 closed

Both surfaces WP-SAFE-02 named now carry the same two affordances as the pairs list — a context
menu and VoiceOver actions, plus the toolbar `SafetyMenuButton` on the full-screen gift sheet —
filing through the SAME machinery: `SafetyJournal`, the `safetyBlock` / `safetyReport` mutation
kinds, the direction-qualified `block:` / `unblock:` acknowledgement subjects, and the Blocked
People surface, where a block placed from either surface is listed under the display name that
surface rendered and can be undone.

`AcceptInviteView`'s post-accept confirmation is fully served: the pair record carries
`partnerId`, so the partner it names can be blocked and reported, and blocking clears the
confirmation that was naming them. (The invite door itself was already shut by WP-SAFE-02:
`PairsModel.acceptInvite` refuses an invite from a blocked person and says why.)

### The finding — a gift carries a name and no identity

`GET /book/me/gifts/{code}` returns `senderName` and deliberately no id ("Returns only the giver's
chosen display name (never their email or id)"). A block is keyed on a user id. So for a gift, this
device is handed a stranger's free-text display name that it **cannot check against the blocked
set** — which is precisely how a blocked person could put their chosen name back on the screen of
somebody who blocked them, by sending them a gift code.

Unknown is not empty (AGENTS §15). A name this device cannot attribute is therefore not printed:

| What the gift carries | What the screen says | What it offers |
|---|---|---|
| a sender id the account has not blocked | "From `<name>`" | block, unblock, report |
| a sender id the account HAS blocked | "From someone you blocked", with the Settings › Blocked People pointer | unblock, report |
| no sender id (**what the deployed route would carry** — it sends no id) | "From a ChapterFlow reader", plus a line saying gift codes do not identify their sender | report only |

The gift stays claimable in every row. Anonymising already removes the only thing a blocked person
could deliver through a gift — their name — and the pairs list is refused rather than anonymised
because a pairing is an ongoing two-way channel (nudges, progress visibility) while a gift is a
one-shot grant with no channel back. Making a block cost the user a week of Pro would be a reason
not to block.

No Block control is offered in the third row: there would be nobody to block, nothing to add to
Blocked People, and nothing to undo there, and a Block that hides nobody is a control that appears
to do something and does not (AGENTS §14). Reporting stays available in all three rows, because the
server holds `giverUserId` against the code and can act on a report that names only the code.

### Consequence today, said plainly

**The deployed gift preview reaches none of those three rows, because it does not decode.** The
route answers with a FLAT body — `bookOk({ status, giftType, proDays, senderName, isOwnGift })` in
`app/app/api/book/me/gifts/[code]/route.ts`, and `bookOk` is `NextResponse.json(data)` with no
envelope (`app/app/api/book/_lib/http.ts:136`). This repo's backend-owned bundle agrees: operation
`gift-preview.get` in `contracts/native-ios/v1/contract-bundle.json` has success payload
`{"status":"available","giftType":"pro_week","proDays":7,"senderName":"Synthetic Reader"}`. iOS
asks for a different shape at `LiveSocialRepository.swift:117` — `GiftPreviewResponse { let gift:
Gift }` through `APIClient.send`, which decodes the 2xx body directly and unwraps nothing. Three
mismatches, the first two of them fatal:

| iOS requires | The deployed route sends | Result |
|---|---|---|
| a `gift` envelope key | the gift's fields at the top level | `keyNotFound("gift")` — the decode throws here first |
| `code` (required by `Gift.init(from:)`) | no `code` at all — the caller already holds it | `keyNotFound("code")` |
| `status` ∈ `pending` / `claimed` / `expired` | `available` / `redeemed` / `expired` | `GiftStatus.unknown("available")`, never `.pending` |

So the honest statement about production is **not** that every preview takes the unattributed row.
It is that the preview **fails before any attribution is computed**, and the screen shows its error
state. `GiftSenderAttribution` is exercised by package tests and previews and by nothing in
production, on any of its three branches — and the tolerant `senderName` / `senderUserId` spellings
`Gift` now accepts are inert for the same reason. That is a finding this addendum owns (AGENTS §3:
a model API nothing calls in production is a finding), not a property of the safety design.

What the safety design does buy today is unconditional: no code path prints a gift sender's name
without a sender id the account can check, so no reconciliation of the shape above can quietly turn
an unverifiable stranger's text back on.

`AcceptInviteView`'s half has no such gap — it works from the `ReadingPair` the accept response
already returns, and its block and report paths carry `partnerId`.

### Routed to the backend

| Route | Ask |
|---|---|
| `GET /book/me/gifts/{code}` | add `senderUserId` — the same id `POST /book/me/blocks` accepts — alongside `senderName`. The iOS `Gift` model accepts the id under `senderUserId`, `giverUserId` or `senderId`, and the name under `senderName` or `senderDisplayName` (pinned by `GiftSenderWireTests`), so no further key negotiation is needed once the response shape is reconciled. **Shipping this field alone changes nothing on iOS**: the gift preview does not decode at all today (see above), so the id would arrive in a body that throws before it is read. Sequence it with the iOS item below, in either order. A per-recipient opaque handle is acceptable only if `POST /book/me/blocks` accepts it. |
| `POST /book/moderation/reports` | accept `contentType: "gift"` (with `contentId` = the gift code and a possibly-null `targetUserId`) in addition to `"public_profile"` and `"reading_pair"`, and resolve the giver from the code server-side. |

### Routed to iOS — the gift response shape (an iOS item, not backend work)

`GiftPreviewResponse`, `Gift.code` and `GiftStatus` have to be reconciled with the flat body the
route actually sends: decode the gift from the body itself (keeping any enveloped form that a route
does ship), take `code` from the request that asked for it rather than from the response, and map
`available` → `.pending` and `redeemed` → `.claimed`. The same class of gap sits on the other two
gift calls, from the same reading of `ef6f6a7ee`: `POST /book/me/gifts/{code}/claim` returns flat
`{ redeemed, giftType, proDays, proExpiresAt, message }` while `GiftClaimResponse` requires
`{ gift, message }`; and `POST /book/me/gifts`, which `LiveSocialRepository.createGift` calls, has
no deployed route at all — the only gift routes under `app/app/api/book/me/gifts/` are
`[code]/route.ts` and `[code]/claim/route.ts`.

WP-SAFE-03 did not take that work. It is a claim-flow contract change needing its own red proof,
decode tests and contract-provenance run, not a safety-surface change, and folding it into a safety
commit would have shipped an untested purchase-adjacent path under a safety rationale. It is
recorded here, with its evidence, rather than left implied by a surface that looks ready.

Alternatively the server may filter for the viewer — omit `senderName` when the signed-in
recipient has blocked the giver — which is the same class of server-only obligation as the
push-fan-out filter above. It does not remove the need for `senderUserId` if a user is ever to be
able to block a gift sender at all.
