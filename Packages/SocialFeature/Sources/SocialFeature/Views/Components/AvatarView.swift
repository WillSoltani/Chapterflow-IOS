import SwiftUI
import DesignSystem

/// A circular avatar showing the two-letter initials of the display name, or
/// the one neutral placeholder (`"?"`) when there is no name (OD-30). Nothing
/// else (no chosen symbol, no remote image) is drawn in v1.
///
/// When a cosmetic frame is equipped it is rendered as a decorative ring.
public struct AvatarView: View {

    private let avatarUrl: String?
    private let initials: String
    private let frame: CosmeticItem?
    private let size: CGFloat

    public init(
        avatarUrl: String?,
        initials: String,
        equippedFrame: CosmeticItem?,
        size: CGFloat = 80
    ) {
        self.avatarUrl = avatarUrl
        self.initials = initials
        self.frame = equippedFrame
        self.size = size
    }

    public var body: some View {
        ZStack {
            // A remote image is not drawn in v1; an AsyncImage could be added
            // here once the avatar-upload flow ships.
            initialsCircle

            if let frame, frame.itemType != .unknown("") {
                frameRing(for: frame)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(initials.isEmpty ? "Avatar" : "Avatar for \(initials)")
    }

    // MARK: - Sub-views

    private var initialsCircle: some View {
        ZStack {
            Circle()
                .fill(Color.cfAccent.opacity(0.18))
            Text(initials)
                .font(.system(size: size * 0.34, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.cfAccent)
        }
    }

    private func frameRing(for equippedFrame: CosmeticItem) -> some View {
        Circle()
            .strokeBorder(
                LinearGradient(
                    colors: frameColors(for: equippedFrame),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: size * 0.06
            )
            .frame(width: size + size * 0.12, height: size + size * 0.12)
    }

    private func frameColors(for equippedFrame: CosmeticItem) -> [Color] {
        switch equippedFrame.rarity {
        case "legendary": return [.yellow, .orange, .red]
        case "rare":      return [Color(red: 1, green: 0.84, blue: 0), Color(red: 0.85, green: 0.65, blue: 0)]
        case "uncommon":  return [Color.gray.opacity(0.8), Color.gray.opacity(0.4)]
        default:          return [Color.cfAccent.opacity(0.6), Color.cfAccent.opacity(0.3)]
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview("AvatarView — variants") {
    VStack(spacing: .cfSpacing24) {
        HStack(spacing: .cfSpacing24) {
            AvatarView(
                avatarUrl: nil,
                initials: "AR",
                equippedFrame: nil
            )

            AvatarView(
                avatarUrl: nil,
                initials: "?",
                equippedFrame: nil
            )

            AvatarView(
                avatarUrl: nil,
                initials: "CL",
                equippedFrame: CosmeticItem(
                    itemId: "frame-gold",
                    name: "Gold Wave",
                    itemType: .avatarFrame,
                    rarity: "rare"
                )
            )
        }

        HStack(spacing: .cfSpacing24) {
            AvatarView(
                avatarUrl: nil,
                initials: "AL",
                equippedFrame: CosmeticItem(
                    itemId: "frame-legend",
                    name: "Stellar",
                    itemType: .avatarFrame,
                    rarity: "legendary"
                ),
                size: 96
            )

            AvatarView(
                avatarUrl: nil,
                initials: "?",
                equippedFrame: nil,
                size: 48
            )
        }
    }
    .padding(.cfSpacing32)
    .background(Color.cfGroupedBackground)
}
#endif
