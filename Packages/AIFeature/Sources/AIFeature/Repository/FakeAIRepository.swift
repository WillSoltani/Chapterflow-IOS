#if DEBUG
import CoreKit
import Models
import Networking

/// In-memory ``AIRepository`` for unit tests and SwiftUI previews (Debug builds only).
///
/// It streams like the deployed Ask route: the answer's tokens in order, then the
/// configured ``Ending`` (`route.ts:226-232`, `:300-311`, `:336-341`). It never
/// invents a citation list or a remaining-question count; the route sends neither.
public actor FakeAIRepository: AIRepository {

    /// A canned answer, delivered as `token` events in order.
    public struct Answer: Sendable, Equatable {
        public let tokens: [String]

        public init(tokens: [String]) {
            self.tokens = tokens
        }

        /// The whole answer, as the client holds it after `done`.
        public var text: String { tokens.joined() }
    }

    /// How the fake stream ends after the tokens.
    public enum Ending: Sendable, Equatable {
        /// `{"type":"done"}` (`route.ts:231-232`, `:309-311`).
        case done
        /// `{"type":"error","message":…}` and no `done` (`route.ts:336-341`).
        case errorEvent(String)
        /// The stream closes with neither `done` nor `error`.
        case closesWithoutDone
    }

    public nonisolated let accountID: String
    public nonisolated let consentNamespace: String

    private let response: Answer?
    private let ending: Ending
    private let graphResponse: ConceptGraph?
    private let depthResponse: DepthRecommendation?
    private let forcedError: AppError?
    /// Artificial delay in seconds to simulate network latency in previews.
    private let delay: Double

    public init(
        response: Answer? = FakeAIRepository.sampleResponse,
        ending: Ending = .done,
        graph: ConceptGraph? = FakeAIRepository.sampleConceptGraph,
        depth: DepthRecommendation? = FakeAIRepository.sampleDepthRecommendation,
        error: AppError? = nil,
        delay: Double = 0.0,
        accountID: String = "preview-user",
        consentNamespace: String = "account-v1-preview"
    ) {
        self.accountID = accountID
        self.consentNamespace = consentNamespace
        self.response = response
        self.ending = ending
        self.graphResponse = graph
        self.depthResponse = depth
        self.forcedError = error
        self.delay = delay
    }

    public nonisolated func askBook(
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        // With no delay and no forced error, the whole stream is buffered up front,
        // so a consumer reads it without waiting on another task.
        if delay <= 0, forcedError == nil {
            return AsyncThrowingStream { continuation in
                Self.fill(continuation, response: response, ending: ending)
            }
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.play(into: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func play(into continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation) async throws {
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        if let error = forcedError { throw error }
        try Task.checkCancellation()
        Self.fill(continuation, response: response, ending: ending)
    }

    private static func fill(
        _ continuation: AsyncThrowingStream<AskStreamUpdate, any Error>.Continuation,
        response: Answer?,
        ending: Ending
    ) {
        guard let response else {
            continuation.finish(throwing: AskStreamFailure.incomplete)
            return
        }
        for token in response.tokens {
            continuation.yield(.token(token))
        }
        switch ending {
        case .done:
            continuation.yield(.done)
            continuation.finish()
        case .errorEvent(let message):
            continuation.finish(throwing: AskStreamFailure.serverError(message: message))
        case .closesWithoutDone:
            continuation.finish(throwing: AskStreamFailure.incomplete)
        }
    }

    public func conceptGraph(bookId: String) async throws -> ConceptGraph {
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        if let error = forcedError { throw error }
        guard let graph = graphResponse else {
            throw AppError.server(code: "no_graph", message: "No fake graph configured.", requestId: nil)
        }
        return graph
    }

    public func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
        }
        if let error = forcedError { throw error }
        guard let depth = depthResponse else {
            throw AppError.server(code: "no_depth", message: "No fake depth recommendation configured.", requestId: nil)
        }
        return depth
    }

    // MARK: - Sample data

    /// A sample answer that cites chapters the way the route's prompt asks
    /// ("In Chapter 3..." or "[Ch. 3]", `route.ts:290`), so its chips come from
    /// the text itself.
    public static let sampleResponse = Answer(tokens: [
        "Atomic habits work through the **compound effect** of small, ",
        "consistent changes. In Chapter 1, the author shows that improving ",
        "by just *1% each day* compounds.\n\n",
        "Key mechanisms include:\n",
        "- **Cue → Craving → Response → Reward** loops [Ch. 1]\n",
        "- Identity-based change: becoming the type of person who does the habit [Ch. 2]\n",
        "- `Environment design` that makes the desired behaviour easier (Chapter 4)\n\n",
        "You don't *rise* to your goals, you *fall* to the level of your systems."
    ])

    public static let sampleConceptGraph = ConceptGraph(
        concepts: [
            ConceptNode(id: "habit-loop", label: "Habit Loop", introducedIn: "1", summary: "The neurological feedback loop — cue, craving, response, reward — that drives all habitual behaviour."),
            ConceptNode(id: "identity-change", label: "Identity-Based Change", introducedIn: "2", summary: "Shifting your self-image to match your desired habits. 'I am a runner' vs 'I am trying to run'."),
            ConceptNode(id: "cue", label: "Cue", introducedIn: "1", summary: "The trigger that initiates a habit. Can be a time, place, emotion, other people, or a preceding action."),
            ConceptNode(id: "craving", label: "Craving", introducedIn: "1", summary: "The motivational force behind every habit. You don't crave the habit itself but the change in state it delivers."),
            ConceptNode(id: "environment-design", label: "Environment Design", introducedIn: "3", summary: "Structuring your physical and social environment to make desired behaviours obvious and undesired ones invisible."),
            ConceptNode(id: "two-minute-rule", label: "Two-Minute Rule", introducedIn: "4", summary: "Scale down any habit to a two-minute version to make starting easy."),
            ConceptNode(id: "reward", label: "Reward", introducedIn: "1", summary: "The end goal of every habit. Rewards close the feedback loop and teach the brain which actions are worth repeating."),
            ConceptNode(id: "compound-growth", label: "Compound Growth", introducedIn: "1", summary: "1% better every day yields 37× improvement after a year. Small consistent gains compound into extraordinary results."),
            ConceptNode(id: "habit-stacking", label: "Habit Stacking", introducedIn: "3", summary: "Pairing a new habit with an existing one using 'After I [current habit], I will [new habit]'.")
        ],
        edges: [
            ConceptEdge(from: "cue", to: "habit-loop", edgeType: .prerequisite),
            ConceptEdge(from: "craving", to: "habit-loop", edgeType: .prerequisite),
            ConceptEdge(from: "reward", to: "habit-loop", edgeType: .prerequisite),
            ConceptEdge(from: "habit-loop", to: "identity-change", edgeType: .prerequisite),
            ConceptEdge(from: "habit-loop", to: "environment-design", edgeType: .prerequisite),
            ConceptEdge(from: "environment-design", to: "habit-stacking", edgeType: .prerequisite),
            ConceptEdge(from: "habit-loop", to: "two-minute-rule", edgeType: .prerequisite),
            ConceptEdge(from: "compound-growth", to: "identity-change", edgeType: .prerequisite)
        ],
        chapterIntroduces: [
            "1": ["habit-loop", "cue", "craving", "reward", "compound-growth"],
            "2": ["identity-change"],
            "3": ["environment-design", "habit-stacking"],
            "4": ["two-minute-rule"]
        ],
        chapterRequires: [
            "2": ["habit-loop"],
            "3": ["habit-loop"],
            "4": ["habit-loop", "environment-design"]
        ]
    )

    /// A confident recommendation (medium/balanced) for use in previews and tests.
    public static let sampleDepthRecommendation = DepthRecommendation(
        recommendedDepth: .medium,
        confidence: 0.85
    )

    /// A low-confidence recommendation — should be hidden by the UI.
    public static let lowConfidenceDepthRecommendation = DepthRecommendation(
        recommendedDepth: .hard,
        confidence: 0.4
    )

    /// A burst 429 (no envelope): retryable, today's behaviour.
    public static let rateLimitedError = AppError.rateLimited(retryAfter: nil)
    /// The deployed daily cap (`route.ts:101-104`, `:266-269`): not retryable.
    public static let dailyLimitError = AppError.rateLimited(
        retryAfter: nil,
        envelope: AppError.ServerEnvelope(
            code: "question_limit",
            message: "Daily question limit reached (5/day)",
            requestId: "req-fake"
        ),
        scope: .daily
    )
    public static let offlineError = AppError.offline
}
#endif
