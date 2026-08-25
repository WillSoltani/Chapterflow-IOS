import SwiftUI
import CoreKit

/// What ``GiftClaimView`` may honestly say about who sent the gift on screen.
///
/// Split out of the view for room: the claim screen sits under the 600-line
/// ceiling `swiftlint --strict` enforces, and the safety strip it now carries
/// had to come from somewhere. Nothing here changed in the move — these are the
/// same decisions, in the same shapes, with the same reasons.
extension GiftClaimView {

    /// Which of the three sentences the preview shows about the sender.
    ///
    /// The DECISION is a value and the COPY is not. A helper that returned the
    /// finished sentence as `String` would be handed to `Text(_:)`, which
    /// resolves to the verbatim initialiser — the copy renders in English and
    /// reaches no string catalog, ever (`LocalizationGuardTests` R6, and
    /// AGENTS §14 requires localized strings). So the sentences live below as
    /// `Text("…")` literals the compiler extracts, and `From %@` — already a
    /// committed key — is reused rather than orphaned.
    ///
    /// Splitting the decision out does not cost the safety rule its proof, it
    /// strengthens it. ``from`` is the only case that carries a name, so a test
    /// pinning `senderLine(for:) == .blocked` proves the name of somebody the
    /// user blocked is not on the screen — and the branches of
    /// ``senderHeadline(for:)`` that render the other two cases have no name in
    /// scope to print, which the compiler enforces and no test has to. A test
    /// that read only the model would pass over a view that still printed it.
    enum SenderLine: Equatable {

        /// The preview prints this display name.
        case from(String)

        /// The sender is somebody this account blocked. No name is printed.
        case blocked

        /// No name this device may print: either the gift carries no sender
        /// identity to check, or it names one whose display name is empty.
        case unnamed
    }

    static func senderLine(for attribution: GiftSenderAttribution) -> SenderLine {
        if let name = attribution.renderableDisplayName { return .from(name) }
        return attribution.isBlocked ? .blocked : .unnamed
    }

    /// The sentence under the headline, when the screen owes the user an
    /// explanation for a name it did not print. `nil` when there is nothing to
    /// explain.
    ///
    /// Returns `Text`, not `String`: the literal stays at the `Text("…")` sink
    /// where the extractor and `LocalizationGuardTests` R1 both see it, while
    /// the optionality stays assertable — a screen that drops a name and says
    /// nothing about why is the defect this exists to prevent.
    static func senderNote(for line: SenderLine) -> Text? {
        switch line {
        case .from:
            return nil
        case .blocked:
            return Text("Their name is hidden because you blocked them. You can unblock them in Settings › Blocked People.")
        case .unnamed:
            // Says what is true of this device, not of the company: the server
            // knows who sent it and declines to say, so no name is shown here.
            return Text("Gift codes don't identify their sender, so no name is shown here.")
        }
    }

    /// The headline itself, one `Text` literal per branch — where the copy is,
    /// so the compiler extracts it and `From %@` is reused rather than
    /// orphaned. The ``SenderLine/blocked`` and ``SenderLine/unnamed`` branches
    /// carry no associated name, so neither one can print one.
    static func senderHeadline(for line: SenderLine) -> Text {
        switch line {
        case .from(let name):
            return Text("From \(name)")
        case .blocked:
            return Text("From someone you blocked")
        case .unnamed:
            return Text("From a ChapterFlow reader")
        }
    }
}
