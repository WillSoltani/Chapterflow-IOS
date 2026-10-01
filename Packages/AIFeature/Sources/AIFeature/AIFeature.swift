/// AIFeature — "Ask the book", audio, and the concept graph (P6.*).
///
/// Public surface:
/// - ``AskTheBookSheet`` — the chat sheet presented from Book Detail / Reader.
/// - ``AskTheBookModel`` — the observable view model; keep alive in presenting view state.
/// - ``AskPhase`` — the sheet's asking / failure / daily-limit phase enum.
/// - ``AIRepository`` — the data contract (protocol); `askBook` streams the answer.
/// - ``AskStreamUpdate`` / ``AskStreamFailure`` — one step of a streamed answer, and why one ended early.
/// - ``LiveAIRepository`` — production implementation over the deployed SSE route.
/// - ``FakeAIRepository`` — test/preview fake (Debug builds only).
/// - ``AskMessage`` — a completed Q&A exchange.
/// - ``ConceptGraphView`` — the interactive concept dependency graph (P6.3).
/// - ``ConceptGraphModel`` — observable view model for the graph; keep alive in presenting view state.
/// - ``ConceptDetailSheet`` — bottom sheet for a selected concept node.
/// - ``GraphAnalyzer`` — pure graph traversal utilities (prerequisite chain, chapter analysis).
/// - ``GraphLayout`` — layered layout engine.
///
/// On-device AI (offline Ask, chapter summary, highlight explainer, smart
/// highlights) is deferred post-v1 (OD-09) and is not part of this module.
/// Ask asks for consent before the first question: the shared
/// `AIProcessingDisclosureView` (DesignSystem) and `AIProcessingConsent` (CoreKit).
public enum AIFeature {
    public static let moduleName = "AIFeature"
}
