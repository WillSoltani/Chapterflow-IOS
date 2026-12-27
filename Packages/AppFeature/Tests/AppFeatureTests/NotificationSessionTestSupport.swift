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
        var dueReviews: Int? = 0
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
    /// The server's due-now total; `nil`: the read failed.
    func setDueReviews(_ value: Int?) { state.withLock { $0.dueReviews = value } }

    var sources: SessionReminderSources {
        SessionReminderSources(
            streak: { [state] in try state.withLock { $0.streak }.get() },
            dueReviews: { [state] in state.withLock { $0.dueReviews } },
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
    let presentation: NotificationPresentationGate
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
        authorized: Bool = true, authorizer: any NotificationAuthorizerProtocol = DeniedTestAuthorizer(),
        snooze: NotificationSnoozeResponder? = nil,
        presentation: NotificationPresentationGate? = nil,
        now: Date = NotificationOwnerHarness.morning(),
        settingsRepository: (any NotificationPreferencesRepository)? = nil,
        reminderSources: SessionReminderSources? = nil
    ) {
        let suite = "cf-notify-owner-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let center = SpyNotificationCenter(authorized: authorized)
        let badge = SessionBadgeRecorder()
        let foreground = ManualTrigger()
        let background = ManualTrigger()
        let commitmentsChanged = ManualTrigger()
        let snooze = snooze ?? makeTestSnoozeResponder(center: center, now: now)
        let presentation = presentation ?? NotificationPresentationGate()
        let devices = RecordingDeviceRegistrationRepository()
        let preferences = FakeNotificationPreferencesRepository(preferences: prefs)
        let inbox = FakeNotificationInboxRepository(unreadCount: 0)
        let sources = ScriptedReminderSources()
        self.center = center
        self.badge = badge
        self.snooze = snooze
        self.presentation = presentation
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
                authorizer: authorizer,
                repository: devices,
                storageNamespace: "owner-\(suite)",
                defaults: defaults
            ),
            settingsModel: NotificationSettingsModel(
                repository: settingsRepository ?? preferences,
                authorizer: authorizer,
                pendingStore: KeyValueStore(defaults: defaults, keyPrefix: "account.owner.")
            ),
            inboxModel: NotificationInboxModel(repository: inbox, badgeSink: badge),
            sources: reminderSources ?? sources.sources,
            environment: SessionNotificationEnvironment(
                center: center,
                clock: FixedNotificationClock(now: now),
                badge: badge,
                triggers: SessionNotificationTriggers(
                    foreground: { foreground.stream() },
                    background: { background.stream() },
                    commitmentsChanged: { commitmentsChanged.stream() }
                ),
                snooze: snooze,
                presentation: presentation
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

    /// Seeds the center as an older build left it (V5-29 (2)), before activation.
    func seedPending(_ identifiers: [String]) async throws {
        for identifier in identifiers { try await seedPending(identifier) }
    }
}

// MARK: - V5-29 doubles (SessionNotificationsHonestyTests)

/// A settings GET that ignores cancellation and never answers until ``answer(with:)``.
final class NeverAnsweringPreferencesRepository: NotificationPreferencesRepository, Sendable {
    private let state = OSAllocatedUnfairLock(
        initialState: (fetches: 0, waiting: [CheckedContinuation<NotificationPreferences, Never>](), answer: NotificationPreferences?.none)
    )
    var fetches: Int { state.withLock { $0.fetches } }

    func fetchPreferences() async throws -> NotificationPreferences {
        await withCheckedContinuation { continuation in
            let answer = state.withLock { held -> NotificationPreferences? in
                held.fetches += 1
                if held.answer == nil { held.waiting.append(continuation) }
                return held.answer
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }
    func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        patch.applied(to: NotificationPreferences())
    }

    /// Answers the waiting GETs, late, and every later one at once.
    func answer(with preferences: NotificationPreferences) {
        let waiting = state.withLock { held in
            defer { held.waiting = [] }
            held.answer = preferences
            return held.waiting
        }
        waiting.forEach { $0.resume(returning: preferences) }
    }
}

/// A streak source that swallows cancellation, as `try?` does. Disarmed: today's
/// answer, last read yesterday. Armed: waits for its task's cancellation, drops
/// the error and answers that the server confirms a reading today.
final class SwallowingStreakSource: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (armed: false, returnedAfterCancel: 0))
    private let now: Date
    init(now: Date) { self.now = now }
    func arm() { state.withLock { $0.armed = true } }
    var returnedAfterCancel: Int { state.withLock { $0.returnedAfterCancel } }

    var read: @Sendable () async throws -> EngagementRead<StreakState> {
        { [state, now] in
            guard state.withLock({ $0.armed }) else {
                return Self.streak(lastActivity: now.addingTimeInterval(-86_400), now: now)
            }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            state.withLock { $0.returnedAfterCancel += 1 }
            return Self.streak(lastActivity: now, now: now)
        }
    }

    private static func streak(lastActivity: Date, now: Date) -> EngagementRead<StreakState> {
        let value = StreakState(
            currentStreak: 4, longestStreak: 4, streakShieldsHeld: 0,
            lastActivityDate: lastActivity.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()), streakHistory: nil
        )
        return EngagementRead(value: value, fetchedAt: now, isFromCache: false)
    }
}

