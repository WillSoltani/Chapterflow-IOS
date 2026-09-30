# Codex upgrade program: supersession map

This directory is history. It held the Codex "ChapterFlow iOS Upgrade Program" at `upgrade/` on iOS
`origin/main` (`3a3950e`..`7d5bcb9`). On 2026-09-27 package W0-RECONCILE merged that line into the v05
integration line and moved the tree here, because owner decision OD-01 made v05 integration the line
of truth: "archive `upgrade/**` as history with a supersession map; the Codex program is not resumed."
Nothing in this directory is run by CI, and no file under `scripts/` or `.github/` names its old
`upgrade/` path, its evidence runner or that runner's test (`scripts/tests/test_ci_checks.py`,
`test_no_live_reference_to_upgrade_tree`, scans every file there).

Every Codex work package, every `F-*` finding in [CURRENT_STATE.md](CURRENT_STATE.md) and every
`D-*` decision it lists appears once below, with what now owns that work.
`scripts/tests/test_ci_checks.py` (`test_codex_archive_supersession_map_is_exhaustive`) enumerates
the ids from this directory and fails if any is missing here.

## How to read this map

- **Codex WP-…** is a package in `workstreams/` here. **v05 WP-…** is an S-Tier plan package
  (`ChapterFlow-S-Tier-Plan/revisions/v04/work-packages/<id>/`, inherited by v05). Six ids name
  different work in the two programs, so this file always writes them with a prefix: Codex
  WP-ACCOUNT-02 is not v05 WP-ACCOUNT-02, and the same holds for Codex WP-AUTH-02, Codex
  WP-CONTRACT-02, Codex WP-ENGAGE-01, Codex WP-EXT-01 and Codex WP-JOURNEY-01.
- **W*N*-…** is a finish-campaign wave package (`ChapterFlow-S-Tier-Plan/state/waves/packages/<id>.md`)
  and **OD-*nn*** is an owner decision (`state/waves/OWNER_DECISIONS.md`). Issue ids come from
  `state/issues/master-issue-list-2026-09-26.json`, and each one cited here belongs to the wave package
  named beside it (`state/waves/WAVE_PLAN.json`).
- "v05 … (integrated)" means the plan ledger (`state/ledger.json`) records that v05 package as
  `INTEGRATED_LOCAL`. It does not mean the Codex package's acceptance criteria were met.
- "No open issue in the 2026-09-26 audit" means that audit's open list has no issue for the item.
  It is not a claim that anything was fixed.

## What arrived through the merge

| Source | Commits | Status after W0-RECONCILE |
|---|---|---|
| Codex WP-HARD-01 CI hardening (`pr-v2.yml`, `pr.yml`, `contract-drift.yml`, `scripts/ci/plan.py`, `scripts/ci/required_gate.py` and their tests) | `d245f96`, `3304b29` | Kept and live; W0-RECONCILE added `localization_guard` to `REASON_CODES` and the Release job |
| Codex WP-NATIVE-01 touch minima (`CFEmptyState.swift`, `CacheMissView.swift`) | `210b2b3`, `53acdf5` | Kept |
| SocialFeature Release compile fix | `99c0e76` | Kept |
| Codex WP-REC-01 evidence runner (`scripts/validation/run_evidence.py` and its test) | `994f52c` | Archived at `scripts/validation/` and `scripts/tests/` here; not run |
| Program plan, prompts, evals and `scripts/validate_upgrade_plan.py` | `3a3950e` and the plan revisions | Archived here; not run |

`run_evidence.py` is archived rather than kept live because `validate_lease_policy` returns early
when `upgrade/program/resource-locks.json` is missing. After the move it would check nothing.

## Work packages (24)

