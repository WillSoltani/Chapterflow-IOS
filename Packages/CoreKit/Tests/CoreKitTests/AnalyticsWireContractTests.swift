import Foundation
import Testing
@testable import CoreKit

/// CL-067: every analytics request the native client sends is valid for a
/// deployed route, keeps the signal's meaning, and counts as delivered only
/// after a 2xx. Validators: ``DeployedAnalyticsRoutes``.
@Suite("Analytics wire contract (CL-067)")
struct AnalyticsWireContractTests {
    private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    /// A sample value for each field a signal declares.
    private static func sampleProperties(_ fields: [String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0, "sample-\($0)") })
    }

    /// Records one signal on a fresh client and returns every request it sent.
    private func requests(
        for signal: AnalyticsCollectionSurface.Signal
    ) async -> [(path: String, payload: Data)] {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy, consent: .granted, batchSize: 1_000, now: fixedNow)
        await client.record(.custom(name: signal.name, properties: Self.sampleProperties(signal.fields)))
        await client.flush()
        return await spy.sent
    }

    // MARK: - F

    @Test("every collected signal encodes to exactly one deployed-valid request")
    func everySignalEncodesToADeployedValidRequest() async throws {
        let surface = AnalyticsCollectionSurface.optionalAnalytics
        #expect(surface.count > 20, "the surface walk is vacuous")
        for signal in surface {
            let sent = await requests(for: signal)
            #expect(sent.count == 1, "\(signal.name) produced \(sent.count) requests, not exactly one")
            for request in sent {
                let violations = DeployedAnalyticsRoutes.violations(path: request.path, payload: request.payload)
                #expect(violations.isEmpty, "\(signal.name) → \(request.path): \(violations)")
            }
        }
    }

    @Test("every typed funnel value and the production beacon encode to deployed-valid requests")
    func typedEventsAndBeaconsEncodeValidly() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy, consent: .granted, batchSize: 1_000, now: fixedNow)
        for event in AnalyticsEvent.funnelSurface {
            await client.record(event)
        }
        await client.flush()
        await client.deliverBeacon(name: "app_background", properties: [:])
        let sent = await spy.sent
        #expect(sent.count == AnalyticsEvent.funnelSurface.count + 1)
        for request in sent {
            let violations = DeployedAnalyticsRoutes.violations(path: request.path, payload: request.payload)
            #expect(violations.isEmpty, "\(request.path): \(violations)")
        }
    }

    // MARK: - G

    @Test("no signal is renamed into an allowlisted track event")
    func noSignalIsRenamedIntoAnAllowlistedTrackEvent() async throws {
        for signal in AnalyticsCollectionSurface.optionalAnalytics {
            let sent = await requests(for: signal)
            let request = try #require(sent.first, "\(signal.name) sent nothing")
            let body = DeployedAnalyticsRoutes.jsonObject(request.payload)
            switch request.path {
            case DeployedAnalyticsRoutes.trackPath:
                // Only a signal whose own name IS the allowlisted event may use track.
                let event = body?["event"] as? String
                #expect(event == signal.name, "\(signal.name) was sent to track as \(String(describing: event))")
                #expect(DeployedAnalyticsRoutes.trackAllowlist.contains(signal.name))
            case DeployedAnalyticsRoutes.beaconPath:
                // A beacon carries the signal's own name, unchanged.
                #expect(body?["event"] as? String == signal.name, "\(signal.name) lost its name on the beacon")
            default:
                Issue.record("\(signal.name) was sent to \(request.path)")
            }
        }
    }

    // MARK: - H

    /// Statuses that keep the event durably queued (invariant 9).
    static let retainedStatuses = [401, 408, 429, 500, 502, 503]
    /// Statuses the server answers the same way on every retry: dropped and
    /// counted, never delivered.
    static let rejectedStatuses = [400, 403, 404, 413]

    @Test("a non-2xx response is not delivery", arguments: [500, 401, 400])
    func aNon2xxResponseIsNotDelivery(status: Int) async throws {
        let host = "h-\(status)-\(UUID().uuidString.lowercased()).invalid"
        StubAnalyticsURLProtocol.respond(host: host, status: status, body: #"{"error":{"code":"x","message":"x"}}"#)
        defer { StubAnalyticsURLProtocol.reset(host: host) }
        let (client, queue) = makeDiskClient(transport: StubAnalyticsURLProtocol.transport(host: host))

        await client.record(.appOpen)
        await client.flush()

        #expect(StubAnalyticsURLProtocol.requestCount(host: host) == 1, "the request was not attempted")
        let stats = await client.deliveryStats
        #expect(stats.delivered == 0, "a \(status) response was counted as delivered")
        if status == 400 {
            #expect(await queue.isEmpty, "a 400 is not retryable: the event is dropped")
            #expect(stats.rejected == 1, "the 400 drop was not counted")
        } else {
            #expect(await queue.count == 1, "a \(status) response removed the event as if delivered")
            #expect(stats.rejected == 0)
        }
    }

    @Test("every retryable status keeps the event; every other 4xx drops and counts it")
    func statusMatrix() async throws {
        for status in Self.retainedStatuses + Self.rejectedStatuses {
            let host = "m-\(status)-\(UUID().uuidString.lowercased()).invalid"
            StubAnalyticsURLProtocol.respond(host: host, status: status, body: "{}")
            defer { StubAnalyticsURLProtocol.reset(host: host) }
            let (client, queue) = makeDiskClient(transport: StubAnalyticsURLProtocol.transport(host: host))
            await client.record(.appOpen)
            await client.record(.signOut)
            await client.flush()
            let stats = await client.deliveryStats
            #expect(stats.delivered == 0, "\(status) counted as delivered")
            if Self.retainedStatuses.contains(status) {
                // The first failure stops the flush: both events stay, in order.
                #expect(StubAnalyticsURLProtocol.requestCount(host: host) == 1, "\(status) kept sending")
                #expect(await queue.count == 2, "\(status) lost a queued event")
            } else {
                #expect(await queue.isEmpty, "\(status) left an event the server will never accept")
                #expect(stats.rejected == 2, "\(status) drops were not counted")
            }
        }
    }

    @Test("offline and a missing token keep the event queued")
    func offlineAndMissingTokenRetain() async throws {
        let host = "o-\(UUID().uuidString.lowercased()).invalid"
        StubAnalyticsURLProtocol.fail(host: host, code: .notConnectedToInternet)
        defer { StubAnalyticsURLProtocol.reset(host: host) }
        let (offline, offlineQueue) = makeDiskClient(transport: StubAnalyticsURLProtocol.transport(host: host))
        await offline.record(.appOpen)
        await offline.flush()
        #expect(await offlineQueue.count == 1)
        #expect(await offline.deliveryStats == AnalyticsDeliveryStats())

        let noToken = URLSessionAnalyticsTransport(
            baseURL: URL(string: "https://\(host)/app/api")!, tokenProvider: { nil }
        )
        let (signedOut, signedOutQueue) = makeDiskClient(transport: noToken)
        await signedOut.record(.appOpen)
        await signedOut.flush()
        #expect(await signedOutQueue.count == 1)
    }

    @Test("a 2xx is delivery and removes the event")
    func a2xxIsDelivery() async throws {
        let host = "ok-\(UUID().uuidString.lowercased()).invalid"
        StubAnalyticsURLProtocol.respond(host: host, status: 200, body: #"{"accepted":true}"#)
        defer { StubAnalyticsURLProtocol.reset(host: host) }
        let (client, queue) = makeDiskClient(transport: StubAnalyticsURLProtocol.transport(host: host))
        await client.record(.appOpen)
        await client.flush()
        #expect(await queue.isEmpty)
        #expect(await client.deliveryStats.delivered == 1)
        let request = try #require(StubAnalyticsURLProtocol.lastRequest(host: host))
        #expect(request.url?.path == "/app/api/book/me/analytics/beacon")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token")
    }

    /// `beacon/route.ts:86-96`: an account the server sees as not opted in (its
    /// opt-out is cached up to 60 s) or a server without an analytics table
    /// answers 200 `{"accepted":false,...}`. That is a decline: resolved, not
    /// delivered, never re-sent in a loop, and consent is left alone.
    @Test("a declined beacon is not delivery, is not re-sent, and changes no consent")
    func aDeclinedBeaconIsNotDeliveredNorResent() async throws {
        let host = "d-\(UUID().uuidString.lowercased()).invalid"
        StubAnalyticsURLProtocol.respond(
            host: host, status: 200, body: #"{"accepted":false,"reason":"analytics_disabled"}"#
        )
        defer { StubAnalyticsURLProtocol.reset(host: host) }
        let (client, queue) = makeDiskClient(transport: StubAnalyticsURLProtocol.transport(host: host))
        await client.record(.appOpen)
        await client.flush()
        await client.flush()

        #expect(StubAnalyticsURLProtocol.requestCount(host: host) == 1, "a declined beacon was re-sent")
        #expect(await queue.isEmpty)
        let stats = await client.deliveryStats
        #expect(stats.declined == 1)
        #expect(stats.delivered == 0)
        // Consent is unchanged: the next event is still collected and sent.
        await client.record(.signOut)
        await client.flush()
        #expect(StubAnalyticsURLProtocol.requestCount(host: host) == 2)
    }

    // MARK: - V

    @Test("events queued before this build never leave in the old shape")
    func eventsQueuedBeforeThisBuildNeverLeaveInTheOldShape() async throws {
        let fileURL = Self.temporaryQueueURL()
        // Records exactly as the base build's DiskQueue wrote them.
        let legacy = """
        [{"id":"7D7A3B0E-1F6A-4D44-9C51-7B7C6E1B2A01","name":"app_open","properties":{},"timestamp":"2026-01-01T00:00:00Z"},\
        {"id":"7D7A3B0E-1F6A-4D44-9C51-7B7C6E1B2A02","name":"chapter_opened","properties":{"bookId":"b1","chapter":"3"},"timestamp":"2026-01-01T00:00:01Z"},\
        {"id":"7D7A3B0E-1F6A-4D44-9C51-7B7C6E1B2A03","name":"notification_sent","properties":{"type":"streak_at_risk"},"timestamp":"2026-01-01T00:00:02Z"},\
        {"id":"7D7A3B0E-1F6A-4D44-9C51-7B7C6E1B2A04","name":"app_will_terminate","properties":{"reason":"x"},"timestamp":"2026-01-01T00:00:03Z"}]
        """
        try Data(legacy.utf8).write(to: fileURL)
        let queue = DiskQueue(fileURL: fileURL)
        #expect(await queue.count == 4, "the legacy records did not load")
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(
            transport: spy, consent: .granted, batchSize: 1_000, now: fixedNow, diskQueue: queue
        )

        await client.flush()

        let sent = await spy.sent
        #expect(!sent.isEmpty, "nothing was drained")
        for request in sent {
            let violations = DeployedAnalyticsRoutes.violations(path: request.path, payload: request.payload)
            #expect(violations.isEmpty, "a legacy record left as \(request.path): \(violations)")
        }
        // The two records that still map leave through the mapping; the two
        // that do not (a since-renamed `type` field, an unregistered name) are
        // discarded and counted, never sent and never left to block the queue.
        #expect(await spy.eventNames == ["app_open", "chapter_opened"])
        #expect(await client.deliveryStats.unmappable == 2)
        #expect(await client.deliveryStats.delivered == 2)
        #expect(await queue.isEmpty)
    }

    // MARK: - Helpers

    static func temporaryQueueURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnalyticsWire-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue.json")
    }

    private func makeDiskClient(transport: any AnalyticsTransport) -> (DefaultAnalyticsClient, DiskQueue) {
        let queue = DiskQueue(fileURL: Self.temporaryQueueURL())
        let client = DefaultAnalyticsClient(
            transport: transport, consent: .granted, batchSize: 1_000, now: fixedNow, diskQueue: queue
        )
        return (client, queue)
    }
}

