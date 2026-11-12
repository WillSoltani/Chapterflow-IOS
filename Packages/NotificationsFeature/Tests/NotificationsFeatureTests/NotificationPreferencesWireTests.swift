import Testing
import Foundation
import CoreKit
import Networking
import Persistence
@testable import NotificationsFeature

// MARK: - Raw-bytes fixtures (never a round-tripped Swift model)

/// `GET /book/me/settings`, the realistic W1 fixture, copied verbatim from the
/// W1-BE-PROFILE-PREFS brief ("Existing: `GET /book/me/settings`") and identical to
/// the `settings.get` registry `responseBody` (`app/app/api/book/_contracts/native-contract-registry.ts:2964-2983`
/// at backend `f6c776d`). Route: `app/app/api/book/me/settings/route.ts:45-55` at
/// `f6c776d` (deployed `ef6f6a7ee` `:81-91`): `{settings: item?.settings ?? null,
/// updatedAt: item?.updatedAt ?? null}`.
let w1SettingsGETFixture = #"{"settings":{"notifications":{"channels":{"push":true,"email":false},"readingReminderEnabled":true,"reminderTimeLocal":"20:00","reminderTimezone":"America/Toronto","streakReminderEnabled":true,"badgeCelebrationEnabled":true,"weeklyDigestEnabled":false,"quietHoursEnabled":true,"quietHoursStart":"22:00","quietHoursEnd":"08:00","marketingPush":false},"privacy":{"publicProfile":{"showStreak":false,"showBooksFinished":false}},"reading":{"defaultDepth":"medium","readingTone":"direct","fontScale":1.0,"audioSpeed":1.0}},"updatedAt":"2026-01-01T00:00:00.000Z"}"#

/// A user with no settings item: `settings/route.ts:51-52` at `f6c776d` returns
/// `item?.settings ?? null` and `item?.updatedAt ?? null`.
let settingsNullFixture = #"{"settings":null,"updatedAt":null}"#

/// A settings item whose `notifications` block holds no key.
let emptyNotificationsFixture = #"{"settings":{"notifications":{}},"updatedAt":"2026-01-01T00:00:00.000Z"}"#

/// The W1 registry request fixture for producer `patchNotificationSettings`
/// (`native-contract-registry.ts:2513-2531` at backend `f6c776d`; the same
/// object is `CANONICAL_NOTIFICATIONS`, `_lib/settings-patch-core.test.ts:48-60`,
/// which that file runs through `validateSettingsPatch`).
let w1SettingsPATCHFixture = #"{"notifications":{"channels":{"push":true,"email":false},"readingReminderEnabled":true,"reminderTimeLocal":"20:00","reminderTimezone":"America/Toronto","streakReminderEnabled":true,"badgeCelebrationEnabled":true,"weeklyDigestEnabled":false,"quietHoursEnabled":true,"quietHoursStart":"22:00","quietHoursEnd":"08:00","marketingPush":false}}"#

/// The deployed notification allowlist, copied from `app/app/api/book/me/settings/route.ts:44-53`
/// at `ef6f6a7ee`, plus the two native additions W1-BE-PROFILE-PREFS adds
/// (`NATIVE_NOTIFICATION_PREFERENCE_ADDITIONS`, `_lib/settings-patch-core.ts:40-43` at `f6c776d`).
let deployedNotificationAllowlist: Set<String> = [
    "channels", "readingReminderEnabled", "reminderTimeLocal", "reminderTimezone",
    "streakReminderEnabled", "badgeCelebrationEnabled", "achievementAlertsEnabled",
    "weeklyDigestEnabled", "welcomeBackEnabled",
    "notificationsEnabled", "reminderSchedule", "customReminderDays",
    "quietHoursStart", "quietHoursEnd", "chapterUnlockedNotification",
    "reminderToneStyle", "productUpdates", "promotionalEmail",
]
let nativeNotificationAdditions: Set<String> = ["quietHoursEnabled", "marketingPush"]

// MARK: - A settings server stub that behaves like the route

