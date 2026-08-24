import SwiftUI
import DesignSystem
import CoreKit

/// Lets a user preview and claim a gift code.
///
/// Two entry points:
/// 1. Deep link — `initialCode` is pre-filled; the preview loads automatically.
/// 2. Manual entry — user types/pastes the code, then taps "Preview Gift".
///
/// After a successful claim the caller is responsible for re-fetching entitlements;
/// this view never grants Pro client-side.
public struct GiftClaimView: View {

    @State private var model: GiftModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var fieldFocused: Bool

    private let onClaimed: (() -> Void)?

    /// - Parameters:
    ///   - code: Pre-fill the code field (e.g. from a deep link). When non-nil,
    ///     the preview is triggered automatically on appear.
    ///   - repository: The social data layer.
    ///   - onClaimed: Called after a successful claim so the parent can
    ///     trigger an entitlement refresh.
    public init(
        code: String? = nil,
        repository: any SocialRepository,
        onClaimed: (() -> Void)? = nil
    ) {
        _model = State(initialValue: GiftModel(repository: repository, initialCode: code))
        self.onClaimed = onClaimed
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationTitle("Redeem Gift")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    closeButton
                    safetyMenu
                }
        }
        .task {
            // Auto-preview when launched from a deep link with a code.
            if !model.codeInput.isEmpty {
                await model.previewGift(code: model.codeInput)
            } else {
                await model.refreshSafetyState()
            }
        }
        // The drain that settles a report runs outside this sheet and finishes
        // without telling it, so coming back to the foreground is the moment to
        // ask again — and a block placed on another screen has to take effect
        // here too.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await model.refreshSafetyState() }
        }
        .sheet(isPresented: $model.isPresentingReport) {
            ReportView(
                displayName: model.senderDisplayNameOnScreen,
                errorMessage: model.safetyError,
                onSubmit: { reason, details in
                    await model.reportGift(reason: reason, details: details)
                },
                onCancel: { model.isPresentingReport = false; model.dismissSafetyError() }
            )
        }
        // The block sheet is what answers for a failed block: it stays open and
        // says so. Nothing else on this screen renders `safetyError`.
        .sheet(isPresented: $model.isPresentingBlock) {
            BlockConfirmationView(
                displayName: model.senderDisplayNameOnScreen,
                errorMessage: model.safetyError,
                isLoading: model.isSubmittingBlock,
                onBlock: { Task { await model.blockSender() } },
                onCancel: { model.isPresentingBlock = false; model.dismissSafetyError() }
            )
        }
    }

    // MARK: - State routing

    @ViewBuilder
    private var content: some View {
        switch model.claimPhase {
        case .idle:
            entryView
        case .loadingPreview:
            loadingView("Loading gift…")
        case .preview(let gift):
            previewView(gift)
        case .claiming:
            loadingView("Claiming gift…")
        case .claimed(let result):
            claimedView(result)
        case .error(let message):
            errorView(message)
        }
    }

    // MARK: - Entry (manual code input)

    private var entryView: some View {
        ScrollView {
            VStack(spacing: .cfSpacing32) {
                VStack(spacing: .cfSpacing12) {
                    ZStack {
                        Circle()
                            .fill(Color.cfAccent.opacity(0.12))
                            .frame(width: 80, height: 80)
                        Text("🎁")
                            .font(.system(size: 40))
                    }
                    .accessibilityHidden(true)

                    Text("You Have a Gift!")
                        .font(.cfTitle2)
                        .foregroundStyle(Color.cfLabel)

                    Text("Enter the gift code you received to preview and claim your Pro access.")
                        .font(.cfBody)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .multilineTextAlignment(.center)
                }

                codeEntryField

                Button {
                    Task { await model.previewGift(code: model.codeInput) }
                } label: {
                    Text("Preview Gift")
                        .font(.cfHeadline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, .cfSpacing12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cfAccent)
                .disabled(model.codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Preview the gift with the entered code")
            }
            .padding(.horizontal, .cfSpacing24)
            .padding(.vertical, .cfSpacing32)
        }
        .background(Color.cfGroupedBackground)
    }

    private var codeEntryField: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text("Gift Code")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)

            TextField("e.g. GIFT1234", text: $model.codeInput)
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .textFieldStyle(.plain)
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                .submitLabel(.search)
                #endif
                .autocorrectionDisabled()
                .focused($fieldFocused)
                .onSubmit {
                    Task { await model.previewGift(code: model.codeInput) }
                }
                .padding(.vertical, .cfSpacing12)
                .padding(.horizontal, .cfSpacing16)
                .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius12))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius12)
                        .strokeBorder(
                            fieldFocused ? Color.cfAccent : Color.cfSeparator,
                            lineWidth: fieldFocused ? 2 : 1
                        )
                )
                .accessibilityLabel("Gift code input field")
        }
    }

    // MARK: - Loading

    private func loadingView(_ label: String) -> some View {
        VStack(spacing: .cfSpacing16) {
            ProgressView()
                .scaleEffect(1.4)
            Text(label)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfGroupedBackground)
        .accessibilityLabel(label)
    }

    // MARK: - Preview (confirm before claiming)

    private func previewView(_ gift: Gift) -> some View {
        ScrollView {
            VStack(spacing: .cfSpacing32) {
                VStack(spacing: .cfSpacing12) {
                    ZStack {
                        Circle()
                            .fill(Color.cfAccent.opacity(0.12))
                            .frame(width: 80, height: 80)
                        Text("🎁")
                            .font(.system(size: 40))
                    }
                    .accessibilityHidden(true)

                    Text("You've Got a Gift!")
                        .font(.cfTitle2)
                        .foregroundStyle(Color.cfLabel)

                    senderSection
                }

                if Self.showsReportBanner(model.lastReportState) {
                    SafetyDeliveryBanner(
                        state: model.lastReportState,
                        subject: "Report",
                        onRetry: { Task { await model.retryLastReport() } }
                    )
                }

                giftPreviewCard(gift)

                // Expiry warning
                if let expiresAt = gift.expiresAt {
                    HStack(spacing: .cfSpacing8) {
                        Image(systemName: "clock")
                            .font(.cfCaption)
                        Text("Expires \(expiresAt)")
                            .font(.cfCaption)
                    }
                    .foregroundStyle(Color.cfSecondaryLabel)
                }

                VStack(spacing: .cfSpacing12) {
                    Button {
                        Task {
                            await model.claimGift(code: gift.code)
                        }
                    } label: {
                        Text("Claim Gift")
                            .font(.cfHeadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, .cfSpacing12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cfAccent)
                    .accessibilityLabel("Claim this gift and activate Pro access")

                    Button("Enter a different code") {
                        model.resetClaim()
                    }
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityLabel("Cancel and enter a different gift code")
                }
            }
            .padding(.horizontal, .cfSpacing24)
            .padding(.vertical, .cfSpacing32)
        }
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Who it is from

    /// What the preview says about the sender, and why it may say no name.
    ///
    /// A static function so the rule can be asserted without a rendered
    /// hierarchy: the name of somebody the user blocked must not reach the
    /// screen, and a test that read only the model would pass over a view that
    /// still printed it.
    static func senderLine(for attribution: GiftSenderAttribution) -> String {
        if let name = attribution.renderableDisplayName { return "From \(name)" }
        return attribution.isBlocked ? "From someone you blocked" : "From a ChapterFlow reader"
    }

    /// The sentence under it, when the screen owes the user an explanation for
    /// a name it did not print. `nil` when there is nothing to explain.
    static func senderNote(for attribution: GiftSenderAttribution) -> String? {
        switch attribution {
        case .identified:
            return nil
        case .blocked:
            return "Their name is hidden because you blocked them. "
                + "You can unblock them in Settings › Blocked People."
        case .unattributed:
            // Says what is true of this device, not of the company: the server
            // knows who sent it and declines to say, so no name is shown here.
            return "Gift codes don't identify their sender, so no name is shown here."
        }
    }

    /// Whether the report banner is on screen for a given delivery state.
    /// A function of the state so the rule is checkable without rendering.
    static func showsReportBanner(_ state: SafetyDeliveryState) -> Bool {
        state != .unknown
    }

    private var senderSection: some View {
        VStack(spacing: .cfSpacing4) {
            Text(Self.senderLine(for: model.senderAttribution))
                .font(.cf(.body))
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)

            if let note = Self.senderNote(for: model.senderAttribution) {
                Text(note)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .multilineTextAlignment(.center)
            }
        }
        // The same two affordances the pairs list carries, on the surface that
        // renders this person's content: a context menu for discovery and touch,
        // and the VoiceOver actions that reach them without one.
        //
        // The labels are the SAFE-02 sibling's verbatim — "Block" / "Unblock" /
        // "Report", the same keys `SafetyMenuButton` and the pairs list ship.
        // Divergence would cost twice: a second vocabulary for one action, and a
        // literal in no committed catalog (`LocalizationGuardTests` R1), which is
        // what a surface-specific "Report this gift" was.
        .contextMenu { safetyMenuItems }
        .accessibilityActions {
            if model.canBlockSender {
                Button("Block") { model.isPresentingBlock = true }
            }
            if model.isSenderBlocked {
                Button("Unblock") { Task { await model.unblockSender() } }
            }
            Button("Report") { model.isPresentingReport = true }
        }
    }

    @ViewBuilder
    private var safetyMenuItems: some View {
        if model.isSenderBlocked {
            Button {
                Task { await model.unblockSender() }
            } label: {
                Label("Unblock", systemImage: "person.badge.plus")
            }
        } else if model.canBlockSender {
            Button(role: .destructive) {
                model.isPresentingBlock = true
            } label: {
                Label("Block", systemImage: "hand.raised")
            }
        }
        Button(role: .destructive) {
            model.isPresentingReport = true
        } label: {
            Label("Report", systemImage: "flag")
        }
    }

    private func giftPreviewCard(_ gift: Gift) -> some View {
        VStack(spacing: .cfSpacing16) {
            HStack {
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(gift.giftTypeLabel)
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                    Text("Full Pro access")
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                Spacer()
                Image(systemName: "crown.fill")
                    .font(.title2)
                    .foregroundStyle(Color.cfAccent)
            }

            Divider()

            Text(gift.code)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .foregroundStyle(Color.cfTertiaryLabel)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityLabel("Gift code: \(gift.code)")
        }
        .padding(.cfSpacing16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
    }

    // MARK: - Claimed (success)

    private func claimedView(_ result: GiftClaimResult) -> some View {
        VStack(spacing: .cfSpacing32) {
            Spacer()

            VStack(spacing: .cfSpacing16) {
                ZStack {
                    Circle()
                        .fill(Color.cfAccent.opacity(0.12))
                        .frame(width: 96, height: 96)
                    Image(systemName: "crown.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.cfAccent)
                }

                Text("You're Pro!")
                    .font(.cfLargeTitle)
                    .foregroundStyle(Color.cfLabel)

                if let message = result.message {
                    Text(message)
                        .font(.cfBody)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .multilineTextAlignment(.center)
                } else {
                    Text("Your \(result.gift.giftTypeLabel) has been activated. Enjoy full Pro access!")
                        .font(.cfBody)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .multilineTextAlignment(.center)
                }

                Text("Entitlement updates on next launch or account refresh.")
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            Button("Done") {
                onClaimed?()
                dismiss()
            }
            .font(.cfHeadline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing12)
            .buttonStyle(.borderedProminent)
            .tint(.cfAccent)
            .accessibilityLabel("Dismiss and return to the app")
            .padding(.horizontal, .cfSpacing24)
            .padding(.bottom, .cfSpacing32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Error

    private func errorView(_ message: String) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.cfLargeTitle)
                .foregroundStyle(Color.cfSecondaryLabel)

            Text(message)
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
                .padding(.horizontal, .cfSpacing8)

            Button("Try Again") {
                model.resetClaim()
            }
            .buttonStyle(.borderedProminent)
            .tint(.cfAccent)
            .accessibilityLabel("Try entering the gift code again")
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Toolbar

    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }
                .accessibilityLabel("Close gift redemption sheet")
        }
    }

    /// The remedy this surface owes for rendering a stranger's content, in the
    /// place every other full screen in the package puts it.
    @ToolbarContentBuilder
    private var safetyMenu: some ToolbarContent {
        if model.showsSafetyMenu {
            ToolbarItem(placement: .primaryAction) {
                SafetyMenuButton(
                    displayName: model.senderDisplayNameOnScreen,
                    isBlocked: model.isSenderBlocked,
                    canBlock: model.canBlockSender,
                    isLoading: model.isSubmittingBlock,
                    onBlockTapped: { model.isPresentingBlock = true },
                    onUnblockTapped: { Task { await model.unblockSender() } },
                    onReportTapped: { model.isPresentingReport = true }
                )
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("GiftClaimView — entry") {
    GiftClaimView(repository: FakeSocialRepository.loaded)
}

#Preview("GiftClaimView — entry dark") {
    GiftClaimView(repository: FakeSocialRepository.loaded)
        .preferredColorScheme(.dark)
}

#Preview("GiftClaimView — entry XXL") {
    GiftClaimView(repository: FakeSocialRepository.loaded)
        .dynamicTypeSize(.accessibility3)
}

#Preview("GiftClaimView — deep link (code pre-filled)") {
    GiftClaimView(code: "GIFT0001", repository: FakeSocialRepository.withPendingGift)
}

#Preview("GiftClaimView — from a blocked sender (anonymised)") {
    GiftClaimView(code: "GIFT0001", repository: FakeSocialRepository.withGiftFromBlockedSender)
}

#Preview("GiftClaimView — sender not identified by the server") {
    GiftClaimView(code: "ANON0001", repository: FakeSocialRepository.withUnattributedGift)
}

#Preview("GiftClaimView — already claimed") {
    GiftClaimView(code: "CLMD0001", repository: FakeSocialRepository.withClaimedGift)
}
#endif
