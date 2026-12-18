import Foundation

/// The ChapterFlow web pages the app links to, one constant each (OD-21).
///
/// OD-21 fixes four pages on the web-app host (``DeepLink/webAppDomain``):
/// `/terms`, `/privacy`, `/support` and `/account/billing`; OD-20 adds the Code
/// of Conduct at `/legal/conduct`. Every in-app link to one of these five pages
/// resolves through this type, so a path or host change is a one-line edit
/// pinned by `ChapterFlowWebLinksTests`.
///
/// - ``terms`` and ``privacy``: the paywall footer and the Settings legal rows.
/// - ``terms`` and ``conduct``: the sign-up and provider-button agreement line
///   and the first-run agreement screen (OD-20), through
///   ``resolvingLegalLinks(in:)``.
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
    /// `https://app.chapterflow.ca/legal/conduct`, the Code of Conduct (OD-20).
    public static let conduct = page("/legal/conduct")

    /// Points the relative link targets of localized legal copy at these pages.
    ///
    /// Copy names its links by target (`[Terms of Service](terms)`,
    /// `[Code of Conduct](conduct)`), so one localizable markdown string carries
    /// the whole sentence and no copy carries a URL literal. `terms` and `conduct`
    /// resolve to ``terms`` and ``conduct``; any other link target is removed
    /// rather than followed.
    public static func resolvingLegalLinks(in text: AttributedString) -> AttributedString {
        var resolved = text
        for run in text.runs {
            guard let target = run.link else { continue }
            resolved[run.range].link = legalLinkTargets[target.relativeString]
        }
        return resolved
    }

    private static let legalLinkTargets: [String: URL] = [
        "terms": terms,
        "conduct": conduct,
    ]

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
