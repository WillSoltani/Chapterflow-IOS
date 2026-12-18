/// AIFeature — "Ask the book" and audio (P6.*).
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
///
/// On-device AI (offline Ask, chapter summary, highlight explainer, smart
/// highlights) and the Concept Graph are deferred post-v1 (OD-09) and are not
/// part of this module. `Models.ConceptGraph` and `Endpoints.getConceptGraph`
/// remain only as contract-tracked retirement debt; nothing here calls them.
/// Ask asks for consent before the first question: the shared
/// `AIProcessingDisclosureView` (DesignSystem) and `AIProcessingConsent` (CoreKit).
public enum AIFeature {
    public static let moduleName = "AIFeature"
}
