# P10.13 — Security & Privacy-Manifest Review

**Status: ✅ SIGNED OFF** · Branch `feat/p10-13` · Pre-submission audit (feeds P10.7's App Privacy label).

**Amended after sign-off:** §9 was added by WP-LOCK-01 and describes only that
package's outcome. W5-BINARY-HYGIENE amended §1 (required-reason APIs), §2 (SDK
rows, coarse location), §6 (the `beforeSend` scrub), §7 and §8 (the shipped SDK
manifests) and the checklist's required-reason line; the earlier §1 `CA92.1`
example fix also stands.

This is the final security + privacy audit before App Store submission. Findings
are reported **by reference** (`file:line`); no secret value, `.p8` content, or
private-key block appears in this document or in git.

---

## 1. Privacy manifests (`PrivacyInfo.xcprivacy`)

A manifest ships in **every** shipping binary — the main app and all five
extensions. Each is a well-formed plist (`plutil -lint` passes).

| Target | File | Tracking | Collected data | Required-reason APIs |
|---|---|---|---|---|
| ChapterFlow (app) | `ChapterFlow/PrivacyInfo.xcprivacy` | none | email, name, user ID, device ID, purchases, other user content, product interaction, coarse location, crash/perf/other diagnostics | UserDefaults `CA92.1`, `1C8F.1`; FileTimestamp `C617.1`; DiskSpace `E174.1`, `85F4.1` |
| ChapterflowWidgets | `ChapterflowWidgets/PrivacyInfo.xcprivacy` | none | — (read-only display) | UserDefaults `1C8F.1` |
| ShareExtension | `ShareExtension/PrivacyInfo.xcprivacy` | none | — (writes App-Group outbox) | UserDefaults `1C8F.1` |
| ActionExtension | `ActionExtension/PrivacyInfo.xcprivacy` | none | — (writes App-Group outbox) | UserDefaults `1C8F.1` |
| NotificationService | `NotificationService/PrivacyInfo.xcprivacy` | none | — | none |
| NotificationContent | `NotificationContent/PrivacyInfo.xcprivacy` | none | — | none |

**Wiring.** The main app uses an Xcode file-system-synchronized root group
(`ChapterFlow/`), so its manifest is auto-included as a bundle resource with no
project edit. The five classic extension targets are wired into their
**Resources** build phase (never Compile Sources) by
`scripts/add_privacy_manifests.rb` via the `xcodeproj` Ruby gem — `project.pbxproj`
is never hand-edited. The script is idempotent.

### Required-reason APIs — why these reasons

The app's own code touches three required-reason categories; the extensions
touch UserDefaults only.

- **UserDefaults** (`NSPrivacyAccessedAPICategoryUserDefaults`).
  - `CA92.1` — the app reads/writes its own defaults (e.g. last-seen release for
    What's New, reader preferences).
  - `1C8F.1` — the app reads and writes the shared `group.com.chapterflow`
    defaults. The widget extension only reads them: the widget snapshot,
    owner-stamped with the writing account's capture fingerprint (an opaque
    64-hex SHA-256 digest, never the account id). The share and action
    extensions write their App-Group outbox. Extensions declare only `1C8F.1`.
- **FileTimestamp** (`NSPrivacyAccessedAPICategoryFileTimestamp`), app only.
  - `C617.1` — the download inventory reads the size of downloaded files with
    `FileManager.attributesOfItem(atPath:)` (an API in this category even when
    only `.size` is read), and the data-export cleanup reads export files'
    `contentModificationDateKey`. Every file is inside the app's own container.
- **DiskSpace** (`NSPrivacyAccessedAPICategoryDiskSpace`), app only.
  - `E174.1` — `volumeAvailableCapacityForImportantUsageKey` checks free space
    before a book download writes (`DownloadManager+Reporting.swift`), and the
    download is refused when it would not fit.
  - `85F4.1` — that refusal's message shows the device's free space to the
    reader ("your device has … free").
- **Not used** (source scan): system-boot-time APIs and active-keyboard APIs.

