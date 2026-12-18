import SwiftUI
import DesignSystem
import Models
import CoreKit

// MARK: - TierView

/// The tier screen: the user's current tier and the server's per-metric
/// progress toward the next one (loops, average score, categories), with the
/// server's own ladder. It draws no overall-progress fraction (the server
/// sends none) and no tier before the first successful load.
///
/// Open the tier explainer sheet via the info button in the navigation bar.
public struct TierView: View {

    @Bindable private var model: TierModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: TierModel) {
        _model = Bindable(model)
    }

    public var body: some View {
        Group {
            switch model.loadState {
            case .loading:
                TierSkeletonView()
            case .loaded(let state):
                loadedView(state)
            case .error(let error):
                errorView(error)
            }
        }
        .navigationTitle("Tier")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Color.cfGroupedBackground.ignoresSafeArea())
        .toolbar {
            ToolbarItem(placement: toolbarPlacement) {
                Button {
                    model.showExplainer = true
                } label: {
                    Image(systemName: "info.circle")
                }
                .accessibilityLabel("Tier levels explainer")
            }
        }
        .sheet(isPresented: $model.showExplainer) {
            TierExplainerView(currentTier: model.currentTier, ladder: ladder)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .task { model.load() }
        .refreshable { await model.refresh() }
    }

    private var ladder: [TierLadderEntry] {
        guard case .loaded(let state) = model.loadState else { return [] }
        return state.tiers ?? []
    }

    // MARK: - Loaded

    private func loadedView(_ state: TierState) -> some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                EngagementFreshnessNote(freshness: model.freshness, refreshFailed: model.refreshFailure != nil)
                heroCard(state)
                if let next = state.nextTier {
                    progressSection(state, next: next)
                } else if state.isTopTier {
                    topTierCard(state)
                }
                if let tiers = state.tiers, !tiers.isEmpty {
                    tierPathSection(tiers, current: state.currentTier)
                }
            }
            .padding(.cfSpacing16)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: model.isRefreshing)
    }

    // MARK: - Hero card

    private func heroCard(_ state: TierState) -> some View {
        CFCard {
            HStack(alignment: .center, spacing: .cfSpacing16) {
                tierBadge(state.currentTier, size: 64)
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(Self.name(of: state))
                        .font(.system(size: 36, weight: .bold, design: .rounded))
                        .foregroundStyle(tierColor(state.currentTier))
                    if let next = state.nextTier {
                        Text("Working toward \(next.displayName ?? next.name.displayName)")
                            .font(.cfSubheadline)
                            .foregroundStyle(Color.cfSecondaryLabel)
                    } else if state.isTopTier {
                        Text("Top tier achieved")
                            .font(.cfSubheadline)
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                }
                Spacer()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.heroAccessibilityLabel(state))
    }

    private func tierBadge(_ tier: TierKey, size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(tierColor(tier).opacity(0.15))
            Image(systemName: tierSystemImage(tier))
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(tierColor(tier))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: - Per-metric progress (the server's numbers)

    private func progressSection(_ state: TierState, next: TierNextProgress) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Label("Progress to \(next.displayName ?? next.name.displayName)", systemImage: "chart.bar")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)

            CFCard {
                VStack(spacing: .cfSpacing16) {
                    ForEach(Self.metricRows(state, next: next), id: \.title) { row in
                        metricRow(row)
                        if row.title != "Categories" { Divider() }
                    }
                }
            }
        }
    }

    private func metricRow(_ row: MetricRow) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack(spacing: .cfSpacing8) {
                Image(systemName: row.icon)
                    .font(.cfSubheadline)
                    .foregroundStyle(row.color)
                    .frame(width: .cfIconSmall)
                    .accessibilityHidden(true)
                Text(row.title)
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text(row.value)
                    .font(.cfSubheadline.weight(.semibold))
                    .foregroundStyle(Color.cfLabel)
            }
            if let fraction = row.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(Color.cfSecondaryFill)
                            .frame(height: 6)
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(row.color)
                            .frame(width: geo.size.width * fraction, height: 6)
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
            }
            if let detail = row.detail {
                Text(detail)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// One metric as the server stated it. `fraction` is the server's own
    /// percentage (never computed here); `nil` draws no bar.
    struct MetricRow {
        let icon: String
        let color: Color
        let title: String
        let value: String
        let fraction: Double?
        let detail: String?
    }

    nonisolated static func metricRows(_ state: TierState, next: TierNextProgress) -> [MetricRow] {
        func number(_ value: Int?) -> String { value.map { "\($0)" } ?? "—" }
        func fraction(_ percent: Int?) -> Double? { percent.map { min(1, max(0, Double($0) / 100)) } }
        let scoreDetail: String? = next.avgScoreMet.map { $0 ? "Requirement met" : "Not met yet" }
        return [
            MetricRow(
                icon: "checkmark.seal.fill", color: .cfAccent, title: "Loops Completed",
                value: "\(number(state.loopsCompleted)) / \(number(next.loopsRequired))",
                fraction: fraction(next.loopsPercent),
                detail: next.loopsRemaining.map { "\($0) to go" }
            ),
            MetricRow(
                icon: "chart.bar.fill", color: .green, title: "Avg. Quiz Score",
                value: "\(state.avgQuizScore.map { "\($0)%" } ?? "—") / \(next.avgScoreRequired.map { "\($0)%" } ?? "—")",
                fraction: nil,
                detail: scoreDetail
            ),
            MetricRow(
                icon: "books.vertical.fill", color: .orange, title: "Categories",
                value: "\(number(state.categoriesExplored)) / \(number(next.categoriesRequired))",
                fraction: fraction(next.categoriesPercent),
                detail: next.categoriesRemaining.map { "\($0) to go" }
            ),
        ]
    }

    // MARK: - Top tier

    private func topTierCard(_ state: TierState) -> some View {
        CFCard {
            HStack(spacing: .cfSpacing16) {
                Image(systemName: "star.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(tierColor(state.currentTier))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text("Pinnacle Achieved")
                        .font(.cfSubheadline.weight(.semibold))
                        .foregroundStyle(Color.cfLabel)
                    Text("You've reached the highest tier.")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Tier ladder (the server's)

    private func tierPathSection(_ tiers: [TierLadderEntry], current: TierKey) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Label("Tier Ladder", systemImage: "arrow.up.right")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
            CFCard {
                VStack(spacing: 0) {
                    ForEach(Array(tiers.enumerated()), id: \.element.name) { index, entry in
                        if index > 0 {
                            Divider().padding(.leading, .cfSpacing40 + .cfSpacing12)
                        }
                        tierLadderRow(entry, isCurrent: entry.name == current)
                    }
                }
            }
        }
    }

    private func tierLadderRow(_ entry: TierLadderEntry, isCurrent: Bool) -> some View {
        let isReached = entry.reached == true
        let name = entry.displayName ?? entry.name.displayName
        return HStack(spacing: .cfSpacing12) {
            ZStack {
                Circle()
                    .fill(isReached ? tierColor(entry.name).opacity(0.15) : Color.cfSecondaryFill)
                Image(systemName: isReached && !isCurrent ? "checkmark" : tierSystemImage(entry.name))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isReached ? tierColor(entry.name) : Color.cfTertiaryLabel)
            }
            .frame(width: .cfSpacing40, height: .cfSpacing40)
            .accessibilityHidden(true)

            Text(name)
                .font(isCurrent ? .cfBody.weight(.semibold) : .cfBody)
                .foregroundStyle(isReached ? Color.cfLabel : Color.cfTertiaryLabel)
            Spacer()
            if isCurrent {
                Text("You are here")
                    .font(.cfCaption.weight(.medium))
                    .foregroundStyle(tierColor(entry.name))
            }
        }
        .padding(.vertical, .cfSpacing12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isCurrent ? "\(name): current tier" : isReached ? "\(name): reached" : "\(name): not yet reached"
        )
    }

    // MARK: - Error

    private func errorView(_ error: AppError) -> some View {
        VStack(spacing: .cfSpacing16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfTertiaryLabel)
            Text(error.errorDescription ?? "Something went wrong.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            Button("Try Again") { model.load() }
                .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(.cfSpacing24)
    }

    // MARK: - Helpers

    private var toolbarPlacement: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarTrailing
        #else
        return .automatic
        #endif
    }

    nonisolated static func name(of state: TierState) -> String {
        state.currentTierDisplay ?? state.currentTier.displayName
    }

    nonisolated static func heroAccessibilityLabel(_ state: TierState) -> String {
        var label = "Current tier: \(name(of: state))."
        if let next = state.nextTier {
            label += " Working toward \(next.displayName ?? next.name.displayName)."
        } else if state.isTopTier {
            label += " Top tier achieved."
        }
        return label
    }
}

// MARK: - TierSkeletonView

private struct TierSkeletonView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                CFCard {
                    CFSkeleton()
                        .frame(height: 100)
                }
                CFCard {
                    CFSkeleton()
                        .frame(height: 140)
                }
                CFCard {
                    CFSkeleton()
                        .frame(height: 200)
                }
            }
            .padding(.cfSpacing16)
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Tier — Analyst (light)") {
    let model = TierModel(repository: .previewTierAnalyst, celebrationPresenter: CelebrationPresenter())
    return NavigationStack { TierView(model: model) }
}

#Preview("Tier — Luminary (dark)") {
    let model = TierModel(repository: .previewTierLuminary, celebrationPresenter: CelebrationPresenter())
    return NavigationStack { TierView(model: model) }
        .preferredColorScheme(.dark)
}

#Preview("Tier — Reader (XXL text)") {
    let model = TierModel(repository: .previewTierReader, celebrationPresenter: CelebrationPresenter())
    return NavigationStack { TierView(model: model) }
        .dynamicTypeSize(.accessibility3)
}
#endif

#Preview("Tier Explainer") {
    TierExplainerView(currentTier: .analyst, ladder: TierState.previewAnalyst.tiers ?? [])
}
