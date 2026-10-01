import SwiftUI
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
public struct ReflectionsView: View {

    @State private var model: ReflectionsModel
    @FocusState private var composeFocused: Bool

    public init(model: ReflectionsModel) {
        _model = State(initialValue: model)
    }

    public init(
        repository: any SocialRepository,
        bookId: String,
        chapterN: Int,
        examples: [ResolvedExample]
    ) {
        self.init(model: ReflectionsModel(
            repository: repository,
            bookId: bookId,
            chapterN: chapterN,
            examples: examples
        ))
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
                ReflectionRowView(row: row)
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
#endif
