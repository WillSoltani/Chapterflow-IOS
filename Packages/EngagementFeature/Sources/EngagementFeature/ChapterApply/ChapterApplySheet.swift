import SwiftUI
import Observation
import DesignSystem
import Models

// MARK: - ChapterApplySheet

/// The chapter-end "Reflect" sheet: for the chapter the reader has loaded, its
/// scenarios and "make a commitment".
///
/// It has exactly one optional input for a reflections part, an injected
/// builder given the chapter's `bookId`, number and loaded examples. With no
/// builder, no reflections part, placeholder or row is drawn (``parts(reflectionsInjected:)``).
/// Community scenarios are drawn only with an injected Report action.
public struct ChapterApplySheet: View {

    /// The sheet's sections, in order.
    public enum Part: Equatable, Sendable {
        case commitment
        case scenarios
        case reflections
    }

    /// The parts drawn: reflections only when a builder was injected.
    public static func parts(reflectionsInjected: Bool) -> [Part] {
        reflectionsInjected ? [.commitment, .scenarios, .reflections] : [.commitment, .scenarios]
    }

    private let model: ChapterApplyModel
    private let examples: [ResolvedExample]
    private let reportAction: CommunityScenarioReportAction?
    private let reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)?

    @Environment(\.dismiss) private var dismiss
    @State private var isCreatingCommitment = false
    @State private var isComposingScenario = false
    @State private var isRefreshing = false

    public init(
        model: ChapterApplyModel,
        examples: [ResolvedExample] = [],
        reportAction: CommunityScenarioReportAction? = nil,
        reflections: (@MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView)? = nil
    ) {
        self.model = model
        self.examples = examples
        self.reportAction = reportAction
        self.reflections = reflections
    }

    public var body: some View {
        NavigationStack {
            List {
                submitResultSection
                ForEach(Self.parts(reflectionsInjected: reflections != nil), id: \.self) { part in
                    switch part {
                    case .commitment: commitmentSection
                    case .scenarios: scenariosSection
                    case .reflections: reflectionsSection
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .navigationTitle("Apply this chapter")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // A visible control, not pull-to-refresh: this sheet adds no
                // custom-action site the accessibility inventory has not verified.
                ToolbarItem(placement: .navigation) {
                    Button("Refresh") {
                        Task { await refresh() }
                    }
                    .disabled(isRefreshing)
                    .accessibilityIdentifier("chapterApply.refresh")
                }
            }
            .sheet(isPresented: $isCreatingCommitment) {
                CreateCommitmentView(model: model.commitments, context: model.commitmentContext)
            }
            .sheet(isPresented: $isComposingScenario) {
                ComposeScenarioView(model: model.scenarios)
            }
            .task { model.load() }
        }
        .accessibilityIdentifier("chapterApply.sheet")
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await model.scenarios.refresh()
        await model.commitments.refresh()
    }

    // MARK: - Submit results

    /// What the last commitment create and scenario submit for this chapter came
    /// to, once their sheet has closed (V2-10): saved, may have been saved, or
    /// not saved; submitted, may have been submitted, or not submitted.
    @ViewBuilder
    private var submitResultSection: some View {
        if model.commitmentSubmitResult != nil || model.scenarioSubmitResult != nil {
            Section {
                if let line = model.commitmentSubmitResult {
                    Text(line)
                        .font(.cf(.footnote))
                        .accessibilityIdentifier("chapterApply.commitmentResult")
                }
                if let line = model.scenarioSubmitResult {
                    Text(line)
                        .font(.cf(.footnote))
                        .accessibilityIdentifier("chapterApply.scenarioResult")
                }
            }
        }
    }

    // MARK: - Commitment

    @ViewBuilder
    private var commitmentSection: some View {
        Section {
            EngagementFreshnessNote(
                freshness: model.commitments.freshness,
                refreshFailed: model.commitments.refreshFailure != nil
            )
            if let active = model.activeCommitment {
                CommitmentRow(commitment: active, onReflect: nil)
                    .accessibilityIdentifier("chapterApply.activeCommitment")
            } else {
                switch model.commitments.loadState {
                case .loaded:
                    Button {
                        isCreatingCommitment = true
                    } label: {
                        Label("Make a commitment", systemImage: "checkmark.seal")
                    }
                    .accessibilityIdentifier("chapterApply.makeCommitment")
                case .error:
                    Text("Couldn't load your commitments. Tap Refresh to try again.")
                        .font(.cf(.footnote))
                        .foregroundStyle(Color.cfSecondaryLabel)
                case .idle, .loading:
                    ProgressView()
                }
            }
        } header: {
            Text("Commitment")
        } footer: {
            Text("An if-then plan for this chapter, with a check-in after 3 or 7 days.")
        }
    }

    // MARK: - Scenarios

    @ViewBuilder
    private var scenariosSection: some View {
        Section {
            switch model.scenarios.loadState {
            case .idle, .loading:
                ProgressView()
            case .error(let message):
                Text(message)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfSecondaryLabel)
            case .loaded:
                EngagementFreshnessNote(
                    freshness: model.scenarios.freshness,
                    refreshFailed: model.scenarios.refreshFailure != nil
                )
                ForEach(model.scenarios.myScenarios) { scenario in
                    ScenarioRow(scenario: scenario)
                }
                if let reportAction, let rows = model.scenarios.communityRows(reportAction: reportAction), !rows.isEmpty {
                    NavigationLink {
                        ScenariosView(model: model.scenarios, reportAction: reportAction)
                    } label: {
                        Label("Scenarios from other readers", systemImage: "person.2")
                    }
                }
            }
            Button {
                isComposingScenario = true
            } label: {
                Label("Write a scenario", systemImage: "square.and.pencil")
            }
            .accessibilityIdentifier("chapterApply.writeScenario")
        } header: {
            Text("Scenarios")
        }
        .accessibilityIdentifier("chapterApply.scenarios")
    }

    // MARK: - Reflections (injected)

    @ViewBuilder
    private var reflectionsSection: some View {
        if let reflections {
            Section {
                reflections(model.bookId, model.chapterNumber, examples)
            }
        }
    }
}

