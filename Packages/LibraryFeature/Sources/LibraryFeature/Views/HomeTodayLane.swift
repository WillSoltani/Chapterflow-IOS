import SwiftUI
import Observation
import CoreKit
import DesignSystem
import EngagementFeature

// MARK: - Home Today lane (CL-108)
//
// Home leads with what is due TODAY: the reviews waiting, today's reading goal
// and the streak, so a reader sees a review is due without opening Reviews.
// Each part has its own source and degrades on its own; none of them can blank
// Home or a sibling part, and a value nobody measured renders as unknown.

/// What the Today lane reads, injected by the app shell from the session's own
/// engagement graph. Guests get no lane: ``HomeModel`` drops these for them.
@MainActor
public struct HomeTodayInputs {
    /// The session's engagement repository: the due count is ITS
    /// ``EngagementRepository/fetchDueReviewTotal(forceRefresh:)`` — the server's
    /// TOTAL from `GET /book/me/reviews?mode=stats` (W0-ENGAGE02), never a page
    /// length.
    public let engagementRepository: EngagementRepository
    /// The session-owned Daily Goal model, or `nil` (that part is not drawn).
    public let dailyGoal: DailyGoalModel?
    /// The session-owned streak model, or `nil` (that part is not drawn).
    public let streak: StreakModel?
    /// Starts the review session. The due part is the one control in the lane,
    /// so it exists only with this.
    public let onStartReview: @MainActor () -> Void

    public init(
        engagementRepository: EngagementRepository,
        dailyGoal: DailyGoalModel?,
        streak: StreakModel?,
        onStartReview: @escaping @MainActor () -> Void
    ) {
        self.engagementRepository = engagementRepository
        self.dailyGoal = dailyGoal
        self.streak = streak
        self.onStartReview = onStartReview
    }
}

/// The Today lane's three fault-isolated parts.
///
/// Reads, never writes: the goal and streak are the session's own models (this
/// lane only asks them to load), and the due total is a read that publishes
/// nothing to the App Group.
@Observable
@MainActor
public final class HomeTodayLaneModel {

    /// One part's state. `unknown` is a part whose source failed or did not
    /// say: drawn as unknown, never as zero.
    public enum Part<Value: Equatable & Sendable>: Equatable, Sendable {
        case loading
        case known(Value)
        case unknown
    }

    /// Today's measured minutes against the goal.
    public struct Goal: Equatable, Sendable {
        public let minutes: Int
        public let goalMinutes: Int
        public var isMet: Bool { goalMinutes > 0 && minutes >= goalMinutes }
    }

    /// The server's total due-review count.
    public private(set) var dueReviews: Part<Int> = .loading

    @ObservationIgnored private let repository: EngagementRepository
    @ObservationIgnored private let dailyGoal: DailyGoalModel?
    @ObservationIgnored private let streak: StreakModel?
    @ObservationIgnored let startReview: @MainActor () -> Void
    @ObservationIgnored private var generation: UInt64 = 0

    public init(inputs: HomeTodayInputs) {
        repository = inputs.engagementRepository
        dailyGoal = inputs.dailyGoal
        streak = inputs.streak
        startReview = inputs.onStartReview
    }

    /// Today's goal, from the session's Daily Goal model; `nil` when none was
    /// injected.
    public var goal: Part<Goal>? {
        guard let dailyGoal else { return nil }
        switch dailyGoal.loadState {
        case .loading:
            return .loading
        case .error:
            return .unknown
        case .loaded(let state):
            guard let minutes = state.todayMinutes else { return .unknown }
            return .known(Goal(minutes: minutes, goalMinutes: state.goalMinutes))
        }
    }

    /// The current streak in days, from the session's streak model; `nil` when
    /// none was injected.
    public var streakDays: Part<Int>? {
        guard let streak else { return nil }
        switch streak.loadState {
        case .loading:
            return .loading
        case .error:
            return .unknown
        case .loaded(let state):
            return .known(state.currentStreak)
        }
    }

    /// Loads every part independently. A failing part settles as unknown and
    /// leaves the others alone.
    func load(refreshing: Bool) async {
        generation &+= 1
        let current = generation
        if case .known = dueReviews {} else { dueReviews = .loading }
        let total: Int?
        if refreshing {
            async let due = repository.fetchDueReviewTotal(forceRefresh: true)
            await dailyGoal?.refresh()
            await streak?.refresh()
            total = await due
        } else {
            dailyGoal?.appear()
            streak?.load()
            total = await repository.fetchDueReviewTotal(forceRefresh: false)
        }
        guard current == generation else { return }
        dueReviews = total.map { .known($0) } ?? .unknown
    }
}

// MARK: - View

