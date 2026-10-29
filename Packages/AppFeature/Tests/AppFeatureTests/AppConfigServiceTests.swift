import Testing
import Foundation
@testable import AppFeature
import Networking
import Persistence
// MARK: - Service (fetch / cache / fail-open)

@Suite("AppConfigService — fetch, cache, fail-open")
@MainActor
struct AppConfigServiceTests {

    private func makeStore() -> KeyValueStore {
        // A fresh, isolated UserDefaults suite per test avoids cross-test bleed.
        let suite = "test.appconfig.\(UUID().uuidString)"
        return KeyValueStore(defaults: UserDefaults(suiteName: suite))
    }

    private func mock(config: IOSAppConfig? = nil, failure: Bool = false) async -> MockAPIClient {
        let client = MockAPIClient()
        if failure {
            await client.setStub(.failure(.offline), for: "/book/config/ios")
        } else if let config {
            try? await client.setStub(config, for: "/book/config/ios")
        }
        return client
    }

    @Test("successful fetch below minimum shows the hard gate")
    func fetchHardGate() async {
        let client = await mock(config: IOSAppConfig(minSupportedVersion: "5.0.0"))
        let service = AppConfigService(apiClient: client, currentVersion: "1.0.0", store: makeStore())
        await service.refresh()
        #expect(service.gateState == .hardGate(message: nil))
    }

    @Test("fetch failure with no cache fails open (.none)")
    func failOpenNoCache() async {
        let client = await mock(failure: true)
        let service = AppConfigService(apiClient: client, currentVersion: "1.0.0", store: makeStore())
        await service.refresh()
        #expect(service.gateState == .none)
    }

    @Test("fetch failure falls back to the last-good cached config (offline)")
    func failOpenUsesCache() async {
        let store = makeStore()

        // First: a successful fetch caches a hard-gate config.
        let good = await mock(config: IOSAppConfig(minSupportedVersion: "5.0.0"))
        let first = AppConfigService(apiClient: good, currentVersion: "1.0.0", store: store)
        await first.refresh()
        #expect(first.gateState == .hardGate(message: nil))

        // Then: a new service backed by the SAME store but a failing client must
        // seed from cache at init and keep the gate after a failed refresh.
        let bad = await mock(failure: true)
        let second = AppConfigService(apiClient: bad, currentVersion: "1.0.0", store: store)
        #expect(second.gateState == .hardGate(message: nil)) // seeded from cache
        await second.refresh()
        #expect(second.gateState == .hardGate(message: nil)) // still gated after failure
    }

    @Test("soft nudge can be dismissed and stays dismissed")
    func softNudgeDismissal() async {
        let store = makeStore()
        let client = await mock(config: IOSAppConfig(latestVersion: "9.0.0"))
        let service = AppConfigService(apiClient: client, currentVersion: "1.0.0", store: store)
        await service.refresh()
        #expect(service.gateState == .softNudge(latestVersion: "9.0.0", message: nil))
        #expect(service.shouldShowSoftNudge)

        service.dismissSoftNudge()
        #expect(!service.shouldShowSoftNudge)

        // A brand-new service (same store, same version) stays dismissed.
        let client2 = await mock(config: IOSAppConfig(latestVersion: "9.0.0"))
        let service2 = AppConfigService(apiClient: client2, currentVersion: "1.0.0", store: store)
        await service2.refresh()
        #expect(!service2.shouldShowSoftNudge)
    }

    @Test("maintenance response shows the maintenance state")
    func maintenanceFetch() async {
        let client = await mock(config: IOSAppConfig(maintenanceMode: true, messageOfTheDay: "brb"))
        let service = AppConfigService(apiClient: client, currentVersion: "1.0.0", store: makeStore())
        await service.refresh()
        #expect(service.gateState == .maintenance(message: "brb"))
    }

    @Test("uses server appStoreURL when present, else the fallback")
    func appStoreURLResolution() async {
        let withURL = await mock(config: IOSAppConfig(latestVersion: "9.0.0", appStoreURL: "https://apps.apple.com/app/id42"))
        let service = AppConfigService(apiClient: withURL, currentVersion: "1.0.0", store: makeStore())
        await service.refresh()
        #expect(service.appStoreURL.absoluteString == "https://apps.apple.com/app/id42")

        let withoutURL = await mock(config: IOSAppConfig(latestVersion: "9.0.0"))
        let service2 = AppConfigService(apiClient: withoutURL, currentVersion: "1.0.0", store: makeStore())
        await service2.refresh()
        #expect(service2.appStoreURL == AppConfigService.fallbackAppStoreURL)
    }
}

// MARK: - Maintenance cache TTL (red-team S)