| Codex package | What it planned | Now covered by |
|---|---|---|
| Codex WP-REC-01 | Classify live work against `main`; one evidence runner for later packages | W0-RECONCILE (NL-release-pipeline-09, NL-codex-reconcile-13) under OD-01; the runner is archived, not run |
| Codex WP-CONTRACT-02 | Canonical fixtures and drift checks for account deletion, Ask, narration plan and notebook | v05 WP-CONTRACT-02 (integrated); open: W5-SIGNIN-ACCOUNT (CL-092), W2-AI-ASK (CL-006), W1-AUDIO-DOWNLOADS (CL-002, CL-019), W1-BE-NOTEBOOK (CL-047), W3-NOTEBOOK (CL-001), W7-CI-QUALITY (CL-070) |
| Codex WP-NATIVE-01 | Deterministic visual, accessibility and localization evidence; shared focus, touch, motion and contrast primitives | Touch-minima code kept (above); v05 WP-SNAPSHOT-01, v05 WP-L10N-02 and v05 WP-AX-02 (integrated); open: W7-A11Y-DESIGN (CL-060, CL-133, NL-codex-reconcile-10) |
| Codex WP-SHELL-02 | Adaptive editorial app shell after D-IA-01 | v05 WP-DS-02, v05 WP-NAV-02 and v05 WP-IPAD-02 (integrated); open: W6-NAV-IPAD-HOME (CL-112, CR1-release-binary-hygiene-03) under OD-16, W2-SURFACES (CL-108) under OD-07 |
| Codex WP-ACCOUNT-02 | Account deletion and backend account status fail closed; App Lock only under an approved policy | v05 WP-ACCOUNT-02 and v05 WP-LOCK-01 (integrated); open: W5-SIGNIN-ACCOUNT (CL-026, CL-027, CL-092, CL-175), where OD-13 sets re-authentication and decision D2-APP-LOCK = REMOVE sets App Lock; W1-BE-INFRA-IAP (NL-codex-reconcile-12) under OD-06 |
| Codex WP-AUTH-02 | Keychain scope and re-authentication truth | v05 WP-AUTH-02 (integrated); open: W5-SIGNIN-ACCOUNT (CL-031, CL-062, CL-092), where OD-13 sets re-authentication |
| Codex WP-ENTRY-01 | Durable, adaptive, localized onboarding | v05 WP-ONB-02 (integrated); open: W6-ONBOARDING-TERMS (CR2-unaudited-surfaces-and-residual-contract-07, CR2-unaudited-surfaces-and-residual-contract-08, CL-167, CL-168) under OD-25 |
| Codex WP-PAYWALL-01 | Truthful paywall and entitlement reconciliation | v05 WP-ENT-02 (integrated); open: W2-PAYWALL (CL-004, CL-049, CL-052, CL-117) under OD-05 |
| Codex WP-CATALOG-01 | Resilient catalog-to-detail journey | v05 WP-LIB-DETAIL-01, v05 WP-SEARCH-01 and v05 WP-DISCOVER-01 (integrated); open: W1-CATALOG-CONTRACT (CR1-contract-decode-exhaustive-01, CR1-release-binary-hygiene-01, CR1-thin-feature-correctness-07) |
| Codex WP-ANNOTATE-01 | One durable contract for notes, highlights and bookmarks | v05 WP-NOTE-02 (integrated); open: W1-BE-NOTEBOOK (CL-047), W3-NOTEBOOK (CL-001, CL-014, CL-075) under OD-10 |
| Codex WP-ASK-01 | Exact Ask streaming, privacy and citations | Open: W2-AI-ASK (CL-006, CL-123, NL-app-store-submission-07) under OD-09, W3-READER-LOOP (CL-082) under OD-10 |
| Codex WP-READER-01 | Coherent reading controls, chapter navigation and preferences | v05 WP-READER-02 (integrated); open: W3-READER-LOOP (CL-011, CL-013, CL-081, NL-codex-reconcile-14) |
| Codex WP-LEARN-01 | Server-graded quiz and durable review mutations | v05 WP-QUIZ-02 and v05 WP-REVIEW-01 (integrated); open: W3-QUIZ-REVIEW (CL-035, CR1-thin-feature-correctness-05, CR1-thin-feature-correctness-09) |
| Codex WP-LOOP-01 | Compose the learning loop and exact durable resume | Open: W3-READER-LOOP (CL-012, CL-017, CL-034), W1-AUDIO-DOWNLOADS (CL-021) |
| Codex WP-AUDIO-01 | Narration contract and background playback | v05 WP-AUDIO-02 (integrated); open: W1-AUDIO-DOWNLOADS (CL-002, CL-019, CL-021, CL-083) under OD-08, W9-DEVICE-PASS (CL-148) under OD-27 |
| Codex WP-OFFLINE-01 | Restorable downloads and offline synchronization | v05 WP-DL-02 and v05 WP-SYNC-03 (integrated); open: W1-AUDIO-DOWNLOADS (CL-024, CL-087, CL-089), W5-SYNC-RESILIENCE (CL-063, CR2-persistence-schema-and-data-actors-01) |
| Codex WP-EXT-01 | Owner-safe, transactional extension data | v05 WP-EXT-01 and v05 WP-EXT-02 (integrated); open: W3-EXTENSIONS (CL-099, CL-150, CL-151), W4-WIDGETS-INTENTS (CL-007, CL-043) under OD-17, W1-BE-NOTEBOOK (CL-100) under OD-10 |
| Codex WP-NOTIFY-01 | Exact notification, widget and Live Activity routing | v05 WP-PUSH-02 and v05 WP-NAV-02 (integrated); open: W5-NOTIFY-PUSH (CL-037, CL-042, CR2-third-party-extensions-policy-04) under OD-14, W4-WIDGETS-INTENTS (CR1-release-binary-hygiene-02, CR1-release-binary-hygiene-04), W2-SURFACES (CL-057) |
| Codex WP-ENGAGE-01 | Adaptive, owner-safe, exactly routed engagement surfaces | v05 WP-ENGAGE-01 (integrated); v05 WP-ENGAGE-02 is gated by W0-ENGAGE02 (CR1-ungated-branch-review-01, CL-046); open: W2-SURFACES (CL-044, CL-057, CL-108, CL-110) under OD-07 |
| Codex WP-GRAPH-01 | Understandable, operable Concept Graph | Deferred by OD-09 (the Concept Graph is not in v1; its unmounted entry points are removed): W2-AI-ASK (CL-124) |
| Codex WP-SOCIAL-01 | Truthful, safe community and moderation surfaces | v05 WP-SAFE-02 (integrated); open: W0-BE-MODERATION (CR1-ungated-branch-review-05; it also carries CL-032, fixed on an unmerged branch, `be-moderation-01` @ `39a60633a`), W1-SOCIAL-CONTRACT (CR1-thin-feature-correctness-01, CL-033, CL-066, CR2-third-party-extensions-policy-01), W2-SOCIAL-SURFACES (CL-114, CL-115) under OD-11 and OD-20 |
| Codex WP-DEVICE-01 | Signed-device qualification and exact-final performance | v05 WP-PERF-01 (integrated; simulator budgets, `scripts/perf-budget.sh`); open: W9-DEVICE-PASS (CL-148) under OD-27, W8-TESTFLIGHT (NL-release-pipeline-06) under OD-04 |
| Codex WP-HARD-01 | Risk-selective development CI and its supply chain | Its CI code is kept (above; CL-153 lands with it); open: W0-RECONCILE (CL-069, CL-152, NL-codex-reconcile-09), W7-CI-QUALITY (CL-071, CL-154, CL-178) under OD-28 |
| Codex WP-JOURNEY-01 | Deterministic simulator journey through the central loop | v05 WP-JOURNEY-01 (integrated); open: W7-CI-QUALITY (CL-149, CL-071) |

