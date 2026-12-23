import DesignSystem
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

#Preview("Quiz — cards and submit area") {
    quizSurfaces
}

#Preview("Quiz — cards and submit area (dark)") {
    quizSurfaces
        .preferredColorScheme(.dark)
}

@MainActor
private var quizSurfaces: some View {
    let question = QuizPreviewData.session.questions[0]
    let result = QuizPreviewData.failedResult.questionResults[0]
    return VStack(spacing: .cfSpacing16) {
        QuizQuestionCard(
            index: 0, total: 3, question: question,
            selectedChoiceId: result.selectedChoiceId, questionResult: nil, onSelect: { _ in }
        )
        QuizQuestionCard(
            index: 0, total: 3, question: question,
            selectedChoiceId: result.selectedChoiceId, questionResult: result, onSelect: { _ in }
        )
        QuizSubmitArea {
            Button("Submit Quiz") {}
                .buttonStyle(QuizPrimaryButtonStyle())
                .disabled(true)
                .padding(.cfSpacing20)
        }
    }
    .background(QuizSurface.page)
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
