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
/// Offline, nothing is saved and the reflection stays in the editor.
public struct CommitmentReflectionView: View {

    let commitment: Commitment
    private let model: CommitmentsModel

    @Environment(\.dismiss) private var dismiss

    @State private var selectedOutcome: CommitmentOutcome?
    @State private var reflectionText: String = ""
    @State private var errorMessage: String?
    @State private var isSubmitting: Bool = false

    private var canSubmit: Bool {
        selectedOutcome != nil && CommitmentReflection(reflectionText).check == .ok
    }

    public init(commitment: Commitment, model: CommitmentsModel) {
        self.commitment = commitment
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    commitmentCard
                    outcomeSection
                    reflectionSection
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.cfFootnote)
                            .foregroundStyle(Color.red)
                            .multilineTextAlignment(.center)
                    }
                    submitButton
                    Button("Skip this commitment") { Task { await submit(action: .skip) } }
                        .buttonStyle(.bordered)
                        .disabled(isSubmitting)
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
                    Button("Later") { dismiss() }
                        .accessibilityLabel("Dismiss and reflect later")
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
        .disabled(!canSubmit || isSubmitting)
        .accessibilityLabel("Submit reflection and outcome")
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
        switch result {
        case .saved, .savedDetailsUnreadable:
            // Saved either way: the server's list is re-read and shows it (V2-10).
            dismiss()
        case .notSavedOffline:
            errorMessage = "Not saved — you're offline. Your reflection is kept; try again when you're connected."
        case .refused(let refusal):
            errorMessage = refusal.message
        case .failed(let message):
            errorMessage = "Not saved. \(message)"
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

#Preview("Reflection — XXL") {
    CommitmentReflectionView(
        commitment: Commitment.preview,
        model: CommitmentsModel.preview
    )
    .dynamicTypeSize(.accessibility2)
}
#endif
