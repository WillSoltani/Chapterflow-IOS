# P10.13 — Security & Privacy-Manifest Review

**Status: ✅ SIGNED OFF** · Branch `feat/p10-13` · Pre-submission audit (feeds P10.7's App Privacy label).

**Amended after sign-off:** §9 was added by WP-LOCK-01 and describes only that
package's outcome. Sections 1–8 are unchanged apart from one stale example in
§1's `CA92.1` line, which named a defaults key §9 deletes.

This is the final security + privacy audit before App Store submission. Findings
are reported **by reference** (`file:line`); no secret value, `.p8` content, or
private-key block appears in this document or in git.

---

## 1. Privacy manifests (`PrivacyInfo.xcprivacy`)

A manifest ships in **every** shipping binary — the main app and all five
extensions. Each is a well-formed plist (`plutil -lint` passes).

| Target | File | Tracking | Collected data | Required-reason APIs |
|---|---|---|---|---|
| ChapterFlow (app) | `ChapterFlow/PrivacyInfo.xcprivacy` | none | email, name, user ID, purchases, other user content, product interaction, crash/perf/other diagnostics | UserDefaults `CA92.1`, `1C8F.1` |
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

- **UserDefaults** (`NSPrivacyAccessedAPICategoryUserDefaults`) is the only
  required-reason category the app's own code touches.
  - `CA92.1` — the app reads/writes its own defaults (e.g. last-seen release for
    What's New, reader preferences).
  - `1C8F.1` — the app reads and writes the shared `group.com.chapterflow`
    defaults. The widget extension only reads them: the widget snapshot,
    owner-stamped with the writing account's capture fingerprint (an opaque
    64-hex SHA-256 digest, never the account id). The share and action
    extensions write their App-Group outbox. Extensions declare only `1C8F.1`.
- **Not used** (verified by source scan — nothing to declare): file-timestamp
  APIs (only file **size** via `.fileSizeKey` / `attributesOfItem[.size]`, which
  is not a required-reason category), system-boot-time APIs, disk-space APIs,
  active-keyboard APIs.

---

## 2. App Privacy "nutrition label" ↔ actual data flows

The label (owned by **P10.7**) must match the manifest above. Actual flows:

| Data | Where it goes | Linked to identity | Purpose | Tracking |
|---|---|---|---|---|
| Email address | AWS Cognito / REST API (account) | yes | App Functionality | no |
| Name / display name | REST API (profile) | yes | App Functionality | no |
| User ID (Cognito subject) | REST API only (never sent to Sentry) | yes | App Functionality | no |
| Purchase history (sub status) | REST API (StoreKit → backend) | yes | App Functionality | no |
| Other user content (notebook, highlights, "Ask", social) | REST API | yes | App Functionality | no |
| Product interaction (funnel events, no PII) | REST API analytics beacon | yes | Analytics, App Functionality | no |
| Crash / performance / other diagnostics | Sentry | no | App Functionality | no |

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
- `CoreKit/Crash/CrashReporter.swift:85` — `PIIScrubber` redacts email addresses
  and `Bearer <token>` from any string/dictionary before it reaches a sink;
  applied at breadcrumb construction and again in Sentry's `beforeSend`.
- Sentry: `sendDefaultPii = false` (`SentryCrashReporter.swift:19`).
- Analytics event properties (`AnalyticsEvent.swift`) carry IDs/counts only — no
  email, name, or free text.

---

## 7. Third-party SDK privacy manifests

Both required SDKs ship their own `PrivacyInfo.xcprivacy` (Apple aggregates them
with the app's):

- **Sentry** (`sentry-cocoa` 8.58.3) — declares CrashData / PerformanceData /
  OtherDiagnosticData and UserDefaults `CA92.1`, SystemBootTime `35F9.1`,
  FileTimestamp `C617.1`.
- **Amplify** (`amplify-swift` 2.58.4) — ships manifests across its modules
  (16 `*.xcprivacy` files; umbrella `Amplify/Resources/PrivacyInfo.xcprivacy`
  present).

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

---

## 9. Deferred: App Lock (WP-LOCK-01 · owner decision D2-APP-LOCK)

### What shipped, and why it is gone

Settings carried a **Security → Face ID / Touch ID Lock** toggle whose entire
implementation was one `UserDefaults` boolean, `appLockEnabled`. Nothing the
app runs ever read it: there was no lock coordinator, no privacy cover and no
`LocalAuthentication` call anywhere the app composes what it runs, so the app
opened straight into the library after background, relaunch and the app switcher
whether the switch was on or off. (One class reads that key —
`AuthKit.AppLockManager` — and it is never instantiated; see the routed residue.)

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
2. `Packages/AuthKit/Sources/AuthKit/AppLockManager.swift` still reads that exact
   key (see the routed residue). A stale `true` plus any future wiring of that
   class is a lock the user cannot turn off, because the control that set it is
   gone.

`Packages/SettingsFeature/Tests/SettingsFeatureTests/AppLockRemovalGuardTests.swift`
holds both halves: in Settings source the legacy key may only ever be *removed*,
never read or written; and Settings may offer a biometric-lock affordance only
when the app composes something that performs the lock. The second assertion
goes quiet on its own once a real coordinator is wired, so it defers the feature
rather than banning it.

### Routed residue — outside WP-LOCK-01's write root

`Packages/AuthKit/Sources/AuthKit/AppLockManager.swift` and `AppLockView.swift`
exist and are **never instantiated in production**: the only construction in the
repository is `AppLockView.swift:41`, inside its own `#Preview`. They are a model
API nothing calls (AGENTS §3). WP-LOCK-01's write root is
`Packages/SettingsFeature` and it did not edit them; they are routed here for
deletion — or adoption — by the package below. Two facts the next owner needs:

- `AppLockManager.requiresBiometrics` reads the legacy `appLockEnabled` key. A
  real App Lock must require a **fresh, informed enable** under a new key and
  must never inherit the old boolean.
- `Config/Info.plist` declares **no** `NSFaceIDUsageDescription`, so a Face ID
  evaluation would be denied by the platform today. The purpose string is part
  of the package below, not a leftover.

Their catalog strings (`ChapterFlow is Locked`, `Unlock`, `Unlock app with Face
ID or Touch ID`) stay in `ChapterFlow/Localizable.xcstrings` because the source
that produces them still compiles into the app. The three strings the removed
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
- [x] Required-reason APIs declared (UserDefaults `CA92.1`/`1C8F.1`); none missing.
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