// MARK: - URLProtocol stub

/// Answers analytics requests per host so parallel tests never share a reply.
final class StubAnalyticsURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Reply {
        var status: Int?
        var body: String
        var failure: URLError.Code?
        var requests = 0
        var lastRequest: URLRequest?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]

    static func respond(host: String, status: Int, body: String) {
        lock.withLock { replies[host] = Reply(status: status, body: body) }
    }

    static func fail(host: String, code: URLError.Code) {
        lock.withLock { replies[host] = Reply(status: nil, body: "", failure: code) }
    }

    static func lastRequest(host: String) -> URLRequest? {
        lock.withLock { replies[host]?.lastRequest }
    }

    static func reset(host: String) {
        lock.withLock { _ = replies.removeValue(forKey: host) }
    }

    static func requestCount(host: String) -> Int {
        lock.withLock { replies[host]?.requests ?? 0 }
    }

    static func transport(host: String) -> URLSessionAnalyticsTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubAnalyticsURLProtocol.self]
        return URLSessionAnalyticsTransport(
            baseURL: URL(string: "https://\(host)/app/api")!,
            session: URLSession(configuration: configuration),
            tokenProvider: { "synthetic-token" }
        )
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let reply: Reply? = Self.lock.withLock {
            Self.replies[host]?.requests += 1
            Self.replies[host]?.lastRequest = request
            return Self.replies[host]
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status ?? 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Mapping

/// CL-067: ``AnalyticsWireMapping`` is total over the collection surface,
/// claims nothing the surface does not hold, and the committed privacy
/// inventory names the envelope keys every beacon carries.
@Suite("Analytics wire mapping (CL-067)")
struct AnalyticsWireMappingTests {

    @Test("the mapping covers exactly the optional-analytics surface")
    func mappingIsTotalOverTheSurface() {
        let surface = AnalyticsCollectionSurface.optionalAnalytics
        let names = surface.map(\.name)
        #expect(Set(names).count == names.count, "two surface signals share a name")
        #expect(Set(AnalyticsWireMapping.signalsByName.keys) == Set(names))
        for signal in surface {
            #expect(signal.beaconType != nil, "\(signal.name) has no beacon type")
            let record = AnalyticsSignalRecord(
                name: signal.name,
                properties: Dictionary(uniqueKeysWithValues: signal.fields.map { ($0, "v") }),
                timestamp: Date(timeIntervalSince1970: 0)
            )
            guard case .success(let body) = AnalyticsWireMapping.body(for: record) else {
                Issue.record("\(signal.name) does not map")
                continue
            }
            #expect(DeployedAnalyticsRoutes.beaconViolations(body).isEmpty, "\(signal.name)")
        }
        #expect(DefaultAnalyticsClient.Path.beacon == DeployedAnalyticsRoutes.beaconPath)
        // Required diagnostics never go through the analytics facade.
        #expect(AnalyticsCollectionSurface.requiredDiagnostics.allSatisfy { $0.beaconType == nil })
    }

    @Test("no declared field collides with the envelope, and every body fits the route's key limit")
    func declaredFieldsFitTheBeacon() {
        let envelope = Set(AnalyticsWireMapping.envelopeFields)
        for signal in AnalyticsCollectionSurface.optionalAnalytics {
            #expect(envelope.isDisjoint(with: signal.fields), "\(signal.name) declares an envelope key")
            // `type` is not counted (`beacon/route.ts:109`); `event` and `occurredAt` are.
            #expect(signal.fields.count + 2 <= DeployedAnalyticsRoutes.beaconMaxPayloadKeys)
        }
        #expect(AnalyticsEvent.notificationSent(type: "t").properties.keys.sorted() == ["notificationType"])
        #expect(AnalyticsEvent.notificationOpened(type: "t", action: "a").properties.keys.sorted()
                == ["action", "notificationType"])
    }

    @Test("a record with an undeclared field or an unknown name does not map")
    func unmappableRecordsAreRefused() {
        let date = Date(timeIntervalSince1970: 0)
        let legacy = AnalyticsSignalRecord(name: "notification_sent", properties: ["type": "x"], timestamp: date)
        #expect(AnalyticsWireMapping.body(for: legacy) == .failure(.undeclaredField))
        let unknown = AnalyticsSignalRecord(name: "app_will_terminate", properties: [:], timestamp: date)
        #expect(AnalyticsWireMapping.body(for: unknown) == .failure(.unknownSignal))
    }

    @Test("an unregistered name is counted at the call and never queued or sent")
    func unregisteredNameIsCountedNotQueued() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy, consent: .granted, batchSize: 1)
        await client.record(.custom(name: "not_a_registered_signal", properties: [:]))
        await client.flush()
        #expect(await spy.isEmpty)
        #expect(await client.bufferedCount == 0)
        #expect(await client.deliveryStats.unmappable == 1)
    }

    @Test("only an explicit accepted:false is a decline")
    func declineIsReadFromTheBeaconBody() {
        let declined = Data(#"{"accepted":false,"reason":"analytics_disabled"}"#.utf8)
        #expect(AnalyticsWireMapping.isDeclined(responseBody: declined))
        #expect(AnalyticsWireMapping.isDeclined(
            responseBody: Data(#"{"accepted":false,"reason":"analytics_not_configured"}"#.utf8)
        ))
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data(#"{"accepted":true}"#.utf8)))
        // track/route.ts:79 `{"recorded": false}` is a delivered request, not a decline.
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data(#"{"recorded":false}"#.utf8)))
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data()))
    }

    @Test("the privacy inventory names exactly the beacon envelope keys")
    func inventoryNamesTheBeaconEnvelope() throws {
        let root = try #require(PrivacyInventoryReconciliationTests.repoRoot(), "repo root not found")
        let data = try Data(contentsOf: root.appendingPathComponent("docs/privacy-inventory.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let envelope = try #require(object["beaconEnvelopeFields"] as? [String])
        #expect(envelope.sorted() == AnalyticsWireMapping.envelopeFields.sorted())
    }
}

// MARK: - Deployed route validators

/// Test-side mirrors of the two DEPLOYED analytics routes (CL-067). Every body
/// the native client sends is checked against these, so a request the server
/// would reject (400) or silently strip cannot pass a test.
///
/// Source: deployed backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/me/analytics/track/route.ts` and `.../beacon/route.ts`.
enum DeployedAnalyticsRoutes {
    static let trackPath = "/book/me/analytics/track"
    static let beaconPath = "/book/me/analytics/beacon"

    /// `track/route.ts:21-29`:
    /// ```
    /// const ALLOWED_EVENTS: ReadonlySet<ReaderFunnelEvent> = new Set([
    ///   "example_expanded", "depth_changed", "quiz_full_bank_opened",
    ///   "commitment_reached", "next_chapter_started", "time_to_first_action",
    ///   "pattern_picked",
    /// ]);
    /// ```
    static let trackAllowlist: Set<String> = [
        "example_expanded", "depth_changed", "quiz_full_bank_opened",
        "commitment_reached", "next_chapter_started", "time_to_first_action",
        "pattern_picked"
    ]

    /// `beacon/route.ts:15`:
    /// `const VALID_BEACON_TYPES = new Set(["session_context", "performance", "navigation"]);`
    static let beaconTypes: Set<String> = ["session_context", "performance", "navigation"]

    /// `beacon/route.ts:18`: `const MAX_PAYLOAD_KEYS = 20;`
    static let beaconMaxPayloadKeys = 20

    /// Keys of the retired native envelopes (`{"events":[...]}` batches and the
    /// `{name, properties, timestamp}` event). No body may carry any of them.
    static let retiredEnvelopeKeys: Set<String> = ["events", "name", "properties", "timestamp"]

    /// Violations of `POST /book/me/analytics/track`, or `[]` when valid.
    ///
    /// `track/route.ts:34-69`:
    /// ```
    /// const body = requireBodyObject(await req.json());          // object, not array (http.ts:321-326)
    /// const event = typeof body.event === "string" ? body.event : "";
    /// if (!ALLOWED_EVENTS.has(event)) return bookErr(req, 400, "invalid_event", ...);
    /// const bookId = typeof body.bookId === "string" ? body.bookId.trim() : "";
    /// if (!bookId) return bookErr(req, 400, "missing_book_id", "bookId is required");
    /// // Whitelist the payload to known scalar fields ...
    /// chapterNumber: number (finite); depth: "simple" | "standard" | "deeper";
    /// fromIndex, revealedCount, msToFirstAction, nextChapterNumber: number (finite);
    /// patternId: string, 1...120 chars
    /// ```
    /// A key outside that whitelist, or one of the wrong type, is dropped by the
    /// server, so the client would be claiming a field it does not deliver.
    static func trackViolations(_ data: Data) -> [String] {
        guard let object = jsonObject(data) else { return ["body is not a single JSON object"] }
        var violations = retiredKeyViolations(object)
        guard let event = object["event"] as? String, trackAllowlist.contains(event) else {
            return violations + ["invalid_event: \(String(describing: object["event"]))"]
        }
        let bookId = (object["bookId"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if bookId.isEmpty { violations.append("missing_book_id") }
        for (key, value) in object where key != "event" && key != "bookId" {
            switch key {
            case "chapterNumber", "fromIndex", "revealedCount", "msToFirstAction", "nextChapterNumber":
                if !isFiniteNumber(value) { violations.append("\(key) is not a finite number") }
            case "depth":
                if !["simple", "standard", "deeper"].contains(value as? String ?? "") {
                    violations.append("depth is not simple|standard|deeper")
                }
            case "patternId":
                let length = (value as? String)?.count ?? 0
                if !(1...120).contains(length) { violations.append("patternId is not a 1-120 char string") }
            default:
                violations.append("\(key) is not whitelisted by track/route.ts:46-69 (the server drops it)")
            }
        }
        return violations
    }

    /// Violations of `POST /book/me/analytics/beacon`, or `[]` when valid.
    ///
    /// `beacon/route.ts:98-128`:
    /// ```
    /// body = await req.json();                       // else 400 invalid_json
    /// if (!body || typeof body !== "object" || Array.isArray(body))
    ///   throw new BookApiError(400, "invalid_body", "Expected an object.");
    /// const { type, ...payload } = body;
    /// if (typeof type !== "string" || !VALID_BEACON_TYPES.has(type))
    ///   throw new BookApiError(400, "invalid_beacon_type", ...);
    /// for (const [k, v] of Object.entries(payload)) {
    ///   if (keyCount >= MAX_PAYLOAD_KEYS) break;      // keys beyond 20 are dropped
    ///   if (typeof v === "string" || typeof v === "number" || typeof v === "boolean") { ... }
    /// }                                               // non-primitive values are stripped
    /// ```
    static func beaconViolations(_ data: Data) -> [String] {
        guard let object = jsonObject(data) else { return ["invalid_body: not a single JSON object"] }
        var violations = retiredKeyViolations(object)
        guard let type = object["type"] as? String, beaconTypes.contains(type) else {
            return violations + ["invalid_beacon_type: \(String(describing: object["type"]))"]
        }
        let payload = object.filter { $0.key != "type" }
        if payload.count > beaconMaxPayloadKeys {
            violations.append("\(payload.count) payload keys exceeds MAX_PAYLOAD_KEYS \(beaconMaxPayloadKeys)")
        }
        for (key, value) in payload where !isPrimitive(value) {
            violations.append("\(key) is not a string, number or boolean (the server strips it)")
        }
        return violations
    }

    /// Violations of whichever deployed route `path` names; an unknown path is a violation.
    static func violations(path: String, payload: Data) -> [String] {
        switch path {
        case trackPath: return trackViolations(payload)
        case beaconPath: return beaconViolations(payload)
        default: return ["\(path) is not a deployed analytics route"]
        }
    }

    // MARK: - Helpers

    static func jsonObject(_ data: Data) -> [String: Any]? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return value as? [String: Any]
    }

    private static func retiredKeyViolations(_ object: [String: Any]) -> [String] {
        retiredEnvelopeKeys.intersection(object.keys).sorted().map { "carries the retired envelope key \($0)" }
    }

    private static func isFiniteNumber(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, !isBoolean(number) else { return false }
        return number.doubleValue.isFinite
    }

    private static func isPrimitive(_ value: Any) -> Bool {
        value is String || value is NSNumber
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
