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
