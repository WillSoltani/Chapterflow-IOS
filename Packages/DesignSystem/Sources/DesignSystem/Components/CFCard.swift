import SwiftUI

/// A surface-level container card for a grouped page (`cfGroupedBackground`).
///
/// The fill is opaque. A material only blurs what is behind it, and behind a
/// card there is just the flat page, so a material card came out in almost the
/// page's own colour, with faint bands at its edges. Being opaque it is also the
/// same card under Reduce Transparency.
public struct CFCard<Content: View>: View {
    /// White on the light grouped page; the lightest system background in Dark.
    static var fill: Color { .cfTertiaryBackground }

    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.cfSpacing16)
            .background(Self.fill, in: RoundedRectangle(cornerRadius: .cfRadius16))
    }
}

// MARK: - Preview

#Preview("CFCard — light") {
    ScrollView {
        VStack(spacing: .cfSpacing16) {
            CFCard {
                VStack(alignment: .leading, spacing: .cfSpacing8) {
                    Text("Card Title")
                        .font(.cfHeadline)
                    Text("Secondary content lives here. Cards defer to content.")
                        .font(.cfBody)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            CFCard {
                HStack(spacing: .cfSpacing12) {
                    Image(systemName: "book.fill")
                        .font(.cfTitle2)
                        .foregroundStyle(Color.cfAccent)
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        Text("Atomic Habits")
                            .font(.cfSubheadline)
                        Text("James Clear · 4 chapters left")
                            .font(.cfCaption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .padding(.cfSpacing16)
    }
    .background(Color.cfGroupedBackground)
}

#Preview("CFCard — dark") {
    CFCard {
        Text("Dark mode card")
            .font(.cfBody)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.cfSpacing16)
    .background(Color.cfGroupedBackground)
    .preferredColorScheme(.dark)
}
