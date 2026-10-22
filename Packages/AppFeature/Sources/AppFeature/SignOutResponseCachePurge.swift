import AuthKit
import Foundation
import Networking
import Observation

/// Removes API-origin responses from every `URLCache` the API client or
/// `URLSession.shared` can read when the session signs out
/// (CR2-networking-auth-core-06, invariant 16).
///
/// The API session itself keeps no cache (``APIURLSessionConfiguration``), but
/// builds before it ran on `URLSession.shared`, whose `URLCache.shared` may still
/// hold an account's private chapter and quiz bodies. `URLCache` cannot list
/// its entries, so the purge clears each of those caches whole. That residue was
/// written by an earlier process, and a disk-backed cache drops such entries on
/// `removeAllCachedResponses()`; nothing in this process writes an API response
/// to them any more. The artwork cache is a separate `URLCache` owned by
/// `BookArtworkLoader` and is never in this list, so covers survive a sign-out.
///
/// It watches `SessionManager.authState` rather than hooking the sign-out call:
/// every path that ends a session (sign-out, a deleted account, a genuine
/// restore failure) lands in `.signedOut`, and a verified identity that changes
/// without one is purged too. The observation re-arms itself for the life of the
/// session manager.
@MainActor
final class SignOutResponseCachePurge {
    /// The caches a live app can read API responses from: `URLCache.shared` (and
    /// the shared session's cache, should it differ) plus any cache the API
    /// session were ever given.
    static func liveCaches() -> [URLCache] {
        var caches = [URLCache.shared]
        let candidates = [
            URLSession.shared.configuration.urlCache,
            APIURLSessionConfiguration.sharedSession.configuration.urlCache,
        ]
        for case let cache? in candidates where !caches.contains(where: { $0 === cache }) {
            caches.append(cache)
        }
        return caches
    }

    private let session: SessionManager
    private let caches: [URLCache]
    private var lastSignedInSubject: String?

    #if DEBUG
    /// How many purges ran (read by tests; not compiled into Release).
    private(set) var purgeCount = 0
    #endif

    /// Starts watching `session`. The returned purge keeps itself alive through
    /// its own observation, so a caller may drop it.
    @discardableResult
    static func start(session: SessionManager, caches: [URLCache]) -> SignOutResponseCachePurge {
        let purge = SignOutResponseCachePurge(session: session, caches: caches)
        if case .signedIn(let identity) = session.authState {
            purge.lastSignedInSubject = identity.subject
        }
        purge.observe()
        return purge
    }

    private init(session: SessionManager, caches: [URLCache]) {
        self.session = session
        self.caches = caches
    }

    private func observe() {
        withObservationTracking {
            _ = session.authState
        } onChange: { [self] in
            // `onChange` runs before the new value is stored: read it on the
            // next main-actor turn, then re-arm.
            Task { @MainActor in
                self.evaluate()
                self.observe()
            }
        }
    }

    private func evaluate() {
        switch session.authState {
        case .signedOut:
            purge()
            lastSignedInSubject = nil
        case .signedIn(let identity):
            if let previous = lastSignedInSubject, previous != identity.subject {
                purge()
            }
            lastSignedInSubject = identity.subject
        case .unknown, .reauthRequired, .reconnecting:
            // Transitional or same-account states: nothing has ended yet.
            break
        }
    }

    private func purge() {
        for cache in caches {
            cache.removeAllCachedResponses()
        }
        #if DEBUG
        purgeCount += 1
        #endif
    }
}
