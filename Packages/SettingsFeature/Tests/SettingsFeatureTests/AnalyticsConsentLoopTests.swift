import Testing
import Foundation
@testable import SettingsFeature
import AuthKit
import CoreKit
import Networking
import Persistence

// MARK: - Deployed wire shapes (quoted, not invented)
//
// `GET /book/me/settings` — deployed `app/app/api/book/me/settings/route.ts:81-91`
// (backend-ref `ef6f6a7ee`):
//
//     return bookOk({
//       settings: item?.settings ?? null,
//       updatedAt: item?.updatedAt ?? null,
//     });
//
// `PATCH /book/me/settings` — the same file, `:106-109` takes `body.settings`, deep
// merges it (`:157-169`) and answers `bookOk({ settings: saved.settings, updatedAt:
// saved.updatedAt })` (`:171-174`), so the merged privacy block comes back in the
// response. `privacy` is in `ALLOWED_SETTINGS_KEYS` (`:23-38`).
//
// Consent on the server — `me/analytics/beacon/route.ts:45-49`:
//
//     const privacy = settingsItem?.settings?.privacy as
//       | { analyticsParticipation?: boolean } | undefined;
//     const optedIn = privacy?.analyticsParticipation ?? false;
//
// so an absent value means "not opted in".

/// Fixture 1 — copied from `packages/W1-BE-PROFILE-PREFS.md`'s `settings.get` fixture:
/// the four native reading keys nested under `settings.reading`, no analytics key.
let settingsFixtureNestedReading = Data(#"""
{"settings":{"notifications":{"channels":{"push":true,"email":false},"readingReminderEnabled":true,"reminderTimeLocal":"20:00","reminderTimezone":"America/Toronto","streakReminderEnabled":true,"badgeCelebrationEnabled":true,"weeklyDigestEnabled":false,"quietHoursEnabled":true,"quietHoursStart":"22:00","quietHoursEnd":"08:00","marketingPush":false},"privacy":{"publicProfile":{"showStreak":false,"showBooksFinished":false}},"reading":{"defaultDepth":"medium","readingTone":"direct","fontScale":1.0,"audioSpeed":1.0}},"updatedAt":"2026-01-01T00:00:00.000Z"}
"""#.utf8)

/// Fixture 2 — the same document carrying the account-level analytics opt-in.
let settingsFixtureAnalyticsOptedIn = Data(#"""
{"settings":{"privacy":{"analyticsParticipation":true,"publicProfile":{"showStreak":false,"showBooksFinished":false}},"reading":{"defaultDepth":"medium","readingTone":"direct","fontScale":1.0,"audioSpeed":1.0}},"updatedAt":"2026-01-01T00:00:00.000Z"}
"""#.utf8)

/// Fixture 2b — the account explicitly opted out.
let settingsFixtureAnalyticsOptedOut = Data(#"""
{"settings":{"privacy":{"analyticsParticipation":false}},"updatedAt":"2026-01-01T00:00:00.000Z"}
"""#.utf8)

/// Fixture 3 — shaped like the web client's `reading` block
/// (`app/book/hooks/useBookPreferences.ts:43-56`: `fontSize`, `lineSpacing`, …) with no
/// native key under it. Same-named native keys at the TOP level of `settings` are a
/// stray shape this client must ignore too.
let settingsFixtureWebReading = Data(#"""
{"settings":{"reading":{"defaultChapterTab":"summary","fontSize":18,"lineSpacing":1.6,"contentWidth":720,"paragraphDensity":"balanced","focusModeDefault":false,"showProgressBar":true,"showKeyTakeawaysByDefault":true,"resumeWhereLeftOff":true,"openNextUnlockedChapterAutomatically":false,"showReadingSessionTimer":false,"showEstimatedReadingTime":true}},"updatedAt":"2026-01-01T00:00:00.000Z"}
"""#.utf8)

let settingsFixtureTopLevelReadingKeys = Data(#"""
{"settings":{"defaultDepth":"hard","readingTone":"competitive","fontScale":1.6,"audioSpeed":2.5},"updatedAt":"2026-01-01T00:00:00.000Z"}
"""#.utf8)

func settingsPatchEcho(_ participates: Bool) -> Data {
    Data(#"{"settings":{"privacy":{"analyticsParticipation":\#(participates)}},"updatedAt":"2026-01-01T00:00:00.000Z"}"#.utf8)
}

// MARK: - Harness

/// The live facade's view of consent: every value pushed into it, and the queue a
/// denial must empty.
actor ConsentFacadeSpy {
    private(set) var applied: [AnalyticsConsent] = []
    private(set) var queued: [String] = ["pending-signal"]

    func apply(_ consent: AnalyticsConsent) {
        applied.append(consent)
        if consent == .denied { queued.removeAll() }
    }
}

struct ConsentHarness {
    let suiteName: String
    let defaults: UserDefaults
    let store: UserDefaultsAnalyticsConsentStore
    let facade: ConsentFacadeSpy
    let context: AccountContext

    var consentKey: String { "com.chapterflow.privacy.analyticsConsent." + context.storageNamespace }

    init(accountID: String = "consent-loop-account") throws {
        suiteName = "test.consent.loop.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        facade = ConsentFacadeSpy()
        let identity = try #require(SessionIdentity(
            subject: accountID,
            username: "consent-loop-reader",
            email: "consent-loop@example.test",
            source: .hermeticUITest
        ))
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "ChapterFlowConsentLoop1234567890",
            cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
        )
        guard case let .valid(validated) = config.validate() else {
            Issue.record("static test configuration must validate")
            throw HarnessError.invalidConfiguration
        }
        context = AccountContext(identity: identity, config: validated)
    }

    enum HarnessError: Error { case invalidConfiguration }

    func privacyService() -> PrivacySettingsService {
        let facade = facade
        return PrivacySettingsService(
            namespace: context.storageNamespace,
            store: store,
            applyConsent: { consent in await facade.apply(consent) }
        )
    }

    @MainActor
    func model(
        client: any APIClientProtocol,
        preferences: AppPreferences? = nil
    ) -> SettingsModel {
        SettingsModel(
            repository: LiveSettingsRepository(client: client),
            preferences: preferences ?? AppPreferences(defaults: defaults),
            onSignOut: {},
            accountContext: context,
            privacyService: privacyService()
        )
    }

    func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

/// An API client whose `PATCH` can be held in flight, so a test can look at the
/// device while the account write is still on the wire.
actor GatedSettingsClient: APIClientProtocol {
    private let echo: Bool
    private var held: CheckedContinuation<Void, Never>?
    private(set) var patchBodies: [Data] = []
    private(set) var patchIsHeld = false

    init(echo: Bool) { self.echo = echo }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.method == .patch {
            patchBodies.append(endpoint.httpBody ?? Data())
            patchIsHeld = true
            await withCheckedContinuation { held = $0 }
            patchIsHeld = false
        }
        return try JSONCoding.decoder.decode(T.self, from: settingsPatchEcho(echo))
    }

    func sendBypassingCache<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await send(endpoint)
    }

    nonisolated func streamEvents(_ endpoint: Endpoint) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func release() {
        held?.resume()
        held = nil
    }
}

/// Waits (bounded) until `condition` holds. Never hangs: a condition that never
/// comes true returns `false` after `attempts` polls (30 s). The bound is wide
/// because the package's render guards hold the main actor for seconds under
/// `--parallel`; a passing run returns as soon as the condition holds.
func eventually(attempts: Int = 3_000, _ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<attempts {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

func patchJSON(_ body: Data?) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: try #require(body))
    return try #require(object as? [String: Any])
}

/// The one body invariant 3 names, compared as JSON (key order is not a contract).
func isAnalyticsPatch(_ body: Data?, participates: Bool) throws -> Bool {
    let json = try patchJSON(body)
    guard json.count == 1,
          let settings = json["settings"] as? [String: Any], settings.count == 1,
          let privacy = settings["privacy"] as? [String: Any], privacy.count == 1,
          let value = privacy["analyticsParticipation"] as? Bool
    else { return false }
    return value == participates
}

// MARK: - B. Server-confirmed opt-in (CR2-…-09, invariant 3)

@Suite("Analytics consent — opt-in is server-confirmed")
struct AnalyticsOptInTests {

    @Test("opt-in grants only after the server echoes analyticsParticipation == true")
    @MainActor
    func optInGrantsOnlyAfterTheServerEchoesTrue() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let client = MockAPIClient()
        await client.setStub(.success(settingsPatchEcho(true)), for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.setAnalyticsConsent(true)

        let patches = await client.recordedEndpoints.filter { $0.method == .patch }
        #expect(patches.count == 1, "opting in must write the account setting")
        #expect(patches.first?.path == "/book/me/settings")
        #expect(try isAnalyticsPatch(patches.first?.httpBody, participates: true))
        #expect(model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .granted)
        #expect(await harness.facade.applied == [.granted])
    }

    @Test("a 2xx that echoes false is not a confirmation: consent stays denied")
    @MainActor
    func aNonConfirmingEchoLeavesConsentDenied() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let client = MockAPIClient()
        await client.setStub(.success(settingsPatchEcho(false)), for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.setAnalyticsConsent(true)

        let patches = await client.recordedEndpoints.filter { $0.method == .patch }
        #expect(patches.count == 1)
        #expect(!model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .denied)
        #expect(await !harness.facade.applied.contains(.granted))
    }

    @Test("a failed opt-in leaves consent denied locally and in the facade")
    @MainActor
    func aFailedOptInLeavesConsentDenied() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let client = MockAPIClient()
        await client.setStub(.failure(.server(code: "invalid_settings_key", message: "x", requestId: nil)),
                             for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.setAnalyticsConsent(true)

        #expect(await client.recordedEndpoints.contains { $0.method == .patch })
        #expect(!model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .denied)
        #expect(await !harness.facade.applied.contains(.granted))
    }
}

// MARK: - C. Privacy-first opt-out (invariant 4)

@Suite("Analytics consent — opt-out stops collection first")
struct AnalyticsOptOutTests {

    @Test("opt-out denies the facade and empties its queue before the account write leaves")
    @MainActor
    func optOutStopsCollectionBeforeTheNetworkCall() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let client = GatedSettingsClient(echo: false)
        let model = harness.model(client: client)

        let optOut = Task { await model.setAnalyticsConsent(false) }

        let inFlight = await eventually { await client.patchIsHeld }
        #expect(inFlight, "turning analytics off must still write the account setting")
        // The PATCH is suspended on the wire. The device must already be quiet.
        #expect(await harness.facade.applied == [.denied])
        #expect(await harness.facade.queued.isEmpty)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .denied)

        await client.release()
        await optOut.value
        let bodies = await client.patchBodies
        #expect(bodies.count == 1)
        #expect(try isAnalyticsPatch(bodies.first, participates: false))
    }
}

// MARK: - D. Server reconcile on load (invariant 5)

@Suite("Analytics consent — the server decision wins on load")
struct AnalyticsReconcileTests {

    @Test("a server true replaces a local denial, a server false replaces a local grant")
    @MainActor
    func aServerDecisionReplacesTheLocalOne() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let client = MockAPIClient()
        await client.setStub(.success(settingsFixtureAnalyticsOptedIn), for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.load()
        #expect(model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .granted)
        #expect(await harness.facade.applied == [.granted])

        await client.setStub(.success(settingsFixtureAnalyticsOptedOut), for: "/book/me/settings")
        await model.load()
        #expect(!model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .denied)
        #expect(await harness.facade.applied == [.granted, .denied])
    }

    @Test("an absent server value means not opted in")
    @MainActor
    func anAbsentServerValueMeansNotOptedIn() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let client = MockAPIClient()
        await client.setStub(.success(settingsFixtureNestedReading), for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.load()
        #expect(!model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .denied)
        #expect(await harness.facade.applied == [.denied])
    }

    @Test("a failed load changes nothing, and records no decision")
    @MainActor
    func aFailedLoadChangesNothing() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let client = MockAPIClient()
        await client.setStub(.failure(.offline), for: "/book/me/settings")
        let model = harness.model(client: client)

        await model.load()
        #expect(model.analyticsConsentEnabled)
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .granted)
        #expect(await harness.facade.applied.isEmpty)

        // An account with no recorded decision stays undecided (the prompt can still ask).
        let fresh = try ConsentHarness(accountID: "consent-loop-undecided")
        defer { fresh.tearDown() }
        let freshModel = fresh.model(client: client)
        await freshModel.load()
        #expect(fresh.defaults.object(forKey: fresh.consentKey) == nil)
        #expect(await fresh.facade.applied.isEmpty)
    }
}

// MARK: - U. Reading settings decode from settings.reading (W1-BE-PROFILE-PREFS consumer)

@Suite("Reading settings — nested settings.reading consumer")
struct ReadingSettingsConsumerTests {

    @Test("load reads the four native reading keys from settings.reading")
    @MainActor
    func readingSettingsDecodeFromTheNestedReadingBlock() async throws {
        let harness = try ConsentHarness(accountID: "reading-nested")
        defer { harness.tearDown() }
        let prefs = AppPreferences(defaults: harness.defaults)
        prefs.depthVariant = .easy
        prefs.readingTone = .gentle
        prefs.readerFontScale = 1.4
        prefs.audioSpeed = 2.0
        let client = MockAPIClient()
        await client.setStub(.success(settingsFixtureNestedReading), for: "/book/me/settings")
        let model = harness.model(client: client, preferences: prefs)

        await model.load()

        #expect(prefs.depthVariant == .medium)
        #expect(prefs.readingTone == .direct)
        #expect(prefs.readerFontScale == 1.0)
        #expect(prefs.audioSpeed == 1.0)
    }

    @Test("the web client's reading keys, and stray top-level keys, leave local preferences untouched")
    @MainActor
    func webReadingKeysLeaveLocalPreferencesUntouched() async throws {
        for fixture in [settingsFixtureWebReading, settingsFixtureTopLevelReadingKeys] {
            let harness = try ConsentHarness(accountID: "reading-web")
            defer { harness.tearDown() }
            let prefs = AppPreferences(defaults: harness.defaults)
            prefs.depthVariant = .easy
            prefs.readingTone = .gentle
            prefs.readerFontScale = 1.1
            prefs.audioSpeed = 1.25
            let client = MockAPIClient()
            await client.setStub(.success(fixture), for: "/book/me/settings")
            let model = harness.model(client: client, preferences: prefs)

            await model.load()

            #expect(prefs.depthVariant == .easy)
            #expect(prefs.readingTone == .gentle)
            #expect(prefs.readerFontScale == 1.1)
            #expect(prefs.audioSpeed == 1.25)
        }
    }
}

// MARK: - V2-13. Withdrawing AI processing consent

@Suite("AI processing consent — withdraw")
struct AIProcessingConsentWithdrawTests {

    /// The OD-09 key scheme `AIProcessingConsent` writes and the W5 account-erasure
    /// sweep removes by its `account.<namespace>.` prefix. Spelled out so a change to
    /// either side fails here.
    static func aiConsentKey(_ namespace: String) -> String {
        "account.\(namespace).aiProcessingConsent.disclosureVersion"
    }

    @Test("withdrawing writes a non-granting value under the same key, which re-gates exactly like never agreeing")
    func withdrawClearsTheValueNotTheKey() throws {
        let suite = "test.ai.withdraw.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = AIProcessingConsent(suiteName: suite)
        let namespace = "account-v1-withdraw"

        consent.grant(forAccount: namespace)
        #expect(defaults.object(forKey: Self.aiConsentKey(namespace)) as? Int == AIProcessingConsent.disclosureVersion)

        consent.withdraw(forAccount: namespace)

        #expect(!consent.isGranted(forAccount: namespace))
        #expect(
            defaults.object(forKey: Self.aiConsentKey(namespace)) as? Int == 0,
            "the withdraw must clear the value, never delete the key the erasure sweep looks for"
        )
        // Re-gated exactly as before first consent: the gate reads the same as an
        // account that never agreed.
        #expect(consent.isGranted(forAccount: namespace) == consent.isGranted(forAccount: "account-v1-never"))
    }
}
