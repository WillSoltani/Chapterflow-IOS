import Foundation

/// The one validator every inbound route value passes before it can become a
/// navigation request, a pending route, a reading flow or a tab change (CL-061).
///
/// Inbound values come from links, universal links, Spotlight, Handoff
/// `userInfo`, push and inbox URLs and widget URLs. `URL.pathComponents`
/// percent-DECODES them (`a%2Fb` arrives as `a/b`), so the check runs on the
/// decoded value. A value that fails is dropped: the link changes nothing.
///
/// Every kind applies the same base rules, so no kind is looser than another:
/// - not empty, at most ``maximumLength`` characters;
/// - not exactly `.` or `..`;
/// - no `/ ? # % \`, no whitespace, no control character, ASCII only.
///
/// A book id additionally is never one of the web's own `/book/...` page names
/// (``reservedBookWords``). A chapter number is positive.
public enum RouteValue {
    /// The kind of value a route carries.
    public enum Kind: Sendable, CaseIterable {
        case bookId
        case pairCode
        case journeyId
        case eventId
        case commitmentId
        case scenarioId
    }

    /// The longest value any kind accepts.
    public static let maximumLength = 128

    /// The web app's `/book/<page>` names (`app/book/library`, `/home`,
    /// `/settings` at backend `f6c776d`): never a book id.
    public static let reservedBookWords: Set<String> = ["library", "home", "settings"]

    private static let forbiddenScalars: Set<Unicode.Scalar> = ["/", "?", "#", "%", "\\"]

    /// Whether `value` (already percent-decoded) is acceptable as `kind`.
    public static func isValid(_ value: String, as kind: Kind) -> Bool {
        guard passesBaseRules(value) else { return false }
        switch kind {
        case .bookId:
            return !reservedBookWords.contains(value)
        case .pairCode, .journeyId, .eventId, .commitmentId, .scenarioId:
            return true
        }
    }

    /// Whether `chapter` names a chapter (chapters are numbered from 1).
    public static func isValidChapter(_ chapter: Int) -> Bool {
        chapter > 0
    }

    private static func passesBaseRules(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maximumLength, value != ".", value != ".." else {
            return false
        }
        for scalar in value.unicodeScalars {
            guard scalar.isASCII,
                  !forbiddenScalars.contains(scalar),
                  !CharacterSet.whitespacesAndNewlines.contains(scalar),
                  !CharacterSet.controlCharacters.contains(scalar) else {
                return false
            }
        }
        return true
    }
}
