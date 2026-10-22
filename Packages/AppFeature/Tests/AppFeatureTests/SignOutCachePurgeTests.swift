@testable import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import AppFeature

/// Sign-out removes API-origin responses from every cache the API client or
/// `URLSession.shared` can read, and leaves the artwork cache alone
/// (CR2-networking-auth-core-06, invariant 16, red-team M).
///
/// The seeded entry has the deployed chapter route's header,
/// `books/[bookId]/chapters/[chapterNumber]/route.ts:86-89`
/// (`"private, max-age=300, stale-while-revalidate=600"`): the shape a build
/// before the no-cache session left in `URLCache.shared` for account A.
@Suite("Sign-out response cache purge", .serialized)
@MainActor
struct SignOutCachePurgeTests {
    private static let identityA = SessionIdentity(
        subject: "purge-subject-a",
        username: "reader-a",
        email: nil,
        source: .cognitoUserPool
    )!

    /// A mirror whose id token names A (`sub`, `iat`, `exp`): the live wiring's
    /// scope activation sends real requests through `validToken`, which signs out
    /// a session whose token it cannot tie to the identity. An opaque token here
    /// made that spontaneous sign-out race the test's own.
    private static let tokens = makeStackTokens(subject: "purge-subject-a", marker: "purge-a")

    private static func memoryCache() -> URLCache {
        URLCache(memoryCapacity: 4_000_000, diskCapacity: 0)
    }

    private static func seed(_ cache: URLCache, url: String, cacheControl: String) throws -> URLRequest {
        let request = URLRequest(url: try #require(URL(string: url)))
        let response = try #require(HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": cacheControl]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: response, data: Data(#"{"chapter":"A's"}"#.utf8), storagePolicy: .allowed),
            for: request
        )
        return request
    }

    private static func signedInSession() throws -> SessionManager {
        let session = SessionManager(tokenStore: InMemoryTokenStore())
        try session.establishSessionForTesting(identity: identityA, tokens: tokens)
        return session
    }

