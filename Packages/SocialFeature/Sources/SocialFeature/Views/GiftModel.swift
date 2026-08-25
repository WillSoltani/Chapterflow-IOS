import SwiftUI
import CoreKit

// MARK: - Phase types

/// The state machine for the gift-send flow.
public enum GiftSendPhase: Equatable {
    case idle
    case creating
    case created(Gift)
    case error(String)
}

/// The state machine for the gift-claim flow.
public enum GiftClaimPhase: Equatable {
    case idle
    case loadingPreview
    case preview(Gift)
    case claiming
    case claimed(GiftClaimResult)
    case error(String)
}

/// A safety action the gift screen can be asked to perform.
///
/// Carried so a REFUSED one can be re-run. A block, unblock or report that was
/// refused outright wrote nothing down, so there is no journal row to re-arm and
/// nothing to re-read — the only honest retry is the action itself, which means
/// the surface has to remember what it was. Without this, a "Try Again" beside
/// the failure could only clear the message: a control that appears to do
/// something and does not (AGENTS §14).
///
/// The report carries its reason and details for the same reason. The sheet the
/// user typed them into is gone by the time they retry, and re-filing a report
/// with a reason the user did not choose would be worse than not offering it.
public enum GiftSafetyAction: Equatable, Sendable {
    case block
    case unblock
    case report(reason: ReportReason, details: String)

    /// What the surface calls this failure, so the user is told which of their
    /// taps did not take rather than being handed a bare transport message in
    /// the middle of a gift screen.
    ///
    /// `String(localized:)` and not a bare literal: the strip hands this to
    /// `CFInlineState.title`, which is a `String` parameter rendered verbatim,
    /// so a literal written at that call site reaches no catalog and no
    /// translator — the defect `LocalizationComponentGuardTests` R7b exists to
    /// catch, and the reason its three siblings in `Views/Safety` are carried in
    /// a debt register. Resolved here instead, where the extractor can see it.
    /// The block and report wordings are the sheets' own, verbatim, so one fact
    /// does not acquire two voices.
    public var failureTitle: String {
        switch self {
        case .block:
            return String(localized: "Block not applied")
        case .unblock:
            return String(localized: "Unblock not applied")
        case .report:
            return String(localized: "Report not sent")
        }
    }
}

// MARK: - GiftModel

/// Observable model that drives both the gift-send and gift-claim flows.
///
/// Send flow:  `createGift()` → `.created(gift)` → user shares link.
/// Claim flow: `previewGift(code:)` → `.preview(gift)` → `claimGift(code:)` → `.claimed(result)`.
@Observable
@MainActor
public final class GiftModel {

    // MARK: State

    public private(set) var sendPhase: GiftSendPhase = .idle
    public private(set) var claimPhase: GiftClaimPhase = .idle

    /// Bound to the manual code-entry text field.
    public var codeInput: String = ""

    // MARK: Safety state

    /// The gift currently on screen, kept across the claim so the safety menu
    /// does not blink out of the toolbar mid-claim and come back afterwards.
    public private(set) var previewedGift: Gift?

    /// Users blocked by the acting account, from durable state. The sender line
    /// is filtered through it, so a blocked person cannot put their chosen name
    /// back on this screen by sending a gift code.
    public private(set) var blockedUserIds: Set<String> = []

    /// Set when a block, unblock or report could not be recorded durably.
    /// Nothing is hidden and nothing is claimed while this is non-nil.
    ///
    /// Rendered by the two safety sheets AND, since WP-SAFE-03 round 3, by the
    /// screen's own safety strip — an unblock has no sheet to fail into, so
    /// before that a refused one set this and the user saw nothing at all.
    public private(set) var safetyError: String?

    /// Which action ``safetyError`` belongs to, so its retry re-runs the work.
    /// `nil` whenever there is no failure outstanding.
    public private(set) var failedSafetyAction: GiftSafetyAction?

    /// What the screen calls the outstanding failure. `nil` with no failure.
    public var safetyFailureTitle: String? { failedSafetyAction?.failureTitle }

    /// Drives the block confirmation sheet's loading state.
    public private(set) var isSubmittingBlock: Bool = false

    /// Re-entrancy guard: a double tap files one report, not two.
    private var isSubmittingReport: Bool = false

    /// The key of the report filed from this screen, for reading its state back.
    private var lastReportKey: String?

    /// What the server has said about that report — never inferred, only read
    /// back from what the dispatcher recorded.
    public private(set) var lastReportState: SafetyDeliveryState = .unknown

    /// Sheet presentation for the two safety actions.
    public var isPresentingReport: Bool = false
    public var isPresentingBlock: Bool = false

    // MARK: Dependencies

