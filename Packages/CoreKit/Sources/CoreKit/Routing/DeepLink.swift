import Foundation

/// A parsed representation of an incoming deep link or universal-link URL.
///
/// Parses the `chapterflow://` custom scheme **and** HTTPS URLs on the two live
/// domains (`chapterflow.ca` and `app.chapterflow.ca`). Parsing an HTTPS form is
/// not the same as iOS delivering it: a Universal Link reaches the app only for
/// the paths the AASA file claims, and at backend `f6c776d` it claims exactly
/// `/pair/accept/*` and `/review` (`app/_lib/apple-app-site-association.ts`).
/// The "HTTPS form" column says which.
///
/// | Custom scheme                                 | HTTPS form (same path)                 | Destination              |
/// |-----------------------------------------------|----------------------------------------|--------------------------|
/// | `chapterflow://pair/accept/{code}`            | Universal Link (claimed)               | ``pairAccept(code:)``    |
/// | `chapterflow://review`                        | Universal Link (claimed)               | ``review``               |
/// | `chapterflow://pair/{code}`                   | parsed, not yet claimed (web form)     | ``pairAccept(code:)``    |
/// | `chapterflow://book/{id}`                     | parsed, not yet claimed                | ``book(id:)``            |
/// | `chapterflow://book/{id}/chapter/{n}`         | parsed, not yet claimed                | ``chapter(bookId:chapter:)`` |
/// | `chapterflow://book/library/{id}`             | parsed, not yet claimed (web form)     | ``book(id:)``            |
/// | `chapterflow://book/library/{id}/chapter/{n}` | parsed, not yet claimed (web form)     | ``chapter(bookId:chapter:)`` |
/// | `chapterflow://book/library`                  | parsed, not yet claimed (web form)     | ``library``              |
/// | `chapterflow://paywall`                       | parsed, not yet claimed                | ``paywall``              |
/// | `chapterflow://journey/{id}`                  | parsed, not yet claimed                | ``journey(id:)``         |
/// | `chapterflow://event/{id}`                    | parsed, not yet claimed                | ``event(id:)``           |
/// | `chapterflow://library`                       | parsed, not yet claimed                | ``library``              |
/// | `chapterflow://profile[/*]`                   | parsed, not yet claimed                | ``profile``              |
/// | `chapterflow://engagement`                    | parsed, not yet claimed                | ``engagement``           |
/// | `chapterflow://notifications`                 | parsed, not yet claimed                | ``notifications``        |
///
/// `library`, `home` and `settings` are the web's own `/book/<page>` names and
/// are never a book id (``RouteValue/reservedBookWords``): `/book/home` and
/// `/book/settings` name nothing (``unknown(_:)``).
///
/// Every value a link carries (book id, pair code, journey, event, commitment
/// and scenario id) must pass ``RouteValue`` on its percent-DECODED form, and a
/// chapter number must be positive; a link whose value fails parses to
/// ``unknown(_:)`` and opens nothing (CL-061).
///
/// The server's push and inbox route vocabulary (`docs/ios/PUSH-CONTRACT.md`
/// §5 and the id-less hubs `_lib/push-payload-core.ts` `routeSpecFor` emits)
/// parses on the custom scheme only (custom scheme only: no HTTPS form).
///
/// | Custom scheme (server route)               | Destination                        |
/// |--------------------------------------------|------------------------------------|
/// | `chapterflow://home`                       | ``home``                           |
/// | `chapterflow://progress`                   | ``progress``                       |
/// | `chapterflow://progress/streak`            | ``streak``                         |
/// | `chapterflow://progress/tier`              | ``tier``                           |
/// | `chapterflow://progress/achievements`      | ``achievements``                   |
/// | `chapterflow://journeys/{id}`              | ``journey(id:)``                   |
/// | `chapterflow://events`                     | ``events``                         |
/// | `chapterflow://events/{id}`                | ``event(id:)``                     |
/// | `chapterflow://commitments`                | ``commitments``                    |
/// | `chapterflow://commitments/{id}`           | ``commitment(id:)``                |
/// | `chapterflow://scenarios`                  | ``scenarios``                      |
/// | `chapterflow://scenarios/{id}`             | ``scenario(id:)``                  |
/// | `chapterflow://partner`                    | ``partner``                        |
///
/// Both `chapterflow.ca` and `app.chapterflow.ca` are accepted so that links
/// from either origin open the app. Both domains need `applinks:` entries in
/// the entitlement **and** an AASA file served by the web team (B7). The
/// `chapterflow://` custom scheme works independently of that deploy.
///
/// Gift (`/gift/{code}`) and referral (`/ref/{code}`) links name no destination:
/// OD-11 removed in-app gift redemption and cut referrals, so both parse to
/// ``unknown(_:)`` like any other path this table does not list.
///
/// iOS has no deferred deep-link API — a code link that sends a new user
/// through the App Store loses the code. The pair/accept flow therefore always
/// shows a manual "Enter a code" fallback.
public enum DeepLink: Sendable, Equatable {
    case book(id: String)
    case chapter(bookId: String, chapter: Int)
    case pairAccept(code: String)
    case review
    /// Opens the paywall / upgrade screen.
    case paywall
    /// Opens a specific journey by server-assigned ID.
    case journey(id: String)
    /// Opens a specific seasonal event by server-assigned ID.
    case event(id: String)
    /// Opens the Library tab.
    case library
    /// Opens the Profile tab (social, pairs, engagement).
    case profile
    /// Opens the Home tab at the engagement/progress dashboard.
    case engagement
    /// Opens the notification inbox (P9.4).
    case notifications
    /// Home / continue reading (`chapterflow://home`).
    case home
    /// The progress hub (`chapterflow://progress`).
    case progress
    /// The streak screen (`chapterflow://progress/streak`).
    case streak
    /// The tier screen (`chapterflow://progress/tier`).
    case tier
    /// The achievements (badges) screen (`chapterflow://progress/achievements`).
    case achievements
    /// The seasonal-events hub (`chapterflow://events`): the active event, if any.
    case events
    /// The commitments list (`chapterflow://commitments`).
    case commitments
    /// One commitment's check-in (`chapterflow://commitments/{id}`).
    case commitment(id: String)
    /// The scenarios hub (`chapterflow://scenarios`).
    case scenarios
    /// One submitted scenario (`chapterflow://scenarios/{submissionId}`).
    case scenario(id: String)
    /// The reading partner (`chapterflow://partner`).
    case partner
    /// A URL we recognize the scheme or domain of but can't map to a known destination.
    case unknown(URL)