/// A cached `maintenanceMode: true` blocks only while it is younger than
/// `AppConfigService.maintenanceCacheTTL`, measured from the fetch that produced
/// it (CR2-unaudited-surfaces-and-residual-contract-13, invariant 22). The body
/// is the deployed `GET /book/config/ios` shape (`config/ios/config-core.ts:25-46`,
/// built at `:166-181`; served `Cache-Control: public, max-age=300`,
/// `config/ios/route.ts:40-45`).
@Suite("AppConfigService — maintenance cache TTL")
@MainActor
struct AppConfigMaintenanceTTLTests {
    private static let maintenanceConfig = IOSAppConfig(
        minSupportedVersion: "1.0.0",
        latestVersion: "1.2.0",
        featureFlags: ["ask": true],
        storeKitProductIds: ["com.chapterflow.pro.monthly"],
        maintenanceMode: true,
        messageOfTheDay: "Back at 10:00 UTC.",
        appStoreURL: "https://apps.apple.com/app/chapterflow/id1234567890"
    )
    private static let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: "test.appconfig.ttl.\(UUID().uuidString)"))
    }

    private func client(_ config: IOSAppConfig? = nil) async -> MockAPIClient {
        let client = MockAPIClient()
        if let config {
            try? await client.setStub(config, for: "/book/config/ios")
        } else {
            await client.setStub(.failure(.offline), for: "/book/config/ios")
        }
        return client
    }

    // The running version is the body's `latestVersion` (1.2.0), so no soft
    // nudge competes with the maintenance gate under test.

    /// Caches the deployed maintenance body through a real successful fetch at `fetchedAt`.
    private func cacheMaintenance(in store: KeyValueStore) async {
        let fetching = AppConfigService(
            apiClient: await client(Self.maintenanceConfig),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt }
        )
        await fetching.refresh()
        #expect(fetching.gateState == .maintenance(message: "Back at 10:00 UTC."))
    }

    @Test("the TTL is 15 minutes and never below the route's max-age=300")
    func ttlConstant() {
        #expect(AppConfigService.maintenanceCacheTTL == 15 * 60)
        #expect(AppConfigService.maintenanceCacheTTL >= 300)
    }

    @Test("a cached maintenance entry older than the TTL does not block at init or after a failed refresh")
    func staleCachedMaintenanceDoesNotBlock() async {
        let store = makeStore()
        await cacheMaintenance(in: store)

        let offline = AppConfigService(
            apiClient: await client(),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt.addingTimeInterval(AppConfigService.maintenanceCacheTTL + 1) }
        )
        #expect(offline.gateState == .none)
        await offline.refresh()
        #expect(offline.gateState == .none)
        // OD-19: the config and its flags stay exposed exactly as cached.
        #expect(offline.config == Self.maintenanceConfig)
        #expect(offline.config?.featureFlags == ["ask": true])
    }

    @Test("a cached maintenance entry younger than the TTL blocks at init and after a failed refresh")
    func freshCachedMaintenanceBlocks() async {
        let store = makeStore()
        await cacheMaintenance(in: store)

        let offline = AppConfigService(
            apiClient: await client(),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt.addingTimeInterval(AppConfigService.maintenanceCacheTTL - 1) }
        )
        #expect(offline.gateState == .maintenance(message: "Back at 10:00 UTC."))
        await offline.refresh()
        #expect(offline.gateState == .maintenance(message: "Back at 10:00 UTC."))
    }

    @Test("a legacy cache entry with no fetch time never blocks for maintenance")
    func legacyEntryNeverBlocks() async throws {
        let store = makeStore()
        // The pre-package record: the config alone under the existing key.
        try store.set(Self.maintenanceConfig, forKey: "appConfig.lastGood")

        let offline = AppConfigService(
            apiClient: await client(),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt }
        )
        #expect(offline.gateState == .none)
        await offline.refresh()
        #expect(offline.gateState == .none)
        #expect(offline.config == Self.maintenanceConfig)
    }

    @Test("a fresh fetch that says maintenance always blocks, whatever the cache holds")
    func freshMaintenanceFetchBlocks() async throws {
        let store = makeStore()
        try store.set(Self.maintenanceConfig, forKey: "appConfig.lastGood")
        let online = AppConfigService(
            apiClient: await client(Self.maintenanceConfig),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt.addingTimeInterval(86_400) }
        )
        #expect(online.gateState == .none, "the undated legacy entry does not block at init")
        await online.refresh()
        #expect(online.gateState == .maintenance(message: "Back at 10:00 UTC."))
    }

    @Test("a fetch time in the future (device clock moved back) is not a fresh maintenance record")
    func futureFetchTimeDoesNotBlock() async {
        let store = makeStore()
        await cacheMaintenance(in: store)
        let offline = AppConfigService(
            apiClient: await client(),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt.addingTimeInterval(-3_600) }
        )
        #expect(offline.gateState == .none)
    }

    @Test("a stale cached maintenance entry still applies its hard gate (owner question 1 default)")
    func staleMaintenanceKeepsTheHardGate() async {
        let store = makeStore()
        let hardAndMaintenance = IOSAppConfig(minSupportedVersion: "5.0.0", maintenanceMode: true)
        let fetching = AppConfigService(
            apiClient: await client(hardAndMaintenance),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt }
        )
        await fetching.refresh()
        #expect(fetching.gateState == .maintenance(message: nil))

        let offline = AppConfigService(
            apiClient: await client(),
            currentVersion: "1.2.0",
            store: store,
            now: { Self.fetchedAt.addingTimeInterval(86_400) }
        )
        #expect(offline.gateState == .hardGate(message: nil))
        await offline.refresh()
        #expect(offline.gateState == .hardGate(message: nil))
    }
}
