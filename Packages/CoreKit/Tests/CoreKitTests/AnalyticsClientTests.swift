import Testing
import Foundation
@testable import CoreKit

/// Records every payload the client hands off, and can be told to fail.
actor SpyTransport: AnalyticsTransport {
    private(set) var sent: [(path: String, payload: Data)] = []
    var failure: Error?

    init(failure: Error? = nil) { self.failure = failure }

    func send(path: String, payload: Data) async throws {
        if let failure { throw failure }
        sent.append((path, payload))
    }

    var count: Int { sent.count }
    var isEmpty: Bool { sent.isEmpty }

    /// The signal name each request carried, in send order (CL-067: one
    /// single-object request per event, its name under `event`; a request
    /// without one appears as `""`).
    var eventNames: [String] {
        sent.map { request in
            let object = try? JSONSerialization.jsonObject(with: request.payload) as? [String: Any]
            return object?["event"] as? String ?? ""
        }
    }

    /// Whether every request is one JSON object carrying exactly one event
    /// (no `events` batch array).
    var everyRequestCarriesOneEvent: Bool {
        sent.allSatisfy { request in
            guard let object = try? JSONSerialization.jsonObject(with: request.payload) as? [String: Any]
            else { return false }
            return object["events"] == nil && object["event"] is String
        }
    }
}