    /// The custom URL scheme the app registers.
    public static let scheme = "chapterflow"

    /// All web domains from which Universal Links are accepted.
    ///
    /// Both `chapterflow.ca` (root / marketing domain) and `app.chapterflow.ca`
    /// (the hosted web app) are included so that links from either origin open
    /// the app correctly. Both must appear in the `com.apple.developer.associated-domains`
    /// entitlement (`applinks:chapterflow.ca` and `applinks:app.chapterflow.ca`).
    public static let universalLinkDomains: Set<String> = [
        "chapterflow.ca",
        "app.chapterflow.ca",
    ]

    /// The primary web-app domain used when constructing `webpageURL` for Handoff,
    /// so non-iOS devices can continue reading in a browser.
    public static let webAppDomain = "app.chapterflow.ca"

    /// Parses a URL into a `DeepLink`.
    ///
    /// Accepts the `chapterflow://` custom-scheme links **and** HTTPS Universal
    /// Links on `chapterflow.ca` or `app.chapterflow.ca`.
    /// Returns `nil` for any other URL (wrong scheme or wrong domain).
    public init?(url: URL) {
        let scheme = url.scheme?.lowercased()
        let isCustomScheme = scheme == DeepLink.scheme
        let isUniversalLink = scheme == "https"
            && DeepLink.universalLinkDomains.contains(url.host?.lowercased() ?? "")
        guard isCustomScheme || isUniversalLink else { return nil }
        let segs = DeepLink.segments(from: url, isUniversalLink: isUniversalLink)
        if isCustomScheme, let serverRoute = DeepLink.parseServerRoute(segments: segs, url: url) {
            self = serverRoute
            return
        }
        self = DeepLink.parse(segments: segs, url: url)
    }

    // MARK: - Private parsing helpers

    /// Extracts the ordered path segments for routing.
    ///
    /// Custom scheme (`chapterflow://book/abc`): host is the first segment.
    /// Universal Link (`https://app.chapterflow.ca/book/abc`): host is the domain;
    /// segments come from path components only.
    private static func segments(from url: URL, isUniversalLink: Bool) -> [String] {
        if isUniversalLink {
            return url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        }
        var result: [String] = []
        if let host = url.host, !host.isEmpty { result.append(host) }
        result.append(contentsOf: url.pathComponents.filter { $0 != "/" && !$0.isEmpty })
        return result
    }

