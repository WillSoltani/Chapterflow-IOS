import CoreKit
import DesignSystem
import SwiftUI

/// The one inline failure treatment in the Library feature.
///
/// It was Book Detail's private `inlineErrorNotice`; it is extracted here so the
/// shelves surface a failed save in the IDENTICAL designed treatment rather than
/// inventing a second, quieter way of saying the same thing. Book Detail still
/// renders it through its own thin wrapper, so both screens change together.
///
/// Structure (DESIGN_LANGUAGE_SPEC §State treatments): an indicator that names
/// the KIND of failure (never colour alone), the approved fixed copy for the
/// error category, the support code for a human to quote, and an action whose
/// presence agrees with the copy — a notice that offers no action never uses
/// copy promising one.
struct InlineFailureNotice: View {

    let error: UserFacingError
    /// Caller copy replacing the category's default message.
    var message: String?
    /// Overrides the default "Try Again" label, and forces the action to show.
    var actionTitle: String?
    /// Prefix for this notice's accessibility identifiers.
    let identifierPrefix: String
    /// Overrides the derived action identifier.
    var actionIdentifier: String?
    var actionHint: String = ""
    let onRetry: () -> Void

    /// Offline is its OWN treatment, not a generic error: `wifi.slash` is what
    /// `CFInlineState.Kind.offline` and Book Detail's entitlement-lease notice
    /// already use, so every place the app says "you're offline" says it the
    /// same way — and a connection drop never reads as a server fault.
    var indicatorName: String {
        error.category == .connection ? "wifi.slash" : "exclamationmark.triangle.fill"
    }

    /// The action label, or `nil` when this failure is not recoverable here.
    var resolvedActionTitle: String? {
        actionTitle ?? (error.recovery == .retry ? "Try Again" : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Image(systemName: indicatorName)
                    .foregroundStyle(Color.cfStateWarning)
                    .accessibilityHidden(true)
                Text(error.title)
                    .cfTextStyle(.headline)
                    .foregroundStyle(Color.cfContentPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("\(identifierPrefix)-heading")
            }

            Text(message ?? error.message)
                .cfTextStyle(.callout)
                .foregroundStyle(Color.cfContentSecondary)

            VStack(alignment: .leading, spacing: Space.xxs / 2) {
                Text("Support code: \(error.supportCode.rawValue)")
                if let requestId = error.requestId {
                    Text("Request reference: \(requestId)")
                }
            }
            .font(.cf(.footnote).monospaced())
            .foregroundStyle(Color.cfContentSecondary)
            .textSelection(.enabled)
            .accessibilityIdentifier("\(identifierPrefix)-support")

            if let title = resolvedActionTitle {
                Button(title, action: onRetry)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(Color.cfAccent)
                    .accessibilityHint(actionHint)
                    .accessibilityIdentifier(actionIdentifier ?? "\(identifierPrefix)-retry")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.md)
        .background(Color.cfSecondaryFill, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
    }
}

/// A shelf's failed save, in the same treatment Book Detail gives its own.
///
/// The retry re-drives the write for THAT book: after a rollback the confirmed
/// value is the pre-tap one again, so toggling it once more asks for exactly
/// what the reader asked for the first time.
struct ShelfSaveFailureNotice: View {

    let failure: ShelfSaveFailure
    let identifierPrefix: String
    let onRetry: () -> Void

    var body: some View {
        InlineFailureNotice(
            error: failure.error,
            // The category copy explains the fault; this names what it cost —
            // otherwise "You're Offline" sits over a bookmark that silently
            // snapped back and never says the two are related.
            message: "We couldn't update your saved books. \(failure.error.message)",
            identifierPrefix: identifierPrefix,
            actionHint: "Tries saving that book again.",
            onRetry: onRetry
        )
        .accessibilityIdentifier(identifierPrefix)
    }
}

#if DEBUG
#Preview("Save failure — offline", traits: .sizeThatFitsLayout) {
    ShelfSaveFailureNotice(
        failure: ShelfSaveFailure(
            bookId: "b-atomic-habits",
            error: UserFacingError(category: .connection)
        ),
        identifierPrefix: "preview-save-failure"
    ) {}
        .padding()
}

#Preview("Save failure — service", traits: .sizeThatFitsLayout) {
    ShelfSaveFailureNotice(
        failure: ShelfSaveFailure(
            bookId: "b-atomic-habits",
            error: UserFacingError(category: .serviceUnavailable)
        ),
        identifierPrefix: "preview-save-failure"
    ) {}
        .padding()
}
#endif
