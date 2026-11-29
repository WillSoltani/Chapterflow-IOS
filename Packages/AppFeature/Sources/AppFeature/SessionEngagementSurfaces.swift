import CoreKit
import EngagementFeature
import Foundation
import Models
import Networking
import Persistence
import SocialFeature
import SwiftData
import SwiftUI

/// The engagement surfaces one session scope owns (CL-044, OD-07, invariant 19).
///
/// Badges, Tier, Insight Points & Shop, Journeys, the Seasonal Event,
/// Commitments and the chapter-end Apply sheet each have exactly one model per
/// scope, built here from that scope's graph only: its API client, its model
/// container, its account id and its key-value store. `SessionFeatureModels`
/// holds this in one stored property, so the whole set is released when the
/// scope ends and an account switch starts from nothing (no cache, no model
/// state, no celebration record of the previous account).
///
/// Views borrow these. No view body constructs a repository or an account-owned
/// model: reopening a surface reuses the instance here.
@MainActor
final class SessionEngagementSurfaces {

    /// The SAME repository the scope's streak and daily-goal models read — the
    /// Home Today lane's due total comes from it too.
    let engagementRepository: EngagementRepository
    let journeysRepository: JourneysRepository
    let seasonalEventRepository: SeasonalEventRepository
    let commitmentRepository: CommitmentRepository
    let scenarioRepository: ScenarioRepository

    let badges: BadgesModel
    let tier: TierModel
    let flowPoints: FlowPointsModel
    let journeys: JourneysModel
    let seasonalEvent: SeasonalEventModel
    let commitments: CommitmentsModel
    /// The chapter-end sheets' models, one per `(bookId, chapter)` this session.
    let chapterApply: ChapterApplyHub

    convenience init(graph: SessionPrivateGraph, celebrations: CelebrationPresenter) {
        self.init(
            apiClient: graph.apiClient,
            container: graph.persistence.controller.container,
            engagementRepository: graph.engagementRepository,
            accountStore: graph.keyValueStore,
            accountID: graph.context.accountID,
            consentNamespace: graph.context.storageNamespace,
            celebrations: celebrations
        )
    }

    /// - Parameters:
    ///   - accountStore: this account's key-value store. The tier, journey and
    ///     event "already celebrated" records live in it under keys that also
    ///     carry `accountID`, never in a process-global key (invariant 26).
    ///   - consentNamespace: the account's `storageNamespace`, the key of its
    ///     AI-processing consent; scenario submission is blocked without it (V2-15).
    ///     Required, with no default, so the composition root cannot leave it out
    ///     and silently block every scenario submission.
    ///   - celebrations: the scope's one presenter, which the shell draws.
    init(
        apiClient: any APIClientProtocol,
        container: ModelContainer?,
        engagementRepository: EngagementRepository,
        accountStore: KeyValueStore,
        accountID: String,
        consentNamespace: String,
        celebrations: CelebrationPresenter
    ) {
        self.engagementRepository = engagementRepository
        journeysRepository = JourneysRepository(apiClient: apiClient, modelContainer: container)
        seasonalEventRepository = SeasonalEventRepository(apiClient: apiClient)
        commitmentRepository = CommitmentRepository(apiClient: apiClient)
        scenarioRepository = ScenarioRepository(
            apiClient: apiClient,
            modelContainer: container,
            consentNamespace: consentNamespace
        )

        badges = BadgesModel(repository: engagementRepository, presenter: celebrations)
        tier = TierModel(
            repository: engagementRepository,
            celebrationPresenter: celebrations,
            celebrationStore: accountStore,
            accountKey: accountID
        )
        flowPoints = FlowPointsModel(repository: engagementRepository)
        journeys = JourneysModel(
            repository: journeysRepository,
            celebrationPresenter: celebrations,
            celebrationStore: accountStore,
            accountKey: accountID
        )
        seasonalEvent = SeasonalEventModel(
            repository: seasonalEventRepository,
            celebrationPresenter: celebrations,
            celebrationStore: accountStore,
            accountKey: accountID
        )
        let commitments = CommitmentsModel(repository: commitmentRepository)
        self.commitments = commitments
        chapterApply = ChapterApplyHub(scenarioRepository: scenarioRepository, commitments: commitments)
    }

