import SwiftUI
import Models
import DesignSystem
import CoreKit
import Networking

// MARK: - ComposeScenarioView

/// Modal sheet for composing and submitting a new real-world application scenario.
///
/// The draft lives in ``ScenariosModel`` so it survives a dismissed sheet and a
/// failed send. Validation uses the route's bounds (``ScenarioBounds``, trimmed
/// UTF-16 lengths). The screen states, before anything is sent, that the text
/// is reviewed automatically by the AI provider and may be shown to other
/// readers. A send is never retried automatically; status and points are
/// server-authoritative.
///
/// Before the first send two gates must open (V2-15): the account agrees to the
/// shared AI-processing disclosure (``AIProcessingDisclosureView``; Not now
/// sends nothing), and the reader accepts the Code of Conduct, recorded by
/// `POST /book/me/terms` before the scenario POST.
public struct ComposeScenarioView: View {

    @Bindable private var model: ScenariosModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case title, scenario, whatToDo, whyItMatters
    }

    public init(model: ScenariosModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: .cfSpacing24) {
                    headerCard

                    scopePicker

                    composeFields

                    moderationDisclosure

                    submissionGateStep

                    if let err = model.submitError {
                        Text(err)
                            .font(.cfSubheadline)
                            .foregroundStyle(Color(red: 0.80, green: 0.25, blue: 0.20))
                            .padding(.horizontal, .cfSpacing16)
                            .padding(.vertical, .cfSpacing12)
                            .background(
                                Color(red: 0.80, green: 0.25, blue: 0.20).opacity(0.08),
                                in: RoundedRectangle(cornerRadius: .cfRadius8)
                            )
                    }

                    submitButton
                }
                .padding(.cfSpacing20)
            }
            .navigationTitle("Apply It")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityLabel("Cancel scenario composition")
                }
            }
            .sheet(isPresented: aiConsentPresented) {
                AIProcessingDisclosureView(
                    onAgree: { Task { await agreeToAIProcessing() } },
                    onNotNow: { model.declineAIProcessing() }
                )
            }
        }
    }

    /// The AI-processing disclosure is up exactly while the gate asks for it;
    /// any close other than Agree is Not now.
    private var aiConsentPresented: Binding<Bool> {
        Binding(
            get: { model.submissionGate == .needsAIConsent },
            set: { if !$0 { model.declineAIProcessing() } }
        )
    }

    // MARK: Header card

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Make it real", systemImage: "lightbulb.fill")
                .font(.cfBody.weight(.semibold))
                .foregroundStyle(Color.cfAccent)
            Text("Describe a specific situation from your own life where you can apply what you just learned. Great applications are concrete, personal, and actionable.")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.cfSpacing16)
        .background(Color.cfAccent.opacity(0.06), in: RoundedRectangle(cornerRadius: .cfRadius12))
    }

    // MARK: Disclosure, then the submission gates (V2-15: OD-09 AI consent, OD-20 Conduct)

    /// Who receives the text and what happens to it.
    static let moderationDisclosureText = String(localized: "Submitting sends your text to Anthropic, an AI company, for an automatic review. If it is approved, other readers of this book may see it.")

    private var moderationDisclosure: some View {
        Label {
            Text(Self.moderationDisclosureText)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "info.circle")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("scenario.compose.disclosure")
    }

    /// The Code of Conduct agreement line, its link resolved from ``ChapterFlowWebLinks``.
    static var conductAgreementText: AttributedString {
        ChapterFlowWebLinks.resolvingLegalLinks(in: AttributedString(localized: """
        Before your first scenario, read and agree to the [Code of Conduct](conduct).
        """))
    }

    /// The step a gate is waiting on, drawn above Submit. Nothing here sends a
    /// scenario: each control only answers its gate.
    @ViewBuilder
    private var submissionGateStep: some View {
        switch model.submissionGate {
        case .idle, .open, .needsAIConsent:
            EmptyView()
        case .accountUnavailable:
            // No namespace: consent cannot be recorded, so nothing is offered.
            let error = UserFacingError(category: .authentication, recovery: .none)
            CFInlineStateView(state: CFInlineState(kind: .error, title: error.title, message: error.message))
        case .checkingConduct, .recordingConduct:
            ProgressView()
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Checking your Code of Conduct agreement")
        case .needsConduct:
            conductStep
        case .conductFailed(let error):
            CFInlineStateView(
                state: CFInlineState(
                    kind: error.category == .connection ? .offline : .error,
                    title: error.title,
                    message: error.message
                ),
                retryAction: CFInlineRetryAction("Try Again") {
                    Task { await retryGate() }
                }
            )
        }
    }

    private var conductStep: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Label("Code of Conduct", systemImage: "shield.checkered")
                .font(.cf(.headline))
                .foregroundStyle(Color.cfLabel)
            Text(Self.conductAgreementText)
                .font(.cf(.subhead))
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: .cfSpacing12) {
                Button("Not now") { model.declineConduct() }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                Button {
                    Task { await agreeToConduct() }
                } label: {
                    Text("I Agree").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
                .accessibilityIdentifier("scenario.compose.conduct-agree")
                .accessibilityHint("Records that you accept the Code of Conduct, then submits")
            }
        }
        .padding(.cfSpacing16)
        .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scenario.compose.conduct")
    }

    // MARK: Scope picker

    private var scopePicker: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            fieldLabel("Context")
            Picker("Scope", selection: $model.selectedScope) {
                Text("Work").tag(ScenarioScope.work)
                Text("School").tag(ScenarioScope.school)
                Text("Personal").tag(ScenarioScope.personal)
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: Compose fields

    private struct FieldConfig {
        let label: String
        let placeholder: String
        let bounds: ClosedRange<Int>
        let focusField: Field
        let minHeight: CGFloat
    }

    private var composeFields: some View {
        VStack(alignment: .leading, spacing: .cfSpacing20) {
            fieldBlock(FieldConfig(
                label: "Headline",
                placeholder: "A short, memorable title for your scenario",
                bounds: ScenarioBounds.title,
                focusField: .title,
                minHeight: 44
            ), text: $model.title)

            fieldBlock(FieldConfig(
                label: "The Scenario",
                placeholder: "Describe a specific situation where you'll apply this…",
                bounds: ScenarioBounds.scenario,
                focusField: .scenario,
                minHeight: 100
            ), text: $model.scenario)

            fieldBlock(FieldConfig(
                label: "What To Do",
                placeholder: "Concretely, what action will you take?",
                bounds: ScenarioBounds.whatToDo,
                focusField: .whatToDo,
                minHeight: 80
            ), text: $model.whatToDo)

            fieldBlock(FieldConfig(
                label: "Why It Matters",
                placeholder: "Why does this application matter to you?",
                bounds: ScenarioBounds.whyItMatters,
                focusField: .whyItMatters,
                minHeight: 80
            ), text: $model.whyItMatters)
        }
    }

    @ViewBuilder
    private func fieldBlock(_ config: FieldConfig, text: Binding<String>) -> some View {
        let count = ScenarioBounds.serverLength(text.wrappedValue)
        let isOver = count > config.bounds.upperBound
        VStack(alignment: .leading, spacing: .cfSpacing6) {
            fieldLabel(config.label)

            ZStack(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(config.placeholder)
                        .font(.cfBody)
                        .foregroundStyle(Color.cfTertiaryLabel)
                        .padding(.top, 8)
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                }
                TextEditor(text: text)
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                    .focused($focusedField, equals: config.focusField)
                    .frame(minHeight: config.minHeight)
                    .scrollContentBackground(.hidden)
            }
            .padding(.cfSpacing12)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius10))
            .overlay(
                RoundedRectangle(cornerRadius: .cfRadius10)
                    .stroke(
                        isOver
                            ? Color(red: 0.80, green: 0.25, blue: 0.20).opacity(0.5)
                            : Color.cfSeparator.opacity(0.3),
                        lineWidth: 1
                    )
            )

            HStack {
                if isOver {
                    Text("Over limit")
                        .font(.cfCaption2)
                        .foregroundStyle(Color(red: 0.80, green: 0.25, blue: 0.20))
                } else if count < config.bounds.lowerBound {
                    Text("At least \(config.bounds.lowerBound) characters")
                        .font(.cfCaption2)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
                Spacer()
                Text("\(count) / \(config.bounds.upperBound)")
                    .font(.cfCaption2)
                    .foregroundStyle(isOver
                        ? Color(red: 0.80, green: 0.25, blue: 0.20)
                        : Color.cfTertiaryLabel
                    )
            }
        }
    }

    // MARK: Submit button

    private var submitButton: some View {
        let isSubmitting = model.isSubmitting
        let canSubmit = model.isFormValid && !isSubmitting
        return Button {
            Task { await submit() }
        } label: {
            HStack {
                if isSubmitting {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .padding(.trailing, .cfSpacing4)
                }
                Text(isSubmitting ? "Submitting…" : "Submit Scenario")
                    .font(.cfBody.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing16)
            .background(
                canSubmit ? Color.cfAccent : Color.cfSecondaryFill,
                in: RoundedRectangle(cornerRadius: .cfRadius12)
            )
            .foregroundStyle(canSubmit ? Color.white : Color.cfTertiaryLabel)
        }
        .disabled(!canSubmit)
        .accessibilityLabel("Submit scenario")
        .accessibilityHint(model.isFormValid ? "Double-tap to submit" : "Complete all fields to enable")
    }

    // MARK: Submit action

    private func submit() async {
        await model.submitScenario()
        dismissIfAccepted()
    }

    private func agreeToAIProcessing() async {
        await model.agreeToAIProcessing()
        dismissIfAccepted()
    }

    private func agreeToConduct() async {
        await model.agreeToConduct()
        dismissIfAccepted()
    }

    private func retryGate() async {
        await model.retrySubmissionGate()
        dismissIfAccepted()
    }

    private func dismissIfAccepted() {
        switch model.submitState {
        case .accepted, .acceptedDetailsUnavailable:
            // Recorded by the server; the hub shows its status.
            dismiss()
        case .idle, .submitting, .mayHaveBeenSubmitted, .refused, .failed:
            // The draft stays in the form with the message above.
            break
        }
    }

    // MARK: Helpers

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.cfCaption.weight(.semibold))
            .foregroundStyle(Color.cfAccent)
            .textCase(.uppercase)
            .tracking(0.5)
    }
}

// MARK: - Private CGFloat tokens

private extension CGFloat {
    static let cfSpacing6: CGFloat = 6
    static let cfSpacing20: CGFloat = 20
    static let cfRadius10: CGFloat = 10
}
