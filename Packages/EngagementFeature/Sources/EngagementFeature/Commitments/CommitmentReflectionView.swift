import SwiftUI
import DesignSystem
import Models
import Networking
import CoreKit

// MARK: - CommitmentReflectionView

/// Full-screen sheet shown at follow-up time — prompts the user to reflect on
/// their commitment (10–1000 characters) and select an outcome (helped / partly
/// / didn't help), or to skip it.
///
/// "Submit" sends `{action:"complete", followThroughReflection, outcome}` and
/// "Skip" sends `{action:"skip"}`; the status shown afterwards is the server's.
/// Offline, nothing is saved and the reflection stays in the editor. A follow-up
/// the server saved without adding its Insight Points stays open saying so,
/// with Submit and Skip disabled and a Done button (V8-05).
public struct CommitmentReflectionView: View {

    let commitment: Commitment
    private let model: CommitmentsModel

    @Environment(\.dismiss) private var dismiss

    @State private var selectedOutcome: CommitmentOutcome?
    @State private var reflectionText: String = ""
    @State private var errorMessage: String?
    @State private var isSubmitting: Bool = false
    /// The server saved the follow-up but its Insight Points were not added (V8-05).
    @State private var isSavedWithoutPoints: Bool = false

    private var canSubmit: Bool {
        selectedOutcome != nil && CommitmentReflection(reflectionText).check == .ok
    }

    public init(commitment: Commitment, model: CommitmentsModel) {
        self.commitment = commitment
        self.model = model
    }

