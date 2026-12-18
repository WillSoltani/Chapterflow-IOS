import Foundation

/// The shipping `URLSession` byte source for rich-notification media.
///
/// ## What the fetch sends, and to whom
///
/// **To whom:** one host, and only a ChapterFlow-controlled one — the request is
/// only issued after `RichMediaURLPolicy` has confirmed the host matches
/// `RichMediaBudget.allowedHostSuffixes` (`chapterflow.ca` and its subdomains).
/// A payload naming any other host never opens a socket. **Redirects are held to
/// the same rule**: `RichMediaRedirectGuard` re-applies the policy to every hop
/// `URLSession` offers, so a first-party URL answering `302 Location:
/// https://tracker.example.com/…` is cut before a task — and so a socket — is
/// created for that host, and the fetch reports `.redirectNotAllowed`.
///
/// **What it sends:** a plain `GET` for the media path, and nothing else that
/// could identify the reader:
///
/// - **No cookies.** `httpCookieStorage` is `nil`, `httpShouldSetCookies` is
///   `false`, `httpCookieAcceptPolicy` is `.never`, and the request itself sets
///   `httpShouldHandleCookies = false`. Set-Cookie in the response is discarded.
/// - **No credentials.** `urlCredentialStorage` is `nil`, so no Keychain or
///   shared-storage credential can be attached, and no `Authorization` header is
///   ever set. The extension holds no session token and needs none: media URLs
///   are unguessable, expiring, publicly readable CDN links.
/// - **No account, device or content identifiers.** No custom header, query
///   parameter or body is added to the URL the payload supplied.
/// - **A fixed `User-Agent` and `Accept-Language`.** Both are constants, so the
///   OS defaults — which carry the app build and the user's configured locale
///   list, a real fingerprinting surface — are suppressed.
///
/// The request unavoidably discloses the device's IP address and the time the
/// notification arrived to that one first-party host. That is stated here rather
/// than hidden, and it is why the host allowlist is a hard bound.
///
/// **What it persists:** nothing. The session is `.ephemeral` with `urlCache`
/// explicitly `nil` and `reloadIgnoringLocalAndRemoteCacheData`, so no response
/// body, cookie or credential is written to disk — and nothing is written to the
/// App Group container. The only file the extension creates is the temporary
/// image handed to `UNNotificationAttachment`, inside the extension's own
/// `NSTemporaryDirectory()`, removed as soon as the system takes ownership.
public struct RichMediaTransport: RichMediaByteSource {

    /// Fixed identity string. A constant, so the request reveals no build,
    /// device model or OS version beyond what TLS already implies.
    public static let userAgent = "ChapterFlow-NotificationService"

    /// Fixed language header, so the user's configured locale list is not sent.
    public static let acceptLanguage = "en"

    /// Bytes accumulated before a chunk is yielded to the loader. Small enough
    /// that the loader's byte ceiling is never overshot by more than this —
    /// `boundedChunks(from:chunkSize:maxByteCount:)` stops the producer one
    /// chunk past `maxByteCount`, so that overshoot is the whole overshoot.
    public static let chunkSize = 16 * 1024

    private let budget: RichMediaBudget

    public init(budget: RichMediaBudget = .standard) {
        self.budget = budget
    }

