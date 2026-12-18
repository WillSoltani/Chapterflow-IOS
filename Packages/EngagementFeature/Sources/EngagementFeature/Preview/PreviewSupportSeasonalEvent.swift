import Foundation
import Models
import Networking
import CoreKit

// MARK: - Seasonal Event fixtures

extension SeasonalEvent {
    private static let previewBadge = BadgeItem(
        badgeId: "summer-scholar",
        name: "Summer Scholar",
        description: "Completed the Summer 2026 reading challenge.",
        category: "seasonal",
        isEarned: false,
        earnedAt: nil,
        icon: "sun"
    )

    static func preview(participation: EventProgress? = nil) -> SeasonalEvent {
        SeasonalEvent(
            eventId: "summer-reading-2026",
            title: "Summer Reading Challenge",
            description: "Read 20 chapters this July and earn the Summer Scholar badge.",
            startsAt: "2026-07-01T00:00:00.000Z",
            endsAt: "2026-07-31T23:59:59.000Z",
            targetChapters: 20,
            dailyTarget: 1,
            badge: previewBadge,
            bonusIp: 500,
            participation: participation
        )
    }
}

extension EventProgress {
    static let previewInProgress = EventProgress(
        eventId: "summer-reading-2026",
        totalChaptersCompleted: 7,
        dailyProgress: ["2026-07-10": ["c1"]],
        completed: false,
        joinedAt: "2026-07-03T08:00:00.000Z",
        completedAt: nil
    )

    static let previewCompleted = EventProgress(
        eventId: "summer-reading-2026",
        totalChaptersCompleted: 20,
        dailyProgress: ["2026-07-28": ["c19", "c20"]],
        completed: true,
        joinedAt: "2026-07-01T10:00:00.000Z",
        completedAt: "2026-07-28T15:30:00.000Z"
    )
}

#if DEBUG
// MARK: - Preview SeasonalEventRepository

extension SeasonalEventRepository {
    /// Active event, user has NOT yet joined.
    static var previewNotJoined: SeasonalEventRepository {
        makeEventPreview(event: .preview())
    }

    /// Active event, user joined and in progress.
    static var previewInProgress: SeasonalEventRepository {
        makeEventPreview(event: .preview(participation: .previewInProgress))
    }

    /// Active event, user completed the challenge.
    static var previewCompleted: SeasonalEventRepository {
        makeEventPreview(event: .preview(participation: .previewCompleted))
    }

    /// No active event.
    static var previewNoEvent: SeasonalEventRepository {
        makeEventPreview(event: nil)
    }

    private static func makeEventPreview(event: SeasonalEvent?) -> SeasonalEventRepository {
        let client = PreviewAPIClient { endpoint in
            switch endpoint.path {
            case "/book/events/active":
                return try JSONCoding.encoder.encode(ActiveEventResponse(event: event))
            case let p where p.hasSuffix("/join"):
                let participation = event?.participation ?? EventProgress(
                    eventId: event?.eventId ?? "",
                    totalChaptersCompleted: 0,
                    dailyProgress: [:],
                    completed: false,
                    joinedAt: "2026-07-03T10:00:00.000Z",
                    completedAt: nil
                )
                return try JSONCoding.encoder.encode(JoinEventResponse(participation: participation, isNew: true))
            case let p where p.hasSuffix("/progress"):
                guard let participation = event?.participation else { throw AppError.notFound }
                return try JSONCoding.encoder.encode(EventProgressResponse(progress: participation))
            default:
                throw AppError.notFound
            }
        }
        return SeasonalEventRepository(apiClient: client)
    }
}

// MARK: - Preview SeasonalEventModel

extension SeasonalEventModel {
    @MainActor static var previewNotJoined: SeasonalEventModel {
        SeasonalEventModel(
            repository: .previewNotJoined,
            celebrationPresenter: CelebrationPresenter()
        )
    }

    @MainActor static var previewInProgress: SeasonalEventModel {
        SeasonalEventModel(
            repository: .previewInProgress,
            celebrationPresenter: CelebrationPresenter()
        )
    }

    @MainActor static var previewCompleted: SeasonalEventModel {
        SeasonalEventModel(
            repository: .previewCompleted,
            celebrationPresenter: CelebrationPresenter()
        )
    }

    @MainActor static var previewNoEvent: SeasonalEventModel {
        SeasonalEventModel(
            repository: .previewNoEvent,
            celebrationPresenter: CelebrationPresenter()
        )
    }
}
#endif