// MARK: - ChapterApplyModel

/// What the chapter-end "Reflect" sheet shows for ONE chapter `(bookId,
/// chapterNumber)`: that chapter's scenarios and "make a commitment" for it.
///
/// Built only by ``ChapterApplyHub`` (one per session scope), so reopening the
/// sheet for the same chapter reuses the same instance and no view body builds
/// an account-owned model.
@Observable
@MainActor
public final class ChapterApplyModel {

    public let bookId: String
    public let chapterNumber: Int
    /// This chapter's scenarios (mine, and community rows when reportable).
    public let scenarios: ScenariosModel
    /// The session's commitments; a new one is created for this chapter.
    public let commitments: CommitmentsModel

    init(bookId: String, chapterNumber: Int, scenarios: ScenariosModel, commitments: CommitmentsModel) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.scenarios = scenarios
        self.commitments = commitments
    }

    /// The chapter a new commitment is for.
    public var commitmentContext: CommitmentsView.CreateContext {
        CommitmentsView.CreateContext(bookId: bookId, chapterNumber: chapterNumber)
    }

    /// The server's active commitment for this chapter, if it lists one (the
    /// route allows one active commitment per chapter, `route.ts:38-41`).
    public var activeCommitment: Commitment? {
        commitments.activeCommitment(bookId: bookId, chapterNumber: chapterNumber)
    }

    /// Starts both reads (idempotent).
    public func load() {
        scenarios.load()
        commitments.load()
    }

    /// What the last commitment create for THIS chapter came to, or `nil` when
    /// none was sent. A failure whose outcome is unknown (its retry key is kept)
    /// may have been saved; offline and a refusal were not.
    public var commitmentSubmitResult: String? {
        guard let receipt = commitments.lastCreateResult,
              receipt.bookId == bookId, receipt.chapterNumber == chapterNumber else { return nil }
        switch receipt.result {
        case .saved, .savedPointsNotAdded:
            // `.savedPointsNotAdded` and `.followUpUnconfirmed` come only from a
            // follow-up (V8-05); a create receipt never holds them.
            return String(localized: "Commitment saved.")
        case .savedDetailsUnreadable:
            return String(localized: "Commitment saved. Its details couldn't be read; your list shows the server's copy.")
        case .failed, .followUpUnconfirmed:
            return String(localized: "Your commitment may have been saved. Refresh to check before you save it again.")
        case .notSavedOffline:
            return String(localized: "Commitment not saved — you're offline.")
        case .refused(let refusal):
            return String(localized: "Commitment not saved. \(refusal.message)")
        }
    }

    /// What the last scenario submit for this chapter came to, or `nil` while
    /// nothing was submitted. Every state is named: a new one must be placed here.
    /// Only a refusal says "not submitted". `.mayHaveBeenSubmitted` covers a
    /// send with no answer and a 503 `points_award_contended`, which the route
    /// can send after saving (V8-04). `.failed` covers a 5xx, a 503
    /// `service_busy` (a write may have applied) and a failed check before a
    /// resubmit, whose earlier send may be on the server, so it claims no outcome.
    public var scenarioSubmitResult: String? {
        switch scenarios.submitState {
        case .idle, .submitting:
            return nil
        case .accepted, .acceptedDetailsUnavailable:
            return String(localized: "Scenario submitted.")
        case .mayHaveBeenSubmitted:
            return String(localized: "Your scenario may have been submitted. Check your scenarios before you send it again.")
        case .refused(let message):
            return String(localized: "Scenario not submitted. \(message)")
        case .failed(let message):
            return String(
                localized: "We couldn't confirm your scenario was submitted. \(message) Check your scenarios before you send it again."
            )
        }
    }
}

