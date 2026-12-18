import Testing
import Foundation
@testable import RichNotificationCore

/// The host allow-list asserted where it is actually attacked: **across a
/// redirect**.
///
/// `RichMediaURLPolicy` only ever sees the URL the payload named. `URLSession`
/// follows up to 20 hops on its own, so without `RichMediaRedirectGuard` a
/// first-party URL answering `302 Location: https://tracker.example.com/…`
/// would open a socket to a third party — leaking the device IP, the instant
/// the notification arrived, and enriching the notification with off-allow-list
/// media. Every test here answers below `URLSession` via `RecordingURLProtocol`,
/// so nothing touches the network, and `contactedHosts` is direct evidence of
/// who the device talked to.
///
/// The suite is serialised because the interception script is process-wide.
@Suite("RichMedia — redirects are held to the host allow-list", .serialized)
struct RichMediaRedirectTests {

    /// Small timeouts: if interception ever stopped working, the fetch fails in
    /// seconds instead of hanging.
    private static let budget = RichMediaBudget(
        maxByteCount: 100_000,
        maxDecodedByteCount: 4_000_000,
        deadline: 2,
        connectTimeout: 2,
        allowedHostSuffixes: ["chapterflow.ca"],
        allowedMIMETypes: ["image/png"]
    )

    private static let image = RichMediaFixtures.png(width: 10, height: 10, totalBytes: 120)

    private func fetch(_ url: URL) async throws -> RichMediaByteStream {
        let configuration = RichMediaTransport.sessionConfiguration(budget: Self.budget)
        configuration.protocolClasses = [RecordingURLProtocol.self]
        // No `defer` cancel here: the returned stream owns `close`, and cancelling
        // the session before the body is read would tear down its own transfer.
        let session = URLSession(configuration: configuration)
        return try await RichMediaTransport.fetch(
            RichMediaTransport.makeRequest(url: url, budget: Self.budget),
            budget: Self.budget,
            session: session
        )
    }

    // MARK: - The edge: a hop off the allow-list

    @Test("a redirect to a third-party host is refused and that host is never contacted")
    func crossHostRedirectNeverOpensASocket() async throws {
        let start = try #require(URL(string: "https://cdn.chapterflow.ca/badges/hop-refused.png"))
        let tracker = "https://tracker.example.com/pixel.png"
        RecordingURLProtocol.install([
            start.absoluteString: .redirect(to: tracker),
            // Served, and valid: if the hop were followed the fetch would
            // succeed, so both assertions below would fail rather than pass
            // vacuously.
            tracker: .png(Self.image),
        ])

        await #expect(throws: RichMediaRefusal.redirectNotAllowed) {
            _ = try await fetch(start)
        }