## Findings in CURRENT_STATE.md (8)

| Codex finding | What it said at the 2026-07-18 cutoff | Now covered by |
|---|---|---|
| F-CONTRACT-DELETE | iOS sent an empty delete body; the backend requires `{confirm:"DELETE"}` and recent auth | No open issue in the 2026-09-26 audit names the body; at W0-RECONCILE the client sends it (`Packages/Networking/Sources/Networking/EndpointWireBodies.swift`, `confirm = "DELETE"`) from v05 WP-ACCOUNT-02 under decision D2-ACCOUNT-SEMANTICS (`runtime/AUTHORIZATION_OVERRIDES.jsonl`, 2026-08-24). Open re-auth and deletion work: W5-SIGNIN-ACCOUNT (CL-027, CL-092) under OD-13 |
| F-KEYCHAIN-GROUP | Main-app entitlement lacked the access group the token queries used | No open issue in the 2026-09-26 audit; v05 WP-AUTH-02 took decision D2-AUTH-KEYCHAIN = NO_EXTENSION_TOKEN_SHARING (see the comments in `ShareExtension/ShareExtension.entitlements`). Registering the keychain group is OD-04; signed-device proof is W9-DEVICE-PASS under OD-27 |
| F-CONTRACT-ASK | iOS expected JSON; the backend streams SSE | W2-AI-ASK (CL-006) under OD-09 |
| F-CONTRACT-AUDIO | iOS expected an envelope and segment `kind`; the backend sends a raw plan and `type` | W1-AUDIO-DOWNLOADS (CL-002, CL-019) under OD-08 |
| F-CONTRACT-NOTEBOOK | Generic note/bookmark CRUD against a highlight-centric backend | W1-BE-NOTEBOOK (CL-047) and W3-NOTEBOOK (CL-001) under OD-10 |
| F-BE-ACCOUNT-GUARD | Backend allows requests when the account-status read fails | W1-BE-INFRA-IAP (NL-codex-reconcile-12); OD-06 accepts and documents the fail-open |
| F-UI-NESTED | Save/remove buttons nested inside row buttons | W7-A11Y-DESIGN (NL-codex-reconcile-10) |
| F-HOME-EMPTY | A loaded-empty Home drew a blank view | No open issue in the 2026-09-26 audit names a blank Home; the related Home work is W2-SURFACES (CL-108, a Today lane) under OD-07 |

