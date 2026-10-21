import SwiftUI

// Previews for ``QuizView`` and ``QuizResultView``, kept out of `QuizView.swift`
// so that file stays under the 600-line lint limit.

#if DEBUG
#Preview("Quiz — loading") {
    QuizView(
        bookId: "b-atomic-habits",
        chapterNumber: 1,
        repository: QuizPreviewData.passRepo,
        onContinue: {}
    )
}

#Preview("Quiz — active (partial answers)") {
    let model = QuizPreviewData.activeModel()
    return QuizView(
        bookId: "b-atomic-habits",
        chapterNumber: 1,
        repository: QuizPreviewData.passRepo,
        onContinue: {}
    )
    .task { _ = model }  // suppress unused warning
}

#Preview("Quiz — passed result") {
    let model = QuizPreviewData.passedModel()
    return QuizResultView(
        model: model,
        onContinue: {},
        onRetry: {}
    )
}

#Preview("Quiz — passed result (dark)") {
    let model = QuizPreviewData.passedModel()
    return QuizResultView(
        model: model,
        onContinue: {},
        onRetry: {}
    )
    .preferredColorScheme(.dark)
}

#Preview("Quiz — failed with cooldown") {
    let model = QuizPreviewData.failedModel()
    return QuizResultView(
        model: model,
        onContinue: {},
        onRetry: {}
    )
}

#Preview("Quiz — offline (submit disabled)") {
    let model = QuizPreviewData.activeModel()
    model.injectActiveForPreview(
        session: QuizPreviewData.session,
        selectedAnswers: ["q-1": "c-1-b", "q-2": "c-2-a", "q-3": "c-3-b"],
        isOnline: false
    )
    return QuizResultView(
        model: model,
        onContinue: {},
        onRetry: {}
    )
}

#Preview("Quiz — XXL text") {
    QuizView(
        bookId: "b-atomic-habits",
        chapterNumber: 1,
        repository: QuizPreviewData.passRepo,
        onContinue: {}
    )
    .dynamicTypeSize(.accessibility3)
}
#endif
