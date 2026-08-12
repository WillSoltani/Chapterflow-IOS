import Foundation
import os

/// Re-applies the host allow-list to every redirect the media fetch is offered.
///
/// `RichMediaURLPolicy` vets the URL the *payload* named. That is only half the
/// bound: `URLSession` follows up to 20 redirects on its own, and the policy
/// never sees the hops. Without this delegate a first-party URL answering
///
/// ```
/// 302 Location: https://tracker.example.com/pixel.png
/// ```
///
/// would open a socket to `tracker.example.com`, handing a third party the
/// device IP, the exact instant the notification arrived — i.e. the user's
/// reading rhythm — and, if it served a plausible image, the notification would
/// be enriched with off-allow-list media. CDN media URLs really do `302` to a
/// signed object-store host on another domain, so this is the ordinary case,
/// not an exotic one.
///
/// The rule is therefore: **every** hop is vetted by exactly the same policy as
/// the first URL. A hop that fails it is cut with `completionHandler(nil)`, so
/// `URLSession` never creates a task for the new host and no socket is opened,
/// and the refusal is recorded so the fetch reports `.redirectNotAllowed`
/// rather than an anonymous transport failure. Either way the extension
/// degrades to the plain notification.
///
/// Hops that pass are still stripped of `Authorization` and `Cookie` — the
/// media session sets neither, so this is belt-and-braces against a future
/// caller that does — matching `BookArtworkLoader`'s redirect guard.
final class RichMediaRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {

    private let budget: RichMediaBudget
    /// Set when a hop is cut, so the caller can name the bound that fired.
    private let cut = OSAllocatedUnfairLock<RichMediaRefusal?>(initialState: nil)

    init(budget: RichMediaBudget) {
        self.budget = budget
        super.init()
    }

    /// The refusal recorded when a hop was cut, or `nil` when none was.
    var refusal: RichMediaRefusal? {
        cut.withLock { $0 }
    }

    /// Whether `url` may be fetched at all — the same question, and the same
    /// answer, as for the URL the payload named. Static and pure so the decision
    /// is assertable without a session.
    static func allows(_ url: URL?, budget: RichMediaBudget) -> Bool {
        guard let url else { return false }
        return RichMediaURLPolicy.refusal(for: url, budget: budget) == nil
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard Self.allows(request.url, budget: budget) else {
            cut.withLock { $0 = .redirectNotAllowed }
            // Nil stops the chain here: no task, and so no socket, for that host.
            completionHandler(nil)
            return
        }

        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.httpShouldHandleCookies = false
        completionHandler(sanitized)
    }
}