// MARK: - ChapterApplyHub

/// The session-scoped owner of the chapter sheets' models. The shell builds one
/// per session from that scope's ``ScenarioRepository`` and ``CommitmentsModel``
/// and releases it with the scope.
@MainActor
public final class ChapterApplyHub {

    private let scenarioRepository: ScenarioRepository
    private let commitments: CommitmentsModel
    private var models: [String: ChapterApplyModel] = [:]

    public init(scenarioRepository: ScenarioRepository, commitments: CommitmentsModel) {
        self.scenarioRepository = scenarioRepository
        self.commitments = commitments
    }

    /// The one model for this chapter in this session.
    public func model(bookId: String, chapterNumber: Int) -> ChapterApplyModel {
        let key = "\(bookId)#\(chapterNumber)"
        if let existing = models[key] { return existing }
        let model = ChapterApplyModel(
            bookId: bookId,
            chapterNumber: chapterNumber,
            scenarios: ScenariosModel(repository: scenarioRepository, bookId: bookId, chapterNumber: chapterNumber),
            commitments: commitments
        )
        models[key] = model
        return model
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Apply — after a commitment and a scenario") {
    let hub = ChapterApplyHub(
        scenarioRepository: .makePreview(),
        commitments: CommitmentsModel(repository: .previewEmpty)
    )
    let model = hub.model(bookId: "atomic-habits", chapterNumber: 3)
    return ChapterApplySheet(model: model)
        .task {
            _ = await model.commitments.create(CommitmentDraft(
                bookId: "atomic-habits", chapterNumber: 3,
                trigger: "I start my workday", action: "I review my top priorities first"
            ))
            model.scenarios.title = "Morning review"
            model.scenarios.scenario = "Priya opens her laptop and lists her three priorities before email."
            model.scenarios.whatToDo = "Write the three priorities first."
            model.scenarios.whyItMatters = "The habit anchors to an existing cue."
            await model.scenarios.submitScenario()
        }
}
#endif
