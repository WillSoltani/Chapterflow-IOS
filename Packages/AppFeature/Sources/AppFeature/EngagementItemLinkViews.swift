import CoreKit
import DesignSystem
import EngagementFeature
import Models
import SocialFeature
import SwiftUI

// V2-08 (W6-WIRE-SAFETY). An `events/<id>` / `event/<id>` link and a
// `commitments/<id>` link open the item they NAME, or say it is unavailable.
// They never fall back to the id-less hub. Both screens read the scope's own
// models (`SessionEngagementSurfaces`); nothing account-owned is built here.
//
// The scope's models live for the whole session: Profile loads the running
// event once, and a list loaded an hour ago may not hold a commitment made on
// the web since. So a link never judges from whatever the model already holds:
// it makes one forced read of its own when it opens (``EngagementLinkRead``),
// shows progress until that read returns, and says "not running" or "not
// found" only from an answer the server gave to it. A read that failed, or was
// served from a cache, leaves the verdict unknown: the failure state, whose
// Try Again reads the server again.

/// What an id link resolves to.
enum EngagementItemLink {

    /// An event link's state.
    enum EventResolution {
        /// The server has not answered yet.
        case loading
        /// The named event is the one running now.
        case running
        /// The server answered, and the named event is not the running one
        /// (another event is running, or none is).
        case notRunning
        /// The event could not be loaded: unknown, never "not running".
        case failed(AppError)
    }

    /// A commitment link's state.
    enum CommitmentResolution {
        case loading
        /// The loaded list holds the named commitment.
        case found(Commitment)
        /// The server answered, and its list does not hold the named commitment.
        case notFound
        /// The list could not be loaded: unknown, never "not found".
        case failed(AppError)
    }

    /// The event and commitment screens of the Profile stack: each hub, and
    /// each item a link names by id. `nil` for any other route.
    @MainActor
    static func destination(
        _ route: ProfileRoute,
        surfaces: SessionEngagementSurfaces,
        returnToProfile: @escaping @MainActor () -> Void
    ) -> AnyView? {
        switch route {
        case .seasonalEvent:
            return AnyView(SeasonalEventLinkView(model: surfaces.seasonalEvent, onNoneActive: returnToProfile))
        case .event(let id):
            return AnyView(EventLinkView(model: surfaces.seasonalEvent, eventId: id, returnToProfile: returnToProfile))
        case .commitments:
            return AnyView(CommitmentsView(model: surfaces.commitments))
        case .commitment(let id):
            return AnyView(CommitmentLinkView(model: surfaces.commitments, commitmentId: id, returnToProfile: returnToProfile))
        case .streak, .dailyGoal, .badges, .tier, .insightPoints, .journeys, .journey, .partners:
            return nil
        }
    }

    /// The verdict a link shows: progress until this link's own read returned;
    /// then the item when the model holds it, and "not running" only when the
    /// model's answer came from the server during or after that read.
    static func event(
        id: String,
        in state: SeasonalEventModel.LoadState,
        read: EngagementLinkRead.Phase,
        freshness: EngagementFreshness?,
        refreshFailure: AppError?
    ) -> EventResolution {
        guard case .returned(let startedAt) = read else { return .loading }
        let verdict = event(id: id, in: state)
        guard case .notRunning = verdict else { return verdict }
        guard EngagementLinkRead.answered(since: startedAt, freshness) else { return .failed(refreshFailure ?? .offline) }
        return .notRunning
    }

    /// The same verdict for a commitment link: "not found" only from an answer
    /// to this link's read (an offline read served from the cache is not one).
    static func commitment(
        id: String,
        in state: CommitmentsModel.LoadState,
        read: EngagementLinkRead.Phase,
        freshness: EngagementFreshness?,
        refreshFailure: AppError?
    ) -> CommitmentResolution {
        guard case .returned(let startedAt) = read else { return .loading }
        let verdict = commitment(id: id, in: state)
        guard case .notFound = verdict else { return verdict }
        guard EngagementLinkRead.answered(since: startedAt, freshness) else { return .failed(refreshFailure ?? .offline) }
        return .notFound
    }

