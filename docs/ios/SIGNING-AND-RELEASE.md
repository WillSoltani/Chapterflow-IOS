# iOS Signing & Release

> **Status:** Authored and ready. Live uploads are deferred until Apple Developer Program enrollment. The signing and TestFlight workflows are fully implemented and secret-guarded — they no-op cleanly when secrets are absent.

---

## Table of contents

1. [Overview](#overview)
2. [Required GitHub secrets](#required-github-secrets)
3. [Generating the App Store Connect API key](#generating-the-app-store-connect-api-key)
4. [Exporting the distribution certificate (.p12)](#exporting-the-distribution-certificate-p12)
5. [Triggering a TestFlight upload](#triggering-a-testflight-upload)
6. [Branch protection & required status checks](#branch-protection--required-status-checks)
7. [Contract-drift monitoring](#contract-drift-monitoring)

---

## Overview

The CI system has four workflows:

| Workflow | File | Trigger | Gating secret |
|---|---|---|---|
| **CI — Required** | `.github/workflows/pr-v2.yml` | Every PR into `main`, merge queue, push to `main`, nightly schedule, manual dispatch | None (always runs) |
| **Release — Archive & TestFlight** | `.github/workflows/release.yml` | Tag push `v*` or manual dispatch | `ASC_KEY_ID` |
| **Contract Drift — Backend-Owned Native Contract** | `.github/workflows/contract-drift.yml` | PRs that touch contract paths, weekly (Sunday 02:00 UTC), or manual | None |
| **Legacy CI — Manual Fallback** | `.github/workflows/pr.yml` | Manual dispatch only | None |

**CI — Required** is the only required merge gate. Its aggregate job reports the single check
`CI / Required` (see [Branch protection](#branch-protection--required-status-checks)). `pr.yml` is the
legacy manual fallback: it never runs on a pull request, so no branch rule may require its jobs. The
release workflow is inert until its secrets are configured. The Release Build and Scheduled Guards jobs
of CI — Required were added by W0-RECONCILE: wired and run locally; first GitHub run is W8's PR (Scheduled Guards: the first nightly
or manual `full` run after W8).

> **`CI / Required` is red wherever Native Contract Semantics runs (recorded by W0-RECONCILE,
> 2026-09-27).** That required job runs `python3 scripts/contracts/verify_ios_incremental_contract_drift.py --layer worktree`,
> which exits 1 with `error: inventory generator changed; coordinated evidence regeneration is required`
> at `ea093c9` and at W0-RECONCILE's head, so `CI / Required` fails on every run listed in the next
> paragraph until an integrator re-pins `contracts/native-ios/v1`. The re-pin is planned as one
> coordinated two-repository regeneration owned by a gated package, W8-CONTRACT-REPIN, which runs
> first in wave 8, after wave 7 is verified and before W8's pull request opens. Until it lands,
> Native Contract Semantics stays red. Requiring the check is still right; expect it red until then.

When Native Contract Semantics runs: it runs on every plan that sets `run_contract_semantics`, which
`scripts/ci/plan.py` does on every force-full plan plus any pull request that changes Swift source
under `Packages/*/Sources/`, `ChapterFlow/` or an extension directory, or the verifier or its policy
file. Force-full plans are every push to `main`, merge-queue run and nightly run; every `full`,
`benchmark` or `clean` dispatch; any pull request labelled `ci-full`; any run whose diff is
unavailable, or empty (other than a manual `affected` dispatch that names packages); and any pull
request with a change that forces a full plan, such as a workflow or `scripts/ci/` file, an
`AGENTS.md` edit (so W8's pull request), any file under `ChapterFlow/`, a package manifest or
lockfile, a foundation-package file, or an unclassified path such as a script under `scripts/`
outside `scripts/ci/` (the AGENTS.md §16 table and `scripts/ci/plan.py` have the complete rule).

---

## Required GitHub secrets

Go to **Settings → Secrets and variables → Actions → New repository secret** for each:

### PR workflow (no secrets needed)

The build/test/lint workflow requires no secrets. It uses placeholder values from `Secrets.example.xcconfig`.

### Release workflow — TestFlight upload

| Secret name | Where to get it |
|---|---|
| `ASC_KEY_ID` | App Store Connect → Users and Access → Integrations → App Store Connect API → key ID (8-character string) |
| `ASC_ISSUER_ID` | Same page — "Issuer ID" (UUID string) |
| `ASC_API_KEY_P8` | The **full contents** of the downloaded `.p8` file (including `-----BEGIN EC PRIVATE KEY-----` header/footer) |
| `APPLE_TEAM_ID` | Developer portal → Membership → Team ID (10-character alphanumeric string) |
| `DISTRIBUTION_CERT_P12_BASE64` | See [Exporting the distribution certificate](#exporting-the-distribution-certificate-p12) |
| `DISTRIBUTION_CERT_PASSWORD` | Password you chose when exporting the `.p12` |

### Drift workflow (optional)

| Secret name | Description |
|---|---|
| `CF_CI_TOKEN` | A valid Cognito `id_token` for a dedicated CI test account. Rotate before it expires (or use a long-lived custom authorizer token). |
| `CF_API_BASE_URL` | Live API base URL (e.g. `https://api.chapterflow.com`) |
| `CF_TEST_BOOK_ID` | ID of a seeded book in the CI test account (default: `b-atomic-habits`) |
| `CF_TEST_CHAPTER_N` | Chapter number to fetch (default: `1`) |

---

## Generating the App Store Connect API key

1. Log into [App Store Connect](https://appstoreconnect.apple.com).
2. Navigate to **Users and Access → Integrations → App Store Connect API**.
3. Click **+** to generate a new key.
   - Name: `ChapterFlow CI`
   - Access: **App Manager** (minimum required for uploads; use Admin only if needed)
4. Download the `.p8` file **immediately** — Apple only lets you download it once.
5. Note the **Key ID** and **Issuer ID** shown on the same page.
6. Add `ASC_KEY_ID`, `ASC_ISSUER_ID`, and `ASC_API_KEY_P8` as GitHub secrets (see table above).

---

## Exporting the distribution certificate (.p12)

You need a **Apple Distribution** (or **iOS Distribution**) certificate to sign Release builds.

### First-time: create via Xcode

1. Open Xcode → **Settings → Accounts** → select your Apple ID.
2. Click **Manage Certificates** → **+** → **Apple Distribution**.
3. Xcode creates the certificate + private key in your Keychain.

### Export from Keychain Access

1. Open **Keychain Access** → **My Certificates**.
2. Find **Apple Distribution: Your Name (TEAMID)**.
3. Right-click → **Export** → choose `.p12` format.
4. Set a strong password (you will need this as `DISTRIBUTION_CERT_PASSWORD`).
5. Encode as base64:
   ```sh
   base64 -i Certificates.p12 | pbcopy
   ```
6. Paste the result as the `DISTRIBUTION_CERT_P12_BASE64` secret.

---

## Triggering a TestFlight upload

### Via a version tag (recommended)

```sh
git tag v1.0.0
git push origin v1.0.0
```

The `release.yml` workflow starts automatically. Monitor progress at **Actions → Release — Archive & TestFlight**.

### Via manual dispatch

Go to **Actions → Release — Archive & TestFlight → Run workflow**. Optionally fill in "What to Test" notes.

### Post-upload steps

After the workflow uploads the build:

1. Log into [App Store Connect](https://appstoreconnect.apple.com).
2. Navigate to your app → **TestFlight**.
3. The build appears under **iOS Builds** (may take 5–30 min to process).
4. Add testers and submit for Beta App Review if required.

> **⚠️ DEFERRED:** The live TestFlight upload has not been verified because Apple Developer Program enrollment is pending. Run the above steps after enrollment and confirm the upload completes successfully.

---

## Branch protection & required status checks

Configure branch protection so that one check gates merges:

1. Go to **Settings → Branches → Add rule** for `main`.
2. Enable:
   - **Require status checks to pass before merging**
   - **Require branches to be up to date before merging**
3. Require exactly one status check: `CI / Required`.
   This is job `required` of workflow **CI — Required** (`.github/workflows/pr-v2.yml`). The job's
   name is an expression that renders as `CI / Required` on `pull_request` and `merge_group` events
   (other events render it as `CI Full / Required` or `CI Affected / Required`, which no branch rule
   needs). It runs with `if: always()` and fails unless every job the plan selected succeeded and
   every job it did not select was skipped, so the Packages, App & UI, Release Build and other
   jobs need no rule of their own. Do not add `Build & Test` or `Lint`: those are jobs of the manual `pr.yml`
   fallback and never report on a pull request, so requiring them would block every merge.

   Until `contracts/native-ios/v1` is re-pinned, this one check is red on every run that selects
   Native Contract Semantics (see the note in the [Overview](#overview)): that job fails with
   `inventory generator changed`, and `CI / Required` fails with it. The re-pin is planned as
   W8-CONTRACT-REPIN, first in wave 8 and before W8's pull request opens.
4. Enable **Require pull request reviews before merging** (recommended: 1 review).
5. Enable **Do not allow bypassing the above settings** to prevent force-pushing around CI.

---

## Contract-drift monitoring

> **Out of date (recorded by W0-RECONCILE, 2026-09-27):** the rest of this section describes a live-token
> drift check. `.github/workflows/contract-drift.yml` today reads no secret and calls no live API: it
> checks out the pinned public backend source and verifies the committed backend-owned contract bundle
> against it. The contract lane is W7-CI-QUALITY's scope (CL-070). Do not run
> `scripts/refresh-fixtures.sh` without `--check`.

The **Contract Drift** workflow runs weekly and validates that live API responses still decode correctly with the current `Codable` models.

### Activating the drift check

1. Create a dedicated ChapterFlow test account (do not use a personal account).
2. Obtain a Cognito `id_token` for that account (sign in via the app or directly via the Cognito `InitiateAuth` API).
3. Add it as `CF_CI_TOKEN` in repository secrets.
4. Add `CF_API_BASE_URL` pointing to the live API.
5. Optionally set `CF_TEST_BOOK_ID` / `CF_TEST_CHAPTER_N` for the book/chapter used in fixture fetches.

### Token rotation

Cognito `id_token`s expire in 1 hour. For CI, use one of:

- A **refresh token** flow: run `InitiateAuth` with `REFRESH_TOKEN_AUTH` before each drift run (requires storing the refresh token as a secret — also expires eventually).
- A **long-lived service account token** from a custom Lambda authorizer endpoint (recommended for production CI).

### Running locally

```sh
CF_CI_TOKEN=<token> API_BASE_URL=https://api.chapterflow.com \
  bash scripts/refresh-fixtures.sh

swift test --package-path Packages/Models --filter "Evolution"
swift test --package-path Packages/Fixtures
```