// MARK: - The live sources' wire

/// Answers the deployed engagement routes the live reminder sources read, with
/// `DeployedEngagementWire` bodies, and records each request's `path?query`, so a
/// test sees whether a read reached the server or was served from a cache.
final class RecordingEngagementClient: APIClientProtocol, Sendable {
    private let streak: Data
    private let dueCards: Int
    private let requests = OSAllocatedUnfairLock(initialState: [String]())

    init(streak: Data, dueCards: Int) {
        self.streak = streak
        self.dueCards = dueCards
    }

    /// `path?query` of every request, in order.
    var sent: [String] { requests.withLock { $0 } }

    func count(_ request: String) -> Int { sent.filter { $0 == request }.count }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let query = endpoint.query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        requests.withLock { $0.append(endpoint.path + (query.isEmpty ? "" : "?" + query)) }
        switch endpoint.path {
        case "/book/me/streak": return try JSONCoding.decoder.decode(T.self, from: streak)
        case "/book/me/reviews": return try JSONCoding.decoder.decode(T.self, from: DeployedEngagementWire.reviewStats(dueCards: dueCards))
        default: throw AppError.notFound
        }
    }
}

// MARK: - Live sources, system triggers and the UIKit-only hops (composition tests, continued)

extension NotificationSessionCompositionTests {

