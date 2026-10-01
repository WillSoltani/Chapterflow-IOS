import SwiftUI
import DesignSystem
import Models

/// One cosmetic in the shop, with the one action the server's facts allow:
/// Buy, or a plain statement of why not (price above the balance, a tier gate,
/// or a balance not stated yet). There is no Owned, Equipped or Equip state:
/// the server sends no ownership and has no equip route.
struct ShopItemCardView: View {

    let item: ShopItem
    let action: ShopItemAction
    let onTap: () -> Void

    var body: some View {
        CFCard {
            HStack(spacing: .cfSpacing12) {
                itemIcon
                itemInfo
                Spacer(minLength: .cfSpacing8)
                actionView
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
    }

    // MARK: - Icon

    private var itemIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: .cfRadius8)
                .fill(iconTint.opacity(0.12))
                .frame(width: 44, height: 44)
            Image(systemName: item.kind.systemImage)
                .font(.system(size: 20))
                .foregroundStyle(iconTint)
        }
        .accessibilityHidden(true)
    }

    // MARK: - Info

    private var itemInfo: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text(item.name)
                .font(.cfBody.weight(.semibold))
                .foregroundStyle(Color.cfLabel)
                .lineLimit(1)
            if !item.description.isEmpty {
                Text(item.description)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            costPill
        }
    }

    private var costPill: some View {
        HStack(spacing: .cfSpacing4) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 10, weight: .semibold))
            Text("\(item.ipCost) IP")
                .font(.cfCaption.weight(.medium))
        }
        .foregroundStyle(action == .buy ? Color.cfAccent : Color.cfTertiaryLabel)
        .padding(.horizontal, .cfSpacing8)
        .padding(.vertical, .cfSpacing2)
        .background(Capsule().fill(action == .buy ? Color.cfAccent.opacity(0.1) : Color.cfSecondaryFill))
    }

    // MARK: - Action

    @ViewBuilder
    private var actionView: some View {
        switch action {
        case .buy:
            Button(action: onTap) {
                Text("Buy")
                    .font(.cfCaption.weight(.semibold))
                    .padding(.horizontal, .cfSpacing12)
                    .padding(.vertical, .cfSpacing8)
                    .background(Color.cfAccent)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
            .accessibilityLabel("Buy \(item.name)")
        case .cannotAfford:
            statusText(Text("Not enough IP"))
        case .needsTier(let tier):
            statusText(Text("\(tier.displayName) tier"))
        case .balanceUnknown:
            statusText(Text(verbatim: "—"))
        }
    }

    private func statusText(_ text: Text) -> some View {
        text
            .font(.cfCaption.weight(.medium))
            .foregroundStyle(Color.cfTertiaryLabel)
            .multilineTextAlignment(.trailing)
    }

    // MARK: - Helpers

    private var iconTint: Color {
        switch item.kind {
        case .theme:    return .purple
        case .frame:    return .teal
        case .seasonal: return .pink
        case .unknown:  return Color.cfTertiaryLabel
        }
    }

    private var accessibilityDescription: String {
        let base = "\(item.name), costs \(item.ipCost) Insight Points"
        switch action {
        case .buy:            return "\(base). Tap to buy."
        case .cannotAfford:   return "\(base). Not enough Insight Points."
        case .needsTier(let tier): return "\(base). Requires the \(tier.displayName) tier."
        case .balanceUnknown: return "\(base). Your balance isn't available yet."
        }
    }
}

// MARK: - Preview

#Preview("Shop item cards") {
    let items: [(ShopItem, ShopItemAction)] = [
        (ShopItem(id: "obsidian", kind: .theme, name: "Obsidian", description: "Pure black tones with subtle geometric patterns.", ipCost: 400, meetsTierGate: true, affordable: true), .buy),
        (ShopItem(id: "twilight", kind: .theme, name: "Twilight", description: "Deep purple-blue gradient panels.", ipCost: 500, meetsTierGate: true, affordable: false), .cannotAfford),
        (ShopItem(id: "frame", kind: .frame, name: "Analyst Frame", description: "A frame for analysts.", ipCost: 150, tierGate: .analyst, meetsTierGate: false, affordable: false), .needsTier(.analyst)),
    ]
    return ScrollView {
        VStack(spacing: .cfSpacing12) {
            ForEach(items, id: \.0.id) { item, action in
                ShopItemCardView(item: item, action: action, onTap: {})
            }
        }
        .padding(.cfSpacing16)
    }
    .background(Color.cfGroupedBackground)
}