    @Test("after sign-out, an injected cache seeded with an API-origin response for A holds none; an artwork-origin entry in a separate cache survives")
    func signOutPurgesAPICacheAndKeepsArtwork() async throws {
        let session = try Self.signedInSession()
        let apiCache = Self.memoryCache()
        let artworkCache = Self.memoryCache()
        let chapterForA = try Self.seed(
            apiCache,
            url: "https://app.chapterflow.test/app/api/book/books/shared-book/chapters/1",
            cacheControl: "private, max-age=300, stale-while-revalidate=600"
        )
        let cover = try Self.seed(
            artworkCache,
            url: "https://cdn.chapterflow.test/covers/shared-book.png",
            cacheControl: "public, max-age=3600"
        )
        #expect(await stackEventually { apiCache.cachedResponse(for: chapterForA) != nil }, "the seed must be readable")
        #expect(await stackEventually { artworkCache.cachedResponse(for: cover) != nil })

        let composition = LiveAPIClientComposition(
            config: makeTestValidatedConfig().value,
            tokenProvider: session,
            reporter: NoopCrashReporter(),
            initialSessionState: .signedIn,
            signOutPurgeSource: session,
            responseCaches: [apiCache]
        )

        #expect(await session.signOut())
        #expect(session.authState == .signedOut)

        #expect(await stackEventually { apiCache.cachedResponse(for: chapterForA) == nil },
                "A's private chapter must not survive sign-out")
        #expect(artworkCache.cachedResponse(for: cover) != nil, "the artwork cache is not the API's")
        #expect(composition.responseCachePurge?.purgeCount == 1)
    }

    @Test("a same-account reconnecting round trip keeps the cache untouched (guard)")
    func noPurgeWithoutSignOut() async throws {
        let session = try Self.signedInSession()
        let apiCache = Self.memoryCache()
        let chapterForA = try Self.seed(
            apiCache,
            url: "https://app.chapterflow.test/app/api/book/books/shared-book/chapters/2",
            cacheControl: "private, max-age=300, stale-while-revalidate=600"
        )
        #expect(await stackEventually { apiCache.cachedResponse(for: chapterForA) != nil })
        let composition = LiveAPIClientComposition(
            config: makeTestValidatedConfig().value,
            tokenProvider: session,
            reporter: NoopCrashReporter(),
            initialSessionState: .signedIn,
            signOutPurgeSource: session,
            responseCaches: [apiCache]
        )
        // A same-account round trip through `.reconnecting` ends nothing. The
        // purge observes each state on its own main-actor turn, so give it one
        // while the session is `.reconnecting`.
        await session.reportSessionError(.verifierUnavailable)
        #expect(session.authState == .reconnecting)
        try await Task.sleep(for: .milliseconds(50))
        session.markReconnected()
        #expect(session.authState == .signedIn(Self.identityA))
        try await Task.sleep(for: .milliseconds(50))

        #expect(apiCache.cachedResponse(for: chapterForA) != nil)
        #expect(composition.responseCachePurge?.purgeCount == 0)
    }

    @Test("a verified identity that changes from A to B without a sign-out purges A's responses")
    func verifiedSubjectChangePurges() async throws {
        let session = try Self.signedInSession()
        let apiCache = Self.memoryCache()
        let composition = LiveAPIClientComposition(
            config: makeTestValidatedConfig().value,
            tokenProvider: session,
            reporter: NoopCrashReporter(),
            initialSessionState: .signedIn,
            signOutPurgeSource: session,
            responseCaches: [apiCache]
        )
        let chapterForA = try Self.seed(
            apiCache,
            url: "https://app.chapterflow.test/app/api/book/books/shared-book/chapters/3",
            cacheControl: "private, max-age=300, stale-while-revalidate=600"
        )
        #expect(await stackEventually { apiCache.cachedResponse(for: chapterForA) != nil })

        let identityB = try #require(SessionIdentity(
            subject: "purge-subject-b", username: "reader-b", email: nil, source: .cognitoUserPool
        ))
        try session.establishSessionForTesting(
            identity: identityB,
            tokens: makeStackTokens(subject: "purge-subject-b", marker: "purge-b")
        )

        #expect(await stackEventually { apiCache.cachedResponse(for: chapterForA) == nil },
                "A's private chapter must not survive a switch to B")
        #expect(composition.responseCachePurge?.purgeCount == 1)
    }

    @Test("the live app wiring purges URLCache.shared when the session signs out")
    func liveWiringPurgesSharedCache() async throws {
        // A disk-backed `URLCache` does not drop an entry stored by the SAME
        // process from `removeAllCachedResponses()` (measured; residue from an
        // earlier process, the real pre-package shape, is dropped). So the
        // shared cache is swapped for a memory-only one for this test, which
        // still proves the wiring: `AppEnvironment` → composition → purge of
        // whatever `URLCache.shared` is when the app composes.
        let original = URLCache.shared
        URLCache.shared = Self.memoryCache()
        defer { URLCache.shared = original }
        let session = SessionManager(tokenStore: InMemoryTokenStore())
        let model = makeTestAppModel(session: session)
        try session.establishSessionForTesting(identity: Self.identityA, tokens: Self.tokens)
        // Let the purge observe the signed-in identity before seeding.
        try await Task.sleep(for: .milliseconds(50))
        let residue = try Self.seed(
            URLCache.shared,
            url: "https://app.chapterflow.test/app/api/book/books/residue-\(UUID().uuidString)/chapters/1",
            cacheControl: "private, max-age=300, stale-while-revalidate=600"
        )
        #expect(await stackEventually { URLCache.shared.cachedResponse(for: residue) != nil }, "the seed must be readable")
        // Only the sign-out below may end the session; anything earlier would
        // purge before the residue existed and prove nothing.
        try #require(session.authState == .signedIn(Self.identityA), "the session must still be A's when it signs out")

        await model.signOut()
        #expect(session.authState == .signedOut)

        #expect(await stackEventually { URLCache.shared.cachedResponse(for: residue) == nil },
                "pre-package residue in URLCache.shared must not survive sign-out")
    }
}
