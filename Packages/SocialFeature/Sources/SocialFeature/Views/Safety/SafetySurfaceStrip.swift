import SwiftUI
import DesignSystem

/// What a surface owes the user about the safety work they did **on it** —
/// rendered in content, in every state that surface can be in.
///
/// Two facts travel together because they go missing the same way:
///
/// - **the failure** — a block, unblock or report that could not be written
///   down. WP-SAFE-02 put this on the sheet the user was looking at, which is
///   right for the actions that HAVE a sheet and wrong for the ones that do
///   not. Unblock is a menu item: it opens nothing, so a refusal had nowhere to
///   land and the tap simply did nothing. A sheet is also transient — swiping
///   the block sheet away does not run its Cancel handler, so the message it
///   was carrying leaves with it. This is the persistent half: it stays on the
///   surface until the work succeeds or the user retires it.
/// - **the delivery outcome** — what the server did with the report. Reporting
///   someone does not hide them (``PublicProfileView`` §"Content states"), so
///   the outcome has to be visible on the surface the report was filed from,
///   whatever that surface is doing now. Filed from an invite confirmation,
///   it must still be there once the confirmation is gone.
///
/// Both are values in, closures out. The strip decides nothing about safety —
/// it renders what the model was told and calls back — so ``PairsModel`` does
/// not leak into it. Its production caller is the invite screen
/// (``AcceptInviteView``), which passes no `errorTitle` and no `onRetryAction`
/// (see that view for why); both stay for a surface that can name its failure
/// and re-run the work behind it.
struct SafetySurfaceStrip: View {

    /// The failure of the last safety action, or `nil` when there is none.
    let error: String?

    /// What the surface calls that failure — "Block not applied" and its
    /// siblings — supplied by the caller because only the caller knows which
    /// action the user took.
    ///
    /// `nil` on a surface that cannot say, and then the message becomes the
    /// headline rather than a framing sentence the app made up.
    var errorTitle: String?

    /// What the server has said about the report this surface is answering for.
    let reportState: SafetyDeliveryState

    /// Re-runs the work the failure belongs to.
    ///
    /// `nil` where the surface has no held work to re-run, and then no retry is
    /// offered at all — a "Try Again" that only clears a message is a control
    /// that appears to do something and does not (AGENTS §14).
    var onRetryAction: (() -> Void)?

    /// Re-arms a refused report. Same contract as everywhere else the delivery
    /// banner appears: the row is made owed again, not merely re-read.
    var onRetryReport: (() -> Void)?

    /// The failure as the design system's inline error state, or `nil` when
    /// there is nothing to report.
    ///
    /// Exposed rather than kept inside `body` for the reason
    /// ``BlockConfirmationView/errorState`` is: "did the failure reach a
    /// surface" has to be a question a test can ask of the value a rendered
    /// view actually consumes, not of a model property nothing reads.
    var errorState: CFInlineState? {
        guard let error, !error.isEmpty else { return nil }
        guard let errorTitle, !errorTitle.isEmpty else {
            return CFInlineState(kind: .error, title: error)
        }
        return CFInlineState(kind: .error, title: errorTitle, message: error)
    }

    /// Whether the failure is shown WITH a way to re-run the work.
    var showsErrorRetry: Bool { errorState != nil && onRetryAction != nil }

    /// Whether the delivery outcome is on screen for a given state. A function
    /// of the state alone, so the rule is checkable without rendering.
    static func showsReportOutcome(_ state: SafetyDeliveryState) -> Bool {
        state != .unknown
    }

    /// Whether the strip has anything at all to say. Callers ask before adding
    /// padding around it, so an empty strip costs no space.
    var isEmpty: Bool {
        errorState == nil && !Self.showsReportOutcome(reportState)
    }

    var body: some View {
        VStack(spacing: .cfSpacing8) {
            if let errorState {
                CFInlineStateView(
                    state: errorState,
                    retryAction: onRetryAction.map {
                        CFInlineRetryAction("Try Again", action: $0)
                    }
                )
            }
            if Self.showsReportOutcome(reportState) {
                SafetyDeliveryBanner(
                    state: reportState,
                    subject: "Report",
                    onRetry: onRetryReport
                )
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Safety strip — a refused unblock, with a retry") {
    SafetySurfaceStrip(
        error: "You appear to be offline.",
        errorTitle: String(localized: "Unblock not applied"),
        reportState: .unknown,
        onRetryAction: {}
    )
    .padding()
}

#Preview("Safety strip — a failure the surface cannot name, and an outcome") {
    SafetySurfaceStrip(
        error: "You appear to be offline.",
        reportState: .failed,
        onRetryReport: {}
    )
    .padding()
}

#Preview("Safety strip — the outcome alone, XXL text") {
    SafetySurfaceStrip(error: nil, reportState: .queued)
        .padding()
        .environment(\.dynamicTypeSize, .accessibility3)
}
#endif
