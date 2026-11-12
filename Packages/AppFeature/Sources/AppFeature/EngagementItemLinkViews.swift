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

/// What an id link resolves to, decided from the scope's loaded state alone.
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

// MARK: - Event by id

/// The seasonal event a link names: the event screen while that event is the
/// running one, otherwise (once the server answered) an explicit "not running"
/// state with a way back to Profile.
struct EventLinkView: View {
    let model: SeasonalEventModel
    let eventId: String
    let returnToProfile: @MainActor () -> Void

    var body: some View {
        Group {
            switch EngagementItemLink.event(id: eventId, in: model.loadState) {
            case .loading:
                EngagementItemLoadingView()
            case .running:
                SeasonalEventView(model: model)
            case .notRunning:
                EventNotRunningView(returnToProfile: returnToProfile)
            case .failed(let error):
                EngagementItemFailureView(error: error, title: "Couldn't Load This Event") { model.load() }
                    .navigationTitle("Event")
            }
        }
        .task { model.load() }
    }
}

// MARK: - Commitment by id

/// The commitment a link names: its check-in (``CommitmentReflectionView``)
/// over the reader's commitments when the loaded list holds it, otherwise
/// (once the server answered) an explicit "not found" state.
struct CommitmentLinkView: View {
    let model: CommitmentsModel
    let commitmentId: String
    let returnToProfile: @MainActor () -> Void

    /// The check-in sheet. Presented once, when the list first holds the
    /// commitment; closing it leaves the reader on their commitments.
    @State private var checkIn: Commitment?
    @State private var presentedCheckIn = false

    var body: some View {
        Group {
            switch resolution {
            case .loading:
                EngagementItemLoadingView()
            case .found:
                CommitmentsView(model: model)
            case .notFound:
                CommitmentNotFoundView(returnToProfile: returnToProfile)
            case .failed(let error):
                EngagementItemFailureView(error: error, title: "Couldn't Load This Commitment") { model.load() }
                    .navigationTitle("Commitments")
            }
        }
        .onChange(of: foundCommitment, initial: true) { _, found in
            guard let found, !presentedCheckIn else { return }
            presentedCheckIn = true
            checkIn = found
        }
        .sheet(item: $checkIn) { commitment in
            CommitmentReflectionView(commitment: commitment, model: model)
        }
        .task { model.load() }
    }

    private var resolution: EngagementItemLink.CommitmentResolution {
        EngagementItemLink.commitment(id: commitmentId, in: model.loadState)
    }

    private var foundCommitment: Commitment? {
        if case .found(let commitment) = resolution { return commitment }
        return nil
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