    /// The session configuration the media fetch runs under. Every privacy and
    /// time bound described above is expressed here and asserted in
    /// `RichMediaTransportTests`.
    public static func sessionConfiguration(budget: RichMediaBudget) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = budget.connectTimeout
        configuration.timeoutIntervalForResource = budget.deadline
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.httpAdditionalHeaders = [
            "Accept": "image/*",
            "Accept-Language": acceptLanguage,
            "User-Agent": userAgent,
        ]
        return configuration
    }

    /// The media request itself: a bare `GET`, no cookies, no credentials, no
    /// caching, bounded by the budget's connect timeout.
    public static func makeRequest(url: URL, budget: RichMediaBudget) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: budget.connectTimeout
        )
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.httpBody = nil
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        return request
    }

    public func open(_ request: URLRequest) async throws -> RichMediaByteStream {
        try await Self.fetch(
            request,
            budget: budget,
            session: URLSession(configuration: Self.sessionConfiguration(budget: budget))
        )
    }

    /// The fetch itself, against a caller-supplied session.
    ///
    /// `open(_:)` hands it the shipping ephemeral session. `RichMediaRedirectTests`
    /// hands it a session whose `protocolClasses` answer below `URLSession`, so
    /// the host bound is proven end to end — including across a redirect — with
    /// no network and no chance of hanging on a remote host.
    static func fetch(
        _ request: URLRequest,
        budget: RichMediaBudget,
        session: URLSession
    ) async throws -> RichMediaByteStream {
        let redirectGuard = RichMediaRedirectGuard(budget: budget)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: redirectGuard)
        } catch {
            session.invalidateAndCancel()
            // A cut hop may surface as an error rather than as the 3xx response;
            // report the bound that fired, not an anonymous transport failure.
            if let refusal = redirectGuard.refusal { throw refusal }
            throw error
        }

        if let refusal = redirectGuard.refusal ?? redirectRefusal(for: response, budget: budget) {
            session.invalidateAndCancel()
            throw refusal
        }

        let http = response as? HTTPURLResponse
        let head = RichMediaResponseHead(
            statusCode: http?.statusCode ?? 0,
            mimeType: http?.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType,
            expectedContentLength: response.expectedContentLength
        )

        // The body is produced only when the loader asks for it, so a head that
        // already breaks a bound never causes a body byte to be read.
        let body: @Sendable () -> AsyncThrowingStream<Data, any Error> = {
            boundedChunks(from: bytes, chunkSize: chunkSize, maxByteCount: budget.maxByteCount)
        }

        return RichMediaByteStream(
            head: head,
            body: body,
            close: { session.invalidateAndCancel() }
        )
    }

    /// The refusal that applies to whoever actually answered, or `nil` when the
    /// response came from an allowed host with no hop cut.
    ///
    /// Two cheap checks, both about *who answered* rather than what they said:
    ///
    /// - A 3xx status arriving here means a hop was cut — `URLSession` hands
    ///   back the redirect response itself when the delegate declines it.
    /// - The URL that produced the response must satisfy exactly the policy the
    ///   payload URL had to, so no followed chain can end somewhere the
    ///   allow-list would have refused.
    ///
    /// This is deliberately redundant with `RichMediaRedirectGuard`: the guard
    /// is the bound, and this is the proof that the bound held.
    static func redirectRefusal(for response: URLResponse, budget: RichMediaBudget) -> RichMediaRefusal? {
        if let status = (response as? HTTPURLResponse)?.statusCode, (300..<400).contains(status) {
            return .redirectNotAllowed
        }
        guard RichMediaRedirectGuard.allows(response.url, budget: budget) else {
            return .redirectNotAllowed
        }
        return nil
    }

    /// Chunks an async byte sequence and **stops reading** once the bytes handed
    /// on pass `maxByteCount`.
    ///
    /// `AsyncThrowingStream` buffers with the default `.unbounded` policy:
    /// `yield` never suspends, so the consumer exerts no back-pressure at all.
    /// Without a bound here the producer races ahead of `BoundedRichMediaLoader`
    /// and the peak memory of a fetch is set by the response, not by the budget
    /// — a 200 MB body on a first-party host (no `Content-Length`, a correct
    /// `image/png`, so every head check passes) would cross the 24 MB
    /// service-extension memory limit and the extension would be **killed**,
    /// delivering nothing. `URLSession` also decompresses transparently, so the
    /// declared `Content-Length` is not a bound on what gets buffered either.
    ///
    /// The stop is deliberately **one chunk late**: reading ends only after
    /// yielding the chunk that carries the total *past* `maxByteCount`, so the
    /// loader's `received.count > maxByteCount` check still trips and reports
    /// `.bodySizeOverBudget`. Stopping exactly at the limit would instead hand a
    /// truncated body to `ImageHeaderInspector`, whose header would still parse
    /// — a notification claiming an image the user cannot properly see.
    static func boundedChunks<Bytes: AsyncSequence & Sendable>(
        from bytes: Bytes,
        chunkSize: Int,
        maxByteCount: Int
    ) -> AsyncThrowingStream<Data, any Error> where Bytes.Element == UInt8 {
        AsyncThrowingStream<Data, any Error> { continuation in
            let pump = Task {
                var buffer = Data()
                buffer.reserveCapacity(chunkSize)
                var handedOn = 0
                do {
                    for try await byte in bytes {
                        buffer.append(byte)
                        guard buffer.count >= chunkSize else { continue }
                        handedOn += buffer.count
                        continuation.yield(buffer)
                        buffer.removeAll(keepingCapacity: true)
                        // Past the ceiling: stop pulling. The loader has enough
                        // to refuse, and nothing more is read or retained.
                        if handedOn > maxByteCount {
                            continuation.finish()
                            return
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // Terminating the stream — because the loader hit a bound, or the
            // service extension's time expired — cancels the transfer.
            // Nothing keeps downloading past a refusal.
            continuation.onTermination = { _ in pump.cancel() }
        }
    }
}
