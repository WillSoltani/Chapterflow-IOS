import SwiftUI
import DesignSystem
import Models
import Networking
import CoreKit

// MARK: - CreateCommitmentView

/// Modal sheet for composing a new if-then implementation commitment for one
/// chapter.
///
/// The user writes the trigger and the action and picks a 3- or 7-day
/// follow-up. The two parts become one `ifThenPlan` by ``CommitmentPlan``'s
/// single rule, shown before saving with the server's character count; a plan
/// over 500 characters is refused here, never cut. On success the sheet
/// dismisses; offline, nothing is saved and the draft stays in the form.
public struct CreateCommitmentView: View {

    private let model: CommitmentsModel
    private let context: CommitmentsView.CreateContext

    @Environment(\.dismiss) private var dismiss

    @State private var draft: CommitmentDraft
    @State private var errorMessage: String?
    @State private var isSaving: Bool = false

    private var canSave: Bool { draft.isSendable && !isSaving }

    public init(model: CommitmentsModel, context: CommitmentsView.CreateContext) {
        self.model = model
        self.context = context
        self._draft = State(initialValue: CommitmentDraft(bookId: context.bookId, chapterNumber: context.chapterNumber))
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    headerCard
                }
                .listRowBackground(Color.clear)
                .listRowInsets(.init())

                Section("If this happens…") {
                    TextField("e.g. I sit down to plan my week", text: $draft.trigger, axis: .vertical)
                        .lineLimit(3, reservesSpace: true)
                        .font(.cfBody)
                        .accessibilityLabel("Trigger situation — if this happens")
                }

                Section("Then I will…") {
                    TextField("e.g. identify the one most important task first", text: $draft.action, axis: .vertical)
                        .lineLimit(3, reservesSpace: true)
                        .font(.cfBody)
                        .accessibilityLabel("Intended action — then I will")
                }

                Section("Saved as") {
                    planPreview
                }

                Section("Follow-up reminder") {
                    Picker("Check in after", selection: $draft.followUpDays) {
                        Text("3 days").tag(3)
                        Text("7 days").tag(7)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Follow-up reminder interval")

                    followUpDatePreview
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.cfFootnote)
                            .foregroundStyle(Color.red)
                            .accessibilityIdentifier("commitment.create.error")
                    }
                }
            }
            .navigationTitle("New commitment")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityLabel("Cancel creating commitment")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(!canSave)
                            .accessibilityLabel("Save commitment")
                    }
                }
            }
        }
    }

    // MARK: - Plan preview

    @ViewBuilder
    private var planPreview: some View {
        let plan = draft.plan
        let count = plan.text.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text(plan.text)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
            switch plan.check {
            case .ok:
                Text("\(count) of \(CommitmentPlan.bounds.upperBound) characters")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            case .tooShort:
                Text("Write a little more: at least \(CommitmentPlan.bounds.lowerBound) characters.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            case .tooLong:
                Text("Too long: \(count) of \(CommitmentPlan.bounds.upperBound) characters. Shorten it to save.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.red)
            }
        }
    }

    // MARK: - Sub-views

    private var headerCard: some View {
        CFCard {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                HStack(spacing: .cfSpacing12) {
                    Image(systemName: "bolt.fill")
                        .font(.title2)
                        .foregroundStyle(Color.cfAccent)
                        .accessibilityHidden(true)
                    Text("Implementation intention")
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                }
                Text("Planning when, where and how you'll act makes it easier to follow through.")
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
            .padding(.cfSpacing4)
        }
        .padding(.cfSpacing16)
    }

    private var followUpDatePreview: some View {
        let followUp = Calendar.current.date(byAdding: .day, value: draft.followUpDays, to: Date()) ?? Date()
        let formatted = followUp.formatted(date: .long, time: .omitted)
        return HStack {
            Image(systemName: "bell")
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)
            Text("Reminder on \(formatted)")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    // MARK: - Save

    private func save() async {
        isSaving = true
        errorMessage = nil
        let result = await model.create(draft)
        isSaving = false
        switch result {
        case .saved, .savedDetailsUnreadable, .savedPointsNotAdded, .followUpUnconfirmed:
            // Saved either way: the server's list is re-read and shows it (V2-10).
            // The last two come only from a follow-up (V8-05), never from a create.
            dismiss()
        case .notSavedOffline:
            errorMessage = String(localized: "Not saved — you're offline. Your draft is kept; try again when you're connected.")
        case .refused(let refusal):
            errorMessage = refusal.message
        case .failed(let message):
            errorMessage = String(localized: "Not saved. \(message)")
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Create sheet — light") {
    CreateCommitmentView(
        model: CommitmentsModel.preview,
        context: CommitmentsView.CreateContext(bookId: "atomic-habits", chapterNumber: 4)
    )
}

#Preview("Create sheet — dark") {
    CreateCommitmentView(
        model: CommitmentsModel.preview,
        context: CommitmentsView.CreateContext(bookId: "atomic-habits", chapterNumber: 4)
    )
    .preferredColorScheme(.dark)
}

#Preview("Create sheet — XXL") {
    CreateCommitmentView(
        model: CommitmentsModel.preview,
        context: CommitmentsView.CreateContext(bookId: "atomic-habits", chapterNumber: 4)
    )
    .dynamicTypeSize(.accessibility2)
}
#endif
