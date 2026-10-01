import Foundation

/// The ChapterFlow web pages the app links to, one constant each (OD-21).
///
/// OD-21 fixes exactly these four pages on the web-app host
/// (``DeepLink/webAppDomain``): `/terms`, `/privacy`, `/support` and
/// `/account/billing`. Every in-app link to one of them resolves through this
/// type, so a path or host change is a one-line edit pinned by
/// `ChapterFlowWebLinksTests`.
///
/// - ``terms`` and ``privacy``: the paywall footer and the Settings legal rows.
/// - ``support``: the "purchase needs help" state. It is also the stand-in for the
///   OD-18 support channel until the owner supplies the final support address.
/// - ``accountBilling``: account management for an existing, server-confirmed web
///   (Stripe) subscriber only. It is never a purchase call to action (OD-11).
public enum ChapterFlowWebLinks {
    /// `https://app.chapterflow.ca/terms`
    public static let terms = page("/terms")
    /// `https://app.chapterflow.ca/privacy`
    public static let privacy = page("/privacy")
    /// `https://app.chapterflow.ca/support`
    public static let support = page("/support")
    /// `https://app.chapterflow.ca/account/billing`
    public static let accountBilling = page("/account/billing")

    private static func page(_ path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = DeepLink.webAppDomain
        components.path = path
        guard let url = components.url else {
            preconditionFailure("ChapterFlowWebLinks: invalid static page path \(path)")
        }
        return url
    }
}
