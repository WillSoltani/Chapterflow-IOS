@testable import AuthKit
import CoreKit
import Foundation
@testable import Networking
import Persistence
import Testing
@testable import AppFeature

/// The production-composed API session keeps no response cache
/// (CR2-networking-auth-core-06, invariant 14, red-team L, AppFeature half).
///
/// `LiveAPIClientComposition` builds the app's one live client for
/// `AppEnvironment` and, through `LiveAPIClientFactory`, every `SessionScope`'s
/// client on the same session. The deployed chapter route answers
/// `private, max-age=300, stale-while-revalidate=600`
/// (`books/[bookId]/chapters/[chapterNumber]/route.ts:86-89`), which a cache on
/// that session could replay across accounts. The transport-level proof is
/// Networking `APISessionCacheIsolationTests`.
@Suite("Production API session isolation")
@MainActor
struct APISessionIsolationTests {
    private func composition() -> LiveAPIClientComposition {
        LiveAPIClientComposition(
            config: makeTestValidatedConfig().value,
            tokenProvider: SessionManager(tokenStore: InMemoryTokenStore()),
            reporter: NoopCrashReporter(),
            initialSessionState: .signedOut
        )
    }

    @Test("the production composition's session has no URLCache and ignores local cache data")
    func productionSessionHasNoCache() {
        let session = composition().clientFactory.session
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(session !== URLSession.shared)
    }

    @Test("every account scope's client rides the composition's one no-cache session")
    func scopeFactorySharesTheNoCacheSession() {
        let first = composition()
        let second = composition()
        // Both compositions (the app's, and any rebuilt one) share the process
        // API session; the factory hands that same session to every scope.
        #expect(first.clientFactory.session === APIURLSessionConfiguration.sharedSession)
        #expect(second.clientFactory.session === first.clientFactory.session)
    }

    @Test("AppEnvironment's live client rides the no-cache API session")
    func appEnvironmentUsesTheNoCacheSession() async throws {
        let model = makeTestAppModel(session: SessionManager(tokenStore: InMemoryTokenStore()))
        // `AppConfigService` holds the client `AppEnvironment` composed.
        let held = Mirror(reflecting: model.environment.appConfigService)
            .children.first { $0.label == "apiClient" }?.value
        let client = try #require(held as? APIClient, "AppConfigService must hold the composed live APIClient")
        let session = await client.session
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(session !== URLSession.shared)
    }
}