    private static func parse(segments: [String], url: URL) -> DeepLink {
        switch segments.first {
        case "book":          return parseBook(segments: segments, url: url)
        case "pair":          return parsePair(segments: segments, url: url)
        case "review":        return parseExactFixed(segments, url: url, route: .review)
        case "paywall":       return parseExactFixed(segments, url: url, route: .paywall)
        // Journey/event destination precision belongs to WP-NAV-01B. Preserve
        // their existing safe tab fallback without widening this slice.
        case "journey":       return parseLegacyCode(segments, url: url, kind: .journeyId) { .journey(id: $0) }
        case "event":         return parseLegacyCode(segments, url: url, kind: .eventId) { .event(id: $0) }
        case "library":       return parseExactFixed(segments, url: url, route: .library)
        case "profile":       return .profile
        case "engagement":    return .engagement
        case "notifications": return parseExactFixed(segments, url: url, route: .notifications)
        default:              return .unknown(url)
        }
    }

    /// The server's route vocabulary (custom scheme only), or `nil` when the
    /// first segment is not one of its roots, so the table above parses it.
    private static func parseServerRoute(segments: [String], url: URL) -> DeepLink? {
        switch segments.first {
        case "home":        return parseExactFixed(segments, url: url, route: .home)
        case "partner":     return parseExactFixed(segments, url: url, route: .partner)
        case "progress":    return parseProgress(segments: segments, url: url)
        case "journeys":    return parseServerItem(segments, url: url, hub: nil, kind: .journeyId) { .journey(id: $0) }
        case "events":      return parseServerItem(segments, url: url, hub: .events, kind: .eventId) { .event(id: $0) }
        case "commitments":
            return parseServerItem(segments, url: url, hub: .commitments, kind: .commitmentId) { .commitment(id: $0) }
        case "scenarios":   return parseServerItem(segments, url: url, hub: .scenarios, kind: .scenarioId) { .scenario(id: $0) }
        default:            return nil
        }
    }

    private static func parseProgress(segments: [String], url: URL) -> DeepLink {
        switch segments.count {
        case 1: return .progress
        case 2:
            switch segments[1] {
            case "streak":       return .streak
            case "tier":         return .tier
            case "achievements": return .achievements
            default:             return .unknown(url)
            }
        default: return .unknown(url)
        }
    }

    /// `<root>` is the hub (or unknown when the root has none) and
    /// `<root>/<id>` the item; anything longer names no destination.
    private static func parseServerItem(
        _ segments: [String],
        url: URL,
        hub: DeepLink?,
        kind: RouteValue.Kind,
        make: (String) -> DeepLink
    ) -> DeepLink {
        switch segments.count {
        case 1: return hub ?? .unknown(url)
        case 2 where RouteValue.isValid(segments[1], as: kind): return make(segments[1])
        default: return .unknown(url)
        }
    }

    /// `book/{id}[/chapter/{n}]`, and the web's `book/library[/{id}[/chapter/{n}]]` (V2-08).
    private static func parseBook(segments: [String], url: URL) -> DeepLink {
        guard segments.count >= 2 else { return .unknown(url) }
        guard segments[1] == "library" else {
            return parseBookItem(Array(segments.dropFirst()), url: url)
        }
        // `/book/library` is the web's library page, never a book named "library".
        return segments.count == 2 ? .library : parseBookItem(Array(segments.dropFirst(2)), url: url)
    }

    /// `{id}` or `{id}/chapter/{n}`, with the id validated and the chapter positive.
    private static func parseBookItem(_ rest: [String], url: URL) -> DeepLink {
        guard let id = rest.first, RouteValue.isValid(id, as: .bookId) else { return .unknown(url) }
        if rest.count == 1 {
            return .book(id: id)
        }
        guard rest.count == 3,
              rest[1] == "chapter",
              let chapter = Int(rest[2]),
              RouteValue.isValidChapter(chapter) else {
            return .unknown(url)
        }
        return .chapter(bookId: id, chapter: chapter)
    }

    /// `pair/accept/{code}`, and the web-minted `pair/{code}` (V2-08).
    private static func parsePair(segments: [String], url: URL) -> DeepLink {
        let code: String
        switch segments.count {
        case 3 where segments[1] == "accept": code = segments[2]
        case 2 where segments[1] != "accept": code = segments[1]
        default: return .unknown(url)
        }
        return RouteValue.isValid(code, as: .pairCode) ? .pairAccept(code: code) : .unknown(url)
    }

    private static func parseExactFixed(
        _ segments: [String],
        url: URL,
        route: DeepLink
    ) -> DeepLink {
        segments.count == 1 ? route : .unknown(url)
    }

    private static func parseLegacyCode(
        _ segments: [String],
        url: URL,
        kind: RouteValue.Kind,
        make: (String) -> DeepLink
    ) -> DeepLink {
        guard segments.count >= 2, RouteValue.isValid(segments[1], as: kind) else { return .unknown(url) }
        return make(segments[1])
    }
}