@Suite("AnalyticsClient")
struct AnalyticsClientTests {
    private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    @Test("events are buffered and flushed once the batch is full")
    func batching() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 3, now: fixedNow)

        await client.record(.appOpen)
        await client.record(.signIn(method: "cognito"))
        #expect(await spy.isEmpty)          // not full yet
        #expect(await client.bufferedCount == 2)

        await client.record(.bookStarted(bookId: "b1"))  // hits batchSize → flush
        // CL-067: the flush delivers the three buffered events as three
        // single-object requests (the deployed routes accept no batch).
        #expect(await spy.count == 3)
        #expect(await client.bufferedCount == 0)
        #expect(await spy.eventNames == ["app_open", "sign_in", "book_started"])
        #expect(await spy.everyRequestCarriesOneEvent)
        // Every request goes to the route the mapping chose: the beacon. No
        // native signal is a reader-funnel `track` event.
        #expect(await spy.sent.allSatisfy { $0.path == DefaultAnalyticsClient.Path.beacon })
        #expect(DefaultAnalyticsClient.Path.beacon == "/book/me/analytics/beacon")
    }

    @Test("explicit flush delivers a partial batch, and is a no-op when empty")
    func explicitFlush() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 100, now: fixedNow)

        await client.flush()                   // nothing buffered → no send
        #expect(await spy.isEmpty)

        await client.record(.paywallViewed(source: "home"))
        await client.record(.purchase(productId: "annual"))
        await client.flush()
        // The partial batch of two leaves as two single-event requests.
        #expect(await spy.count == 2)
        #expect(await spy.eventNames == ["paywall_viewed", "purchase"])
    }

    @Test("a failing transport never throws and retains the batch")
    func nonThrowingOnFailure() async {
        let spy = SpyTransport(failure: AppError.offline)
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 1, now: fixedNow)

        // record() auto-flushes at batchSize 1; must not throw despite failure.
        await client.record(.appOpen)
        await client.flush()
        await client.deliverBeacon(name: "app_will_terminate", properties: [:])

        #expect(await spy.isEmpty)          // failing transport recorded nothing
        #expect(await client.bufferedCount == 1) // retained for a later delivery attempt
    }

    @Test("beacons post immediately to the beacon path")
    func beaconDelivery() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, now: fixedNow)

        // CL-067: the production beacon (AppRootView's `app_background`); an
        // unregistered name has no deployed request and is never sent.
        await client.deliverBeacon(
            name: "app_background",
            properties: [:]
        )
        #expect(await spy.count == 1)
        #expect(await spy.sent.last?.path == DefaultAnalyticsClient.Path.beacon)
        let payload = await spy.sent.last?.payload
        let object = try? JSONSerialization.jsonObject(with: payload!) as? [String: Any]
        #expect(object?["event"] as? String == "app_background")
        #expect(object?["type"] as? String == "session_context")
        #expect(object?["name"] == nil)
        #expect(object?["id"] == nil)
    }

    @Test("opting out discards buffered events and drops new ones")
    func optOut() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 100, now: fixedNow)

        await client.record(.appOpen)
        await client.setOptedOut(true)
        #expect(await client.bufferedCount == 0)   // buffer cleared on opt-out

        await client.record(.signIn(method: "cognito"))
        await client.deliverBeacon(name: "app_background", properties: [:])
        await client.flush()
        #expect(await spy.isEmpty)              // nothing sent while opted out
    }

    @Test("the fire-and-forget track API eventually delivers")
    func fireAndForgetTrack() async throws {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 1, now: fixedNow)

        client.track(.appOpen)   // sync, non-throwing

        // Poll briefly for the detached task to enqueue + flush.
        var delivered = false
        for _ in 0..<50 where !delivered {
            if await spy.count == 1 { delivered = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(delivered)
    }

    @Test("overlapping flushes serialize and cannot consume an unsent tail")
    func overlappingFlushesPreserveTail() async {
        let transport = BlockingFirstAnalyticsTransport()
        let client = DefaultAnalyticsClient(
            transport: transport,
            consent: .granted,
            batchSize: 100,
            now: fixedNow
        )

        await client.record(.appOpen)
        let firstFlush = Task { await client.flush() }
        await transport.waitUntilFirstSendStarts()

        await client.record(.signIn(method: "cognito"))
        let overlappingFlush = Task { await client.flush() }
        while !(await client.hasPendingFlushForTest) {
            await Task.yield()
        }

        await transport.releaseFirstSend()
        await firstFlush.value
        await overlappingFlush.value

        #expect(await transport.batchSizes == [1, 1])
        #expect(await client.bufferedCount == 0)
    }

    @Test("an old flush cannot remove an event recorded after opt-out and re-opt-in")
    func oldFlushCannotRemoveReoptedTail() async {
        let transport = BlockingFirstAnalyticsTransport()
        let client = DefaultAnalyticsClient(
            transport: transport,
            consent: .granted,
            batchSize: 100,
            now: fixedNow
        )

        await client.record(.appOpen)
        let oldFlush = Task { await client.flush() }
        await transport.waitUntilFirstSendStarts()

        await client.setOptedOut(true)
        await client.setOptedOut(false)
        await client.record(.signIn(method: "new-session"))

        await transport.releaseFirstSend()
        await oldFlush.value
        #expect(await client.bufferedCount == 1)

        await client.flush()
        #expect(await transport.batchSizes == [1, 1])
        #expect(await client.bufferedCount == 0)
    }

    /// Opting out does not invalidate the session's work permit, so the only
    /// thing that stops a flush already past its snapshot is the consent
    /// re-check before each request in `deliver` (its doc comment claims it).
    @Test("an opt-out during a flush stops it before the next request")
    func anOptOutMidFlushStopsTheNextSend() async {
        let transport = BlockingFirstAnalyticsTransport()
        let client = DefaultAnalyticsClient(
            transport: transport,
            consent: .granted,
            batchSize: 100,
            now: fixedNow
        )

        await client.record(.appOpen)
        await client.record(.signIn(method: "cognito"))
        let flush = Task { await client.flush() }
        // The flush has taken its two-event snapshot and is inside the first send.
        await transport.waitUntilFirstSendStarts()

        await client.setConsent(.denied)
        await transport.releaseFirstSend()
        await flush.value

        #expect(await transport.batchSizes == [1], "the queued second event was sent after the opt-out")
        await client.flush()
        #expect(await transport.batchSizes == [1], "a later flush sent an event queued before the opt-out")
        #expect(await client.bufferedCount == 0)
    }

    @Test("NoopAnalyticsClient does nothing and never throws")
    func noop() async {
        let client = NoopAnalyticsClient()
        client.track(.appOpen)
        client.beacon("x")
        await client.flush()
    }
}