    // MARK: - Profile routes (invariant 18)

    /// The engagement entries Profile draws beyond Streak and Today's Goal, in
    /// order. The Seasonal Event is listed only while the server says one is
    /// running — never while that is unknown.
    var profileRoutes: [ProfileRoute] {
        var routes: [ProfileRoute] = [.badges, .tier, .insightPoints, .journeys]
        if seasonalEvent.activeEvent != nil { routes.append(.seasonalEvent) }
        routes.append(.commitments)
        return routes
    }

    /// Routes a link or push can open without an entry row: the event (whose
    /// screen returns the reader to Profile when none is running) and reading
    /// partners (whose row Profile always draws).
    static let profileLinkRoutes: [ProfileRoute] = [.seasonalEvent, .partners]

    /// Asks the server whether an event is running, so Profile can list it.
    /// Idempotent: a second call while loaded or loading does nothing.
    func loadProfileFacts() {
        seasonalEvent.load()
    }
}

// MARK: - Chapter-end Apply sheet (invariant 21)

/// What the chapter-end Reflect CTA asks the shell to open: the chapter the
/// reader had loaded when they tapped it, with its loaded examples.
struct ChapterApplyRequest: Identifiable {
    let id = UUID()
    let bookId: String
    let chapterNumber: Int
    let examples: [ResolvedExample]
}

/// The session's chapter-sheet models and the Report producer its community
/// scenarios use. Present only with an active scope; without one the reader's
/// Reflect CTA is not drawn (`onReflect == nil`).
@MainActor
struct ChapterApplyEntry {
    let hub: ChapterApplyHub
    let reporter: CommunityScenarioReporter
}

/// Reports a community scenario through SocialFeature's existing report
/// producer — `POST /book/moderation/reports`, `contentType`
/// `"community_scenario"`, `contentId` the row's `id` (invariant 27). No new
/// endpoint: EngagementFeature cannot import SocialFeature, so the shell joins
/// them here.
struct CommunityScenarioReporter: Sendable {

    enum Outcome: Equatable, Sendable {
        /// Written down durably for delivery. Not "received": the dispatcher
        /// learns that from the server later.
        case recorded
        case failed(message: String)
    }

    let repository: any SocialRepository

    func submit(
        _ target: CommunityScenarioReportTarget,
        reason: ReportReason,
        details: String
    ) async -> Outcome {
        do {
            _ = try await repository.submitReport(
                targetUserId: nil,
                contentId: target.contentId,
                contentType: target.contentType,
                reason: reason,
                details: details.isEmpty ? nil : details
            )
            return .recorded
        } catch let appError as AppError {
            return .failed(message: appError.errorDescription ?? appError.code)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }
}

/// Hosts ``ChapterApplySheet`` for one request and presents the Report sheet
/// its community rows ask for, from inside the sheet so it stacks on top.
struct ChapterApplyHostView: View {
    let request: ChapterApplyRequest
    let entry: ChapterApplyEntry
    /// The W2-SOCIAL-SURFACES reflections part (WAVE_PLAN wiring[2]). `nil`
    /// without an active matching scope: the sheet then draws no reflections
    /// part at all.
    let reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)?

    @State private var reportTarget: CommunityScenarioReportTarget?
    @State private var reportError: String?

    /// The parts the sheet draws for this host's injection.
    var parts: [ChapterApplySheet.Part] {
        ChapterApplySheet.parts(reflectionsInjected: reflections != nil)
    }

    var body: some View {
        ChapterApplySheet(
            model: entry.hub.model(bookId: request.bookId, chapterNumber: request.chapterNumber),
            examples: request.examples,
            reportAction: { target in
                reportError = nil
                reportTarget = target
            },
            reflections: reflections
        )
        .sheet(isPresented: Binding(
            get: { reportTarget != nil },
            set: { if !$0 { reportTarget = nil } }
        )) {
            if let target = reportTarget {
                ReportView(
                    displayName: target.title,
                    errorMessage: reportError,
                    onSubmit: { reason, details in
                        switch await entry.reporter.submit(target, reason: reason, details: details) {
                        case .recorded: reportTarget = nil
                        case .failed(let message): reportError = message
                        }
                    },
                    onCancel: { reportTarget = nil }
                )
            }
        }
    }
}
