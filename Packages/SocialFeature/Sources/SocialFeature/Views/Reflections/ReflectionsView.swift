import SwiftUI
import CoreKit
import DesignSystem
import Models

/// The chapter sheet's reflections part, for one `(bookId, chapterN)` (CL-114).
///
/// A part, not a screen: it draws no navigation chrome and no scroll view, so
/// the chapter sheet that hosts it owns both. It offers a composer only for an
/// example of the loaded chapter that carries an `exampleId`, and states for
/// every reflection only what the server confirmed (``ReflectionRowStatus``).
/// A history that cannot be read says so, with a retry, and is never drawn as
/// an empty list. Built by AppFeature's session composition from the session
/// scope's repository; it lays out without fixed widths (iPad).
///
/// A saved reflection offers AI feedback only with the account's OD-09
/// AI-processing consent (``ReflectionFeedbackModel``); without it no feedback
/// control is in the hierarchy at all (V2-14).
public struct ReflectionsView: View {

    @State private var model: ReflectionsModel
    /// `nil` when no feedback client was given: no feedback control is drawn.
    @State private var feedback: ReflectionFeedbackModel?
    @FocusState private var composeFocused: Bool

    public init(model: ReflectionsModel) {
        self.init(model: model, feedback: nil)
    }

    init(model: ReflectionsModel, feedback: ReflectionFeedbackModel?) {
        _model = State(initialValue: model)
        _feedback = State(initialValue: feedback)
    }

    /// - Parameter feedbackRepository: the reflection AI-feedback client. `nil`
    ///   (production) takes the one `repository` vends, the session scope's.
    public init(
        repository: any SocialRepository,
        bookId: String,
        chapterN: Int,
        examples: [ResolvedExample],
        feedbackRepository: (any ReflectionFeedbackRepository)? = nil
    ) {
        self.init(
            model: ReflectionsModel(
                repository: repository,
                bookId: bookId,
                chapterN: chapterN,
                examples: examples
            ),
            feedback: Self.feedbackModel(
                repository: repository,
                feedbackRepository: feedbackRepository,
                bookId: bookId,
                chapterN: chapterN
            )
        )
    }

    /// The feedback model the public init builds: over `feedbackRepository`
    /// when given, else the one `repository` vends; `nil` when neither has one.
    static func feedbackModel(
        repository: any SocialRepository,
        feedbackRepository: (any ReflectionFeedbackRepository)?,
        bookId: String,
        chapterN: Int,
        consent: AIProcessingConsent = AIProcessingConsent()
    ) -> ReflectionFeedbackModel? {
        (feedbackRepository ?? repository.reflectionFeedback).map {
            ReflectionFeedbackModel(repository: $0, bookId: bookId, chapterN: chapterN, consent: consent)
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing16) {
            header
            if let note = model.awardNote {
                Label(note, systemImage: "sparkles")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfAccent)
            }
            historyStatus
            if model.composableExamples.isEmpty {
                Text("This chapter has no examples to reflect on.")
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            ForEach(model.composableExamples) { example in
                exampleCard(example)
            }
            if !model.otherRows.isEmpty {
                otherSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.load() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text("Reflect")
                .font(.cf(.titleS))
                .foregroundStyle(Color.cfLabel)
                .accessibilityAddTraits(.isHeader)
            Text("Pick an example and write how it applies to you. Reflections are private to your account.")
                .font(.cf(.callout))
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - History status

    @ViewBuilder
    private var historyStatus: some View {
        switch model.historyPhase {
        case .idle, .loading:
            HStack(spacing: .cfSpacing8) {
                ProgressView()
                Text("Loading your reflections…")
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        case .failed:
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                Label(ReflectionsCopy.historyFailed, systemImage: "exclamationmark.triangle")
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfLabel)
                Text("Reflections you wrote on this device are still listed below.")
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") {
                    Task { await model.load() }
                }
                .font(.cf(.subhead))
                .frame(minHeight: 44)
            }
        case .loaded:
            EmptyView()
        }
    }

    // MARK: - Examples

    private func exampleCard(_ example: ReflectableExample) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                if let title = example.title {
                    Text(title)
                        .font(.cf(.headline))
                        .foregroundStyle(Color.cfLabel)
                }
                Text(example.scenario)
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .lineLimit(4)
            }
            ForEach(model.rows(for: example.id)) { row in
                VStack(alignment: .leading, spacing: .cfSpacing8) {
                    ReflectionRowView(row: row)
                    // Outside the row's combined accessibility element, so it
                    // stays its own control; absent without consent.
                    if let feedback, let target = feedback.target(for: row) {
                        ReflectionFeedbackSection(model: feedback, target: target)
                    }
                }
            }
            if model.composingExampleId == example.id {
                composer
            } else {
                Button {
                    if model.startComposing(exampleId: example.id) { composeFocused = true }
                } label: {
                    model.rows(for: example.id).isEmpty ? Text("Write a reflection") : Text("Write a new reflection")
                }
                .font(.cf(.subhead))
                .frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing16)
        .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius12))
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            TextEditor(text: $model.draftText)
                .font(.cf(.body))
                .foregroundStyle(Color.cfLabel)
                .frame(minHeight: 100)
                .scrollContentBackground(.hidden)
                .padding(.cfSpacing4)
                .background(Color.cfBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
                .focused($composeFocused)
                .accessibilityLabel("Your reflection")
            Text("At least 20 characters.")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
            if let issue = model.formIssue {
                Text(issue)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfStateDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.submitError {
                Text(error)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfStateDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel") { model.stopComposing() }
                    .frame(minHeight: 44)
                Spacer()
                Button {
                    composeFocused = false
                    Task { await model.submitReflection() }
                } label: {
                    if model.isSubmitting {
                        ProgressView()
                    } else {
                        Text("Save reflection")
                    }
                }
                .frame(minHeight: 44)
                .disabled(model.isSubmitting)
                .accessibilityLabel("Save reflection")
            }
            .font(.cf(.subhead))
        }
    }

    // MARK: - Other reflections

    private var otherSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text("Other reflections")
                .font(.cf(.headline))
                .foregroundStyle(Color.cfLabel)
            ForEach(model.otherRows) { row in
                ReflectionRowView(row: row)
            }
        }
    }
}

