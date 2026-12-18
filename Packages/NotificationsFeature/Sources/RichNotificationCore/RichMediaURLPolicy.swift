import Foundation

/// Decides whether a media URL taken from a push payload may be fetched at all.
///
/// The push payload is **attacker-influenceable input**. Even though ChapterFlow's
/// own backend mints these URLs, a spoofed or replayed payload could name any
/// host, and the fetch itself discloses the device IP address and the exact
/// moment a notification arrived — i.e. the user's reading rhythm. This policy
/// is the gate that keeps that disclosure first-party.
public enum RichMediaURLPolicy {

    /// Returns the refusal that applies to `url`, or `nil` when the URL may be
    /// fetched under `budget`.
    public static func refusal(for url: URL, budget: RichMediaBudget) -> RichMediaRefusal? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .hostNotAllowed
        }
        guard components.scheme?.lowercased() == "https" else {
            return .insecureScheme
        }
        // `https://user:password@host/…` — a credential the extension must never forward.
        if components.user != nil || components.password != nil {
            return .embeddedCredentials
        }
        guard budget.allowsHost(components.host) else {
            return .hostNotAllowed
        }
        if let port = components.port, port != 443 {
            return .nonDefaultPort
        }
        return nil
    }
}