/// Answers `GET /book/me/settings` with raw bytes and `PATCH` like the route:
/// deep-merges the body's `settings` (or bare object) into the stored item
/// (`settings/route.ts:28-43,109-121` at `f6c776d`) and returns
/// `{"settings": <merged>, "updatedAt": ...}` (`:123-126`). Records every body.
actor SettingsRouteStub: APIClientProtocol {
    private var stored: [String: Any]?
    private var patchBodies: [Data] = []
    private var patchFailure: AppError?
    /// When set, PATCH answers 200 with these bytes instead of the merged item.
    private var patchResponseOverride: Data?

    init(getFixture: String) {
        let object = try? JSONSerialization.jsonObject(with: Data(getFixture.utf8)) as? [String: Any]
        stored = object?["settings"] as? [String: Any]
    }

    func failPatches(with error: AppError?) { patchFailure = error }
    func overridePatchResponse(_ json: String?) { patchResponseOverride = json.map { Data($0.utf8) } }

    /// The raw bytes of every PATCH body, in order.
    func patchBodyData() -> [Data] { patchBodies }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard endpoint.path == "/book/me/settings" else { throw AppError.notFound }
        switch endpoint.method {
        case .get:
            return try decode(["settings": stored ?? NSNull(), "updatedAt": "2026-01-01T00:00:00.000Z"])
        case .patch:
            let bytes = endpoint.httpBody ?? Data()
            patchBodies.append(bytes)
            let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
            if let patchFailure { throw patchFailure }
            let incoming = (body["settings"] as? [String: Any]) ?? body
            stored = Self.merge(stored ?? [:], incoming)
            if let patchResponseOverride {
                return try JSONCoding.decoder.decode(T.self, from: patchResponseOverride)
            }
            return try decode(["settings": stored ?? NSNull(), "updatedAt": "2026-01-02T00:00:00.000Z"])
        default:
            throw AppError.notFound
        }
    }

    private func decode<T: Decodable>(_ object: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        do {
            return try JSONCoding.decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decoding(error)
        }
    }

    /// `mergeSettings` (`settings/route.ts:28-43` at `f6c776d`).
    static func merge(_ existing: [String: Any], _ incoming: [String: Any]) -> [String: Any] {
        var next = existing
        for (key, value) in incoming {
            if let value = value as? [String: Any], let current = existing[key] as? [String: Any] {
                next[key] = merge(current, value)
            } else {
                next[key] = value
            }
        }
        return next
    }
}

/// The `notifications` object of each recorded PATCH body.
func notificationBodies(_ bodies: [Data]) -> [[String: Any]] {
    bodies.compactMap { data in
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["notifications"] as? [String: Any]
    }
}

@MainActor
func makeWireModel(
    stub: SettingsRouteStub,
    store: KeyValueStore = KeyValueStore(
        defaults: UserDefaults(suiteName: "NotificationPreferencesWireTests.\(UUID().uuidString)")!,
        keyPrefix: "account.a."
    ),
    zone: String = "America/Toronto"
) -> NotificationSettingsModel {
    NotificationSettingsModel(
        repository: LiveNotificationPreferencesRepository(apiClient: stub),
        authorizer: MockNotificationAuthorizer(),
        pendingStore: store,
        deviceTimeZone: { zone }
    )
}

// MARK: - Tests

@Suite("NotificationPreferencesWire")
@MainActor
struct NotificationPreferencesWireTests {

