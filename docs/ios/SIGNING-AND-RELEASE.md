# iOS Signing & Release

> **Status:** The release lane (`.github/workflows/release.yml`) is authored but has **never run end to end**:
> no archive has been signed, exported or uploaded by it, and its first live run belongs to W8-TESTFLIGHT.
> What has run is local: the Python tests over the workflow and its scripts, `actionlint`, and an unsigned
> local archive checked by the archive verifier. The workflow is skipped (with a warning) only when
> `ASC_KEY_ID` is absent. With `ASC_KEY_ID` set, a missing, empty, template or placeholder configuration
> secret, or a missing Sentry secret, fails the job instead of skipping it.

---

## Table of contents

1. [Overview](#overview)
2. [Required GitHub secrets](#required-github-secrets)
3. [Generating the App Store Connect API key](#generating-the-app-store-connect-api-key)
4. [Exporting the distribution certificate (.p12)](#exporting-the-distribution-certificate-p12)
5. [Triggering a TestFlight upload](#triggering-a-testflight-upload)
6. [What the release lane checks](#what-the-release-lane-checks)
7. [Branch protection & required status checks](#branch-protection--required-status-checks)
8. [Contract-drift monitoring](#contract-drift-monitoring)

---

## Overview

The workflows this document covers:

| Workflow | File | Trigger | Gating secret |
|---|---|---|---|
| **CI — Required** | `.github/workflows/pr-v2.yml` | Every PR into `main`, merge queue, push to `main`, nightly schedule, manual dispatch, only while `pr-v2.yml` is enabled on GitHub | None |
| **Release — Archive & TestFlight** | `.github/workflows/release.yml` | Tag push `v*` or manual dispatch | `ASC_KEY_ID` |
| **Contract Drift — Backend-Owned Native Contract** | `.github/workflows/contract-drift.yml` | PRs that touch contract paths, weekly (Sunday 02:00 UTC), or manual | None |
| **Legacy CI — Manual Fallback** | `.github/workflows/pr.yml` | Manual dispatch only | None |

**CI — Required** is the one workflow meant to be the required merge gate, and its aggregate job
reports the single check `CI / Required` (see
[Branch protection](#branch-protection--required-status-checks)). It runs, and so can gate a merge,
only while `pr-v2.yml` is enabled on GitHub. GitHub auto-disabled the workflow for inactivity; enabling it
again is RP-01, the owner-authorized enable step at W8-PUSH-CI. `pr.yml` is the
legacy manual fallback: it never runs on a pull request, so no branch rule may require its jobs. The
release workflow is inert until its secrets are configured. The Release Build and Scheduled Guards jobs
of CI — Required were added by W0-RECONCILE: wired and run locally; first GitHub run is W8's PR (Scheduled Guards: the first nightly
or manual `full` run after W8). Like every CI — Required job, they run only while `pr-v2.yml` is enabled on GitHub.

> **Native Contract Semantics, a job of `CI / Required`, runs only while `pr-v2.yml` is enabled on
> GitHub (RP-01, above).** It runs `python3 scripts/contracts/verify_ios_incremental_contract_drift.py --layer worktree`
> and requires the exact pass line (83 operations / 93 producers / 29 matrix rows / 93 relations) and the verifier's policy digest.
> W8-CONTRACT-REPIN (2026-12-15) committed what those numbers pin: `contracts/native-ios/v1/ios-source-inventory-manifest.json`
> records iOS source revision `f74fe9ba7ea7e077d34ab8ecd719b88574107733` (H), committed alone as
> `7e0d98cd51ae3087ecba3e1ed8f5994e38dca9de` (M), and `contracts/native-ios/v1/contract-bundle.json` records backend
> `sourceRevision` `de94b4f4b14831cf98f0c4f20e074a47cd4adf69` (B2) with `sourceRevisionPhase`
> `merged_backend`; W8-TESTFLIGHT Phase C re-pinned it after the backend merges
> (2026-12-18).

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

### Release workflow (`release.yml`)

`release.yml` reads exactly the secrets in this table, all owner-supplied (OD-03, OD-04). Each reaches a step
only through that step's `env:`, and no step prints a value. `ReleaseWorkflowTests.test_every_secret_the_workflow_reads_is_documented`
in `scripts/tests/test_ci_release_lane.py` fails when `release.yml` reads a `secrets.<NAME>` that has no row here,
or when a row names a secret `release.yml` does not read. That module runs in the "Run planner and
repository-check unit tests" step when `pr-v2.yml` runs, which is only while `pr-v2.yml` is enabled on
GitHub. CI — Required enforcement on GitHub requires RP-01, the owner-authorized enable step at W8-PUSH-CI.

| Secret | Read by (step) | Where it comes from, and the rule the lane applies |
|---|---|---|
| `ASC_KEY_ID` | Check signing secrets (the `guard` job); Install App Store Connect API key; Archive (Release); Export IPA; Validate IPA with App Store Connect; Upload to TestFlight; Delete temporary keychain | App Store Connect → Users and Access → Integrations → App Store Connect API → key ID (8-character string). Its absence skips the whole release with a warning. |
| `ASC_ISSUER_ID` | Archive (Release); Export IPA; Validate IPA with App Store Connect; Upload to TestFlight | Same page, "Issuer ID" (UUID string) |
| `ASC_API_KEY_P8` | Install App Store Connect API key, which writes it to the key file that Archive (Release), Export IPA, Validate IPA with App Store Connect and Upload to TestFlight use (Upload to TestFlight also signs its App Store Connect API token with it); Delete temporary keychain deletes that file | The **full contents** of the downloaded `.p8` file, including its BEGIN and END header and footer lines |
| `APPLE_TEAM_ID` | Prepare ExportOptions.plist; Archive (Release); Verify signed entitlements | Developer portal → Membership → Team ID (10-character alphanumeric string). The repository holds no Team ID: `Config/ExportOptions.plist` keeps `TEAM_ID_PLACEHOLDER`, and the archive verifier fails the job if the prepared plist's `teamID` is missing, a placeholder or not 10 characters. |
| `DISTRIBUTION_CERT_P12_BASE64` | Import distribution certificate | See [Exporting the distribution certificate](#exporting-the-distribution-certificate-p12) |
| `DISTRIBUTION_CERT_PASSWORD` | Import distribution certificate | The password you chose when exporting the `.p12` |
| `CF_API_BASE_URL` | Write Secrets.xcconfig (`API_BASE_URL`) | Exactly `https://app.chapterflow.ca/app/api`. The app joins every endpoint path (`/book/...`) onto this base by string, and the deployed API routes are served under `/app/api/book/...`; on the bare origin, `/book/...` is the web app's pages. The writer refuses host `app.chapterflow.ca` with any path other than `/app/api`, and any non-https URL or one with a query, fragment or credentials. |
| `CF_COGNITO_REGION` | Write Secrets.xcconfig (`COGNITO_REGION`) | The user pool's AWS region, such as `us-east-1` (must match `^[a-z]{2}(-[a-z0-9]+)+-[0-9]+$`) |
| `CF_COGNITO_USER_POOL_ID` | Write Secrets.xcconfig (`COGNITO_USER_POOL_ID`) | Cognito → User pools → Pool ID, `<region>_<id>` in the same region as `CF_COGNITO_REGION` |
| `CF_COGNITO_CLIENT_ID` | Write Secrets.xcconfig (`COGNITO_CLIENT_ID`) | The pool's app client id, 10 to 128 letters and digits |
| `CF_COGNITO_DOMAIN` | Write Secrets.xcconfig (`COGNITO_DOMAIN`) | The hosted-UI domain as a bare hostname; an `amazoncognito.com` host must be `<prefix>.auth.<region>.amazoncognito.com` in the pool's region |
| `CF_SENTRY_DSN` | Write Secrets.xcconfig (`SENTRY_DSN`) | Sentry → the iOS project's Client Keys (DSN); a non-empty https URL |
| `CF_SK_MONTHLY_PRODUCT_ID` | Write Secrets.xcconfig (`SK_MONTHLY_PRODUCT_ID`) | Exactly `com.chapterflow.pro.monthly` (OD-05) |
| `CF_SK_ANNUAL_PRODUCT_ID` | Write Secrets.xcconfig (`SK_ANNUAL_PRODUCT_ID`) | Exactly `com.chapterflow.pro.annual` (OD-05) |
| `SENTRY_AUTH_TOKEN` | Upload dSYMs to Sentry | A Sentry auth token that can upload debug files to the iOS project; must be non-empty |
| `SENTRY_ORG` | Upload dSYMs to Sentry | The Sentry organization slug; must be non-empty |
| `SENTRY_PROJECT` | Upload dSYMs to Sentry | The Sentry project slug of the iOS app; must be non-empty |

How the `CF_*` secrets are checked: `scripts/release/write_release_xcconfig.py` writes `Secrets.xcconfig` on the
runner (never uploaded) and refuses, naming the field and never the value, any `CF_*` secret that is missing,
empty, a template value, an X-filled placeholder, an unexpanded `$(`, or outside the rule in its row; these are
the app's own launch-time configuration rules plus the release-only ones above. `SK_ANNUAL_UPFRONT_PRODUCT_ID` has
no secret and is always written empty (OD-05: no upfront product). The signing secrets have no presence check of
their own, except `APPLE_TEAM_ID` through the verifier's `teamID` check.

### Contract-drift workflow (no secrets)

`.github/workflows/contract-drift.yml` reads no repository secret and calls no live API (see
[Contract-drift monitoring](#contract-drift-monitoring)). The names `CF_CI_TOKEN`, `CF_TEST_BOOK_ID` and
`CF_TEST_CHAPTER_N` belonged to a retired live-token drift check, and no workflow or script reads them.
Live Smoke — Manual uses the same seven API, Cognito and StoreKit `CF_*` secrets as the release workflow.
Both workflows write the corresponding unprefixed xcconfig keys. The release workflow also reads `CF_SENTRY_DSN`.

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

The tag must be `v<MAJOR>.<MINOR>.<PATCH>`, for example `v1.0.0`, and `<MAJOR>.<MINOR>.<PATCH>` becomes the
marketing version (`MARKETING_VERSION`, shown as `CFBundleShortVersionString`). A tag that starts the workflow
(`v*`) but has any other shape, such as `v1.0` or `v1.0.0-beta`, fails the job in its first step, before Archive.

### Via manual dispatch

Go to **Actions → Release — Archive & TestFlight → Run workflow** and fill in the required `version` input as
`X.Y.Z` (it must match `^[0-9]+\.[0-9]+\.[0-9]+$`). It becomes the marketing version. A dispatch without it, or
with any other shape, fails before Archive. A dispatch on a tag must give the tag's own version. The workflow has
no "What to Test" input: add tester notes in App Store Connect.

### Build number

The build number (`CURRENT_PROJECT_VERSION`, shown as `CFBundleVersion`) is `github.run_number`, the run counter
GitHub keeps for this workflow and increases with each new run. Both values are passed to `xcodebuild archive` as
build-setting overrides, so the app and all five extensions carry them; `project.pbxproj` keeps `1.0` / `1` for
local builds. A **re-run** of the same workflow run ("Re-run jobs") reuses that run's number, so re-running a run
that already uploaded produces a duplicate build number, which App Store Connect rejects.

After any failed or cancelled run, without exception, do not re-run it or start a new one straight away.
Read App Store Connect first (your app → **TestFlight** → iOS builds): a run that failed or was cancelled once its
upload had started may already have put its build there, and a new run would upload a second build. If the run's
build is there and processes, do not upload again. Start a new run (push a new tag or dispatch again), never a
re-run, only when the build is not there or App Store Connect marks it invalid.

### Post-upload steps

After the workflow uploads the build:

1. Log into [App Store Connect](https://appstoreconnect.apple.com).
2. Navigate to your app → **TestFlight**.
3. The build appears under **iOS Builds**. The workflow's **Upload to TestFlight** step has already read from the
   App Store Connect API that it processed (`VALID`).
4. Add testers and submit for Beta App Review if required.

> **Not yet run:** no TestFlight upload has been made by this workflow. The first live run belongs to
> W8-TESTFLIGHT and needs the secrets above plus the remaining App Store Connect owner items (OD-04). Run the
> steps above after it and confirm that the build appears.

---

## What the release lane checks

These checks live only in `release.yml`, so they run **at release time** (a `v*` tag push or a manual dispatch,
with `ASC_KEY_ID` set), **not on every pull request**. On a pull request, and only while `pr-v2.yml` is enabled on GitHub,
the step "Run planner and repository-check unit tests" runs every `scripts/tests/test_*.py` module, among them
`test_ci_release_lane.py` and `test_ci_testflight_release.py`: they read the workflow text and run its scripts and
steps on synthetic inputs with stubs, without Xcode, signing, secrets or a call to Apple. In step order:

1. **Derive version and build number** fails on a tag or `version` input that is not `X.Y.Z`
   ([above](#triggering-a-testflight-upload)).
2. **Write Secrets.xcconfig from repository secrets** writes the configuration from the `CF_*` secrets and fails
   on any refused value ([Required GitHub secrets](#required-github-secrets)).
3. **Import distribution certificate** runs `security set-key-partition-list -S apple-tool:,apple:,codesign:`
   directly after `security import`, so `codesign` can use the key without a prompt, and keeps the login keychain
   in the user search list beside the temporary one.
4. **Archive (Release)** passes the version and build number as overrides. It runs under the Xcode that
   **Select Xcode 26.6** selected: exactly `/Applications/Xcode_26.6.app`, and the job fails if that install is
   absent. **Check the archive was built by a release Xcode** then reads `DTXcodeBuild` from the archived app's
   `Info.plist` and fails when it is unreadable or not a release build number (a beta ends in a lowercase letter,
   as in `17A5285i`).
5. **Verify archive and ExportOptions.plist** runs `scripts/release/verify_release_archive.py` on the archived
   `ChapterFlow.app` with `--config-check`, `--export-options` and `--dsyms`, before the dSYM upload, Export and
   Upload. It fails when a built
   configuration value is empty, unexpanded, a template or a placeholder (by the writer's rules); when the prepared
   `ExportOptions.plist` has a `teamID` that is missing, a template or placeholder, `TEAM_ID_PLACEHOLDER`, or not a
   10-character Team ID; when the app or any `PlugIns/*.appex` does not carry exactly
   this run's version and build number; when `ITSAppUsesNonExemptEncryption` is missing or not `false`; or when an
   embedded framework has a `MinimumOSVersion` above 18.0 or is loaded by nothing. With `--dsyms` it also fails
   when the archive's `dSYMs/` lacks `ChapterFlow.app.dSYM` or a `<name>.appex.dSYM` for any `PlugIns/*.appex`, or
   when an architecture slice's `LC_UUID` of the app's or an extension's executable is not in a Mach-O under that
   dSYM's `Contents/Resources/DWARF/`. Other dSYMs there (for example the AWS SDK build plugin's
   `SmithyCodegenCLI.dSYM`, which an unsigned Release archive of this app holds) neither satisfy nor fail the check, and the symbols of embedded frameworks are
   not checked. One framework is allowlisted in
   `scripts/release/verifier-allowlist.json`: the Sentry stub (`MinimumOSVersion 100.0`, loaded by nothing because
   Sentry is linked statically). Step 10 runs App Store validation on the exported IPA, stub included, before
   the upload.
6. **Upload dSYMs to Sentry** installs `@sentry/cli@2.58.6` (pinned, from npm) and uploads the archive's `dSYMs/`
   with `sentry-cli debug-files upload`. A missing `SENTRY_*` secret, no `dSYMs/` directory, zero `.dSYM` bundles
   or a non-zero `sentry-cli` exit fails the job. Because step 5 and this step both run before Export, no build is
   exported or uploaded unless the app and every extension had a dSYM matching its binary's UUIDs and
   `sentry-cli debug-files upload` of that directory exited 0. The lane does not query Sentry afterwards to confirm
   the files were processed.
7. **Export IPA** exports with the prepared copy `$RUNNER_TEMP/ExportOptions.plist`, which **Prepare
   ExportOptions.plist** made from `Config/ExportOptions.plist` with the Team ID filled in: `method`
   `app-store-connect` and `manageAppVersionAndBuildNumber` `false`, so the export does not change the version or
   build number.
8. **Verify the exported IPA** fails unless the export directory holds exactly one `.ipa`. It unzips that IPA under
   `$RUNNER_TEMP` and runs `scripts/release/verify_release_archive.py` again on `Payload/ChapterFlow.app` with
   `--config-check`, so the app and every extension in the IPA carry exactly this run's version and build number.
9. **Verify signed entitlements** runs `scripts/release/verify_signed_ipa.py` on that app. For the app and every
   `PlugIns/*.appex` it fails when the bundle is unsigned or ad-hoc signed, is signed by a team other than
   `APPLE_TEAM_ID`, sets `get-task-allow` to anything but `false`, has an `aps-environment` other than
   `production` (or none while its entitlements file declares one), or has app groups, associated domains or
   keychain access groups that differ from its entitlements file (found through `project.pbxproj`, with
   `$(AppIdentifierPrefix)` expanded to the team). One exception: a bundle whose entitlements file declares no
   keychain access group may carry none, or exactly Xcode's default `<TEAM>.<its bundle identifier>`. A bundle
   whose bundle identifier maps to no entitlements file fails as `unmapped-bundle`. Violations exit 1; input it
   cannot read (an `Info.plist`, the project file, or signed entitlements `codesign` cannot read or that are not a
   plist) exits 2. Both fail the job. It prints key names and the team ID, never a value.
10. **Validate IPA with App Store Connect** runs `xcrun altool --validate-app` on the IPA. A non-zero exit or an
    `ERROR ITMS-` line fails the job before anything is uploaded.
11. **Upload to TestFlight** first checks that `PROCESSING_BUDGET_MINUTES` is a positive whole number and that
    `scripts/release/wait_for_build_processing.py` is a file in the checkout; either failing ends the step with an
    error before anything is uploaded. It reads the bundle identifier from the `Info.plist` of the app step 8
    unzipped, then runs `xcrun altool --upload-app` with `--api-key` / `--api-issuer`. No verdict comes from text
    that altool prints: its exit code alone decides the upload. The delivery UUID is logged when the upload output
    names exactly one; when it names none or several, a warning says so and the step goes on. Then
    `scripts/release/wait_for_build_processing.py` confirms processing through the App Store Connect API with two
    read-only calls: `GET /v1/apps` filtered by the bundle identifier (exactly one app must have it), then
    `GET /v1/builds` filtered by that app, the build number, the marketing version and the processing states
    `PROCESSING`, `FAILED`, `INVALID` and `VALID`. It signs an ES256 token of at most 15 minutes with the system
    `openssl` and the installed key file, renews it before it expires, and reads the key ID and issuer ID from the
    step's environment, never from its command line. It exits 0 only when exactly one build matches and its
    `processingState` is `VALID`. `FAILED` or `INVALID` exits 1 at once, and so does more than one matching build.
    No build yet, `PROCESSING` or a state it does not know is polled again every 45 seconds; HTTP 429, other HTTP
    errors and network errors are retried the same way. With no verdict by its deadline it exits 1. HTTP 401 or 403,
    or a key file it cannot read or sign with, exits 2 at once, without a retry. It prints the states it saw, the
    poll count, the HTTP status codes, the build's App Store Connect ID and the rate-limit headroom, never the token,
    the key, the key ID or the issuer ID. Any non-zero exit fails the step, and the step ends 0 only when the
    script exits 0. The deadline is `PROCESSING_BUDGET_MINUTES` (79) after the step starts; past it the script
    finishes at most one poll, under a minute, and ends by itself. When the upload ends within the budget, the wait
    ends at least 10 minutes before the step's 90-minute timeout. Only the wait is bounded by this budget, not the
    upload: a hung upload is bounded only by the step's `timeout-minutes`, and when GitHub then kills the step it
    may print nothing. Once the upload has started, every failing exit of the step's own script, and an INT or
    TERM signal it receives, prints one error saying the build may already be in App Store Connect and that App
    Store Connect must be read before any new dispatch or re-run. A step that GitHub kills outright may print
    nothing. After any failed or cancelled run, read App Store Connect first, without exception
    ([Build number](#build-number)).

    For a read-only rehearsal with a local key, `--probe` (with `--bundle-id`, `--version` and `--build`) makes one
    app lookup and one builds listing, prints the app's bundle identifier and how many builds match (and their
    states), and exits 0; it exits 2 when access fails and 1 on any other failure. Like the check itself, it reads
    the key ID and issuer ID from the environment variables `ASC_KEY_ID` and `ASC_ISSUER_ID` and signs with the key
    file `$HOME/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8`, or with the file `--key-file` names.

    **Delete temporary keychain** runs last with `if: always()`, whatever happened before it: it deletes the
    temporary keychain (a failed keychain delete is silent), then the App Store Connect key file and the
    certificate file by exact path; only a failed file delete warns.

Release runs share one concurrency group (`release-testflight`) with `cancel-in-progress: false`: a second run
waits for the first and never cancels it. GitHub keeps at most one running and one pending run in a group: when
another run is queued while one is pending, the newer run replaces the older pending one, which GitHub cancels.

### Export compliance (OD-23)

`Config/Info.plist` declares `ITSAppUsesNonExemptEncryption` as `false`, so uploads do not wait on the "Missing
Compliance" question. The determination is **exempt**: all encryption of data (HTTPS, Keychain, file protection)
is Apple's. The linked sign-in library, Amplify Auth, also contains the published SRP sign-in method: its big-number
arithmetic is a third-party library and runs at email-and-password sign-in, with hashing by CryptoKit. The AWS
SDK's request-signing code is linked too. There is no proprietary encryption. **Owner confirmation of OD-23 is
pending.** If the owner's determination changes, change this key and the App Store Connect answers together. The
verifier (step 5) fails a build whose Info.plist lacks the key or carries anything but `false`.

---

## Branch protection & required status checks

Configure branch protection so that one check gates merges. That check reports only while
`pr-v2.yml` is enabled on GitHub (RP-01, the owner-authorized enable step at W8-PUSH-CI):

1. Go to **Settings → Branches → Add rule** for `main`.
2. Enable:
   - **Require status checks to pass before merging**
   - **Require branches to be up to date before merging**
3. Require exactly one status check: `CI / Required`.
   It reports only while `pr-v2.yml` is enabled on GitHub; while the workflow is disabled, a rule that
   requires the check holds every merge waiting for it.
   This is job `required` of workflow **CI — Required** (`.github/workflows/pr-v2.yml`). The job's
   name, reported only while `pr-v2.yml` is enabled on GitHub, is an expression that renders as `CI / Required` on `pull_request` and `merge_group` events
   (other events render it as `CI Full / Required` or `CI Affected / Required`, which no branch rule
   needs). It runs with `if: always()` and fails unless every job the plan selected succeeded and
   every job it did not select was skipped, so the Packages, App & UI, Release Build and other
   jobs need no rule of their own. Do not add `Build & Test` or `Lint`: those are jobs of the manual `pr.yml`
   fallback and never report on a pull request, so requiring them would block every merge.

   Runs happen only while `pr-v2.yml` is enabled on GitHub.
   On every run that selects Native Contract Semantics, this one check fails if that job fails (see
   the note in the [Overview](#overview) for what the job compares).
4. Enable **Require pull request reviews before merging** (recommended: 1 review).
5. Enable **Do not allow bypassing the above settings** to prevent force-pushing around CI.

---

## Contract-drift monitoring

`.github/workflows/contract-drift.yml` reads no secret and calls no live API: it checks out the pinned public
backend source and verifies the committed backend-owned contract bundle against it (recorded by W0-RECONCILE,
2026-09-27). The contract lane is W7-CI-QUALITY's scope (CL-070). Do not run `scripts/refresh-fixtures.sh`
without `--check`.

An earlier version of this section described a live-token drift check that read `CF_CI_TOKEN`,
`CF_API_BASE_URL`, `CF_TEST_BOOK_ID` and `CF_TEST_CHAPTER_N`. That check is retired: no workflow or script reads
those names for it, and `CF_API_BASE_URL` is now only the release secret in
[Required GitHub secrets](#required-github-secrets).