// MARK: - AI feedback

/// One saved reflection's AI feedback: the control, the arriving text, the
/// complete feedback, or what arrived marked incomplete with a reviewed reason.
///
/// Drawn only for a target ``ReflectionFeedbackModel/target(for:)`` named, so
/// never without consent. Every button is `.borderless`, so inside a List row
/// only the tapped one fires. Nothing here says the feedback was saved.
struct ReflectionFeedbackSection: View {

    let model: ReflectionFeedbackModel
    let target: ReflectionFeedbackTarget

    var body: some View {
        switch model.phase(for: target) {
        case .idle:
            requestButton
        case .streaming(let partial):
            arriving(partial)
        case .complete(let text):
            complete(text)
        case .incomplete(let partial, let error):
            incomplete(partial: partial, error: error)
        }
    }

    /// The control, which also says what tapping it sends. The sentence is drawn
    /// inside the control, whose own label replaces everything it draws, so
    /// VoiceOver reads the sentence once: as the hint.
    private var requestButton: some View {
        Button {
            model.request(target)
        } label: {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Label(ReflectionFeedbackCopy.request, systemImage: "sparkles")
                    .font(.cf(.subhead))
                Text(ReflectionFeedbackCopy.requestHint)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.borderless)
        .frame(minHeight: .cfIconLarge)
        .accessibilityLabel(ReflectionFeedbackCopy.requestAccessibility)
        .accessibilityHint(ReflectionFeedbackCopy.requestHint)
        .accessibilityIdentifier("reflection.feedback.request")
    }