    /// The verdict a loaded state gives once the server answered for this link.
    static func event(id: String, in state: SeasonalEventModel.LoadState) -> EventResolution {
        switch state {
        case .loading:
            return .loading
        case .loaded(let event, _):
            return event?.eventId == id ? .running : .notRunning
        case .error(let error):
            return .failed(error)
        }
    }

    static func commitment(id: String, in state: CommitmentsModel.LoadState) -> CommitmentResolution {
        switch state {
        case .idle, .loading:
            return .loading
        case .loaded(let commitments):
            return commitments.first { $0.id == id }.map(CommitmentResolution.found) ?? .notFound
        case .error(let error):
            return .failed(error)
        }
    }
}

// MARK: - This link's own read

/// One id link's forced read of the server, made when the link opens and again
/// by Try Again. ``EngagementItemLink`` shows progress until it returned.
@MainActor
@Observable
final class EngagementLinkRead {
    enum Phase: Equatable {
        case notStarted
        case reading
        /// The read returned (answered, failed or was cancelled); it began at `startedAt`.
        case returned(startedAt: Date)
    }

    private(set) var phase: Phase = .notStarted
    private let reread: @MainActor () async -> Void

    init(reread: @escaping @MainActor () async -> Void) {
        self.reread = reread
    }

    /// The link's first read, when it opens. A screen that appears again (the
    /// reader came back to it) keeps the verdict it has; Try Again reads anew.
    func runOnce() async {
        guard phase == .notStarted else { return }
        await run()
    }

    /// One forced read; a call while one is in flight does nothing.
    func run() async {
        guard phase != .reading else { return }
        let startedAt = Date()
        phase = .reading
        await reread()
        phase = .returned(startedAt: startedAt)
    }

    /// Whether `freshness` is an answer the server gave during or after a read
    /// that began at `startedAt` (a cache hit keeps its old answer time).
    nonisolated static func answered(since startedAt: Date, _ freshness: EngagementFreshness?) -> Bool {
        guard let freshness else { return false }
        return freshness.fetchedAt >= startedAt
    }
}

// MARK: - Event by id

/// An event link's state: the scope's event model plus this link's own read.
@MainActor
@Observable
final class EventLink {
    let model: SeasonalEventModel
    let eventId: String
    let read: EngagementLinkRead

    init(model: SeasonalEventModel, eventId: String) {
        self.model = model
        self.eventId = eventId
        read = EngagementLinkRead { await model.refresh() }
    }

    var resolution: EngagementItemLink.EventResolution {
        EngagementItemLink.event(
            id: eventId, in: model.loadState, read: read.phase,
            freshness: model.freshness, refreshFailure: model.refreshFailure
        )
    }

    /// The link opened: one forced read, whatever the model already holds.
    func open() async { await read.runOnce() }

    /// Try Again on the failure state: reads the server again.
    func retry() async { await read.run() }
}

/// The seasonal event a link names: the event screen while that event is the
/// running one, otherwise (once the server answered this link) an explicit
/// "not running" state with a way back to Profile.
struct EventLinkView: View {
    let model: SeasonalEventModel
    let eventId: String
    let returnToProfile: @MainActor () -> Void
    @State private var link: EventLink

    init(model: SeasonalEventModel, eventId: String, returnToProfile: @escaping @MainActor () -> Void) {
        self.model = model
        self.eventId = eventId
        self.returnToProfile = returnToProfile
        _link = State(initialValue: EventLink(model: model, eventId: eventId))
    }

    var body: some View {
        Group {
            switch link.resolution {
            case .loading:
                EngagementItemLoadingView()
            case .running:
                SeasonalEventView(model: model)
            case .notRunning:
                EventNotRunningView(returnToProfile: returnToProfile)
            case .failed(let error):
                EngagementItemFailureView(error: error, title: "Couldn't Load This Event") {
                    Task { await link.retry() }
                }
                .navigationTitle("Event")
            }
        }
        .task { await link.open() }
    }
}

// MARK: - Commitment by id

/// A commitment link's state: the scope's commitments model, this link's own
/// read, and the check-in sheet it presents once.
@MainActor
@Observable
final class CommitmentLink {
    let model: CommitmentsModel
    let commitmentId: String
    let read: EngagementLinkRead
    /// The check-in sheet's commitment. Set once, the first time this link's
    /// read finds the commitment; closing the sheet leaves the reader on their
    /// commitments.
    var checkIn: Commitment?
    @ObservationIgnored private var presentedCheckIn = false

