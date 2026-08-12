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

    private let userId: String
    private let repository: any SocialRepository

    // MARK: - Init

    public init(userId: String, repository: any SocialRepository) {
        self.userId = userId
        self.repository = repository
    }

    // MARK: - Profile actions

    public func load() async {
        phase = .loading
        do {
            async let profileResult = repository.getPublicProfile(userId: userId)
            async let blockedResult = repository.isBlocked(userId: userId)
            profile = try await profileResult
            isBlocked = await blockedResult
            phase = .loaded
        } catch let appError as AppError {
            phase = .error(appError.errorDescription ?? appError.code)
        } catch {
            phase = .error(error.localizedDescription)
        }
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

    public func dismissSafetyError() { safetyError = nil }
}