/// The Today lane: due reviews (one tap starts the session), today's goal and
/// the streak, each drawn from its own part's state.
struct HomeTodayLane: View {
    let model: HomeTodayLaneModel

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Today")
                .cfTextStyle(.titleXL)
                .foregroundStyle(Color.cfContentPrimary)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: Space.sm) { tiles }
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: Space.sm) { tiles }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.top, Space.md)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-today-lane")
    }

    @ViewBuilder private var tiles: some View {
        Button(action: model.startReview) {
            HomeTodayTile(systemImage: "rectangle.stack", caption: Text("Reviews due")) { dueValue }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dueAccessibilityLabel)
        .accessibilityHint(Text("Starts your review session."))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home-today-reviews")

        if let goal = model.goal {
            HomeTodayTile(systemImage: "target", caption: goalCaption(goal)) { goalValue(goal) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(goalAccessibilityLabel(goal))
                .accessibilityIdentifier("home-today-goal")
        }
        if let streak = model.streakDays {
            HomeTodayTile(systemImage: "flame", caption: Text("Day streak")) { streakValue(streak) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(streakAccessibilityLabel(streak))
                .accessibilityIdentifier("home-today-streak")
        }
    }

    // MARK: Values (unknown is "—", never 0)

    @ViewBuilder
    private func number(_ part: HomeTodayLaneModel.Part<Int>) -> some View {
        switch part {
        case .loading: ProgressView().controlSize(.small)
        case .known(let value): Text("\(value)").cfTextStyle(.title).monospacedDigit()
        case .unknown: Text(verbatim: "—").cfTextStyle(.title).foregroundStyle(Color.cfContentTertiary)
        }
    }

    private var dueValue: some View { number(model.dueReviews) }

    @ViewBuilder
    private func goalValue(_ goal: HomeTodayLaneModel.Part<HomeTodayLaneModel.Goal>) -> some View {
        switch goal {
        case .loading: number(.loading)
        case .known(let value): number(.known(value.minutes))
        case .unknown: number(.unknown)
        }
    }

    private func goalCaption(_ goal: HomeTodayLaneModel.Part<HomeTodayLaneModel.Goal>) -> Text {
        if case .known(let value) = goal { return Text("of \(value.goalMinutes) min today") }
        return Text("Today's goal")
    }

    private func streakValue(_ streak: HomeTodayLaneModel.Part<Int>) -> some View { number(streak) }

    // MARK: Spoken

    private var dueAccessibilityLabel: Text {
        switch model.dueReviews {
        case .loading: Text("Reviews due: loading")
        case .known(let count): Text("^[\(count) review](inflect: true) due")
        case .unknown: Text("Reviews due: not available")
        }
    }

    private func goalAccessibilityLabel(_ goal: HomeTodayLaneModel.Part<HomeTodayLaneModel.Goal>) -> Text {
        switch goal {
        case .loading: Text("Today's goal: loading")
        case .known(let value): Text("Today's reading: \(value.minutes) of \(value.goalMinutes) minutes")
        case .unknown: Text("Today's reading: not available")
        }
    }

    private func streakAccessibilityLabel(_ streak: HomeTodayLaneModel.Part<Int>) -> Text {
        switch streak {
        case .loading: Text("Streak: loading")
        case .known(let days): Text("Current streak: ^[\(days) day](inflect: true)")
        case .unknown: Text("Streak: not available")
        }
    }
}

/// One card of the Today lane: a symbol, a value and what the value counts.
///
/// Side by side the cards line up: the symbol and the value each take the same
/// room whatever they are (the symbols differ in height, and a value may still be
/// a spinner), and a card grows to its row's height when a neighbour's caption
/// wraps. The row must be `fixedSize` vertically, or the cards fill the screen.
struct HomeTodayTile<Value: View>: View {
    let systemImage: String
    let caption: Text
    @ViewBuilder let value: Value

    /// Taller than any of the lane's symbols, and grows with them.
    @ScaledMetric(relativeTo: .body) private var symbolHeight = CGFloat.cfSpacing24

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.cfAccent)
                .frame(height: symbolHeight)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                Text(verbatim: "0")
                    .cfTextStyle(.title)
                    .hidden()
                value
            }
            caption
                .cfTextStyle(.footnote)
                .foregroundStyle(Color.cfContentSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Space.md)
        .background(Color.cfSurfaceSecondary, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
    }
}

/// The Today lane above a full-screen state (the library's empty or error
/// state), so neither blanks the lane; `content` alone when there is no lane.
struct HomeTodayLaneLeading<Content: View>: View {
    let lane: HomeTodayLaneModel?
    @ViewBuilder let content: Content

    var body: some View {
        if let lane {
            VStack(spacing: Space.md) {
                HomeTodayLane(model: lane)
                content
            }
        } else {
            content
        }
    }
}