    @Test("a session whose preferences never loaded still answers a cold-launch Snooze, moving nothing")
    func coldLaunchSnoozeWithUnknownPreferences() async throws {
        let defaults = try #require(UserDefaults(suiteName: "cf-notify-snooze-\(UUID().uuidString)"))
        let center = SpyNotificationCenter()
        let harness = NotificationOwnerHarness(
            preferences: NotificationPreferences(quietHoursEnabled: true, quietHoursStart: "19:00", quietHoursEnd: "21:30"),
            snooze: makeTestSnoozeResponder(center: center, defaults: defaults)
        )
        harness.preferences.fetchError = .offline
        harness.owner.activate()
        await harness.owner.waitUntilIdle()
        #expect(harness.owner.settingsModel.preferences == nil)

        // The process ends with the session live; the tap relaunches it in the
        // background with no session running.
        let relaunched = makeTestSnoozeResponder(center: center, defaults: defaults)
        #expect(relaunched.canRespond, "a live session whose preferences are unknown left no record: the tap is dropped")
        let outcome = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: UNMutableNotificationContent(),
            requestIdentifier: "apns-10", route: nil, responder: relaunched
        )
        #expect(outcome == .snoozed)
        let copy = try #require(center.addedRequests.first { $0.identifier == "cf.local.snooze.apns-10" })
        let trigger = try #require(copy.trigger as? UNCalendarNotificationTrigger)
        let fires = try #require(Calendar.current.date(from: trigger.dateComponents))
        // Unknown quiet hours move nothing: the policy's own time (20:00 at 10:00),
        // not the end of a window the device never learned.
        #expect(fires == NotificationCoordinator.snoozeFireDate(from: harness.now))
        await harness.owner.invalidate()
    }

    @Test("each pass re-reads the streak and the due total from the server, never the repository's cache")
    func liveSourcesBypassTheEngagementCache() async throws {
        // Deployed me/streak/route.ts:29-43 and me/reviews/route.ts:27-31
        // (`DeployedEngagementWire`): today's reading is confirmed, 3 cards due.
        // Every streak GET carries the current zone (`Endpoint.getStreak`, W5-SYNC-RESILIENCE),
        // so the zone is pinned and the exact request counted, whatever the host's zone.
        let streakRequest = "/book/me/streak?timezone=America/Toronto"
        try await ReadingDayZone.$override.withValue(TimeZone(identifier: "America/Toronto")) {
            let today = NotificationOwnerHarness.dayKey(Date())
            let client = RecordingEngagementClient(
                streak: DeployedEngagementWire.streak(current: 4, lastActiveDate: today), dueCards: 3
            )
            let engagement = EngagementRepository(apiClient: client)
            // The streak screen and the dashboard read first and fill the cache.
            _ = try await engagement.readStreak()
            _ = await engagement.fetchDueReviewTotal()
            #expect(client.sent == [streakRequest, "/book/me/reviews?mode=stats"])

            let live = SessionReminderSources.live(engagement: engagement, commitments: CommitmentRepository(apiClient: client))
            let streak = try await live.streak()
            let due = await live.dueReviews()

            #expect(client.count(streakRequest) == 2, "the pass took the streak from the cache")
            #expect(!streak.isFromCache)
            #expect(ConfirmedStreak(streak, now: Date())?.readToday == true, "a cached read can never confirm a reading")
            #expect(client.count("/book/me/reviews?mode=stats") == 2, "the pass took the due total from the cache")
            #expect(due == 3)
        }
    }

    @Test("the system triggers relay the app's foreground, background and commitment notifications")
    func systemTriggersRelayTheirNotifications() async throws {
        let center = NotificationCenter()
        let triggers = SessionNotificationTriggers.posted(on: center)
        // Each stream is opened only for its own name's posts, so a stream that
        // listened to another name cannot be satisfied by that name's posts.
        let streams: [(Notification.Name, @MainActor @Sendable () -> AsyncStream<Void>)] = [
            (SessionNotificationTriggers.foregroundName, triggers.foreground),
            (SessionNotificationTriggers.backgroundName, triggers.background),
            (CommitmentRepository.didChangeNotification, triggers.commitmentsChanged),
        ]
        #expect(SessionNotificationTriggers.foregroundName.rawValue == "UIApplicationWillEnterForegroundNotification")
        #expect(SessionNotificationTriggers.backgroundName.rawValue == "UIApplicationDidEnterBackgroundNotification")
        for (name, open) in streams {
            let stream = open()
            let heard = OSAllocatedUnfairLock(initialState: false)
            let listener = Task { @MainActor in
                for await _ in stream {
                    heard.withLock { $0 = true }
                    break
                }
            }
            // Post until the relay's observer is attached and hears one (bounded: 5 s).
            var relayed = false
            for _ in 0..<1_000 where !relayed {
                center.post(name: name, object: nil)
                try? await Task.sleep(for: .milliseconds(5))
                relayed = heard.withLock { $0 }
            }
            listener.cancel()
            #expect(relayed, "\(name.rawValue) was not relayed")
        }
    }

    @Test("AppDelegate hands its completion to the bridge instead of calling it first")
    func appDelegateCompletionWaitsForTheBridge() throws {
        let source = try QuickActionSources.text(atSourcePath: "AppDelegate.swift")
        let body = try #require(source.components(separatedBy: "didReceive response: UNNotificationResponse").last)
        let method = try #require(body.components(separatedBy: "\n    }\n").first)
        let respond = try #require(method.range(of: "await PushRoutingBridge.shared.respond(to: response)"),
                                   "the delegate does not wait for the bridge")
        let completion = try #require(method.range(of: "completionHandler()"), "the completion is never called")
        #expect(respond.upperBound <= completion.lowerBound, "the completion is called before the snooze add settles")
        #expect(method.components(separatedBy: "completionHandler()").count == 2, "the completion is called twice")
    }

    @Test("AppDelegate asks the presentation gate before showing a foreground notification")
    func appDelegateWillPresentAsksTheGate() throws {
        let source = try QuickActionSources.text(atSourcePath: "AppDelegate.swift")
        let body = try #require(source.components(separatedBy: "willPresent notification: UNNotification").last)
        let method = try #require(body.components(separatedBy: "\n    }\n").first)
        let ask = try #require(method.range(of: "await NotificationPresentationGate.shared.shouldPresent(identifier)"),
                               "the delegate shows every notification without asking")
        let completion = try #require(method.range(of: "completionHandler(show ? [.banner, .badge, .sound] : [])"))
        #expect(ask.upperBound <= completion.lowerBound)
        #expect(method.components(separatedBy: "completionHandler(").count == 2, "the completion is called twice")
    }

    /// The UIKit-only hops of Snooze and foreground presentation, which host
    /// tests cannot run: the bridge hands Snooze to the device's shared
    /// responder, and the iOS environment installs the session on that same
    /// shared responder and on the gate AppDelegate asks.
    @Test("the bridge and the iOS session environment use the same shared Snooze responder and presentation gate")
    func uikitHopsShareTheDeviceResponders() throws {
        let bridge = try QuickActionSources.text(
            atRepositoryPath: "Packages/NotificationsFeature/Sources/NotificationsFeature/PushNotificationHandler.swift"
        )
        let handle = try #require(bridge.components(separatedBy: "private func handle(_ response: UNNotificationResponse)").last)
        let dispatch = try #require(handle.components(separatedBy: "\n    }\n").first)
        #expect(dispatch.contains("await PushResponseDispatch.respond("), "the bridge does not dispatch through the responder")
        #expect(dispatch.contains("responder: .shared"), "the bridge does not hand Snooze to the shared responder")

        let environment = try QuickActionSources.text(atSourcePath: "SessionNotifications.swift")
        let live = try #require(environment.components(separatedBy: "static var live: SessionNotificationEnvironment").last)
        let iOS = try #require(live.components(separatedBy: "#else").first)
        #expect(iOS.contains("#if os(iOS)"))
        #expect(iOS.contains("snooze: .shared"), "the iOS session installs Snooze on a responder the bridge never asks")
        #expect(iOS.contains("presentation: .shared"), "the iOS session installs on a gate AppDelegate never asks")
    }

    @Test("the content extension draws the push's own userInfo")
    func contentExtensionPassesThePushUserInfo() throws {
        let source = try QuickActionSources.text(atRepositoryPath: "NotificationContent/NotificationViewController.swift")
        #expect(source.contains("userInfo: content.userInfo"), "the extension draws something other than the push it got")
    }
}