**Pinned.** `PrivacyManifestAuditTests.everyTargetDeclaresTheRequiredReasonAPIsItsSourcesUse`
(CoreKit package suite) scans the source roots of each of the six targets (the
app: `ChapterFlow/**` and every `Packages/*/Sources`; Share and Action: their own
directory plus SharedExtensionKit's top-level sources; Widgets: its own
directory, `ChapterFlow/LiveActivities/**` and SharedExtensionKit's top-level
sources; the two notification extensions: their own directory and
`Packages/NotificationsFeature/Sources/RichNotificationCore/**`) for the
FileTimestamp, SystemBootTime, DiskSpace, ActiveKeyboards and UserDefaults API
families, and fails when a target uses a category its manifest does not declare.
It refuses a root that yields no source. A root may hold files its target does
not compile (an over-scan only demands more declarations). That these roots
cover everything each target compiles is pinned by
`PrivacyManifestAuditTests.scanRootsCoverEveryCompiledSource`, which reads
`project.pbxproj` (each target's Sources phase, synchronized folders, linked
local-package products and the local modules they import, transitively) and
fails when a compiled source lies outside its target's roots or when a non-test
target has no scanned manifest. The scan is a source-pattern match, not a binary
analysis: it sees only the API spellings listed in the test.

---

## 2. App Privacy "nutrition label" ↔ actual data flows

The label (owned by **P10.7**) must match the manifest above. Actual flows:

| Data | Where it goes | Linked to identity | Purpose | Tracking |
|---|---|---|---|---|
| Email address | AWS Cognito / REST API (account); also receives announcement emails while email notifications are on | yes | App Functionality, Developer's Advertising or Marketing | no |
| Name / display name | REST API (profile) | yes | App Functionality | no |
| User ID (Cognito subject) | REST API only (never sent to Sentry) | yes | App Functionality | no |
| Device ID (identifier the API issues to the device; push token when notifications are on) | REST API: stored with the account for abuse prevention and, for the push token, notification delivery, announcements included | yes | App Functionality, Developer's Advertising or Marketing | no |
| Purchase history (sub status) | REST API (StoreKit → backend); the plan can decide who receives an announcement | yes | App Functionality, Developer's Advertising or Marketing | no |
| Other user content (notebook, highlights, "Ask", social) | REST API | yes | App Functionality | no |
| Product interaction (funnel events, no PII; reading progress and quiz results) | REST API and its analytics beacon; activity can decide who receives an announcement, and quiz results and reading time decide the recommended reading depth | yes | Analytics, App Functionality, Developer's Advertising or Marketing, Product Personalization | no |
| Coarse location (IP-derived) | REST API: derived server-side from the request IP address and CDN headers, stored with reading sessions only while Share Usage Analytics is on; the country can decide who receives an announcement | yes | Analytics, Developer's Advertising or Marketing | no |
| Crash / performance / other diagnostics | Sentry | no | App Functionality | no |

**SDK-declared data.** The privacy report App Store Connect builds also
aggregates what each bundled SDK's own manifest declares. These rows restate
`docs/ios/SDK-PRIVACY-MANIFESTS.json` (§7) exactly; the label answers must carry
them too (W7-APPSTORE-PACKAGE).

| Data (SDK-declared) | Declaring SDK manifest | Linked to identity | Purpose | Tracking |
|---|---|---|---|---|
| `OtherDataTypes` | `AWSCognitoAuthPlugin` (Amplify Cognito auth plugin) | no | Analytics | no |
| `OtherDiagnosticData` | `AWSClientRuntime` (AWS SDK for Swift client runtime) | no | App Functionality | no |
| `CrashData` | `Sentry` (`Sentry.framework`) | no | App Functionality | no |
| `PerformanceData` | `Sentry` (`Sentry.framework`) | no | App Functionality | no |
| `OtherDiagnosticData` | `Sentry` (`Sentry.framework`) | no | App Functionality | no |

