import Foundation
import Observation
import CoreKit

/// Observable model driving ``PublicProfileView`` (read-only partner profile).
@Observable
@MainActor
public final class PublicProfileModel {

    public enum Phase: Equatable {
        case idle
        case loading
        case loaded
        /// The server refused this viewer: a block stands between the two
        /// accounts, or the viewer's own account may not read it (403). Reads
        /// "You can't view this profile" and shows nothing about the person.
        case forbidden
        /// There is no profile this viewer may see (404 `not_found`, which is
        /// also the deployed server's answer until the route ships, or 400
        /// `invalid_user_id`). Reads "Profile not available", never as an
        /// empty profile.
        case unavailable
        /// Any other failure: retryable, with the reason.
        case error(String)
    }

    // MARK: - Profile state

    public private(set) var phase: Phase = .idle
    public private(set) var profile: PublicProfile?

    // MARK: - Safety state

    public private(set) var isBlocked: Bool = false
    public private(set) var isSubmittingBlock: Bool = false
    public private(set) var isSubmittingReport: Bool = false

    /// What the SERVER said about the report just filed, read from the
    /// dispatcher's own record. `.queued` means recorded on this device and not
    /// yet answered — it is deliberately NOT a success, and the confirmation copy
    /// must not read like one.
    public private(set) var reportState: SafetyDeliveryState = .unknown
    /// The key of the report just filed, so its state can be re-read. Internal:
    /// the surface asks ``reportState``, never the key.
    private var reportKey: String?
    /// What the server said about the block just placed.
    public private(set) var blockState: SafetyDeliveryState = .unknown

    /// Set when a safety action (block / report) fails.
    public private(set) var safetyError: String?

    /// Controls presentation of ``ReportView`` sheet.
    public var showReportSheet: Bool = false

    /// Controls presentation of ``BlockConfirmationView`` sheet.
    public var showBlockConfirmation: Bool = false

    /// Whether the profile screen's error alert may present.
    ///
    /// An alert asked to present from a view that is already presenting a sheet
    /// is dropped by UIKit, so it is held back whenever a safety sheet is up —
    /// each of those sheets renders ``safetyError`` itself and stays open. What
    /// is left for the alert is the path with no sheet at all: a refused
    /// unblock, which would otherwise leave the person hidden and say nothing.
    public var showsSafetyErrorAlert: Bool {
        safetyError != nil && !showReportSheet && !showBlockConfirmation
    }

    /// The person this screen is about. Internal so the entry that opens the
    /// screen can be proved to name the partner and nobody else.
    let userId: String
    private let repository: any SocialRepository

    // MARK: - Init

    public init(userId: String, repository: any SocialRepository) {
        self.userId = userId
        self.repository = repository
    }

    // MARK: - Profile actions

    public func load() async {
        phase = .loading
        // This screen is reachable by deep link in a session where nothing else
        // has read the block list yet, so it asks for one itself. A failure is
        // tolerated: the durable blocked set below is authoritative for this
        // device, and a list that could not be read is not a list of nobody.
        _ = try? await repository.refreshBlockedUsers()
        await refreshSafetyState()
        do {
            profile = try await repository.getPublicProfile(userId: userId)
            phase = .loaded
        } catch {
            switch PublicProfileRefusal(error) {
            case .forbidden?:
                // A refusal is final for what was on screen: once a block
                // stands, nothing about the person stays drawn.
                profile = nil
                phase = .forbidden
            case .unavailable?:
                profile = nil
                phase = .unavailable
            case nil:
                let appError = error as? AppError
                phase = .error(appError.map { $0.errorDescription ?? $0.code } ?? error.localizedDescription)
            }
        }
    }

    /// Re-reads the durable answers about this person: whether they are blocked,
    /// what the server did with that block, and what became of the last report.
    ///
    /// Called on appear and on every return to the foreground, because the drain
    /// that settles any of it runs elsewhere and finishes without telling anyone.
    public func refreshSafetyState() async {
        isBlocked = await repository.isBlocked(userId: userId)
        blockState = await repository.blockDeliveryState(userId: userId)
        if reportKey == nil {
            reportKey = await repository.latestReportKey(targetUserId: userId)
        }
        await refreshReportState()
    }

    // MARK: - Safety actions

    /// Blocks the user being viewed. Call after the user confirms in ``BlockConfirmationView``.
    ///
    /// The block takes effect on this device the moment it is recorded durably,
    /// and stays in effect across relaunch. The sheet is dismissed only when the
    /// block was actually written down — a failure leaves it open with the error,
    /// never dismissing on a write that did not happen.
    public func blockUser() async {
        guard !isSubmittingBlock else { return }
        isSubmittingBlock = true
        safetyError = nil
        do {
            // Written first, and from the profile on screen: once the block
            // lands this person is filtered out of every surface, so this is the
            // last moment anything knows their name — and the blocked list is
            // where the user has to recognise them to undo it.
            await repository.rememberBlockedPerson(
                userId: userId, displayName: profile?.displayName
            )
            try await repository.blockUser(userId: userId)
            isBlocked = true
            blockState = await repository.blockDeliveryState(userId: userId)
            showBlockConfirmation = false
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        isSubmittingBlock = false
    }

    /// Unblocks the user being viewed.
    public func unblockUser() async {
        guard !isSubmittingBlock else { return }
        isSubmittingBlock = true
        safetyError = nil
        do {
            try await repository.unblockUser(userId: userId)
            isBlocked = false
            blockState = await repository.blockDeliveryState(userId: userId)
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        isSubmittingBlock = false
    }

    /// Records a moderation report for this user.
    ///
    /// Dismisses ``ReportView`` only when the report was written down durably.
    /// It does NOT claim the report was received: ``reportState`` says `.queued`
    /// until the dispatcher records what the server answered.
    public func submitReport(reason: ReportReason, details: String) async {
        guard !isSubmittingReport else { return }
        isSubmittingReport = true
        safetyError = nil
        reportState = .unknown
        do {
            let key = try await repository.submitReport(
                targetUserId: userId,
                contentId: nil,
                contentType: "public_profile",
                reason: reason,
                details: details.isEmpty ? nil : details
            )
            reportKey = key
            reportState = await repository.reportDeliveryState(reportKey: key)
            showReportSheet = false
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        isSubmittingReport = false
    }

    /// Re-reads what the server said about the report just filed. Safe on appear.
    public func refreshReportState() async {
        guard let reportKey else { return }
        reportState = await repository.reportDeliveryState(reportKey: reportKey)
    }

    /// Retries a refused report about this person, then re-reads its state.
    ///
    /// The repository re-arms the held row first — re-reading alone could only
    /// ever return the same refusal, which is a button that does nothing.
    public func retryReport() async {
        guard let reportKey else { return }
        _ = await repository.retryReport(reportKey: reportKey)
        reportState = await repository.reportDeliveryState(reportKey: reportKey)
    }

    /// The same for a block this account placed on this person that the server
    /// refused. The person stays hidden throughout: only the delivery state moves.
    public func retryBlock() async {
        _ = await repository.retryBlock(userId: userId)
        blockState = await repository.blockDeliveryState(userId: userId)
    }

    public func dismissSafetyError() { safetyError = nil }
}