## Decisions in CURRENT_STATE.md (5)

| Codex decision | Question | Now decided by |
|---|---|---|
| D-IA-01 | Top-level shell, Discover, Profile and Settings structure | OD-07 (Home gets a Today lane; the standalone Dashboard is not mounted) and OD-16 (universal iPad, keyboard shortcuts); work in W2-SURFACES (CL-108) and W6-NAV-IPAD-HOME (CL-112, CL-173) |
| D-DATA-01 | Recover or discard ownerless legacy private data | OD-17 (widgets through owner-stamped App Group snapshots, WP-ID-01B); work in W4-WIDGETS-INTENTS (CL-007, CL-043), whose brief keeps legacy ownerless keys purge-only and never applies them to an account |
| D-SURFACE-01 | Complete or truthfully remove unsupported social, moderation, journey and event surfaces | OD-07 (engagement), OD-09 (defer on-device AI and the Concept Graph), OD-11 (social) and OD-20 (moderation); work in W2-SURFACES (CL-044, CL-057), W1-SOCIAL-CONTRACT (CL-066), W2-SOCIAL-SURFACES (CL-114, CL-115) and W0-BE-MODERATION (CR1-ungated-branch-review-05) |
| D-LOCK-01 | App Lock enforcement and recovery policy | Decision D2-APP-LOCK = REMOVE (`runtime/AUTHORIZATION_OVERRIDES.jsonl`, 2026-08-24) through v05 WP-LOCK-01; the dead types left behind are W5-SIGNIN-ACCOUNT (CL-175) |
| D-ANNOTATION-01 | Cross-device annotation sync or local-only truth | OD-10 (D-ANNOTATION-01 = SYNC); work in W1-BE-NOTEBOOK (CL-047) and W3-NOTEBOOK (CL-001) |