**No tracking anywhere:** there is no `AdSupport`/IDFA, no
`AppTrackingTransparency` prompt, and no data shared for cross-app/cross-site
tracking. `NSPrivacyTracking = false` and `NSPrivacyTrackingDomains` is empty in
every manifest (source scan for `ASIdentifierManager` / `ATTrackingManager` /
`advertisingIdentifier`: **0 hits**).

Diagnostics are marked **not linked** (OD-15, CL-142): no production code
attaches an account or user identifier to crash reports. The `CrashReporter`
protocol has no user-identity method (`setUser(id:)` was removed from it, from
`NoopCrashReporter` and from `SentryCrashReporter`), `sendDefaultPii = false`,
and PII is scrubbed before send. Pinned by `CrashIdentityTests`
(`noProductionSourceAttachesAnAccountToCrashReports`, a scan of
`Packages/*/Sources` and `ChapterFlow` for `setUser(`, `Sentry.User` and
`User(userId:)`) and `PrivacyManifestAuditTests.diagnosticsAreDeclaredNotLinked`
(the three diagnostic types in `ChapterFlow/PrivacyInfo.xcprivacy` declare
`NSPrivacyCollectedDataTypeLinked = false`).

---

## 3. Secrets — none in bundle or history

- `Secrets.xcconfig` is **gitignored** (`git check-ignore` → tracked ignore) and
  **never committed** — only `Secrets.example.xcconfig` (placeholders only) is in
  the tree.
- Config values reach the bundle as build-time substitutions
  (`Config/Info.plist` → `CoreKit.AppConfig`); the `.xcconfig` itself is not
  bundled.
- Git history scan (`git log --all -p`) for private-key blocks, `AKIA…` AWS keys,
  `xox…` / `sk_live_…` tokens, and Sentry-DSN-shaped URLs: **no secret values**.
  The single `-----BEGIN … PRIVATE KEY-----` string match is documentation prose
  in `docs/ios/SIGNING-AND-RELEASE.md` describing the `ASC_API_KEY_P8` CI
  variable — not a key value.
- No `.p8` / `.pem` / `.mobileprovision` / private-key file was ever added to git.

---

## 4. Transport security (ATS)

- **No** `NSAppTransportSecurity` / `NSAllowsArbitraryLoads` key anywhere —
  `Config/Info.plist`, all extension `Info.plist`s, `project.pbxproj`, and Swift
  sources (scan: **0 hits**). ATS is at its secure default.
- `API_BASE_URL` is **HTTPS** (verified in `Secrets.xcconfig`; value not printed).
  All backend/S3/Cognito traffic is TLS.

---

## 5. Token storage (Keychain)

- Tokens live in the Keychain via
  `Packages/Persistence/Sources/Persistence/Keychain.swift` and `TokenStore.swift`.
- Accessibility is **`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`** by
  default (`Keychain.swift:31,47,100`) — matches the runbook: survives background
  refresh after first unlock, never syncs off-device.
