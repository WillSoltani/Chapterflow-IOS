import Foundation

// MARK: - The API session: no response cache (CR2-networking-auth-core-06)

/// Builds the `URLSession` every live ``APIClient`` talks through.
///
/// Why it exists: `URLSession.shared` stores responses in `URLCache.shared`,
/// keyed by URL alone. The deployed chapter GET is served
/// `Cache-Control: private, max-age=300, stale-while-revalidate=600`
/// (`app/app/api/book/books/[bookId]/chapters/[chapterNumber]/route.ts:86-90`)
/// and the quiz GET `private, max-age=10, stale-while-revalidate=30`
/// (`…/quiz/route.ts:148`). `private` permits a client cache, so on the shared
/// session account B could be answered with account A's cached body, and a
/// cached 200 could be counted as the server's confirmation.
///
/// This configuration has **no** `URLCache` and a request cache policy that
/// never reads local data, so every API request reaches the transport. Cookie
/// handling is deliberately left exactly as on `URLSession.shared` (the shared
/// `HTTPCookieStorage`, cookies sent and accepted as before): the backend's
/// device-scoped `cf_device` anti-abuse cookie (`_lib/abuse.ts:98-120`) still
/// rides it. Whether the API session should keep cookies at all is an open
/// owner question (AGENTS.md §10), not decided here.
public enum APIURLSessionConfiguration {
    /// A fresh configuration for the API session.
    ///
    /// - Parameter protocolClasses: test-only transport stubs. When `nil`, a
    ///   Debug build launched with `CF_STUB_SERVER=1` routes through the app's
    ///   hermetic stub protocols, because global `URLProtocol` registration does
    ///   not reach a newly constructed session (the
    ///   `BookArtworkLoader.makeConfiguration` precedent). Release builds contain
    ///   no stub reference.
    public static func make(protocolClasses: [AnyClass]? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        var resolvedProtocolClasses = protocolClasses
        #if DEBUG
        if resolvedProtocolClasses == nil,
           ProcessInfo.processInfo.environment["CF_STUB_SERVER"] == "1" {
            // The notebook stub claims only its own path and is consulted first,
            // exactly as its later global registration orders it.
            let stubs = ["CFStubNotebookURLProtocol", "CFStubURLProtocol"].compactMap(NSClassFromString)
            if !stubs.isEmpty {
                resolvedProtocolClasses = stubs + (configuration.protocolClasses ?? [])
            }
        }
        #endif
        if let resolvedProtocolClasses {
            configuration.protocolClasses = resolvedProtocolClasses
        }
        return configuration
    }

    /// The process-wide API session built from ``make(protocolClasses:)``. The
    /// app's one live client and every account scope's client share it
    /// (`LiveAPIClientFactory`), so one connection pool serves them all.
    public static let sharedSession = URLSession(configuration: make())
}
