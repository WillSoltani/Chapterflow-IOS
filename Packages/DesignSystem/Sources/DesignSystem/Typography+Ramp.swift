import SwiftUI

/// The ratified ChapterFlow type ramp (DESIGN_LANGUAGE_SPEC §Typography).
///
/// Each role maps 1:1 to an Apple text style so Dynamic Type scaling is free —
/// feature code never specifies point sizes. `display` (and reader contexts)
/// may opt into the serif design (`New York`) for book titles; everything else
/// is SF Pro.
///
/// This ramp is the spec-faithful superset of the older ``CFEditorialTextRole``
/// (which remains for existing callers and maps a smaller set of roles). New UI
/// should prefer `CFTextStyle`.
public enum CFTextStyle: String, CaseIterable, Hashable, Sendable {
    case display
    case titleXL
    case title
    case titleS
    case headline
    case body
    case callout
    case subhead
    case footnote
    case caption

    /// The Apple text style that drives Dynamic Type scaling for this role.
    public var textStyle: Font.TextStyle {
        switch self {
        case .display: .largeTitle
        case .titleXL: .title
        case .title: .title2
        case .titleS: .title3
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subhead: .subheadline
        case .footnote: .footnote
        case .caption: .caption
        }
    }

    /// Default weight per role. Spec rule: max two weights per screen
    /// (regular + semibold); bold is reserved for `display`.
    public var weight: Font.Weight {
        switch self {
        case .display: .bold
        case .titleXL, .title, .titleS, .headline: .semibold
        case .body, .callout, .subhead, .footnote, .caption: .regular
        }
    }

    /// Whether serif is the natural default for this role (book-title contexts).
    public var prefersSerif: Bool {
        self == .display
    }

    /// Resolved SwiftUI font. Pass `serif: true` for reader/book-title contexts
    /// (`New York`); the default follows ``prefersSerif``.
    public func font(serif: Bool) -> Font {
        .system(textStyle, design: serif ? .serif : .default, weight: weight)
    }

    /// Resolved font using the role's natural design (serif only for `display`).
    public var font: Font {
        font(serif: prefersSerif)
    }
}

public extension Font {
    /// Semantic type-ramp accessor: `Font.cf(.headline)`.
    static func cf(_ style: CFTextStyle, serif: Bool = false) -> Font {
        style.font(serif: serif)
    }
}

public extension View {
    /// Applies a spec type-ramp role as this view's font.
    func cfTextStyle(_ style: CFTextStyle, serif: Bool = false) -> some View {
        font(style.font(serif: serif))
    }
}
