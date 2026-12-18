import AuthKit
import DesignSystem
import SwiftUI

/// The confirmation surface for permanent account deletion.
///
/// It states only what the deployed route actually does, discloses what is at
/// stake on THIS device before the destructive control is reachable, and — when
/// the deletion does not happen — says so plainly instead of dismissing.
@MainActor
struct DeleteAccountSheet: View {
    @Binding var isPresented: Bool
    let isLoading: Bool
    let disclosure: AccountDeletionDisclosure?
    let stage: AccountDeletionStage
    let onPrepare: () async -> Void
    let onConfirm: () async -> Void

    @State private var confirmText = ""
    private let requiredPhrase = "delete my account"

    var body: some View {
        NavigationStack {
            Form {
                if let completion = stage.completionMessage {
                    Section { Text(completion).font(.cfSubheadline) }
                } else if case .confirmingIdentity(let stepUp) = stage {
                    confirmIdentitySection(stepUp)
                } else {
                    if case .blocked(let block) = stage {
                        blockedSection(block)
                    }
                    consequencesSection
                    onThisDeviceSection
                    confirmationSection
                    actionSection
                }
            }
            .navigationTitle("Delete Account")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                        .disabled(isLoading)
                }
            }
            .task { await onPrepare() }
        }
        // While a deletion is in flight, or waits on the reader to confirm who
        // they are, the only way out is a control that resolves it (the
        // form's Cancel). A swipe-down would hide a deletion that is still
        // pending.
        .interactiveDismissDisabled(Self.blocksInteractiveDismissal(isLoading: isLoading, stage: stage))
        .onDisappear { Self.surfaceDidDisappear(stage: stage) }
    }

    /// Whether a swipe-down may close the sheet.
    static func blocksInteractiveDismissal(isLoading: Bool, stage: AccountDeletionStage) -> Bool {
        if isLoading { return true }
        if case .confirmingIdentity = stage { return true }
        return false
    }

    /// The sheet is gone however it went (invariant 14: dismissal resolves the
    /// waiter). A confirmation this sheet was hosting is cancelled: the
    /// deletion it parked fails with `reauth_required` and is never replayed
    /// by a step-up confirmed anywhere else.
    static func surfaceDidDisappear(stage: AccountDeletionStage) {
        guard case .confirmingIdentity(let stepUp) = stage else { return }
        stepUp.cancel()
    }

    // MARK: - Confirm identity (STEPUP)

    /// The server asked for a recent sign-in. The app's Reauth sheet cannot
    /// present over this sheet, so the step-up for this account is drawn here,
    /// and the deletion is sent once more when it succeeds.
    private func confirmIdentitySection(_ stepUp: AccountStepUp) -> some View {
        Section {
            StepUpReauthenticationForm(sessionManager: stepUp.session, presentation: .inline)
                .padding(.vertical, .cfSpacing8)
        } header: {
            Text("Confirm it's you")
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text("Your account has not been deleted yet. Once you confirm, the deletion continues.")
                .font(.cf(.footnote))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Blocked

    private func blockedSection(_ block: AccountDeletionBlock) -> some View {
        Section {
            Text(block.message)
                .font(.cfFootnote)
                .foregroundStyle(.primary)
                .accessibilityLabel("\(block.headline). \(block.message)")
        } header: {
            // The block owns this heading: an outcome the app could not confirm
            // must not be announced as "Nothing was deleted".
            Text(block.headline)
                .accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - Consequences

    private var consequencesSection: some View {
        Section {
            consequenceRow(
                icon: "person.crop.circle.badge.xmark",
                title: "Your account closes for good",
                detail: """
                You will not be able to sign in again, and you cannot reopen the \
                account yourself.
                """
            )
            consequenceRow(
                icon: "externaldrive.badge.xmark",
                title: "This device is cleared",
                detail: """
                Your downloads, notes, progress and anything waiting to sync are \
                removed from this device once the server confirms the deletion.
                """
            )
            consequenceRow(
                icon: "apple.logo",
                title: "Sign in with Apple is revoked",
                detail: "If you signed in with Apple, that connection is revoked for you."
            )
            consequenceRow(
                icon: "creditcard",
                title: "Check your subscription first",
                detail: """
                A subscription bought in the App Store is not cancelled by \
                deleting your account — cancel it in the App Store. One bought on \
                the web is cancelled with the account.
                """
            )
        } header: {
            Text("What happens when you delete")
                .accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - Disclosure

    @ViewBuilder
    private var onThisDeviceSection: some View {
        Section {
            ForEach(deviceDisclosureLines, id: \.self) { line in
                Text(line)
                    .font(.cfFootnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("On this device")
                .accessibilityAddTraits(.isHeader)
        }
    }

    /// The measured facts, resolved. `AccountDeletionDisclosure` owns the copy so
    /// the sentences can be tested as sentences — the markup they carry only
    /// resolves through `AttributedString`, and reached the reader verbatim while
    /// they were `String`s handed to `Text`.
    private var deviceDisclosureLines: [AttributedString] {
        guard let disclosure else {
            return [AttributedString(localized: "Checking what is stored on this device…")]
        }
        return disclosure.deviceDisclosureLines
    }

    // MARK: - Confirmation

    private var confirmationSection: some View {
        Section {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                Text("Type \"\(requiredPhrase)\" to confirm")
                    .font(.cfFootnote)
                    .foregroundStyle(.secondary)
                TextField("Confirmation phrase", text: $confirmText)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .accessibilityLabel("Type delete my account to confirm")
            }
        }
    }

    private var isConfirmed: Bool {
        confirmText.trimmingCharacters(in: .whitespaces).lowercased() == requiredPhrase
    }

    private var actionSection: some View {
        Section {
            Button(role: .destructive) {
                Task { await onConfirm() }
            } label: {
                if isLoading {
                    HStack {
                        ProgressView().tint(.red)
                        Text("Deleting…")
                    }
                } else {
                    Text("Delete My Account Permanently")
                        .frame(maxWidth: .infinity)
                }
            }
            .disabled(!isConfirmed || isLoading)
            .accessibilityLabel("Delete my account permanently")
            .accessibilityHint(
                isConfirmed
                    ? "Deletes your account and clears this device. This cannot be undone."
                    : "Disabled until you type the confirmation phrase"
            )
        } footer: {
            Text("""
            Nothing is removed from this device until the server confirms the \
            deletion. If you last signed in more than 10 minutes ago, you'll be \
            asked to confirm it's you first.
            """)
                .font(.cfFootnote)
                .foregroundStyle(.secondary)
        }
    }

    private func consequenceRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: icon)
                .font(.cfBody)
                .foregroundStyle(Color.red)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(title)
                    .font(.cfSubheadline)
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.cfFootnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(detail)")
    }
}

// MARK: - Preview

#if DEBUG
#Preview("Delete Sheet") {
    DeleteAccountSheet(
        isPresented: .constant(true),
        isLoading: false,
        disclosure: AccountDeletionDisclosure(
            unsyncedWriteCount: 3,
            downloadedBookCount: 2,
            downloadedBytes: 148_000_000
        ),
        stage: .idle,
        onPrepare: {},
        onConfirm: {}
    )
}

#Preview("Delete Sheet — nothing measurable") {
    DeleteAccountSheet(
        isPresented: .constant(true),
        isLoading: false,
        disclosure: AccountDeletionDisclosure(
            unsyncedWriteCount: nil,
            downloadedBookCount: nil,
            downloadedBytes: nil
        ),
        stage: .idle,
        onPrepare: {},
        onConfirm: {}
    )
}

#Preview("Delete Sheet — needs a fresh sign-in") {
    DeleteAccountSheet(
        isPresented: .constant(true),
        isLoading: false,
        disclosure: AccountDeletionDisclosure(
            unsyncedWriteCount: 0,
            downloadedBookCount: 0,
            downloadedBytes: 0
        ),
        stage: .blocked(.needsFreshSignIn),
        onPrepare: {},
        onConfirm: {}
    )
}
#endif