    private let repository: any SocialRepository

    // MARK: Init

    public init(repository: any SocialRepository, initialCode: String? = nil) {
        self.repository = repository
        if let code = initialCode {
            codeInput = code
        }
    }

    // MARK: - Send flow

    /// Calls `POST /book/me/gifts` to generate a new shareable gift code.
    public func createGift(giftType: String = "pro_week") async {
        sendPhase = .creating
        do {
            let gift = try await repository.createGift(giftType: giftType)
            sendPhase = .created(gift)
        } catch let appError as AppError {
            sendPhase = .error(appError.errorDescription ?? "Something went wrong.")
        } catch {
            sendPhase = .error("Something went wrong. Please try again.")
        }
    }

    public func resetSend() {
        sendPhase = .idle
    }

    // MARK: - Claim flow

    /// Fetches gift details for preview without claiming.
    public func previewGift(code: String) async {
        let trimmed = normalized(code)
        guard !trimmed.isEmpty else { return }
        claimPhase = .loadingPreview
        // Read the blocked set BEFORE the gift can be rendered. This screen is
        // reachable by deep link with no prior load, so a set trusted from
        // somewhere else would be empty exactly when it matters.
        await refreshSafetyState()
        do {
            let gift = try await repository.getGift(code: trimmed)
            previewedGift = gift
            claimPhase = .preview(gift)
        } catch let appError as AppError {
            claimPhase = .error(claimError(from: appError))
        } catch {
            claimPhase = .error("Something went wrong. Please try again.")
        }
    }

    /// Claims the gift, activating the entitlement server-side.
    ///
    /// On success the caller should re-fetch entitlements — never grant Pro client-side.
    public func claimGift(code: String) async {
        let trimmed = normalized(code)
        claimPhase = .claiming
        do {
            let result = try await repository.claimGift(code: trimmed)
            previewedGift = result.gift
            claimPhase = .claimed(result)
        } catch let appError as AppError {
            claimPhase = .error(claimError(from: appError))
        } catch {
            claimPhase = .error("Something went wrong. Please try again.")
        }
    }

    public func resetClaim() {
        claimPhase = .idle
        codeInput = ""
        previewedGift = nil
        clearSafetyFailure()
    }

    // MARK: - Safety

    /// What this screen may honestly say about who sent the gift on it.
    public var senderAttribution: GiftSenderAttribution {
        GiftSenderAttribution.attribution(for: previewedGift, blockedUserIDs: blockedUserIds)
    }

    /// The sender name that reaches the screen, or `nil` when none may.
    public var senderDisplayNameOnScreen: String? { senderAttribution.renderableDisplayName }

    /// Whether the safety menu is on screen. It is whenever a gift is: a
    /// surface that renders another person's content carries a remedy for it.
    public var showsSafetyMenu: Bool { previewedGift != nil }

    /// Whether a block can be placed from here.
    ///
    /// False for a gift that carries no sender id — there would be nobody to
    /// block, nobody to add to Blocked People, and nothing to undo there. A
    /// Block control offered anyway would be a control that appears to do
    /// something and does not (AGENTS §14). Reporting stays available: the
    /// server can resolve the giver from the code even when it declines to tell
    /// this device who they are.
    public var canBlockSender: Bool { senderAttribution.blockableUserID != nil }

    /// Whether the sender is already blocked, so the menu offers the way back.
    public var isSenderBlocked: Bool { senderAttribution.isBlocked }

    /// Re-reads the durable blocked set. Safe to call on appear and on returning
    /// to the foreground — a block placed elsewhere must take effect here too.
    public func refreshSafetyState() async {
        // A server that cannot be reached changes nothing: the durable set is
        // authoritative for this device, and a list we could not read must never
        // be mistaken for a list with nobody on it.
        _ = try? await repository.refreshBlockedUsers()
        blockedUserIds = await repository.blockedUserIds()
        await refreshReportState()
    }

    /// Blocks the sender of the gift on screen.
    ///
    /// The name goes the moment the block is written down, and stays gone across
    /// relaunch because the repository records it durably before this returns.
    /// A block that could not be recorded hides nobody and says so — a hide the
    /// app cannot keep is worse than no hide.
    ///
    /// The name the gift showed is written down FIRST, so the Blocked People row
    /// says who this was instead of "Someone you blocked": nothing that runs
    /// later knows who `sender-9` was. Recording it never gates the block.
    @discardableResult
    public func blockSender() async -> Bool {
        guard let userID = senderAttribution.blockableUserID, !isSubmittingBlock else {
            return false
        }
        isSubmittingBlock = true
        clearSafetyFailure()
        defer { isSubmittingBlock = false }
        do {
            await repository.rememberBlockedPerson(
                userId: userID, displayName: previewedGift?.senderDisplayName
            )
            try await repository.blockUser(userId: userID)
            blockedUserIds.insert(userID)
            isPresentingBlock = false
            return true
        } catch {
            recordSafetyFailure(.block, error)
        }
        return false
    }

