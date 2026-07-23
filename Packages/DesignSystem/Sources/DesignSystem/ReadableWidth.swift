import SwiftUI

/// Caps a prose surface's measure at a comfortable line length
/// (DESIGN_LANGUAGE_SPEC §Typography: line length ≤ ~70 characters).
///
/// On wide layouts (iPad, landscape) an uncapped column runs far past the
/// readable measure. This constrains `maxWidth` to roughly `characters` ems and
/// centers the column, while scaling with Dynamic Type via `@ScaledMetric` so
/// the measure grows with the reader's chosen text size.
public struct ReadableWidthModifier: ViewModifier {
    private let characters: CGFloat
    private let alignment: Alignment

    /// Approximate average glyph advance at `.body`, in points. Scales with
    /// Dynamic Type so the character-count measure holds across text sizes.
    @ScaledMetric(relativeTo: .body) private var emWidth: CGFloat = 8.5

    public init(characters: CGFloat, alignment: Alignment) {
        self.characters = characters
        self.alignment = alignment
    }

    public func body(content: Content) -> some View {
        content
            .frame(maxWidth: characters * emWidth, alignment: alignment)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

public extension View {
    /// Constrains this view to a readable measure (default ≤ 70 characters) and
    /// centers it in the available width. Use on prose surfaces.
    func readableWidth(_ characters: CGFloat = 70, alignment: Alignment = .leading) -> some View {
        modifier(ReadableWidthModifier(characters: characters, alignment: alignment))
    }
}
