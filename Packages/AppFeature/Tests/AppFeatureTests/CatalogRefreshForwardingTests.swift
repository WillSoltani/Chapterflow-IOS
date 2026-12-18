import AuthKit
import CoreKit
import Foundation
import LibraryFeature
import Models
import Networking
import Persistence
import Testing
@testable import AppFeature

/// The two forwarding wrappers in front of the catalog pass a user's refresh
/// through (CR1-thin-feature-correctness-07, invariant 16).
///
/// Both refresh seams ship with protocol-extension defaults that are correct for
/// a conformer with no cache and wrong for a wrapper: `APIClientProtocol`'s
/// `sendBypassingCache` defaults to a plain `send` (which `URLCache` can answer),
/// and `LibraryRepository.refreshCatalog()` defaults to the cache-first
/// `loadCatalog()`. The signed-in `LiveLibraryRepository` talks through
/// `SessionScopedAPIClient` (`SessionScope.swift`), and a guest's through
/// `GuestPublicLibraryRepository`, so either wrapper taking the default would
/// quietly turn pull-to-refresh back into a cached read.
@Suite("Catalog refresh — forwarding wrappers")
@MainActor
struct CatalogRefreshForwardingTests {

    private static let catalogJSON = Data("""
    {"books":[{"bookId":"b-refresh","title":"Refreshed","author":"A. Author","categories":["Focus"],"tags":[],"variantFamily":"emh"}]}
    """.utf8)

    @Test("SessionScopedAPIClient forwards the bypassing send to its base")
    func sessionScopedClientForwardsBypass() async throws {
        let (session, context) = try Self.signedInSession(subject: "account-a")
        let base = MockAPIClient()
        await base.setStub(.success(Self.catalogJSON), for: "/book/books")
        let client = SessionScopedAPIClient(
            base: base, context: context, session: session, permit: SessionWorkPermit()
        )

        let response: CatalogResponse = try await client.sendBypassingCache(Endpoints.getBooks())

        #expect(response.books.map(\.bookId) == ["b-refresh"])
        #expect(
            await base.cacheBypassingPaths == ["/book/books"],
            "the wrapper's call landed on the non-bypassing default"
        )
    }

    @Test("a signed-in LiveLibraryRepository's refresh reaches the base client as a cache-bypassing GET")
    func signedInRepositoryRefreshBypasses() async throws {
        let (session, context) = try Self.signedInSession(subject: "account-a")
        let base = MockAPIClient()
        await base.setStub(.success(Self.catalogJSON), for: "/book/books")
        let client = SessionScopedAPIClient(
            base: base, context: context, session: session, permit: SessionWorkPermit()
        )
        let repository = LiveLibraryRepository(
            client: client,
            reachability: ReachabilityService(),
            connectivityCheck: { true }
        )

        let payload = try await repository.refreshCatalog()

        #expect(payload.origin == .network)
        #expect(payload.value.map(\.bookId) == ["b-refresh"])
        #expect(await base.cacheBypassingPaths == ["/book/books"])
    }

    @Test("the guest facade forwards refreshCatalog to the repository it wraps")
    func guestFacadeForwardsRefresh() async throws {
        let base = RefreshCountingRepository()
        let guest = GuestPublicLibraryRepository(base: base)

        let payload = try await guest.refreshCatalog()

        #expect(payload.origin == .network)
        #expect(await base.refreshCalls == 1, "the guest's refresh must reach the wrapped repository's refresh")
        #expect(await base.loadCalls == 0, "a cache-first read is not a refresh")
    }

    // MARK: - Session helpers (as SessionScopedAPIClientTests builds them)

    private static func signedInSession(subject: String) throws -> (SessionManager, AccountContext) {
        let identity = try #require(SessionIdentity(
            subject: subject, username: nil, email: nil, source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identity
        )
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "chapterflowtestsclient12345",
            cognitoDomain: "auth.chapterflow.test"
        )
        guard case let .valid(validated) = config.validate() else {
            throw SetupError.invalidConfiguration
        }
        return (session, AccountContext(identity: identity, config: validated))
    }

    private enum SetupError: Error {
        case invalidConfiguration
    }
}

/// Counts which catalog read path a wrapper took.
private actor RefreshCountingRepository: LibraryRepository {
    private(set) var loadCalls = 0
    private(set) var refreshCalls = 0

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        loadCalls += 1
        return LibraryPayload(value: [], origin: .cache)
    }

    func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        refreshCalls += 1
        return LibraryPayload(value: [], origin: .network)
    }

    func getCatalog() async throws -> [BookCatalogItem] { [] }
    func getProgressOverview() async throws -> ProgressOverviewResponse { ProgressOverviewResponse(progress: []) }
    func getSaved() async throws -> [String] { [] }
    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] { [] }
    func getSearchIndex() async throws -> SearchIndexResponse { SearchIndexResponse(books: []) }
}
