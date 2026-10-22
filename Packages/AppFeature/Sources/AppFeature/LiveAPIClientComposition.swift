import AuthKit
import CoreKit
import Foundation
import Networking

/// Owns the one live API client and its bounded, privacy-safe observer graph.
///
/// Tests can inject a URL session and crash reporter without changing the live
/// composition used by `AppModel`. The default session is the no-cache API
/// session (``APIURLSessionConfiguration``), so no private response is ever
/// answered from a local cache, for this client or any account scope's.
struct LiveAPIClientComposition {
    let client: APIClient
    let healthRecorder: APIObservationHealthRecorder
    let clientFactory: LiveAPIClientFactory
    /// Clears API-origin cache residue whenever `signOutPurgeSource` signs out.
    let responseCachePurge: SignOutResponseCachePurge?

    @MainActor
    init(
        config: AppConfig,
        tokenProvider: any TokenProviding,
        session: URLSession = APIURLSessionConfiguration.sharedSession,
        reporter: any CrashReporter,
        initialSessionState: APIObservationSessionState,
        signOutPurgeSource: SessionManager? = nil,
        responseCaches: [URLCache] = SignOutResponseCachePurge.liveCaches()
    ) {
        let healthRecorder = APIObservationHealthRecorder(
            initialSessionState: initialSessionState
        )
        let observer = CompositeAPIClientObserver([
            healthRecorder,
            CrashBreadcrumbAPIObserver(reporter: reporter),
        ])

        let clientFactory = LiveAPIClientFactory(
            config: config,
            session: session,
            observer: observer
        )
        self.healthRecorder = healthRecorder
        self.clientFactory = clientFactory
        client = clientFactory.make(tokenProvider: tokenProvider)
        responseCachePurge = signOutPurgeSource.map {
            SignOutResponseCachePurge.start(session: $0, caches: responseCaches)
        }
    }
}

/// Recreates the exact live networking stack with an account-bound token
/// provider while sharing the process-long, privacy-safe observer graph.
struct LiveAPIClientFactory: Sendable {
    let config: AppConfig
    let session: URLSession
    let observer: any APIClientObserver

    func make(tokenProvider: any TokenProviding) -> APIClient {
        APIClient(
            config: config,
            tokenProvider: tokenProvider,
            session: session,
            observer: observer
        )
    }
}