        #expect(RecordingURLProtocol.contactedHosts == ["cdn.chapterflow.ca"],
                "the redirect target must never learn the notification arrived")
        #expect(RecordingURLProtocol.startedURLs.contains { $0.host == "tracker.example.com" } == false)
    }

    @Test("an off-allow-list hop degrades to the plain notification, not to a failure")
    func crossHostRedirectDegradesToPlain() async throws {
        let start = try #require(URL(string: "https://cdn.chapterflow.ca/badges/hop-degrade.png"))
        RecordingURLProtocol.install([
            start.absoluteString: .redirect(to: "https://tracker.example.com/beacon.png"),
            "https://tracker.example.com/beacon.png": .png(Self.image),
        ])

        let loader = BoundedRichMediaLoader(
            budget: Self.budget,
            source: InterceptedTransport(budget: Self.budget)
        )
        let outcome = await loader.load(AttachmentPreparation(sourceURL: start))
        #expect(outcome.refusal == .redirectNotAllowed)
        #expect(outcome.asset == nil, "no media may be attached from a host the allow-list refuses")

        var gate = RichMediaDeliveryGate()
        let decision = gate.resolve(mediaAvailable: outcome.asset != nil, refusal: outcome.refusal)
        #expect(decision == .deliverPlain(.redirectNotAllowed))
        #expect(decision.delivers, "the user must still get the notification")
        #expect(decision.attachesMedia == false)
        #expect(RecordingURLProtocol.contactedHosts == ["cdn.chapterflow.ca"])
    }

    @Test("a redirect to a scheme or port the policy refuses is cut too")
    func downgradedRedirectIsCut() async throws {
        let start = try #require(URL(string: "https://cdn.chapterflow.ca/badges/hop-downgrade.png"))
        RecordingURLProtocol.install([
            start.absoluteString: .redirect(to: "http://cdn.chapterflow.ca/plain.png"),
            "http://cdn.chapterflow.ca/plain.png": .png(Self.image),
        ])

        await #expect(throws: RichMediaRefusal.redirectNotAllowed) {
            _ = try await fetch(start)
        }
        #expect(RecordingURLProtocol.startedURLs.count == 1,
                "the cleartext hop must not be started, same host or not")
    }

    // MARK: - The other edge: a hop that stays on the allow-list

    @Test("a redirect to another first-party host is followed and its body is read")
    func allowedHostRedirectIsFollowed() async throws {
        let start = try #require(URL(string: "https://cdn.chapterflow.ca/badges/hop-allowed.png"))
        let signed = "https://media.chapterflow.ca/signed/hop-allowed.png"
        RecordingURLProtocol.install([
            start.absoluteString: .redirect(to: signed),
            signed: .png(Self.image),
        ])

        let stream = try await fetch(start)
        #expect(stream.head.statusCode == 200)
        #expect(stream.head.mimeType == "image/png")
        #expect(RecordingURLProtocol.contactedHosts == ["cdn.chapterflow.ca", "media.chapterflow.ca"],
                "a signed object-store hop on a ChapterFlow host is ordinary and must still work")

        var received = Data()
        for try await chunk in stream.body() { received.append(chunk) }
        stream.close()
        #expect(received == Self.image)
    }

    @Test("a first-party fetch with no redirect at all is unaffected")
    func directFetchIsUnaffected() async throws {
        let start = try #require(URL(string: "https://cdn.chapterflow.ca/badges/direct.png"))
        RecordingURLProtocol.install([start.absoluteString: .png(Self.image)])

        let stream = try await fetch(start)
        #expect(stream.head.statusCode == 200)
        #expect(RecordingURLProtocol.contactedHosts == ["cdn.chapterflow.ca"])
        stream.close()
    }

    // MARK: - The decision itself, asserted without a session

    @Test("the guard admits exactly what the payload policy admits", arguments: [
        ("https://cdn.chapterflow.ca/a.png", true),
        ("https://chapterflow.ca/a.png", true),
        ("https://media.chapterflow.ca:443/a.png", true),
        ("https://tracker.example.com/a.png", false),
        ("https://chapterflow.ca.evil.com/a.png", false),
        ("http://cdn.chapterflow.ca/a.png", false),
        ("https://cdn.chapterflow.ca:8443/a.png", false),
        ("https://user:secret@cdn.chapterflow.ca/a.png", false),
    ])
    func guardMirrorsThePayloadPolicy(raw: String, allowed: Bool) throws {
        let url = try #require(URL(string: raw))
        #expect(RichMediaRedirectGuard.allows(url, budget: .standard) == allowed)
    }

    @Test("a hop with no URL at all is refused")
    func hopWithoutURLIsRefused() {
        #expect(RichMediaRedirectGuard.allows(nil, budget: .standard) == false)
    }

    @Test("the delegate cuts an off-allow-list hop and records the bound")
    func delegateCutsOffAllowListHop() throws {
        let redirectGuard = RichMediaRedirectGuard(budget: .standard)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: RichMediaFixtures.allowedURL)  // never resumed
        let response = try #require(HTTPURLResponse(
            url: RichMediaFixtures.allowedURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://tracker.example.com/pixel.png"]
        ))
        let hop = try #require(URL(string: "https://tracker.example.com/pixel.png"))
        let captured = CapturedRequest()

        redirectGuard.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: hop)
        ) { captured.capture($0) }

        #expect(captured.wasCalled, "the handler must always be called — a dropped hop would hang the task")
        #expect(captured.request == nil, "nil is what stops URLSession creating a task for that host")
        #expect(redirectGuard.refusal == .redirectNotAllowed)
    }

    @Test("the delegate follows an allowed hop with credentials stripped")
    func delegateStripsCredentialsFromAllowedHop() throws {
        let redirectGuard = RichMediaRedirectGuard(budget: .standard)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: RichMediaFixtures.allowedURL)  // never resumed
        let hop = try #require(URL(string: "https://media.chapterflow.ca/signed/a.png"))
        var next = URLRequest(url: hop)
        next.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        next.setValue("sid=1", forHTTPHeaderField: "Cookie")
        let response = try #require(HTTPURLResponse(
            url: RichMediaFixtures.allowedURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": hop.absoluteString]
        ))
        let captured = CapturedRequest()

        redirectGuard.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: next
        ) { captured.capture($0) }

        let forwarded = try #require(captured.request)
        #expect(forwarded.url == hop)
        #expect(forwarded.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(forwarded.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(forwarded.httpShouldHandleCookies == false)
        #expect(redirectGuard.refusal == nil)
    }

    // MARK: - The response-level backstop

    @Test("a 3xx that reaches the caller is reported as a cut hop, not as a body")
    func redirectStatusIsRefusedAtTheResponse() throws {
        let response = try #require(HTTPURLResponse(
            url: RichMediaFixtures.allowedURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://tracker.example.com/pixel.png"]
        ))
        #expect(RichMediaTransport.redirectRefusal(for: response, budget: .standard) == .redirectNotAllowed)
    }

    @Test("a 200 from an off-allow-list URL is refused even if the hop was never seen")
    func offAllowListResponderIsRefused() throws {
        let url = try #require(URL(string: "https://tracker.example.com/pixel.png"))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"]
        ))
        #expect(RichMediaTransport.redirectRefusal(for: response, budget: .standard) == .redirectNotAllowed)
    }

    @Test("a 200 from the allowed host is not refused")
    func firstPartyResponderIsAccepted() throws {
        let response = try #require(HTTPURLResponse(
            url: RichMediaFixtures.allowedURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "image/png"]
        ))
        #expect(RichMediaTransport.redirectRefusal(for: response, budget: .standard) == nil)
    }
}