    private func arriving(_ partial: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            HStack(spacing: .cfSpacing8) {
                ProgressView()
                Text(ReflectionFeedbackCopy.arriving)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            if !partial.isEmpty {
                Text(partial)
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ReflectionFeedbackCopy.arrivingAccessibility(partial))
        .accessibilityIdentifier("reflection.feedback.arriving")
        .cfAnnouncement(ReflectionFeedbackCopy.arriving)
    }

    private func complete(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Label(ReflectionFeedbackCopy.heading, systemImage: "sparkles")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfAccent)
            Text(text)
                .font(.cf(.callout))
                .foregroundStyle(Color.cfLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing12)
        .background(Color.cfBackground, in: RoundedRectangle(cornerRadius: CFCornerRadius.cover))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ReflectionFeedbackCopy.completeAccessibility(text))
        .accessibilityIdentifier("reflection.feedback.complete")
    }

    private func incomplete(partial: String, error: UserFacingError) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Label(
                    partial.isEmpty ? error.title : ReflectionFeedbackCopy.incomplete,
                    systemImage: "exclamationmark.triangle"
                )
                .font(.cf(.caption))
                .foregroundStyle(Color.cfStateWarning)
                if !partial.isEmpty {
                    Text(ReflectionFeedbackCopy.partialNote)
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                    Text(partial)
                        .font(.cf(.callout))
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(partial.isEmpty ? error.message : "\(error.title). \(error.message)")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ReflectionFeedbackCopy.incompleteAccessibility(partial: partial, error: error))
            .accessibilityIdentifier("reflection.feedback.incomplete")
            .cfAnnouncement(ReflectionFeedbackCopy.incompleteAccessibility(partial: partial, error: error), priority: .high)
            if model.canRequest(target) {
                Button(ReflectionFeedbackCopy.retry) {
                    model.request(target)
                }
                .buttonStyle(.borderless)
                .font(.cf(.subhead))
                .frame(minHeight: .cfIconLarge)
                .accessibilityHint(ReflectionFeedbackCopy.retryAccessibility)
                .accessibilityIdentifier("reflection.feedback.retry")
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Loaded") {
    ScrollView {
        ReflectionsView(
            repository: FakeSocialRepository.reflectionsPreview,
            bookId: "atomic-habits",
            chapterN: 3,
            examples: ResolvedExample.reflectionPreviews
        )
        .padding()
    }
}

#Preview("Loaded, dark, XXL type") {
    ScrollView {
        ReflectionsView(
            repository: FakeSocialRepository.reflectionsPreview,
            bookId: "atomic-habits",
            chapterN: 3,
            examples: ResolvedExample.reflectionPreviews
        )
        .padding()
    }
    .preferredColorScheme(.dark)
    .dynamicTypeSize(.accessibility3)
}

#Preview("History unavailable") {
    ScrollView {
        ReflectionsView(
            repository: FakeSocialRepository(error: .offline),
            bookId: "atomic-habits",
            chapterN: 3,
            examples: ResolvedExample.reflectionPreviews
        )
        .padding()
    }
}

/// The loaded preview part with AI feedback consented and `ex-cue-2`'s saved
/// reflection in `phase` (`nil`: the control, which plays a short stream).
@MainActor
private func feedbackPreview(_ phase: ReflectionFeedbackModel.Phase?) -> some View {
    let namespace = "preview-reflection-feedback"
    let consent = AIProcessingConsent(suiteName: "com.chapterflow.preview.reflection-feedback")
    consent.grant(forAccount: namespace)
    let feedback = ReflectionFeedbackModel(
        repository: FakeReflectionFeedbackRepository(consentNamespace: namespace, answers: [
            .init([
                .token("Pairing reading with coffee "),
                .complete("Pairing reading with coffee gives the new habit a cue you already trust."),
            ]),
        ]),
        bookId: "atomic-habits",
        chapterN: 3,
        consent: consent
    )
    if let phase {
        feedback.previewPhase(phase, for: ReflectionFeedbackTarget(
            exampleId: "ex-cue-2",
            text: "I want to try habit stacking: link my new reading habit to my morning coffee."
        ))
    }
    return ScrollView {
        ReflectionsView(
            model: ReflectionsModel(
                repository: FakeSocialRepository.reflectionsPreview,
                bookId: "atomic-habits",
                chapterN: 3,
                examples: ResolvedExample.reflectionPreviews
            ),
            feedback: feedback
        )
        .padding()
    }
}

#Preview("AI feedback: control (consented)") {
    feedbackPreview(nil)
}

#Preview("AI feedback: arriving") {
    feedbackPreview(.streaming(partial: "Pairing reading with coffee gives the new habit"))
}

#Preview("AI feedback: complete, dark, XXL type") {
    feedbackPreview(.complete(text: "Pairing reading with coffee gives the new habit a cue you already trust."))
        .preferredColorScheme(.dark)
        .dynamicTypeSize(.accessibility3)
}

#Preview("AI feedback: incomplete, retry") {
    feedbackPreview(.incomplete(
        partial: "Pairing reading with coffee gives the new habit",
        error: UserFacingError(category: .serviceUnavailable)
    ))
}

#Preview("AI feedback: daily limit, no retry") {
    feedbackPreview(.incomplete(partial: "", error: UserFacingError(category: .dailyLimitReached, recovery: .none)))
}
#endif