    @Test("fetchPreferences reads settings.notifications from the deployed GET shape")
    func readsNestedBlock() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(w1SettingsGETFixture.utf8)), for: "/book/me/settings")

        let prefs = try await LiveNotificationPreferencesRepository(apiClient: client).fetchPreferences()

        #expect(prefs.channels.push == true)
        #expect(prefs.channels.email == false)
        #expect(prefs.readingReminderEnabled == true)
        #expect(prefs.reminderTimeLocal == "20:00")
        #expect(prefs.reminderTimezone == "America/Toronto")
        #expect(prefs.streakReminderEnabled == true)
        #expect(prefs.badgeCelebrationEnabled == true)
        #expect(prefs.weeklyDigestEnabled == false)
        #expect(prefs.quietHoursEnabled == true)
        #expect(prefs.quietHoursStart == "22:00")
        #expect(prefs.quietHoursEnd == "08:00")
        #expect(prefs.marketingPush == false)
        #expect(prefs.quietHoursInForce)

        // The model holds exactly what the server sent.
        let model = makeWireModel(stub: SettingsRouteStub(getFixture: w1SettingsGETFixture))
        await model.onAppear()
        #expect(model.loadState == .loaded)
        #expect(model.preferences?.reminderTimezone == "America/Toronto")
        #expect(model.preferences?.quietHoursEnd == "08:00")
        #expect(model.preferences?.channels.email == false)
    }

    @Test(
        "an absent key shows the value the server enforces",
        arguments: [settingsNullFixture, emptyNotificationsFixture, #"{"settings":{"reading":{"fontScale":1.0}},"updatedAt":null}"#]
    )
    func absentKeysUseServerTable(fixture: String) async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(fixture.utf8)), for: "/book/me/settings")

        let prefs = try await LiveNotificationPreferencesRepository(apiClient: client).fetchPreferences()

        // push-fanout-core.ts:114 (`=== true`)
        #expect(prefs.channels.push == false)
        // email-consent.ts:10 (`=== true`)
        #expect(prefs.channels.email == false)
        // reading-reminder-cron.ts:317 (`!readingReminderEnabled` skips)
        #expect(prefs.readingReminderEnabled == false)
        // reading-reminder-cron.ts:322-323
        #expect(prefs.reminderTimeLocal == "20:00")
        #expect(prefs.reminderTimezone == "UTC")
        // streak-at-risk.ts:64, weekly-digest.ts:48, email-compliance-core.ts:267 (`=== false` / `!== false`)
        #expect(prefs.streakReminderEnabled == true)
        #expect(prefs.weeklyDigestEnabled == true)
        #expect(prefs.badgeCelebrationEnabled == true)
        // email-compliance-core.ts:268 (`!== false`)
        #expect(prefs.achievementAlertsEnabled == true)
        #expect(prefs.celebrationEmailsEnabled == true)
        // push-fanout-core.ts:115 (`=== true`)
        #expect(prefs.marketingPush == false)
        // push-fanout-core.ts:102 (`=== true`); no times stored
        #expect(prefs.quietHoursEnabled == false)
        #expect(prefs.quietHoursStart == nil)
        #expect(prefs.quietHoursEnd == nil)
        #expect(prefs == .serverEnforcedWhenAbsent)
    }

    @Test("quietHoursEnabled absent reads off even with both times stored")
    func quietHoursFlagAbsentWithTimes() async throws {
        // The web stores default times the user never chose (W1-BE-INFRA-IAP invariant 7).
        let fixture = #"{"settings":{"notifications":{"quietHoursStart":"22:00","quietHoursEnd":"07:00"}},"updatedAt":"2026-01-01T00:00:00.000Z"}"#
        let client = MockAPIClient()
        await client.setStub(.success(Data(fixture.utf8)), for: "/book/me/settings")

        let prefs = try await LiveNotificationPreferencesRepository(apiClient: client).fetchPreferences()

        #expect(prefs.quietHoursEnabled == false)
        #expect(prefs.quietHoursStart == "22:00")
        #expect(prefs.quietHoursEnd == "07:00")
        #expect(prefs.quietHoursInForce == false)
    }

    @Test("web-only keys are tolerated on decode and never sent")
    func webOnlyKeysTolerated() async throws {
        let fixture = #"{"settings":{"notifications":{"channels":{"push":true,"email":true,"inApp":true},"notificationsEnabled":true,"reminderSchedule":"daily","customReminderDays":[1,3],"chapterUnlockedNotification":true,"reminderToneStyle":"gentle","productUpdates":true,"promotionalEmail":false,"achievementAlertsEnabled":true,"welcomeBackEnabled":true}},"updatedAt":null}"#
        let stub = SettingsRouteStub(getFixture: fixture)
        let model = makeWireModel(stub: stub)
        await model.onAppear()
        #expect(model.preferences?.channels.push == true)

        model.update { $0.weeklyDigestEnabled = false }
        await model.waitForPendingSave()

        let sent = try #require(notificationBodies(await stub.patchBodyData()).first)
        #expect(Set(sent.keys) == ["weeklyDigestEnabled"])
    }

    @Test("every PATCH key is in the allowlist plus quietHoursEnabled and marketingPush")
    func everyKeyIsAServerKey() async throws {
        let stub = SettingsRouteStub(getFixture: settingsNullFixture)
        let model = makeWireModel(stub: stub)
        await model.onAppear()

        // Every editable row of the screen.
        let edits: [(inout NotificationPreferences) -> Void] = [
            { $0.channels.push = true },
            { $0.channels.email = true },
            { $0.readingReminderEnabled = true },
            { $0.reminderTimeLocal = "07:30" },
            { $0.streakReminderEnabled = false },
            { $0.reviewReminderEnabled = false },
            { $0.badgeCelebrationEnabled = false },
            { $0.achievementAlertsEnabled = false },
            { $0.weeklyDigestEnabled = false },
            { $0.quietHoursEnabled = true },
            { $0.quietHoursStart = "23:00" },
            { $0.quietHoursEnd = "06:00" },
            { $0.marketingPush = true },
        ]
        for edit in edits {
            model.update(edit)
            await model.waitForPendingSave()
        }

        let bodies = notificationBodies(await stub.patchBodyData())
        #expect(bodies.count == edits.count - 1, "the device-local review row sends nothing")
        let allowed = deployedNotificationAllowlist.union(nativeNotificationAdditions)
        var sentKeys = Set<String>()
        for body in bodies {
            sentKeys.formUnion(body.keys)
            if let channels = body["channels"] as? [String: Any] {
                #expect(Set(channels.keys).isSubset(of: ["push", "email"]))
            }
        }
        #expect(sentKeys.isSubset(of: allowed), "not a server key: \(sentKeys.subtracting(allowed).sorted())")
        for legacy in ["readingReminderTime", "reviewReminderEnabled", "badgeAlertsEnabled"] {
            #expect(!sentKeys.contains(legacy))
        }
        #expect(sentKeys.contains("quietHoursEnabled"))
        #expect(sentKeys.contains("marketingPush"))
    }

    @Test("a full patch encodes to the W1 settings.patch registry fixture")
    func fullPatchMatchesW1Fixture() throws {
        let patch = NotificationPreferencesPatch(
            channelsPush: true, channelsEmail: false,
            readingReminderEnabled: true, reminderTimeLocal: "20:00", reminderTimezone: "America/Toronto",
            streakReminderEnabled: true, weeklyDigestEnabled: false, badgeCelebrationEnabled: true,
            quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "08:00", marketingPush: false
        )
        let encoded = try JSONCoding.encoder.encode(NotificationSettingsUpdate(patch: patch))
        let produced = try JSONSerialization.jsonObject(with: encoded) as? NSDictionary
        let fixture = try JSONSerialization.jsonObject(with: Data(w1SettingsPATCHFixture.utf8)) as? NSDictionary
        #expect(produced == fixture)
    }

    @Test("a single toggle change sends only that key; a time or quiet-hours change also sends reminderTimezone")
    func diffOnlyBodies() async throws {
        let stub = SettingsRouteStub(getFixture: w1SettingsGETFixture)
        let model = makeWireModel(stub: stub, zone: "Europe/Berlin")
        await model.onAppear()

        model.update { $0.streakReminderEnabled = false }
        await model.waitForPendingSave()
        model.update { $0.channels.email = true }
        await model.waitForPendingSave()
        model.update { $0.reminderTimeLocal = "07:15" }
        await model.waitForPendingSave()
        model.update { $0.quietHoursEnd = "07:00" }
        await model.waitForPendingSave()
        model.update { $0.quietHoursEnabled = false }
        await model.waitForPendingSave()

        let bodies = notificationBodies(await stub.patchBodyData())
        try #require(bodies.count == 5)
        #expect(Set(bodies[0].keys) == ["streakReminderEnabled"])
        #expect(bodies[0]["streakReminderEnabled"] as? Bool == false)
        #expect(Set(bodies[1].keys) == ["channels"])
        #expect((bodies[1]["channels"] as? [String: Any]).map { Set($0.keys) } == ["email"])
        #expect(Set(bodies[2].keys) == ["reminderTimeLocal", "reminderTimezone"])
        #expect(bodies[2]["reminderTimezone"] as? String == "Europe/Berlin")
        #expect(Set(bodies[3].keys) == ["quietHoursEnd", "reminderTimezone"])
        #expect(Set(bodies[4].keys) == ["quietHoursEnabled", "reminderTimezone"])
        #expect(model.syncState == .synced)
    }

    @Test("turning quiet hours on with no stored times sends the flag with both times and the zone")
    func quietHoursOnSendsTimes() async throws {
        let stub = SettingsRouteStub(getFixture: settingsNullFixture)
        let model = makeWireModel(stub: stub, zone: "America/Toronto")
        await model.onAppear()

        model.update { $0.quietHoursEnabled = true }
        await model.waitForPendingSave()

        let body = try #require(notificationBodies(await stub.patchBodyData()).first)
        // Matches the brief's canonical quiet-hours body shape (Contracts, invariant 4).
        #expect(Set(body.keys) == ["quietHoursEnabled", "quietHoursStart", "quietHoursEnd", "reminderTimezone"])
        #expect(body["quietHoursEnabled"] as? Bool == true)
        #expect(body["quietHoursStart"] as? String == "22:00")
        #expect(body["quietHoursEnd"] as? String == "08:00")
        #expect(model.preferences?.quietHoursInForce == true)
    }

    @Test("marketingPush absent reads off and the promotional switch writes marketingPush")
    func promotionalOptIn() async throws {
        let stub = SettingsRouteStub(getFixture: emptyNotificationsFixture)
        let model = makeWireModel(stub: stub)
        await model.onAppear()
        #expect(model.preferences?.marketingPush == false)

        model.update { $0.marketingPush = true }
        await model.waitForPendingSave()

        let body = try #require(notificationBodies(await stub.patchBodyData()).first)
        #expect(Set(body.keys) == ["marketingPush"])
        #expect(body["marketingPush"] as? Bool == true)
        #expect(model.confirmedPreferences?.marketingPush == true)

        // Only an explicit server `true` reads on.
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"settings":{"notifications":{"marketingPush":true}},"updatedAt":null}"#.utf8)),
            for: "/book/me/settings"
        )
        let optedIn = try await LiveNotificationPreferencesRepository(apiClient: client).fetchPreferences()
        #expect(optedIn.marketingPush == true)
    }

    @Test("the celebration row is on only while both server keys are; turning it on after a celebration unsubscribe sends both")
    func celebrationRowFollowsBothKeys() async throws {
        // email/unsubscribe/route.ts:92-94 (f6c776d): the "celebration" link sets
        // both keys false. email-compliance-core.ts:263-269: the category is sent
        // only while neither is false.
        let unsubscribed = #"{"settings":{"notifications":{"badgeCelebrationEnabled":false,"achievementAlertsEnabled":false}},"updatedAt":"2026-01-01T00:00:00.000Z"}"#
        let stub = SettingsRouteStub(getFixture: unsubscribed)
        let model = makeWireModel(stub: stub)
        await model.onAppear()
        #expect(model.preferences?.celebrationEmailsEnabled == false)

        model.update { $0.celebrationEmailsEnabled = true }
        await model.waitForPendingSave()
        let on = try #require(notificationBodies(await stub.patchBodyData()).first)
        #expect(Set(on.keys) == ["badgeCelebrationEnabled", "achievementAlertsEnabled"])
        #expect(on["badgeCelebrationEnabled"] as? Bool == true)
        #expect(on["achievementAlertsEnabled"] as? Bool == true)
        #expect(model.syncState == .synced)
        #expect(model.confirmedPreferences?.celebrationEmailsEnabled == true, "the row shows ON while the emails stay off")

        model.update { $0.celebrationEmailsEnabled = false }
        await model.waitForPendingSave()
        let off = try #require(notificationBodies(await stub.patchBodyData()).last)
        #expect(Set(off.keys) == ["badgeCelebrationEnabled"])
        #expect(off["badgeCelebrationEnabled"] as? Bool == false)
        #expect(model.confirmedPreferences?.celebrationEmailsEnabled == false)

        // The web stored achievementAlertsEnabled=false alone: no celebration email
        // is sent, so the row is off.
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"settings":{"notifications":{"achievementAlertsEnabled":false}},"updatedAt":null}"#.utf8)),
            for: "/book/me/settings"
        )
        let webOff = try await LiveNotificationPreferencesRepository(apiClient: client).fetchPreferences()
        #expect(webOff.badgeCelebrationEnabled == true)
        #expect(webOff.celebrationEmailsEnabled == false)
    }

    /// The screen's half of the quiet-hours footer split
    /// (`NotificationSettingsModelTests`) and of the celebration row above: it draws exactly the model's
    /// footer (no sentence of its own) and binds the celebration row to both
    /// server keys. The view is UIKit-hosted, so this pins its source.
    @Test("the screen draws only the model's quiet-hours footer and binds the celebration row to both keys")
    func settingsViewDrawsTheModelsDecisions() throws {
        let url = try ExtensionConfigurationFiles.repositoryRoot()
            .appendingPathComponent("Packages/NotificationsFeature/Sources/NotificationsFeature/NotificationSettingsView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("ForEach(notice.footer, id: \\.self) { Text($0) }"), "the footer is not the model's")
        #expect(!source.contains("server doesn't send"), "the screen states server suppression on its own")
        #expect(!source.contains("serverSuppressesPushes"), "the screen decides server suppression on its own")
        #expect(source.contains("get: { prefs.celebrationEmailsEnabled }"))
        #expect(source.contains("set: { val in model.update { $0.celebrationEmailsEnabled = val } }"))
        #expect(!source.contains("get: { prefs.badgeCelebrationEnabled }"), "the row shows one key of two")
    }

    @Test("a save is confirmed only when the PATCH response carries the sent values, and the response is adopted")
    func confirmationRequiresEcho() async throws {
        let stub = SettingsRouteStub(getFixture: w1SettingsGETFixture)
        let store = KeyValueStore(
            defaults: UserDefaults(suiteName: "NotificationPreferencesWireTests.\(UUID().uuidString)")!,
            keyPrefix: "account.a."
        )
        let model = makeWireModel(stub: stub, store: store)
        await model.onAppear()

        // A 200 whose notifications block does not hold the sent value confirms nothing.
        await stub.overridePatchResponse(w1SettingsGETFixture)
        model.update { $0.weeklyDigestEnabled = true }
        await model.waitForPendingSave()
        #expect(model.syncState == .pendingRetry(.init(code: "not_confirmed", message: "The server didn't confirm this change.")))
        #expect(model.preferences?.weeklyDigestEnabled == true, "the change stays on this device")
        #expect(model.confirmedPreferences?.weeklyDigestEnabled == false)
        #expect(model.hasUnsyncedChanges)

        // The server's merged answer (here also carrying a value the web wrote) becomes the truth.
        let merged = #"{"settings":{"notifications":{"channels":{"push":true,"email":false},"readingReminderEnabled":true,"reminderTimeLocal":"06:45","reminderTimezone":"America/Toronto","weeklyDigestEnabled":true}},"updatedAt":"2026-01-02T00:00:00.000Z"}"#
        await stub.overridePatchResponse(merged)
        await model.retry()
        #expect(model.syncState == .synced)
        #expect(model.hasUnsyncedChanges == false)
        #expect(model.preferences?.weeklyDigestEnabled == true)
        #expect(model.preferences?.reminderTimeLocal == "06:45")
        #expect(model.confirmedPreferences?.quietHoursEnabled == false, "absent in the response: the server table")
    }
}
