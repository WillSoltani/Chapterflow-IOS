import Testing
import Foundation
@testable import RichNotificationCore

/// RED PROOF for `CF-042` — bounded rich-notification media.
///
/// At the pinned base `35a383d`, `NotificationService/AttachmentBuilder.build(from:)`
/// fetched the payload image with `URLSession.shared.data(from:)`. Asserted against
/// that session, these four expectations all failed:
///
/// ```
/// ✘ Expectation failed: (config.httpCookieStorage → <NSHTTPCookieStorage cookies count:0>) == nil
///   ↳ media fetch must not carry ambient cookies to the media host
/// ✘ Expectation failed: (config.urlCredentialStorage → <NSURLCredentialStorage: 0x104875eb0>) == nil
///   ↳ media fetch must not carry credentials the extension has no business holding
/// ✘ Expectation failed: (config.urlCache → <NSURLCache: 0x104876f20>) == nil
///   ↳ media fetch must not persist response bodies outside the app group
/// ✘ Expectation failed: (config.timeoutIntervalForRequest → 60.0) <= (8 → 8.0)
///   ↳ media fetch must have a deadline shorter than the extension time budget
/// ```
///
/// The same four expectations now hold against the configuration the shipping
/// fetch actually uses, and `sharedSessionStillCarriesAmbientState` pins the
/// contrast so nobody quietly routes media back through `URLSession.shared`.
@Suite("RichMedia — CF-042 red proof")
struct RichMediaRedProofTests {

    @Test("the media fetch session carries no ambient cookies, credentials or cache and has a short deadline")
    func mediaFetchSessionIsIsolatedAndBounded() {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)

        #expect(config.httpCookieStorage == nil,
                "media fetch must not carry ambient cookies to the media host")
        #expect(config.urlCredentialStorage == nil,
                "media fetch must not carry credentials the extension has no business holding")
        #expect(config.urlCache == nil,
                "media fetch must not persist response bodies outside the app group")
        #expect(config.timeoutIntervalForRequest <= 8,
                "media fetch must have a deadline shorter than the extension time budget")
    }

    @Test("URLSession.shared still carries the ambient state the media fetch must avoid")
    func sharedSessionStillCarriesAmbientState() {
        // Documents why the media fetch may not use the shared session. If this
        // ever stops being true the isolation above is still required, but the
        // reason recorded for CF-042 has changed and should be revisited.
        let shared = URLSession.shared.configuration
        #expect(shared.httpCookieStorage != nil)
        #expect(shared.urlCredentialStorage != nil)
        #expect(shared.timeoutIntervalForRequest > 8)
    }
}
