@testable import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Models
import Networking
@testable import NotificationsFeature
import os
import Persistence
import Testing
@preconcurrency import UserNotifications
@testable import AppFeature

// Fakes and composition helpers for the W5-NOTIFY-PUSH session tests
// (`NotificationSessionCompositionTests`). The production-graph helpers build
// the real account graph through `DefaultSessionScopeFactory`
// (`makeProductionSessionScope`), so the notification members under test are
// the ones `SessionPrivateGraph` composes; only the URL transport is scripted.

// MARK: - Recording transport

/// Every request the scripted transport saw, in order.
final class NotificationRequestRecorder: Sendable {
    private let paths = OSAllocatedUnfairLock(initialState: [String]())

    func record(_ request: URLRequest) {
        paths.withLock { $0.append(request.url?.path ?? "?") }
    }

    var all: [String] { paths.withLock { $0 } }

    func count(containing fragment: String) -> Int {
        all.filter { $0.contains(fragment) }.count
    }
}

/// The deployed unregister route's acknowledgement (`me/devices/unregister/route.ts:27`).
let deployedUnregisterAcknowledgement = Data(#"{"unregistered":true}"#.utf8)

/// A deployed-shaped 500 (`_lib/http.ts` `bookErr`).
let deployedServerError = Data(#"{"error":{"code":"internal_error","message":"Internal error","requestId":"req-500"}}"#.utf8)

/// A signed-in `SessionManager` for `subject`, restored from local evidence
/// (no network), as `SessionIndicatorTests` builds one.
@MainActor
func makeNotificationTestSession(subject: String) async throws -> SessionManager {
    let store = InMemoryTokenStore(tokens: makeStackTokens(subject: subject, marker: "notify-\(subject)"))
    let cognito = OfflineCognitoSessionClient(
        localUser: CognitoUserSnapshot(userId: subject, username: "reader", email: nil)
    )
    let session = SessionManager(authService: AuthService(
        config: makeStackConfig(host: "auth.chapterflow.test").value,
        tokenStore: store,
        sessionClient: cognito
    ))
    await session.restoreSession()
    let identity = try makeStackIdentity(subject)
    try #require(session.authState == .signedIn(identity))
    return session
}

/// The production account graph for `subject` over a transport that records
/// every request and answers the device-unregister route with `unregisterStatus`.
@MainActor
func makeRecordedProductionScope(
    subject: String,
    unregisterStatus: Int = 200
) async throws -> (SessionScope, NotificationRequestRecorder) {
    let recorder = NotificationRequestRecorder()
    let host = makeStackHost()
    let urlSession = ScriptedStackURLProtocol.session(host: host) { request in
        recorder.record(request)
        if request.url?.path.hasSuffix("/book/me/devices/unregister") == true {
            return ScriptedHTTPReply(
                status: unregisterStatus,
                body: unregisterStatus == 200 ? deployedUnregisterAcknowledgement : deployedServerError
            )
        }
        return ScriptedHTTPReply(status: 500, body: deployedServerError)
    }
    let session = try await makeNotificationTestSession(subject: subject)
    let scope = try await makeProductionSessionScope(
        session: session,
        identity: try makeStackIdentity(subject),
        host: host,
        urlSession: urlSession
    )
    return (scope, recorder)
}

// MARK: - The production graph's APNs storage

/// The production graph's APNs manager stores under `UserDefaults.standard`,
/// namespaced by the account (`APNSRegistrationManager.init`). These helpers
/// read and write exactly those keys and clean them up.
@MainActor
enum ProductionAPNsStore {
    static func tokenKey(_ namespace: String) -> String {
        "com.chapterflow.apns.v2.\(namespace).last-token"
    }

    /// Seeds an acknowledged registration, as a registration the backend
    /// answered on an earlier launch leaves it.
    static func seedAcknowledgedToken(_ token: String, namespace: String) {
        UserDefaults.standard.set(token, forKey: tokenKey(namespace))
    }

    /// The removal claim the account's namespace holds, read through a manager
    /// that is never started (so it sends nothing).
    static func removalClaim(namespace: String) -> String? {
        APNSRegistrationManager(
            authorizer: DeniedTestAuthorizer(),
            repository: FakeDeviceRegistrationRepository(),
            storageNamespace: namespace
        ).retainedRemovalClaim?.apnsToken
    }

    static func clear(namespace: String) {
        for suffix in ["last-token", "pending-registration", "pending-removal"] {
            UserDefaults.standard.removeObject(forKey: "com.chapterflow.apns.v2.\(namespace).\(suffix)")
        }
    }
}

struct DeniedTestAuthorizer: NotificationAuthorizerProtocol {
    func currentStatus() async -> NotificationPermissionStatus { .denied }
    func requestAuthorization() async -> NotificationAuthorizationOutcome { .denied }
    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}

// MARK: - The local-reminder owner, composed with fakes

/// A production ``NotificationSnoozeResponder`` over its own center and
/// defaults: a test answers a tap through it the way `PushRoutingBridge` does.
@MainActor
func makeTestSnoozeResponder(
    center: SpyNotificationCenter = SpyNotificationCenter(),
    now: Date = NotificationOwnerHarness.morning(),
    defaults: UserDefaults = UserDefaults(suiteName: "cf-notify-snooze-\(UUID().uuidString)")!
) -> NotificationSnoozeResponder {
    NotificationSnoozeResponder(center: center, clock: FixedNotificationClock(now: now), defaults: defaults)
}

/// Records whether `APNSRegistrationManager` attempted an unregister: every
/// attempt reaches the repository, refused by a closed permit or not.
final class RecordingDeviceRegistrationRepository: DeviceRegistrationRepository, Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: [String]())

    var unregisterAttempts: [String] { calls.withLock { $0 } }

    func register(apnsToken: String) async throws {}

    func unregister(apnsToken: String) async throws {
        calls.withLock { $0.append(apnsToken) }
    }
}

