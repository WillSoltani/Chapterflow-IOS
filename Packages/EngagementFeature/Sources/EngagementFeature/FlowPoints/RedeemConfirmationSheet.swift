import SwiftUI
import DesignSystem
import Models
import CoreKit

/// The confirmation shown before buying a cosmetic with Insight Points.
///
/// It states the price and the server's current balance ("—" when unknown).
/// It does not project a "balance after": the balance shown after a purchase
/// is the one `POST /book/me/shop` answers with.
struct RedeemConfirmationSheet: View {

    let item: ShopItem
    let currentBalance: Int?
    let isPurchasing: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: .cfSpacing24) {
                iconSection
                detailSection
                costSection
                Spacer()
                buyButton
            }
            .padding(.cfSpacing24)
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .navigationTitle("Confirm Purchase")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(isPurchasing)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private var iconSection: some View {
        ZStack {
            RoundedRectangle(cornerRadius: .cfRadius20)
                .fill(Color.cfAccent.opacity(0.15))
                .frame(width: 80, height: 80)
            Image(systemName: item.kind.systemImage)
                .font(.system(size: 36))
                .foregroundStyle(Color.cfAccent)
        }
        .accessibilityHidden(true)
    }

    private var detailSection: some View {
        VStack(spacing: .cfSpacing8) {
            Text(item.name)
                .font(.cfTitle3.weight(.semibold))
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)
            Text(item.description)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var costSection: some View {
        CFCard {
            VStack(spacing: .cfSpacing12) {
                row(label: "Cost", value: "\(item.ipCost) IP")
                Divider()
                row(label: "Your balance", value: currentBalance.map { "\($0) IP" } ?? "—")
            }
        }
    }

    private func row(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
            Text(value)
                .font(.cfBody.weight(.medium))
                .foregroundStyle(Color.cfLabel)
        }
        .accessibilityElement(children: .combine)
    }

    private var buyButton: some View {
        Button(action: onConfirm) {
            HStack(spacing: .cfSpacing8) {
                if isPurchasing {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(0.8)
                }
                Text("Buy Now")
                    .font(.cfBody.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing16)
            .background(Color.cfAccent)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .disabled(isPurchasing)
        .accessibilityLabel("Buy \(item.name) for \(item.ipCost) Insight Points")
    }
}

// MARK: - Preview

#Preview("Purchase — known balance") {
    RedeemConfirmationSheet(
        item: ShopItem(id: "obsidian", kind: .theme, name: "Obsidian", description: "Pure black tones with subtle geometric patterns.", ipCost: 400),
        currentBalance: 1_250,
        isPurchasing: false,
        onConfirm: {},
        onCancel: {}
    )
}

#Preview("Purchase — balance unknown") {
    RedeemConfirmationSheet(
        item: ShopItem(id: "twilight", kind: .theme, name: "Twilight", description: "Deep purple-blue gradient panels.", ipCost: 500),
        currentBalance: nil,
        isPurchasing: false,
        onConfirm: {},
        onCancel: {}
    )
}
