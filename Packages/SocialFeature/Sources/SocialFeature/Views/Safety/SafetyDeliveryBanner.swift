import SwiftUI
import DesignSystem

/// The one place the app says what happened to a safety action.
///
/// Three states, three different sentences, because they are three different
/// facts and a user deciding whether they are safe needs the real one:
///
/// - **queued** — written down on this device, not yet answered. Deliberately
///   worded as "we'll send it", never as a confirmation. This is the state a
///   report sits in while offline, and it must not look like success.
/// - **confirmed** — the server said it applied. Only reachable from the
///   dispatcher's own record, never from a row's disappearance.
/// - **failed** — the server refused it, or it ran out of retries. Said plainly,
///   with a retry, instead of being swallowed. The retry must RE-ARM the held
///   row, not merely re-read its verdict: a refused row is excluded from the
///   dispatcher's drainable set, so a re-read could only ever return the same
///   refusal, and the button would be a control that does nothing (AGENTS §14).
///
/// Shared by every surface that files a report, so the same fact never gets two
/// different voices. Built on ``CFInlineStateView`` so the queued and failed
/// states carry the same symbols, copy shape, and 44-point retry target the rest
/// of the app uses (G-3).
struct SafetyDeliveryBanner: View {

    let state: SafetyDeliveryState
    /// What is being reported on — "Report", "Block". Leads every sentence.
    let subject: String
    var onRetry: (() -> Void)?

    var body: some View {
        switch state {
        case .unknown:
            EmptyView()
        case .queued:
            CFInlineStateView(
                state: CFInlineState(
                    kind: .loading,
                    title: "\(subject) saved",
                    message: "It's stored on this device and will be sent as soon as you're online."
                )
            )
        case .confirmed:
            confirmed
        case .failed:
            CFInlineStateView(
                state: CFInlineState(
                    kind: .error,
                    title: "\(subject) couldn't be sent",
                    message: "It's still saved on this device — nothing is lost if you don't retry now."
                ),
                retryAction: onRetry.map { CFInlineRetryAction("Try Again", action: $0) }
            )
        }
    }

    /// The only affirmative state, and the only one reachable from a recorded
    /// server answer. Not a `CFInlineState` kind: none of them mean "this
    /// succeeded", and inventing a success out of `.empty` would be a lie in
    /// the design system as well as in the copy.
    private var confirmed: some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text("\(subject) received")
                    .font(.cfSubheadline.weight(.medium))
                    .foregroundStyle(Color.cfLabel)
                Text("Our safety team has it and will review it.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.cfSpacing12)
        .background(
            Color.cfSecondaryBackground,
            in: RoundedRectangle(cornerRadius: .cfRadius12, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(subject) received. Our safety team has it and will review it.")
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Safety delivery — every state") {
    VStack(spacing: .cfSpacing16) {
        SafetyDeliveryBanner(state: .queued, subject: "Report")
        SafetyDeliveryBanner(state: .confirmed, subject: "Report")
        SafetyDeliveryBanner(state: .failed, subject: "Report", onRetry: {})
    }
    .padding()
}

#Preview("Safety delivery — XXL text") {
    VStack(spacing: .cfSpacing16) {
        SafetyDeliveryBanner(state: .queued, subject: "Report")
        SafetyDeliveryBanner(state: .failed, subject: "Report", onRetry: {})
    }
    .padding()
    .environment(\.dynamicTypeSize, .accessibility3)
}
#endif