/// A trigger the test fires (the foreground notification, a commitment change).
@MainActor
final class ManualTrigger {
    private var continuations: [AsyncStream<Void>.Continuation] = []

    func stream() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        continuations.append(continuation)
        return stream
    }

    func fire() {
        continuations.forEach { $0.yield() }
    }
}

/// Every badge write, in order.
actor SessionBadgeRecorder: NotificationBadgeSink {
    private(set) var writes: [Int] = []
    func setBadgeCount(_ count: Int) async { writes.append(count) }
}

/// The owner's inputs, scripted per test.
final class ScriptedReminderSources: Sendable {
    private struct State {
        var streak: Result<EngagementRead<StreakState>, AppError> = .failure(.offline)
        var cards: Result<[FsrsCard], AppError> = .success([])
        var commitments: Result<[Commitment], AppError> = .success([])
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A streak the server answered at `answeredAt`.
    func setStreak(current: Int, lastActivityDate: String?, answeredAt: Date) {
        let value = StreakState(
            currentStreak: current, longestStreak: current, streakShieldsHeld: 0,
            lastActivityDate: lastActivityDate, streakHistory: nil
        )
        state.withLock { $0.streak = .success(EngagementRead(value: value, fetchedAt: answeredAt, isFromCache: false)) }
    }

    func failStreak() { state.withLock { $0.streak = .failure(.offline) } }

    /// A copy of an earlier answer, as `readStreak` returns when the refresh failed.
    func setCachedStreak(current: Int, lastActivityDate: String?, storedAt: Date) {
        let value = StreakState(
            currentStreak: current, longestStreak: current, streakShieldsHeld: 0,
            lastActivityDate: lastActivityDate, streakHistory: nil
        )
        state.withLock { $0.streak = .success(EngagementRead(value: value, fetchedAt: storedAt, isFromCache: true)) }
    }
    func setCommitments(_ value: Result<[Commitment], AppError>) { state.withLock { $0.commitments = value } }
    func setCards(_ value: Result<[FsrsCard], AppError>) { state.withLock { $0.cards = value } }

    var sources: SessionReminderSources {
        SessionReminderSources(
            streak: { [state] in try state.withLock { $0.streak }.get() },
            reviewCards: { [state] in try state.withLock { $0.cards }.get() },
            commitments: { [state] in try state.withLock { $0.commitments }.get() }
        )
    }
}

/// One account's notification owner built exactly as `SessionNotifications.make`
/// builds it, with every outside dependency faked.
@MainActor
struct NotificationOwnerHarness {
    let owner: SessionNotifications
    let center: SpyNotificationCenter
    let badge: SessionBadgeRecorder
    let snooze: NotificationSnoozeResponder
    let devices: RecordingDeviceRegistrationRepository
    let foreground: ManualTrigger
    let background: ManualTrigger
    let commitmentsChanged: ManualTrigger
    let preferences: FakeNotificationPreferencesRepository
    let inbox: FakeNotificationInboxRepository
    let sources: ScriptedReminderSources
    let now: Date
    private let apnsDefaults: UserDefaults
    private let apnsNamespace: String