    /// The sheet as it stands after `result` (previews and tests).
    init(commitment: Commitment, model: CommitmentsModel, showing result: CommitmentWriteResult) {
        self.init(commitment: commitment, model: model)
        switch Self.outcome(for: result) {
        case .close:
            break
        case .savedWithoutPoints:
            _isSavedWithoutPoints = State(initialValue: true)
        case .message(let text):
            _errorMessage = State(initialValue: text)
        }
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    commitmentCard
                    outcomeSection
                    reflectionSection
                    if isSavedWithoutPoints {
                        savedWithoutPointsSection
                    } else if let errorMessage {
                        Text(errorMessage)
                            .font(.cfFootnote)
                            .foregroundStyle(Color.red)
                            .multilineTextAlignment(.center)
                    }
                    submitButton
                    Button("Skip this commitment") { Task { await submit(action: .skip) } }
                        .buttonStyle(.bordered)
                        .disabled(isSubmitting || isSavedWithoutPoints)
                        .accessibilityHint("Closes this commitment without a reflection")
                }
                .padding(.cfSpacing16)
            }
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .navigationTitle("Commitment check-in")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Saved already: nothing is left to do later; Done closes it.
                    if !isSavedWithoutPoints {
                        Button("Later") { dismiss() }
                            .accessibilityLabel("Dismiss and reflect later")
                    }
                }
            }
        }
    }

    // MARK: - Commitment recap card

    private var commitmentCard: some View {
        CFCard {
            VStack(alignment: .leading, spacing: .cfSpacing12) {
                HStack {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(Color.cfAccent)
                        .accessibilityHidden(true)
                    Text("Your commitment")
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                }
                Divider()
                labeledRow(label: "PLAN", value: commitment.plan)
            }
            .padding(.cfSpacing4)
        }
    }

    private func labeledRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing2) {
            Text(label)
                .font(.cfCaption2)
                .foregroundStyle(Color.cfAccent)
                .tracking(1.2)
            Text(value)
                .font(.cfBody)
                .foregroundStyle(Color.cfLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Outcome picker

    private var outcomeSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Text("How did it go?")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)

            VStack(spacing: .cfSpacing8) {
                ForEach([CommitmentOutcome.helped, .partly, .didnt], id: \.rawValue) { outcome in
                    OutcomeButton(
                        outcome: outcome,
                        isSelected: selectedOutcome == outcome,
                        onTap: { selectedOutcome = outcome }
                    )
                }
            }
        }
    }

    // MARK: - Reflection text

    private var reflectionSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text("Reflect")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
            Text("What did you notice? What would you adjust?")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)

            TextEditor(text: $reflectionText)
                .frame(minHeight: 100)
                .padding(.cfSpacing8)
                .background(Color.cfSecondaryBackground)
                .clipShape(RoundedRectangle(cornerRadius: .cfRadius12))
                .font(.cfBody)
                .accessibilityLabel("Reflection text")
            reflectionCount
        }
    }

    @ViewBuilder
    private var reflectionCount: some View {
        let count = reflectionText.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
        switch CommitmentReflection(reflectionText).check {
        case .tooLong:
            Text("Too long: \(count) of \(CommitmentReflection.bounds.upperBound) characters. Shorten it to submit.")
                .font(.cfCaption)
                .foregroundStyle(Color.red)
        case .ok, .tooShort:
            Text("\(count) of \(CommitmentReflection.bounds.upperBound) characters (at least \(CommitmentReflection.bounds.lowerBound))")
                .font(.cfCaption)
                .foregroundStyle(Color.cfTertiaryLabel)
        }
    }

    // MARK: - Submit button

    private var submitButton: some View {
        Button {
            Task { await submit(action: .complete) }
        } label: {
            if isSubmitting {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
            } else {
                Text("Submit reflection")
                    .font(.cfHeadline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSubmit || isSubmitting || isSavedWithoutPoints)
        .accessibilityLabel("Submit reflection and outcome")
    }

    // MARK: - Saved without points (V8-05)

    /// The server saved the follow-up but could not add its Insight Points
    /// (503 `points_award_contended` after the write, then a fresh read that
    /// lists it completed). Said in place; Done closes the sheet.
    private var savedWithoutPointsSection: some View {
        VStack(spacing: .cfSpacing12) {
            HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityHidden(true)
                Text("Follow-up saved. We couldn't add your Insight Points this time.")
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("commitment.reflection.savedWithoutPoints")
            Button {
                dismiss()
            } label: {
                Text("Done")
                    .font(.cf(.headline))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("commitment.reflection.done")
        }
    }

    // MARK: - Submit

    private func submit(action: CommitmentFollowUpAction) async {
        if action == .complete, selectedOutcome == nil { return }
        isSubmitting = true
        errorMessage = nil
        let result = await model.followUp(
            commitmentId: commitment.id,
            action: action,
            reflection: action == .complete ? reflectionText : nil,
            outcome: action == .complete ? selectedOutcome : nil
        )
        isSubmitting = false
        switch Self.outcome(for: result) {
        case .close:
            dismiss()
        case .savedWithoutPoints:
            isSavedWithoutPoints = true
        case .message(let text):
            errorMessage = text
        }
    }

    // MARK: - Result

    /// What the sheet does with a follow-up's result.
    enum Outcome: Equatable {
        /// Saved: the sheet closes and the server's re-read list shows it.
        case close
        /// Saved, points not added: said in place, Submit and Skip disabled (V8-05).
        case savedWithoutPoints
        /// Stays open with this line; the reflection stays in the editor.
        case message(String)
    }

    /// Every result named. "Not saved" only where the app knows it was not:
    /// offline, a refusal, a failure, or a fresh read that still lists it active.
    static func outcome(for result: CommitmentWriteResult) -> Outcome {
        switch result {
        case .saved, .savedDetailsUnreadable:
            // Saved either way: the server's list is re-read and shows it (V2-10).
            return .close
        case .savedPointsNotAdded:
            return .savedWithoutPoints
        case .followUpUnconfirmed:
            return .message(String(
                localized: "We couldn't confirm your follow-up was saved. Refresh your commitments before trying again."
            ))
        case .notSavedOffline:
            return .message("Not saved — you're offline. Your reflection is kept; try again when you're connected.")
        case .refused(let refusal):
            return .message(refusal.message)
        case .failed(let message):
            return .message("Not saved. \(message)")
        }
    }
}

// MARK: - OutcomeButton

private struct OutcomeButton: View {

    let outcome: CommitmentOutcome
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: .cfSpacing12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(isSelected ? .white : tintColor)
                    .frame(width: .cfIconSmall)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: .cfSpacing2) {
                    Text(title)
                        .font(.cfSubheadline)
                        .foregroundStyle(isSelected ? .white : Color.cfLabel)
                    Text(subtitle)
                        .font(.cfFootnote)
                        .foregroundStyle(isSelected ? .white.opacity(0.8) : Color.cfSecondaryLabel)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.white)
                        .accessibilityHidden(true)
                }
            }
            .padding(.cfSpacing16)
            .background(isSelected ? tintColor : Color.cfSecondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) — \(subtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var icon: String {
        switch outcome {
        case .helped:  return "hand.thumbsup.fill"
        case .partly:  return "hand.thumbsup"
        case .didnt:   return "hand.thumbsdown"
        case .unknown: return "questionmark"
        }
    }

    private var title: String {
        switch outcome {
        case .helped:  return "It helped"
        case .partly:  return "Partly helped"
        case .didnt:   return "Didn't help"
        case .unknown: return "Unknown"
        }
    }

    private var subtitle: String {
        switch outcome {
        case .helped:  return "I applied it and it made a difference"
        case .partly:  return "I tried it but with mixed results"
        case .didnt:   return "It didn't fit or I couldn't apply it"
        case .unknown: return "Unknown outcome"
        }
    }

    private var tintColor: Color {
        switch outcome {
        case .helped:  return .green
        case .partly:  return .orange
        case .didnt:   return .red
        case .unknown: return Color.cfSecondaryLabel
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Reflection — light") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview
    )
}

#Preview("Reflection — dark") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview
    )
    .preferredColorScheme(.dark)
}

#Preview("Reflection — saved, points not added") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview,
        showing: .savedPointsNotAdded(Commitment.previewDone)
    )
}

#Preview("Reflection — follow-up unconfirmed") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview,
        showing: .followUpUnconfirmed
    )
}

#Preview("Reflection — XXL") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview
    )
    .dynamicTypeSize(.accessibility2)
}
#endif
