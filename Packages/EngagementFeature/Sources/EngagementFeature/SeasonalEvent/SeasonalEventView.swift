import SwiftUI
import DesignSystem
import Models
import CoreKit

// MARK: - SeasonalEventView

/// The seasonal-events screen.
///
/// Shows the active event (or an empty state when none is running), lets the
/// user join, shows the server-recorded total and today's (UTC day) progress,
/// and a live countdown to the event end using server time. A value the server
/// did not send renders as "—"; an unknown end date draws no countdown.
public struct SeasonalEventView: View {

    private let model: SeasonalEventModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: SeasonalEventModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            switch model.loadState {
            case .loading:
                loadingView
            case .loaded(let event, let progress):
                if let event {
                    loadedView(event: event, progress: progress)
                } else {
                    emptyView
                }
            case .error(let error):
                errorView(error)
            }
        }
        .navigationTitle("Events")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Color.cfGroupedBackground.ignoresSafeArea())
        .task { model.load() }
        .refreshable { await model.refresh() }
    }

    // MARK: - Loaded

    private func loadedView(event: SeasonalEvent, progress: EventProgress?) -> some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                EngagementFreshnessNote(freshness: model.freshness, refreshFailed: model.refreshFailure != nil)
                eventHeaderCard(event)

                if event.hasJoined, let progress {
                    progressSection(event: event, progress: progress)
                } else {
                    joinSection(event: event)
                }

                eventDetailsCard(event)
            }
            .padding(.cfSpacing16)
        }
    }

    // MARK: - Event header card

    private func eventHeaderCard(_ event: SeasonalEvent) -> some View {
        CFCard {
            VStack(alignment: .leading, spacing: .cfSpacing16) {
                // Title + badge icon row
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        Text(event.title)
                            .font(.cfTitle2)
                            .foregroundStyle(Color.cfLabel)

                        if let description = event.description {
                            Text(description)
                                .font(.cfBody)
                                .foregroundStyle(Color.cfSecondaryLabel)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer()

                    if let badge = event.badge, let icon = badge.icon {
                        // The server names a lucide icon; draw its SF Symbol, never the name.
                        Image(systemName: BadgeCatalog.systemImage(forLucide: icon))
                            .font(.system(size: 36))
                            .foregroundStyle(Color.cfAccent)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "star.circle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.cfAccent)
                            .accessibilityHidden(true)
                    }
                }

                Divider()

                // Countdown
                countdownRow(event)

                // Reward pills
                rewardPills(event)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Countdown row

    @ViewBuilder
    private func countdownRow(_ event: SeasonalEvent) -> some View {
        if let seconds = model.secondsRemaining, let text = model.countdownText {
            HStack(spacing: .cfSpacing12) {
                Image(systemName: "timer")
                    .font(.cfSubheadline)
                    .foregroundStyle(seconds > 0 ? Color.cfAccent : Color.cfTertiaryLabel)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: .cfSpacing2) {
                    Text(seconds > 0 ? "Time remaining" : "Event ended")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfTertiaryLabel)

                    Text(seconds > 0 ? text : "—")
                        .font(.cfTitle3.monospacedDigit())
                        .foregroundStyle(
                            seconds < 3600
                                ? Color.orange
                                : Color.cfLabel
                        )
                        .contentTransition(.numericText(countsDown: true))
                        .animation(
                            reduceMotion ? .none : .linear(duration: 0.2),
                            value: text
                        )
                }

                Spacer()
            }
            .accessibilityLabel(
                seconds > 0
                    ? "Time remaining: \(text)"
                    : "Event has ended"
            )
        }
        // No parseable end date: no countdown at all (never one from 1970).
    }

    // MARK: - Reward pills

    private func rewardPills(_ event: SeasonalEvent) -> some View {
        HStack(spacing: .cfSpacing8) {
            if let bonus = event.bonusIp, bonus > 0 {
                rewardPill(
                    icon: "bolt.fill",
                    label: "+\(bonus) IP",
                    color: .yellow
                )
            }
            if let badge = event.badge {
                rewardPill(
                    icon: "medal.fill",
                    label: badge.name,
                    color: Color(red: 0.85, green: 0.65, blue: 0.15)
                )
            }
            Spacer()
        }
    }

    private func rewardPill(icon: String, label: String, color: Color) -> some View {
        HStack(spacing: .cfSpacing4) {
            Image(systemName: icon)
                .font(.cfCaption2)
            Text(label)
                .font(.cfCaption.weight(.medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, .cfSpacing8)
        .padding(.vertical, .cfSpacing4)
        .background(color.opacity(0.12), in: Capsule())
        .accessibilityLabel("\(label) reward")
    }

    // MARK: - Join section

    private func joinSection(event: SeasonalEvent) -> some View {
        CFCard {
            VStack(spacing: .cfSpacing16) {
                VStack(spacing: .cfSpacing8) {
                    Text("Ready to join?")
                        .font(.cfSubheadline.weight(.semibold))
                        .foregroundStyle(Color.cfLabel)
                    if let target = event.targetChapters {
                        Text("Complete \(target) chapters before the event ends to earn your badge and bonus IP.")
                            .font(.cfBody)
                            .foregroundStyle(Color.cfSecondaryLabel)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let joinError = model.joinError {
                        Text(joinError.errorDescription ?? "Couldn't join the event.")
                            .font(.cfFootnote)
                            .foregroundStyle(Color.cfSecondaryLabel)
                            .multilineTextAlignment(.center)
                    }
                }

                Button {
                    model.join()
                } label: {
                    HStack(spacing: .cfSpacing8) {
                        if model.isJoining {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                                .scaleEffect(0.8)
                        }
                        Text(model.isJoining ? "Joining…" : "Join Event")
                            .font(.cfBody.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isJoining || (model.secondsRemaining.map { $0 <= 0 } ?? false))
                .accessibilityLabel(model.isJoining ? "Joining event" : "Join event")
                .accessibilityHint("Join the \(event.title) challenge")
            }
        }
    }

    // MARK: - Progress section

    private func progressSection(event: SeasonalEvent, progress: EventProgress) -> some View {
        VStack(spacing: .cfSpacing12) {
            if progress.isCompleted {
                completedBanner(event: event)
            }

            CFCard {
                VStack(alignment: .leading, spacing: .cfSpacing16) {
                    // Total progress
                    progressRow(
                        label: "Total progress",
                        current: progress.totalChaptersCompleted,
                        target: event.targetChapters,
                        icon: "book.fill",
                        color: .cfAccent
                    )

                    Divider()

                    // Daily progress: the server keys days in UTC (`events-repo.ts:100`).
                    progressRow(
                        label: "Today (UTC)",
                        current: progress.chaptersCompleted(onUTCDayOf: Date()),
                        target: event.dailyTarget,
                        icon: "sun.max.fill",
                        color: .orange
                    )
                }
            }
        }
    }

    private func progressRow(
        label: String,
        current: Int?,
        target: Int?,
        icon: String,
        color: Color
    ) -> some View {
        let fraction: Double = {
            guard let current, let target, target > 0 else { return 0 }
            return min(1, Double(current) / Double(target))
        }()
        let currentText = current.map(String.init) ?? "—"
        let targetText = target.map(String.init) ?? "—"
        let isKnown = current != nil && target != nil
        return VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack {
                Label(label, systemImage: icon)
                    .font(.cfSubheadline.weight(.medium))
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text("\(currentText) / \(targetText)")
                    .font(.cfSubheadline.monospacedDigit())
                    .foregroundStyle(color)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: .cfRadius4)
                        .fill(Color.cfSecondaryFill)
                        .frame(height: 8)
                    if isKnown {
                        RoundedRectangle(cornerRadius: .cfRadius4)
                            .fill(color)
                            .frame(width: geo.size.width * fraction, height: 8)
                            .animation(
                                reduceMotion ? .none : .spring(response: 0.4, dampingFraction: 0.8),
                                value: fraction
                            )
                    }
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(currentText) of \(targetText) chapters")
    }

    // MARK: - Completed banner

    private func completedBanner(event: SeasonalEvent) -> some View {
        HStack(spacing: .cfSpacing12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.cfTitle3)
                .foregroundStyle(Color.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing2) {
                Text("Challenge complete!")
                    .font(.cfSubheadline.weight(.semibold))
                    .foregroundStyle(Color.green)
                if let badge = event.badge {
                    Text("You earned the \"\(badge.name)\" badge.")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
            Spacer()
        }
        .padding(.cfSpacing12)
        .background {
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.green.opacity(0.12))
                .overlay {
                    RoundedRectangle(cornerRadius: .cfRadius12)
                        .strokeBorder(Color.green.opacity(0.3), lineWidth: 1)
                }
        }
        .accessibilityLabel("Challenge complete. You earned the \(event.badge?.name ?? "event") badge.")
    }

    // MARK: - Event details card

    private func eventDetailsCard(_ event: SeasonalEvent) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Label("Event Details", systemImage: "info.circle")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)

            CFCard {
                VStack(spacing: 0) {
                    detailRow(
                        label: "Target",
                        value: event.targetChapters.map { "\($0) chapters" } ?? "—",
                        icon: "target"
                    )
                    Divider().padding(.leading, .cfSpacing32 + .cfSpacing12)
                    detailRow(
                        label: "Daily pace",
                        value: event.dailyTarget.map { "\($0) chapter\($0 == 1 ? "" : "s") / day" } ?? "—",
                        icon: "calendar"
                    )
                    Divider().padding(.leading, .cfSpacing32 + .cfSpacing12)
                    detailRow(
                        label: "Ends",
                        value: eventEndDateText(event),
                        icon: "clock"
                    )
                }
            }
        }
    }

    private func detailRow(label: String, value: String, icon: String) -> some View {
        HStack(spacing: .cfSpacing12) {
            Image(systemName: icon)
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfAccent)
                .frame(width: .cfSpacing20)
                .accessibilityHidden(true)
            Text(label)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
            Text(value)
                .font(.cfBody.weight(.medium))
                .foregroundStyle(Color.cfLabel)
        }
        .padding(.vertical, .cfSpacing12)
        .accessibilityLabel("\(label): \(value)")
    }

    private func eventEndDateText(_ event: SeasonalEvent) -> String {
        guard let date = event.endDate else { return "—" }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    // MARK: - Loading

    private var loadingView: some View {
        ScrollView {
            VStack(spacing: .cfSpacing20) {
                CFCard { CFSkeleton().frame(height: 180) }
                CFCard { CFSkeleton().frame(height: 120) }
                CFCard { CFSkeleton().frame(height: 100) }
            }
            .padding(.cfSpacing16)
        }
    }

    // MARK: - Empty

    private var emptyView: some View {
        VStack(spacing: .cfSpacing16) {
            EngagementFreshnessNote(freshness: model.freshness, refreshFailed: model.refreshFailure != nil)
            Spacer()
            Image(systemName: "calendar.badge.clock")
                .font(.system(size: 48))
                .foregroundStyle(Color.cfTertiaryLabel)
                .accessibilityHidden(true)
            Text("No Active Event")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
            Text("Check back soon for the next seasonal challenge.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(.cfSpacing24)
    }

    // MARK: - Error

    private func errorView(_ error: AppError) -> some View {
        VStack(spacing: .cfSpacing16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfTertiaryLabel)
                .accessibilityHidden(true)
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
}

// MARK: - Previews

#if DEBUG
#Preview("Event — not joined (light)") {
    let presenter = CelebrationPresenter()
    let model = SeasonalEventModel(
        repository: .previewNotJoined,
        celebrationPresenter: presenter
    )
    return NavigationStack {
        SeasonalEventView(model: model)
    }
    .celebrationOverlay(presenter)
}

#Preview("Event — in progress (dark)") {
    let presenter = CelebrationPresenter()
    let model = SeasonalEventModel(
        repository: .previewInProgress,
        celebrationPresenter: presenter
    )
    return NavigationStack {
        SeasonalEventView(model: model)
    }
    .preferredColorScheme(.dark)
    .celebrationOverlay(presenter)
}

#Preview("Event — completed") {
    let presenter = CelebrationPresenter()
    let model = SeasonalEventModel(
        repository: .previewCompleted,
        celebrationPresenter: presenter
    )
    return NavigationStack {
        SeasonalEventView(model: model)
    }
    .celebrationOverlay(presenter)
}

#Preview("Event — none active") {
    let presenter = CelebrationPresenter()
    let model = SeasonalEventModel(
        repository: .previewNoEvent,
        celebrationPresenter: presenter
    )
    return NavigationStack {
        SeasonalEventView(model: model)
    }
}

#Preview("Event — XXL text") {
    let presenter = CelebrationPresenter()
    let model = SeasonalEventModel(
        repository: .previewInProgress,
        celebrationPresenter: presenter
    )
    return NavigationStack {
        SeasonalEventView(model: model)
    }
    .dynamicTypeSize(.accessibility3)
}
#endif

// MARK: - SeasonalEventLinkView

/// The active event as an `events` link or push names it.
///
/// Opens the event screen; once the server says no event is running it calls
/// `onNoneActive` (the shell returns the reader to Profile), so a link never
/// leaves the reader on an empty event screen it named.
public struct SeasonalEventLinkView: View {

    private let model: SeasonalEventModel
    private let onNoneActive: @MainActor () -> Void

    public init(model: SeasonalEventModel, onNoneActive: @escaping @MainActor () -> Void) {
        self.model = model
        self.onNoneActive = onNoneActive
    }

    public var body: some View {
        SeasonalEventView(model: model)
            .onChange(of: model.isKnownToHaveNoActiveEvent, initial: true) { _, noneActive in
                if noneActive { onNoneActive() }
            }
    }
}