private actor BlockingFirstAnalyticsTransport: AnalyticsTransport {
    private(set) var batchSizes: [Int] = []
    private var firstSendStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstSendRelease: CheckedContinuation<Void, Never>?
    private var isFirstSendReleased = false

    func send(path: String, payload: Data) async throws {
        // Events carried by this request: one single-object event (CL-067),
        // or the length of a retired `events` batch array.
        let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
        let count = (object?["events"] as? [Any])?.count ?? (object?["event"] is String ? 1 : 0)
        batchSizes.append(count)

        guard batchSizes.count == 1 else { return }
        firstSendStarted = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
        if !isFirstSendReleased {
            await withCheckedContinuation { continuation in
                firstSendRelease = continuation
            }
        }
    }

    func waitUntilFirstSendStarts() async {
        if firstSendStarted { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstSend() {
        isFirstSendReleased = true
        firstSendRelease?.resume()
        firstSendRelease = nil
    }
}

// MARK: - AnalyticsEvent tests

@Suite("AnalyticsEvent")
struct AnalyticsEventTests {

    @Test("reviewCompleted has correct name and reviewed property")
    func reviewCompletedEvent() {
        let event = AnalyticsEvent.reviewCompleted(reviewed: 7)
        #expect(event.name == "review_completed")
        #expect(event.properties["reviewed"] == "7")
        #expect(event.properties.count == 1)
    }

    @Test("share has correct name and cardType property")
    func shareEvent() {
        let event = AnalyticsEvent.share(cardType: "streak")
        #expect(event.name == "share")
        #expect(event.properties["cardType"] == "streak")
        #expect(event.properties.count == 1)
    }

    @Test("reviewCompleted encodes through the client")
    func reviewCompletedEncodes() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 1,
                                            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        await client.record(.reviewCompleted(reviewed: 3))
        #expect(await spy.count == 1)
        let data = await spy.sent.last?.payload
        let json = try? JSONSerialization.jsonObject(with: data!) as? [String: Any]
        // CL-067: one object, the signal's name under `event`, its field beside it.
        #expect(json?["events"] == nil)
        #expect(json?["event"] as? String == "review_completed")
        #expect(json?["reviewed"] as? String == "3")
    }

    @Test("share encodes through the client")
    func shareEncodes() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy,
            consent: .granted, batchSize: 1,
                                            now: { Date(timeIntervalSince1970: 1_700_000_000) })
        await client.record(.share(cardType: "badge"))
        #expect(await spy.count == 1)
        let data = await spy.sent.last?.payload
        let json = try? JSONSerialization.jsonObject(with: data!) as? [String: Any]
        #expect(json?["events"] == nil)
        #expect(json?["event"] as? String == "share")
        #expect(json?["cardType"] as? String == "badge")
    }
}

// MARK: - Recorded consent (OD-15's one prompt)

@Suite("UserDefaultsAnalyticsConsentStore recorded decision")
struct UserDefaultsAnalyticsConsentStoreTests {
    private let account = "account-v1-" + String(repeating: "c", count: 64)
    private let key = "com.chapterflow.privacy.analyticsConsent."

    @Test("nothing stored reads as never asked, and still collects nothing")
    func nothingStoredIsNeverAsked() throws {
        let defaults = try #require(UserDefaults(suiteName: "RecordedConsent-\(UUID().uuidString)"))
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        #expect(store.recordedConsent(forAccount: account) == nil)
        #expect(store.consent(forAccount: account) == .denied)
    }

    /// Unknown is not "never asked": a value this build cannot read is still a
    /// decision the account recorded, so the one-time prompt must not ask
    /// again, and it collects nothing.
    @Test("an unreadable stored value is a recorded denial, not never asked", arguments: Unreadable.allCases)
    func anUnreadableValueIsARecordedDenial(_ stored: Unreadable) throws {
        let defaults = try #require(UserDefaults(suiteName: "RecordedConsent-\(UUID().uuidString)"))
        defaults.set(stored.value, forKey: key + account)
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        #expect(store.recordedConsent(forAccount: account) == .denied, "\(stored)")
        #expect(store.consent(forAccount: account) == .denied, "\(stored)")
    }

    /// Values a later or corrupted build could leave under the key.
    enum Unreadable: CaseIterable, Sendable {
        case unknownRawValue, number, flag, bytes

        var value: Any {
            switch self {
            case .unknownRawValue: "withdrawn-v2"
            case .number: 1
            case .flag: true
            case .bytes: Data([0x01])
            }
        }
    }

    @Test("a stored decision reads back verbatim", arguments: [AnalyticsConsent.granted, .denied])
    func aStoredDecisionReadsBack(_ consent: AnalyticsConsent) throws {
        let defaults = try #require(UserDefaults(suiteName: "RecordedConsent-\(UUID().uuidString)"))
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        store.setConsent(consent, forAccount: account)
        #expect(store.recordedConsent(forAccount: account) == consent)
    }
}
