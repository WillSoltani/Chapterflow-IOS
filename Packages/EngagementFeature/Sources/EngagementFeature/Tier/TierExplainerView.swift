import SwiftUI
import DesignSystem
import Models

// MARK: - TierExplainerView

/// Sheet that explains the tiers and what advances the user.
///
/// Every requirement number is the server's (`tiers` in `GET /book/me/tier`,
/// `me/tier/route.ts:25-33`); when the ladder was not sent the sheet explains
/// the three metrics and draws no requirement it would have to invent. The
/// current tier is highlighted only when one has been loaded.
struct TierExplainerView: View {

    let currentTier: TierKey?
    let ladder: [TierLadderEntry]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: .cfSpacing16) {
                    metricsExplainer
                    if !ladder.isEmpty {
                        Divider()
                        tierLadder
                    }
                }
                .padding(.cfSpacing16)
            }
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .navigationTitle("Tier Levels")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    // MARK: - Metrics explainer

    private var metricsExplainer: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Text("How You Advance")
                .font(.cfTitle3.weight(.semibold))
                .foregroundStyle(Color.cfLabel)

            Text("Your tier reflects depth and breadth of learning. Three metrics are tracked:")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: .cfSpacing8) {
                metricRow(
                    icon: "checkmark.seal.fill",
                    color: Color.cfAccent,
                    title: "Loops Completed",
                    detail: "Finish a chapter's quiz successfully to complete a loop."
                )
                metricRow(
                    icon: "chart.bar.fill",
                    color: .green,
                    title: "Average Quiz Score",
                    detail: "Your average quiz score across your loops."
                )
                metricRow(
                    icon: "books.vertical.fill",
                    color: .orange,
                    title: "Categories Explored",
                    detail: "Unique book categories you've explored."
                )
            }
        }
        .padding(.cfSpacing16)
        .background {
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.cfSecondaryBackground)
        }
    }

    private func metricRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: icon)
                .font(.cfSubheadline)
                .foregroundStyle(color)
                .frame(width: .cfIconSmall)

            VStack(alignment: .leading, spacing: .cfSpacing2) {
                Text(title)
                    .font(.cfSubheadline.weight(.medium))
                    .foregroundStyle(Color.cfLabel)
                Text(detail)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(detail)")
    }

    // MARK: - Tier ladder (the server's)

    private var tierLadder: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Text("The Tiers")
                .font(.cfTitle3.weight(.semibold))
                .foregroundStyle(Color.cfLabel)

            VStack(spacing: .cfSpacing12) {
                ForEach(ladder, id: \.name) { entry in
                    tierRow(entry)
                }
            }
        }
    }

    private func tierRow(_ entry: TierLadderEntry) -> some View {
        let isCurrent = entry.name == currentTier
        let isReached = entry.reached == true
        let name = entry.displayName ?? entry.name.displayName

        return HStack(alignment: .top, spacing: .cfSpacing16) {
            ZStack {
                Circle()
                    .fill(isReached ? tierColor(entry.name).opacity(0.15) : Color.cfSecondaryFill)
                Image(systemName: tierSystemImage(entry.name))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isReached ? tierColor(entry.name) : Color.cfTertiaryLabel)
            }
            .frame(width: .cfSpacing48, height: .cfSpacing48)

            VStack(alignment: .leading, spacing: .cfSpacing4) {
                HStack(spacing: .cfSpacing8) {
                    Text(name)
                        .font(isCurrent ? .cfSubheadline.weight(.bold) : .cfSubheadline.weight(.medium))
                        .foregroundStyle(isReached ? Color.cfLabel : Color.cfSecondaryLabel)
                    if isCurrent {
                        Text("Current")
                            .font(.cfCaption.weight(.semibold))
                            .foregroundStyle(tierColor(entry.name))
                    }
                }
                if let statement = entry.identityStatement, !statement.isEmpty {
                    Text(statement)
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let requirement = Self.requirementText(entry) {
                    Text(requirement)
                        .font(.cfCaption2)
                        .foregroundStyle(Color.cfTertiaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()
        }
        .padding(.cfSpacing12)
        .background {
            if isCurrent {
                RoundedRectangle(cornerRadius: .cfRadius12)
                    .fill(tierColor(entry.name).opacity(0.07))
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The server's thresholds for a tier, or `nil` when it sent none.
    nonisolated static func requirementText(_ entry: TierLadderEntry) -> String? {
        var parts: [String] = []
        if let loops = entry.loopsRequired, loops > 0 { parts.append("\(loops) loops") }
        if let score = entry.avgScoreRequired, score > 0 { parts.append("\(score)% average score") }
        if let categories = entry.categoriesRequired, categories > 0 { parts.append("\(categories) categories") }
        return parts.isEmpty ? nil : "Requires " + parts.joined(separator: ", ")
    }
}

// MARK: - TierKey display helpers (internal to EngagementFeature)

extension TierKey {
    var displayName: String {
        switch self {
        case .reader:      return "Reader"
        case .analyst:     return "Analyst"
        case .synthesizer: return "Synthesizer"
        case .polymath:    return "Polymath"
        case .luminary:    return "Luminary"
        case .unknown(let s): return s.capitalized
        }
    }
}

// MARK: - Free functions shared with TierView

func tierColor(_ tier: TierKey) -> Color {
    switch tier {
    case .reader:      return .secondary
    case .analyst:     return Color(red: 0.18, green: 0.40, blue: 0.82) // cfAccent
    case .synthesizer: return .green
    case .polymath:    return .orange
    case .luminary:    return Color(red: 0.95, green: 0.75, blue: 0.20) // gold
    case .unknown:     return .secondary
    }
}

func tierSystemImage(_ tier: TierKey) -> String {
    switch tier {
    case .reader:      return "book.fill"
    case .analyst:     return "magnifyingglass"
    case .synthesizer: return "arrow.triangle.merge"
    case .polymath:    return "brain.head.profile"
    case .luminary:    return "star.fill"
    case .unknown:     return "questionmark.circle"
    }
}
