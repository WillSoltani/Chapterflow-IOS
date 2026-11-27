# Data protection classes for on-device stores

The protection seam lives in
`Packages/Persistence/Sources/Persistence/StoreProtection.swift`. Its tests are
in `Packages/Persistence/Tests/PersistenceTests/StoreProtectionTests.swift`
(CR1-release-binary-hygiene-08, V5-21, V5-41).

## The class

For each location in the first table, `StoreProtection` requests the class
`FileProtectionType.completeUntilFirstUserAuthentication` on iOS.

Why not `.complete`: background outbox drains (BGAppRefresh), lock-screen playback of
downloaded narration, and widget refreshes read these files while the device is locked
after its first unlock. Under `.complete` all three would fail with the screen locked.
`completeUntilFirstUserAuthentication` keeps the files encrypted from boot until the first
unlock, which is the protection these files need against a powered-off or rebooted device.

## Set by the app

| Location | How the class is applied | Where |
|---|---|---|
| App Group `ChapterFlow.store` (guest cache), with `-wal` and `-shm` | `StoreProtection.protectStore(at:)` after the store opens | `PersistenceController.init`, `SwiftDataStack.swift` |
| `Application Support/com.chapterflow/accounts/<namespace>/` | `StoreProtection.protectDirectory(at:)` after the directory is created | `DefaultAccountPersistenceLoader`, `AccountPersistence.swift` |
| `accounts/<namespace>/ChapterFlow.private.store`, with `-wal` and `-shm` | `StoreProtection.protectStore(at:)` after the store opens | `PersistenceController.init` (through `makeDefault`) |
| `accounts/<namespace>/Downloads/` | `StoreProtection.protectDirectory(at:)` after the file store opens | `DefaultAccountPersistenceLoader`, `AccountPersistence.swift` |
| App-level `Application Support/ChapterFlow/Downloads/` | `StoreProtection.protectDirectory(at:)` at the call site | `DefaultAppPersistenceLoader.makeFileStore`, `AppPersistenceBootstrap.swift` |
| App Group `Downloads/<namespace>/<subdirectory>/` | `StoreProtection.protectDirectory(at:)` after the directory is created | `FileStore.appGroup(storageNamespace:subdirectory:)`, `FileStore.swift` |
| App Group `WidgetArtwork/` | `StoreProtection.protectDirectory(at:)` after the directory is created | `WidgetArtworkStore.stage`, `WidgetArtworkStore.swift` |

New files in a protected directory inherit its class on iOS. A store's existing
`-wal` and `-shm` files are included when it opens. Files SQLite creates later
inherit the class of their directory.

The recorder records the outcome after the write attempt. It reports applied if
all attribute writes succeeded, failed with the original error if any write
failed, or not enforced on platforms without the iOS write. Each failure is
also logged through `os.Logger` (subsystem `com.chapterflow.ios`, category
`StoreProtection`) at error level, with the location kind and the error's domain
and code; the path, which can hold an account namespace, is logged `.private`.
File protection remains best effort, and a failure leaves the store open.

## Test coverage

`StoreProtectionTests` observes the requested path and class in the app and
account loaders and in the App Group downloads and widget artwork paths.
The App Group store uses the same `PersistenceController.init` call as a
`.privateStore` test URL. The two App Group directories use a test-owned container.
Injected writes verify success and failure outcomes, including a failed SQLite
sidecar write. The failure tests also verify that each failure reaches the
logging call once; the unified-log entry itself is not read back by a package
test. A macOS test verifies the outcome when the platform omits the write.

Locked-device enforcement is UNEVALUABLE in these package tests. A physical
device run before and after first unlock can verify enforcement (W9-DEVICE-PASS).

## Not set by the app this wave

| Location | Class | Why |
|---|---|---|
| App Group `UserDefaults` plists: the widget and Live Activity snapshot (`SharedStateWriter`), the extension outbox (`ExtensionOutbox.swift`, `SharedExtensionKit/ExtensionOutboxWriter.swift`) | Inherited: the App Group container's default, `completeUntilFirstUserAuthentication` on iOS | `UserDefaults` exposes no per-plist protection API |
| `AppGroupSnapshot.store` | None: this build never creates it | The widget snapshot moved to App Group `UserDefaults` (CL-101); `AppGroupAccountPurge` removes a file an older install left |