- Asserted by test `PersistenceTests.swift:26` ("default configuration uses
  afterFirstUnlockThisDeviceOnly").

---

## 6. Logs are PII-free

- `Networking/RequestLogger.swift` — `DebugRequestLogger` is **`#if DEBUG`**-only
  (no request logging in Release); it logs method/URL/status only and **never**
  the `Authorization` header or bodies.
- `PIIScrubber` (`CoreKit/Logging/DiagnosticRedaction.swift`) redacts email
  addresses, `Bearer` credentials, bare JWTs, UUIDs, long hex runs and absolute
  URLs, and bounds the length, before a string reaches a sink. It runs at
  breadcrumb construction, on `captureError` context and `captureMessage` text,
  and again in Sentry's `beforeSend` (`SentryCrashReporter.cleanEvent`), which
  re-scrubs exactly these event fields: each breadcrumb's message and string
  data values; string `extra` values; `message` (formatted, raw and params);
  each exception's `type` and `value`; `tags` values; every string leaf of
  `contexts`; `request` URL, query string and header values; and `user` email,
  username, name and IP address. It adds no field and never attaches an
  account identifier (OD-15). Pinned by
  `SentryEventScrubTests.scrubsMessageExceptionsTagsContextsRequestAndUser`
  (CoreKit package suite). Fields outside that list (for example stack frames
  or thread names) are not re-scrubbed.
- Sentry: `sendDefaultPii = false` (`SentryCrashReporter.swift:19`).
- Analytics event properties (`AnalyticsEvent.swift`) carry IDs/counts only — no
  email, name, or free text.

---

## 7. Third-party SDK privacy manifests

The Release `ChapterFlow.app` (Release-iphoneos build of this tree) ships 14
privacy manifests: the app's own (`PrivacyInfo.xcprivacy`), one in each of the
five extensions (`PlugIns/<target>.appex/PrivacyInfo.xcprivacy`), and eight
from SDKs. `docs/ios/SDK-PRIVACY-MANIFESTS.json` records every one of them with
its collected data types (linked, tracking, purposes) and its required-reason
API categories and reasons. Paths are relative to `ChapterFlow.app`.

| SDK manifest | Package (version) | Collected data | Required-reason APIs |
|---|---|---|---|
| `Frameworks/Sentry.framework/PrivacyInfo.xcprivacy` | `sentry-cocoa` 8.58.3 | CrashData, PerformanceData, OtherDiagnosticData (not linked, App Functionality) | UserDefaults `CA92.1`, SystemBootTime `35F9.1`, FileTimestamp `C617.1` |
| `Amplify_AWSCognitoAuthPlugin.bundle/PrivacyInfo.xcprivacy` | `amplify-swift` 2.58.4 | OtherDataTypes (not linked, Analytics) | UserDefaults `CA92.1` |
| `Amplify_Amplify.bundle/PrivacyInfo.xcprivacy` | `amplify-swift` 2.58.4 | none | none |
| `Amplify_AWSPluginsCore.bundle/PrivacyInfo.xcprivacy` | `amplify-swift` 2.58.4 | none | none |
| `Amplify_InternalAmplifyCredentials.bundle/PrivacyInfo.xcprivacy` | `amplify-swift` 2.58.4 | none | none |
| `aws-sdk-swift_AWSClientRuntime.bundle/PrivacyInfo.xcprivacy` | `aws-sdk-swift` 1.7.27 | OtherDiagnosticData (not linked, App Functionality) | none |
| `smithy-swift_ClientRuntime.bundle/PrivacyInfo.xcprivacy` | `smithy-swift` 0.223.0 | none | none |
| `aws-crt-swift_AwsCommonRuntimeKit.bundle/PrivacyInfo.xcprivacy` | `aws-crt-swift` 0.63.1 | none | FileTimestamp `0A2A.1` |

**What checks this, and when.**
- `scripts/hygiene/sdk_privacy_manifests.py --app <ChapterFlow.app> --check
  docs/ios/SDK-PRIVACY-MANIFESTS.json` compares a built product with the
  committed inventory and exits 1 on any drift (a manifest added, removed or
  changed). It refuses a product with zero manifests and an unreadable
  manifest. It needs a Release build, so it is a release-product lane run by
  hand (W5-BINARY-HYGIENE Lanes step 4); no CI workflow runs it, on pull
  requests or at release time.
- `scripts/tests/test_ci_binary_hygiene.py` (`ReleaseHygieneManifestTests`,
  discovered by the Python lane of `pr-v2.yml` on pull requests) is hermetic:
  it checks that every SDK manifest in the inventory is listed in this table,
  that each SDK-declared data type has its row in §2 with the same linkage,
  purposes and tracking, that the inventory's app and extension records equal
  the committed `*/PrivacyInfo.xcprivacy` files, and that §1 names every
  declared category and reason. It cannot see a dependency bump that changes
  an SDK manifest; only the release-product lane can.

---

## 8. Dependency / license check

31 resolved SPM dependencies (app-level `Package.resolved`). All licenses are
**permissive and App-Store-compatible** — no copyleft (GPL/LGPL/MPL):

- **MIT:** `SQLite.swift`, `sentry-cocoa`.
- **Apache-2.0:** everything else — `amplify-swift`, `aws-sdk-swift`,
  `aws-crt-swift`, `smithy-swift`, `async-http-client`, and the Apple Swift
  ecosystem (`swift-nio*`, `swift-crypto`, `swift-certificates`, `swift-asn1`,
  `swift-collections`, `swift-algorithms`, `swift-log`, `swift-http-types`, …).

No package pins to an unstable branch/revision; all pin to released versions.

Five of these packages ship a privacy manifest inside the app: `sentry-cocoa`,
`amplify-swift`, `aws-sdk-swift`, `smithy-swift` and `aws-crt-swift` (§7 lists
each manifest and what it declares).

---

## 9. Deferred: App Lock (WP-LOCK-01 · owner decision D2-APP-LOCK)

### What shipped, and why it is gone

Settings carried a **Security → Face ID / Touch ID Lock** toggle whose entire
implementation was one `UserDefaults` boolean, `appLockEnabled`. Nothing the
app runs ever read it: there was no lock coordinator, no privacy cover and no
`LocalAuthentication` call anywhere the app composes what it runs, so the app
opened straight into the library after background, relaunch and the app switcher
whether the switch was on or off.

The control announced a protection that did not exist — the exact defect
`CF-028` recorded, and the defect class this campaign removes.

**D2-APP-LOCK** resolves it: the control is removed now, a real App Lock is
post-launch. Removed from
`Packages/SettingsFeature/Sources/SettingsFeature/SettingsView.swift` (the
`Security` section) and `SettingsModel.swift` (the `appLockEnabled` property).
No consumer was left behind: `SettingsModel.appLockEnabled` had no reader in any
package, test, UI test or script.

### The flag already on disk

A user of a shipped build may hold `appLockEnabled = true`. **It is deleted, not
left inert.** `SettingsModel.purgeLegacyAppLockPreference(in:)` runs from
`SettingsModel.init`, which the composition root calls once per authenticated
session scope (`Packages/AppFeature/Sources/AppFeature/SessionFeatureModels.swift`).
So the byte goes on the next launch of a signed-in app, and on the next sign-in
otherwise — a live production path, not a migration API nothing calls.

Deleted rather than left because:

1. the boolean records a consent the app never honoured. The user agreed to a
   protection that was never performed, so the record is evidence of nothing and
   must not be inherited by a future feature as if it were a decision; and
2. a stale `true` inherited by any future App Lock would be a lock the user
   cannot turn off, because the control that set it is gone.

`Packages/SettingsFeature/Tests/SettingsFeatureTests/AppLockRemovalGuardTests.swift`
holds both halves: in Settings source the legacy key may only ever be *removed*,
never read or written; and Settings may offer a biometric-lock affordance only
when the app composes something that performs the lock. The second assertion
goes quiet on its own once a real coordinator is wired, so it defers the feature
rather than banning it.

### Routed residue — settled by W5-SIGNIN-ACCOUNT

`AuthKit.AppLockManager` and `AuthKit.AppLockView` were never instantiated in
production; the only construction in the repository was the view's own
`#Preview`. They were a model API nothing called (AGENTS §3). WP-LOCK-01's write
root was `Packages/SettingsFeature`, so they were routed onward, and
W5-SIGNIN-ACCOUNT deleted both files (`CL-175`). No biometric lock source
remains in the app. Two facts the next owner needs:

- The deleted `AppLockManager.requiresBiometrics` read the legacy
  `appLockEnabled` key. A real App Lock must require a **fresh, informed
  enable** under a new key and must never inherit the old boolean.
- `Config/Info.plist` declares **no** `NSFaceIDUsageDescription`, so a Face ID
  evaluation would be denied by the platform today. The purpose string is part
  of the package below, not a leftover.

The catalog strings those files produced (`ChapterFlow is Locked`, `Unlock`,
`Unlock app with Face ID or Touch ID`) left `ChapterFlow/Localizable.xcstrings`
with them, through `scripts/l10n-extract.sh`. The three strings the removed
Settings control produced (`Security`, `Face ID / Touch ID Lock`, `Require Face
ID or Touch ID when opening the app`) were deleted with it.

### Post-launch package — App Lock, specified

Not a plan to re-add a toggle. The toggle is the last thing built.

**Gate.** One `AppLockCoordinator` owned by the composition root, above every
scene. Evaluation uses `LAPolicy.deviceOwnerAuthentication` — *not*
`.deviceOwnerAuthenticationWithBiometrics` — so the device passcode is the
built-in fallback and a reader whose biometry fails or is unenrolled is never
locked out of their own library. `LAContext` is reached through an injected seam
so every branch is testable off-device.

**Enable is atomic with a successful evaluation.** The preference is written
only after `evaluatePolicy` succeeds, under a new key, with copy that states what
the lock does and does not cover before consent. There is never an enabled flag
without a usable policy — that state is what shipped, and it is what this
package exists to make unrepresentable.

**Policy.** States: `disabled`, `evaluating`, `locked`, `unlocked(until:)`,
`unavailable(reason:)`, `recoveryRequired`. Lock on `scenePhase == .background`
past a configurable grace (default 0 s; a grace is a product decision, not a
default to be invented). The privacy cover is applied on `.inactive`, before iOS
takes the app-switcher snapshot — not on `.background`, which is too late.

**Surfaces covered.** Every window of the app, including iPad multi-window and
any additional `UIScene`, because the cover lives above the scene rather than
inside a feature. Explicitly **not** covered, and the copy must not imply
otherwise: server-side data, the encrypted backup, the same account on another
device, widget/Live Activity content, and notification previews — those are
separate processes with their own privacy settings.

**Recovery.** Biometry change (`evaluatedPolicyDomainState` differs) requires the
passcode. `LAError.biometryLockout` routes to the passcode path.
`LAError.userCancel` stays locked and offers a retry control that is a labelled
button, not a biometric glyph alone (VoiceOver and Switch Control reach it).
Protected data unavailable defers rather than unlocking. Neither biometry nor
passcode enrolled → `unavailable(reason:)`: the preference cannot be enabled,
and an already-enabled preference degrades to `disabled` with an explicit notice
rather than an app nobody can open.

**Platform.** `NSFaceIDUsageDescription` in `Config/Info.plist` with honest copy.

**Proof it must carry.** Coordinator tests over the injected context for success,
cancel, failure, lockout, biometry change, passcode fallback and
protected-data-unavailable; a scene-phase test that the cover precedes the
snapshot in both directions; a relaunch test that a locked app renders no
library content before a successful evaluation; and an XCUI journey that fails
rather than hangs. `AppLockRemovalGuardTests.affordanceFollowsEnforcement` then
passes with the control restored, because the enforcement exists.

---

## Sign-off checklist

- [x] Privacy manifest present in app + all 5 extensions; validates (`plutil -lint`).
- [x] Required-reason APIs declared (UserDefaults `CA92.1`/`1C8F.1`, FileTimestamp `C617.1`, DiskSpace `E174.1`/`85F4.1`); none missing per the §1 source scan.
- [x] App Privacy label data types match actual flows (§2) — feeds P10.7.
- [x] `NSPrivacyTracking = false`, empty tracking domains; no IDFA/ATT in code.
- [x] No secrets/keys in the bundle or git history; `Secrets.xcconfig` gitignored.
- [x] ATS clean — no arbitrary-loads exception; base URL is HTTPS.
- [x] Tokens in Keychain with `afterFirstUnlockThisDeviceOnly` (test-asserted).
- [x] Logs PII-free (Release logging off; email/Bearer scrubbed; Sentry PII off).
- [x] Third-party manifests present (Amplify **and** Sentry).
- [x] Dependency/license check clean (permissive licenses only).
- [x] App-target build succeeds with manifests wired.
- [x] No security control is offered that the app does not perform — the App Lock
      toggle is removed and its flag deleted (§9), asserted by
      `SettingsFeatureTests/AppLockRemovalGuardTests.swift`.
