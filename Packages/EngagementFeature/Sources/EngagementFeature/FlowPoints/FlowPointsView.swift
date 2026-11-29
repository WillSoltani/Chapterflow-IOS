import SwiftUI
import DesignSystem
import Models
import CoreKit

// MARK: - FlowPointsView

/// The Insight Points screen.
///
/// Shows the server's balance ("—" until it answers) and the transaction
/// ledger. The cosmetics shop is drawn only when the served flags explicitly
/// enable `shop` (V2-16, OD-35 under OD-19): iOS has no equip route and nothing
/// that applies a theme or frame, so by default it sells nothing. A purchase is
/// shown only once the server confirms it. There is no equip, ownership, gift
/// or referral surface: the server has none of them for iOS (OD-11).
public struct FlowPointsView: View {

    private let model: FlowPointsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.featureFlags) private var featureFlags

    /// Whether the cosmetics shop is offered: only on an explicit served
    /// `true`. Absent, `nil` (no config held) or `false` hide it; `false` also
    /// removes the whole Insight Points route (`RemoteKillSwitches`).
    static func offersCosmeticsShop(_ flags: FeatureFlags) -> Bool {
        flags.served?[FeatureFlags.Flag.shop.rawValue] == true
    }

    public init(model: FlowPointsModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            switch model.loadState {
            case .loading:
                FlowPointsSkeletonView()
            case .loaded:
                loadedView
            case .error(let error):
                errorView(error)
            }
        }
        .navigationTitle("Insight Points")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Color.cfGroupedBackground.ignoresSafeArea())
        .task { model.load() }
        .refreshable { await model.refresh() }
        .sheet(item: Binding(
            get: { model.pendingItem },
            set: { if $0 == nil { model.dismissConfirmation() } }
        )) { item in
            RedeemConfirmationSheet(
                item: item,
                currentBalance: model.balance,
                isPurchasing: model.isPurchasing,
                onConfirm: { model.confirm() },
                onCancel: { model.dismissConfirmation() }
            )
        }
        .alert(
            // Drawn only while an outcome exists; the fallback is never shown.
            Text((model.purchaseOutcome ?? .notConfirmed).title),
            isPresented: Binding(
                get: { model.purchaseOutcome != nil },
                set: { if !$0 { model.dismissOutcome() } }
            )
        ) {
            Button("OK", role: .cancel) { model.dismissOutcome() }
        } message: {
            if let outcome = model.purchaseOutcome {
                Text(outcome.message)
            }
        }
    }

    // MARK: - Loaded

    private var loadedView: some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                EngagementFreshnessNote(
                    freshness: showsShop ? model.shopFreshness : model.freshness,
                    refreshFailed: (showsShop ? model.shopRefreshFailure : model.refreshFailure) != nil
                )
                balanceHero
                if Self.offersCosmeticsShop(featureFlags) {
                    tabPicker
                    switch model.selectedTab {
                    case .ledger:
                        ledgerSection
                    case .shop:
                        shopSection
                    }
                } else {
                    ledgerSection
                }
            }
            .padding(.cfSpacing16)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.selectedTab)
        }
    }

    /// The shop tab is on screen: offered and selected.
    private var showsShop: Bool {
        Self.offersCosmeticsShop(featureFlags) && model.selectedTab == .shop
    }

    // MARK: - Balance hero

    private var balanceHero: some View {
        CFCard {
            HStack(alignment: .center, spacing: .cfSpacing16) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(model.balanceText)
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.cfLabel)
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : .spring(duration: 0.4), value: model.balance)
                    Text("Insight Points")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }

                Spacer()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(model.balance.map { "Balance: \($0) Insight Points" } ?? "Balance not available yet")
    }

    // MARK: - Tab picker

    private var tabPicker: some View {
        Picker("View", selection: Binding(
            get: { model.selectedTab },
            set: { model.selectedTab = $0 }
        )) {
            Text("Ledger").tag(FlowPointsModel.Tab.ledger)
            Text("Shop").tag(FlowPointsModel.Tab.shop)
        }
        .pickerStyle(.segmented)
        .onChange(of: model.selectedTab) { _, newTab in
            if newTab == .shop { model.loadShopIfNeeded() }
        }
    }

    // MARK: - Ledger

    @ViewBuilder
    private var ledgerSection: some View {
        if model.ledger.isEmpty {
            emptyLedger
        } else {
            VStack(spacing: 0) {
                CFCard {
                    VStack(spacing: 0) {
                        ForEach(model.ledger.reversed()) { entry in
                            LedgerRowView(entry: entry)
                            if entry.id != model.ledger.first?.id {
                                Divider()
                                    .padding(.leading, .cfSpacing48 + .cfSpacing8)
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptyLedger: some View {
        CFEmptyState(
            systemImage: "bolt.slash",
            title: "No Transactions Yet",
            description: "Insight Points appear here as you read, quiz, and hit milestones."
        )
        .padding(.top, .cfSpacing32)
    }

    // MARK: - Shop

    @ViewBuilder
    private var shopSection: some View {
        switch model.shopLoadState {
        case .idle, .loading:
            ShopSkeletonView()
        case .loaded:
            shopContent
        case .error(let error):
            shopErrorView(error)
        }
    }

    private var shopContent: some View {
        VStack(spacing: .cfSpacing24) {
            if FlowPointsModel.rewardsOffered && !model.rewards.isEmpty {
                rewardsGroup
            }
            if model.shopItems.isEmpty {
                CFEmptyState(
                    systemImage: "storefront",
                    title: "Shop is Empty",
                    description: "New items will appear here when they become available."
                )
                .padding(.top, .cfSpacing32)
            } else {
                VStack(alignment: .leading, spacing: .cfSpacing12) {
                    Label("Cosmetics", systemImage: "paintpalette.fill")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfSecondaryLabel)
                    VStack(spacing: .cfSpacing8) {
                        ForEach(model.shopItems) { item in
                            ShopItemCardView(
                                item: item,
                                action: model.action(for: item),
                                onTap: { model.showConfirmation(for: item) }
                            )
                        }
                    }
                }
            }
        }
    }

    /// Drawn only while ``FlowPointsModel/rewardsOffered`` is on (Q1): each
    /// reward with the server's own status. Read-only.
    private var rewardsGroup: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Label("Rewards", systemImage: "gift.fill")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
            CFCard {
                VStack(alignment: .leading, spacing: .cfSpacing12) {
                    ForEach(model.rewards) { reward in
                        HStack {
                            Text(reward.name).font(.cfBody)
                            Spacer()
                            Text(rewardStatusText(reward.status))
                                .font(.cfCaption)
                                .foregroundStyle(Color.cfSecondaryLabel)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func rewardStatusText(_ status: FlowPointsRewardStatus) -> String {
        switch status {
        case .claimed:     return "Claimed"
        case .unavailable: return "Unavailable"
        case .available:   return "Available"
        case .locked:      return "Locked"
        case .unknown:     return "—"
        }
    }

    private func shopErrorView(_ error: AppError) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "storefront")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfTertiaryLabel)
            Text("Couldn't load the shop.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
            Button("Try Again") { model.loadShopIfNeeded() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.top, .cfSpacing32)
    }

    // MARK: - Error state

    private func errorView(_ error: AppError) -> some View {
        VStack(spacing: .cfSpacing16) {
            Spacer()
            Image(systemName: "bolt.slash")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfTertiaryLabel)
            Text(error.errorDescription ?? "Couldn't load Flow Points.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            Button("Try Again") { model.load() }
                .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(.cfSpacing24)
    }
}

// MARK: - LedgerRowView

private struct LedgerRowView: View {

    let entry: FlowLedgerEntry

    var body: some View {
        HStack(spacing: .cfSpacing12) {
            iconView
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(entry.description)
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                    .lineLimit(2)
                Text(formattedDate)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            Spacer()
            amountView
        }
        .padding(.vertical, .cfSpacing12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var iconView: some View {
        ZStack {
            Circle()
                .fill(iconTint.opacity(0.12))
                .frame(width: 36, height: 36)
            Image(systemName: entry.type.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(iconTint)
        }
        .accessibilityHidden(true)
    }

    private var amountView: some View {
        let isEarning = entry.amount >= 0
        return Text(isEarning ? "+\(entry.amount)" : "\(entry.amount)")
            .font(.cfBody.weight(.semibold))
            .foregroundStyle(isEarning ? Color.green : Color.cfLabel)
    }

    private var iconTint: Color {
        switch entry.type {
        case .earnDaily, .earnStreak, .earnMilestone, .earnQuiz: return Color.green
        case .redeem:       return Color.cfAccent
        case .adjustment:   return Color.orange
        case .unknown:      return Color.cfTertiaryLabel
        }
    }

    private var formattedDate: String {
        guard let date = ISO8601DateFormatter().date(from: entry.createdAt) else {
            return entry.createdAt
        }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d"
        return fmt.string(from: date)
    }

    private var accessibilityLabel: String {
        let sign = entry.amount >= 0 ? "earned" : "spent"
        return "\(entry.description). \(sign) \(abs(entry.amount)) Flow Points. \(formattedDate)."
    }
}

// MARK: - Skeletons

private struct FlowPointsSkeletonView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                CFCard { CFSkeleton().frame(height: 80) }
                CFSkeleton().frame(height: 32).clipShape(RoundedRectangle(cornerRadius: .cfRadius8))
                CFCard { CFSkeleton().frame(height: 240) }
            }
            .padding(.cfSpacing16)
        }
    }
}

private struct ShopSkeletonView: View {
    var body: some View {
        VStack(spacing: .cfSpacing12) {
            ForEach(0..<4, id: \.self) { _ in
                CFCard { CFSkeleton().frame(height: 72) }
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Flow Points — light") {
    NavigationStack {
        FlowPointsView(model: .preview)
    }
}

#Preview("Flow Points — dark") {
    NavigationStack {
        FlowPointsView(model: .preview)
    }
    .preferredColorScheme(.dark)
}

#Preview("Flow Points — XXL text") {
    NavigationStack {
        FlowPointsView(model: .preview)
    }
    .dynamicTypeSize(.accessibility3)
}

#Preview("Flow Points — empty ledger") {
    NavigationStack {
        FlowPointsView(model: .previewEmpty)
    }
}

#Preview("Flow Points — shop tab (shop switch on)") {
    NavigationStack {
        FlowPointsView(model: .previewShop)
    }
    // The cosmetics shop is drawn only on an explicit served `true` (V2-16).
    .environment(\.featureFlags, FeatureFlags(served: [FeatureFlags.Flag.shop.rawValue: true]))
}
#endif