    init(
        preferences prefs: NotificationPreferences,
        authorized: Bool = true,
        snooze: NotificationSnoozeResponder? = nil,
        now: Date = NotificationOwnerHarness.morning()
    ) {
        let suite = "cf-notify-owner-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let center = SpyNotificationCenter(authorized: authorized)
        let badge = SessionBadgeRecorder()
        let foreground = ManualTrigger()
        let background = ManualTrigger()
        let commitmentsChanged = ManualTrigger()
        let snooze = snooze ?? makeTestSnoozeResponder(center: center, now: now)
        let devices = RecordingDeviceRegistrationRepository()
        let preferences = FakeNotificationPreferencesRepository(preferences: prefs)
        let inbox = FakeNotificationInboxRepository(unreadCount: 0)
        let sources = ScriptedReminderSources()
        self.center = center
        self.badge = badge
        self.snooze = snooze
        self.devices = devices
        self.foreground = foreground
        self.background = background
        self.commitmentsChanged = commitmentsChanged
        self.preferences = preferences
        self.inbox = inbox
        self.sources = sources
        self.now = now
        apnsDefaults = defaults
        apnsNamespace = "owner-\(suite)"
        owner = SessionNotifications(
            apnsManager: APNSRegistrationManager(
                authorizer: DeniedTestAuthorizer(),
                repository: devices,
                storageNamespace: "owner-\(suite)",
                defaults: defaults
            ),
            settingsModel: NotificationSettingsModel(
                repository: preferences,
                authorizer: DeniedTestAuthorizer(),
                pendingStore: KeyValueStore(defaults: defaults, keyPrefix: "account.owner.")
            ),
            inboxModel: NotificationInboxModel(repository: inbox, badgeSink: badge),
            sources: sources.sources,
            environment: SessionNotificationEnvironment(
                center: center,
                clock: FixedNotificationClock(now: now),
                badge: badge,
                triggers: SessionNotificationTriggers(
                    foreground: { foreground.stream() },
                    background: { background.stream() },
                    commitmentsChanged: { commitmentsChanged.stream() }
                ),
                snooze: snooze
            ),
            account: "owner-\(suite)"
        )
    }

    /// Today at 10:00 local: tonight's 20:00 streak warning is still ahead.
    static func morning() -> Date {
        Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: Date()) ?? Date()
    }

    /// `yyyy-MM-dd` for `date` in the device's zone, the server's day key.
    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func commitment(_ id: String, followUp: Date) -> Commitment {
        Commitment(
            id: id, bookId: "book-a", chapterId: "ch-1", ifStatement: "I pour my coffee",
            thenStatement: "I read one page", followUpDate: followUp, status: .active,
            outcome: nil, reflection: nil, createdAt: followUp.addingTimeInterval(-3 * 86_400)
        )
    }

    /// Seeds the token a registration the backend acknowledged on an earlier
    /// launch leaves in this account's APNs store.
    func seedAcknowledgedToken(_ token: String) {
        apnsDefaults.set(token, forKey: ProductionAPNsStore.tokenKey(apnsNamespace))
    }

    /// The removal claim this account's APNs store holds.
    var removalClaim: String? {
        APNSRegistrationManager(
            authorizer: DeniedTestAuthorizer(), repository: FakeDeviceRegistrationRepository(),
            storageNamespace: apnsNamespace, defaults: apnsDefaults
        ).retainedRemovalClaim?.apnsToken
    }

    /// Seeds a request as if an earlier pass (or a retired path) had added it.
    func seedPending(_ identifier: String) async throws {
        try await center.addRequest(UNNotificationRequest(
            identifier: identifier, content: UNMutableNotificationContent(), trigger: nil
        ))
    }
}

// MARK: - The live sources' wire

/// Answers `GET /book/me/reviews` with raw bytes and records each request's
/// path and query, so a test sees which deck the live source asks for.
final class ReviewDeckWireClient: APIClientProtocol, Sendable {
    private let body: Data
    private let requests = OSAllocatedUnfairLock(initialState: [String]())

    init(body: Data) { self.body = body }

    /// `path?query` of every request, in order.
    var sent: [String] { requests.withLock { $0 } }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let query = endpoint.query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        requests.withLock { $0.append(endpoint.path + (query.isEmpty ? "" : "?" + query)) }
        guard endpoint.path == "/book/me/reviews" else { throw AppError.notFound }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}