    init(model: CommitmentsModel, commitmentId: String) {
        self.model = model
        self.commitmentId = commitmentId
        read = EngagementLinkRead { await model.refresh() }
    }

    var resolution: EngagementItemLink.CommitmentResolution {
        EngagementItemLink.commitment(
            id: commitmentId, in: model.loadState, read: read.phase,
            freshness: model.freshness, refreshFailure: model.refreshFailure
        )
    }

    /// The link opened: one forced read, then the check-in when it is found.
    func open() async {
        await read.runOnce()
        presentCheckInIfFound()
    }

    /// Try Again on the failure state: reads the server again.
    func retry() async {
        await read.run()
        presentCheckInIfFound()
    }

    private func presentCheckInIfFound() {
        guard !presentedCheckIn, case .found(let found) = resolution else { return }
        presentedCheckIn = true
        checkIn = found
    }
}

/// The commitment a link names: its check-in (``CommitmentReflectionView``)
/// over the reader's commitments when the server's list holds it, otherwise
/// (once the server answered this link) an explicit "not found" state.
struct CommitmentLinkView: View {
    let model: CommitmentsModel
    let commitmentId: String
    let returnToProfile: @MainActor () -> Void
    @State private var link: CommitmentLink

    init(model: CommitmentsModel, commitmentId: String, returnToProfile: @escaping @MainActor () -> Void) {
        self.model = model
        self.commitmentId = commitmentId
        self.returnToProfile = returnToProfile
        _link = State(initialValue: CommitmentLink(model: model, commitmentId: commitmentId))
    }

    var body: some View {
        Group {
            switch link.resolution {
            case .loading:
                EngagementItemLoadingView()
            case .found:
                CommitmentsView(model: model)
            case .notFound:
                CommitmentNotFoundView(returnToProfile: returnToProfile)
            case .failed(let error):
                EngagementItemFailureView(error: error, title: "Couldn't Load This Commitment") {
                    Task { await link.retry() }
                }
                .navigationTitle("Commitments")
            }
        }
        .sheet(item: Binding(get: { link.checkIn }, set: { link.checkIn = $0 })) { commitment in
            CommitmentReflectionView(commitment: commitment, model: model)
        }
        .task { await link.open() }
    }
}

// MARK: - States

/// The server answered and the named event is not the running one.
struct EventNotRunningView: View {
    let returnToProfile: @MainActor () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("This Event Isn't Running", systemImage: "calendar.badge.exclamationmark")
        } description: {
            Text("The event this link names isn't running now.")
        } actions: {
            Button("Back to Profile") { returnToProfile() }
                .accessibilityHint("Returns to your profile")
        }
        .navigationTitle("Event")
    }
}

/// The server answered and the reader's commitments do not hold the named one.
struct CommitmentNotFoundView: View {
    let returnToProfile: @MainActor () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Commitment Not Found", systemImage: "checkmark.seal")
        } description: {
            Text("This commitment isn't in your commitments any more.")
        } actions: {
            Button("Back to Profile") { returnToProfile() }
                .accessibilityHint("Returns to your profile")
        }
        .navigationTitle("Commitments")
    }
}

struct EngagementItemLoadingView: View {
    var body: some View {
        ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Loading")
    }
}

/// The shared error treatment (``CFErrorState``) with approved copy only.
struct EngagementItemFailureView: View {
    let error: AppError
    let title: String
    let retry: () -> Void

    /// Catalog-backed: `CFErrorState` takes `String`, which renders verbatim.
    private static let retryLabel = String(localized: "Try Again")

    var body: some View {
        CFErrorState(
            title: title,
            message: (UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable)).message,
            retryLabel: Self.retryLabel,
            retry: retry
        )
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Event not running") {
    NavigationStack { EventNotRunningView(returnToProfile: {}) }
}

#Preview("Commitment not found") {
    NavigationStack { CommitmentNotFoundView(returnToProfile: {}) }
}

#Preview("Item loading") {
    NavigationStack { EngagementItemLoadingView() }
}

#Preview("Item failed offline") {
    NavigationStack { EngagementItemFailureView(error: .offline, title: "Couldn't Load This Event") {} }
}