    /// Lifts a block placed from here. The sender is named again only once the
    /// unblock is recorded durably.
    @discardableResult
    public func unblockSender() async -> Bool {
        guard let userID = senderAttribution.userID, isSenderBlocked, !isSubmittingBlock else {
            return false
        }
        isSubmittingBlock = true
        clearSafetyFailure()
        defer { isSubmittingBlock = false }
        do {
            try await repository.unblockUser(userId: userID)
            blockedUserIds.remove(userID)
            return true
        } catch {
            // The only one of the three with no sheet of its own. It fails onto
            // the screen's safety strip or it fails silently, and it used to
            // fail silently.
            recordSafetyFailure(.unblock, error)
        }
        return false
    }

    /// Reports the gift on screen.
    ///
    /// It names the gift by its code, and its sender only when the gift said who
    /// that is. The server holds the giver against the code either way, so a
    /// report is filable even when this device is not told who to name — which
    /// is the whole reason the report path is not gated on the block path.
    ///
    /// Returns having recorded the report durably, never having claimed the
    /// server received it: ``lastReportState`` carries what the server actually
    /// said, once it says anything.
    @discardableResult
    public func reportGift(reason: ReportReason, details: String) async -> Bool {
        guard let gift = previewedGift, !isSubmittingReport else { return false }
        isSubmittingReport = true
        clearSafetyFailure()
        defer { isSubmittingReport = false }
        do {
            let key = try await repository.submitReport(
                targetUserId: senderAttribution.userID,
                contentId: gift.code,
                contentType: "gift",
                reason: reason,
                details: details.isEmpty ? nil : details
            )
            lastReportKey = key
            lastReportState = await repository.reportDeliveryState(reportKey: key)
            isPresentingReport = false
            return true
        } catch {
            recordSafetyFailure(.report(reason: reason, details: details), error)
        }
        return false
    }

    /// Re-runs the safety work that failed, whatever it was.
    ///
    /// Deliberately the action and not a re-read: a refusal here means nothing
    /// reached the journal, so there is no held row whose verdict could have
    /// changed. Does nothing when no failure is outstanding, which is also when
    /// no retry is on screen.
    public func retryFailedSafetyAction() async {
        guard let action = failedSafetyAction else { return }
        switch action {
        case .block:
            await blockSender()
        case .unblock:
            await unblockSender()
        case .report(let reason, let details):
            await reportGift(reason: reason, details: details)
        }
    }

    /// Re-reads what the server said about the report filed from here.
    public func refreshReportState() async {
        guard let key = lastReportKey else { return }
        lastReportState = await repository.reportDeliveryState(reportKey: key)
    }

    /// Retries a refused report, then re-reads its state. The repository re-arms
    /// the held row first, so this is a retry and not a re-read wearing its coat.
    public func retryLastReport() async {
        guard let key = lastReportKey else { return }
        _ = await repository.retryReport(reportKey: key)
        lastReportState = await repository.reportDeliveryState(reportKey: key)
    }

    /// Retires the failure and the retry together. A "Try Again" left standing
    /// beside a dismissed message would have no work to re-run.
    public func dismissSafetyError() { clearSafetyFailure() }

    // MARK: - Helpers

    private func clearSafetyFailure() {
        safetyError = nil
        failedSafetyAction = nil
    }

    /// Records a refusal in the two places the screen reads it: the message, and
    /// the work the retry has to re-run.
    private func recordSafetyFailure(_ action: GiftSafetyAction, _ error: any Error) {
        if let appError = error as? AppError {
            safetyError = appError.errorDescription ?? appError.code
        } else {
            safetyError = error.localizedDescription
        }
        failedSafetyAction = action
    }

    /// Strips whitespace and uppercases the code for consistent server calls.
    private func normalized(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private func claimError(from error: AppError) -> String {
        if case .server(let serverCode, let message, _) = error {
            switch serverCode {
            case "gift_already_claimed":
                return "This gift has already been redeemed by someone else."
            case "gift_expired":
                return "This gift code has expired."
            case "gift_not_found":
                return "Gift code not found. Check the code and try again."
            default:
                return message.isEmpty ? "Something went wrong. Please try again." : message
            }
        }
        if case .notFound = error {
            return "Gift code not found. Check the code and try again."
        }
        return error.errorDescription ?? "Something went wrong. Please try again."
    }
}
