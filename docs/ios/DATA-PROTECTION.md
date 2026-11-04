# Data protection classes for on-device stores

Issue: CR1-release-binary-hygiene-08 (W5-SYNC-RESILIENCE). Seam:
`Packages/Persistence/Sources/Persistence/StoreProtection.swift`. Pin:
`Packages/Persistence/Tests/PersistenceTests/StoreProtectionTests.swift`
(`everyStoreLocationIsOpenedWithTheDocumentedClass`).

## The class

Every location in the first table is given `FileProtectionType.completeUntilFirstUserAuthentication`
(`StoreProtection.storeClass`) through `StoreProtection`, and only through it.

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

New files created inside a protected directory inherit its class on iOS. A store's
`-wal` and `-shm` files are set when they exist at open; SQLite creates them later in the
same directory, which carries the container's default class (the same class).

## What the test proves, and what it does not

`StoreProtectionTests` opens the app-level loader over an on-disk store and download root,
and the account loader over a namespace, with a recording seam installed, and checks that
each of the five locations above is passed through `StoreProtection` with
`completeUntilFirstUserAuthentication`. The App Group store row is covered through the same
`PersistenceController.init` call with a `.privateStore` URL: the App Group container cannot
be resolved in a macOS package test, and the `.appGroup` case reaches the same
`protectStore(at:)` line with the container URL.

Device enforcement is UNEVALUABLE in package tests: the Simulator and macOS do not enforce
file protection, and `StoreProtection` applies the attribute only on iOS. A locked-device
read refusal needs a device run (W9-DEVICE-PASS).

## Not set by the app this wave

| Location | Class | Why |
|---|---|---|
| App Group `UserDefaults` plists: the widget and Live Activity snapshot (`SharedStateWriter`), the extension outbox (`ExtensionOutbox.swift`, `SharedExtensionKit/ExtensionOutboxWriter.swift`) | Inherited: the App Group container's default, `completeUntilFirstUserAuthentication` on iOS | `UserDefaults` exposes no per-plist protection API |
| App Group shared downloads root, `FileStore.appGroup(subdirectory:)` | Inherited container default | `FileStore.swift` is W5-SIGNIN-ACCOUNT's file this wave. Follow-up for its next owner: call `StoreProtection.protectDirectory(at:)` on the root it creates |
| App Group widget artwork directory (`WidgetArtworkStore`) | Inherited container default | Outside this package's write roots; same follow-up |
| `AppGroupSnapshot.store` | None: this build never creates it | The widget snapshot moved to App Group `UserDefaults` (CL-101); `AppGroupAccountPurge` removes a file an older install left |
