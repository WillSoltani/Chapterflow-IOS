import Foundation

/// The shipping `URLSession` byte source for rich-notification media.
///
/// ## What the fetch sends, and to whom
///
/// **To whom:** one host, and only a ChapterFlow-controlled one — the request is
/// only issued after `RichMediaURLPolicy` has confirmed the host matches
/// `RichMediaBudget.allowedHostSuffixes` (`chapterflow.ca` and its subdomains).
/// A payload naming any other host never opens a socket.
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
    /// that the loader's byte ceiling is never overshot by more than this.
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
        let session = URLSession(configuration: Self.sessionConfiguration(budget: budget))
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            session.invalidateAndCancel()
            throw error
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
            AsyncThrowingStream<Data, any Error> { continuation in
                let pump = Task {
                    var buffer = Data()
                    buffer.reserveCapacity(Self.chunkSize)
                    do {
                        for try await byte in bytes {
                            buffer.append(byte)
                            if buffer.count >= Self.chunkSize {
                                continuation.yield(buffer)
                                buffer.removeAll(keepingCapacity: true)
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

        return RichMediaByteStream(
            head: head,
            body: body,
            close: { session.invalidateAndCancel() }
        )
    }
}
