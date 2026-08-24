import Foundation
import Observation
import CoreKit

/// Observable model driving ``PairsView`` and supporting pair operations.
@Observable
@MainActor
public final class PairsModel {

    public enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    // MARK: - State

    public private(set) var phase: Phase = .idle
    public private(set) var pairs: [ReadingPair] = []

    /// Set after a successful nudge; drives a transient confirmation toast.
    public private(set) var lastNudgedPartnerId: String?

    /// Set while a nudge is in-flight (keyed by partner ID).
    public private(set) var nudgingPartnerId: String?

    /// Set while an unpair is in-flight (keyed by partner ID).
    public private(set) var unpairingPartnerId: String?

    /// Set while accepting an invite.
    public var isAccepting: Bool = false

    /// The partner named by the post-accept confirmation, or `nil` when there is
    /// nothing to confirm.
    ///
    /// Held here rather than in ``AcceptInviteView``'s own state because the
    /// confirmation is a surface that renders another person's display name, and
    /// what it may say about them has to move when the user acts: blocking from
    /// that sheet must stop it naming them at once, and a rule kept in a view's
    /// `@State` can be neither driven nor proven.
    public private(set) var acceptedPair: ReadingPair?

    /// Error message surfaced by accept / nudge / unpair operations.
    public var operationError: String?

    // MARK: - Safety state

    /// Users blocked by the acting account. Every partner rendered on this
    /// surface is filtered through it, so a blocked person cannot come back
    /// through the pairs list after being blocked on their profile.
    public private(set) var blockedUserIds: Set<String> = []

    /// How many partners the server returned that are hidden by a block.
    ///
    /// Drives the empty state that is empty BECAUSE of blocking rather than
    /// because the user has no partners — two different facts that must not be
    /// shown with the same words.
    public private(set) var hiddenByBlockCount: Int = 0

    /// The partner a safety sheet is currently open for.
    public var reportTarget: ReadingPair?
    public var blockTarget: ReadingPair?

    /// Set when a block or report could not be recorded durably.
    public private(set) var safetyError: String?
    /// The key of the most recent report, for reading its delivery state back.
    private var lastReportKey: String?
    /// What the server has said about the most recent report. Rendered by
    /// ``SafetyDeliveryBanner`` on both partner surfaces.
    public private(set) var lastReportState: SafetyDeliveryState = .unknown
    /// Re-entrancy guard: a double tap files one report, not two.
    private var isSubmittingReport: Bool = false
    /// Drives the block confirmation sheet's loading state.
    public private(set) var isSubmittingBlock: Bool = false

    // MARK: - Dependencies

    private let repository: any SocialRepository

    // MARK: - Init

    public init(repository: any SocialRepository) {
        self.repository = repository
    }

    // MARK: - Load

    public func load() async {
        phase = .loading
        // Give the server a chance to speak about the block list before the
        // filter is applied. A failure here is tolerated on purpose: the durable
        // block set below is still authoritative for this device, and a list we
        // could not read must never be mistaken for a list with nobody on it.
        _ = try? await repository.refreshBlockedUsers()
        blockedUserIds = await repository.blockedUserIds()
        await adoptLatestReport()
        do {
            applyBlockFilter(to: try await repository.getPairs())
            phase = .loaded
        } catch is CancellationError {
            return
        } catch let appError as AppError {
            phase = .error(appError.errorDescription ?? appError.code)
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    /// Keeps only partners the acting user has not blocked, and remembers how
    /// many were removed so the empty state can say why it is empty.
    private func applyBlockFilter(to fetched: [ReadingPair]) {
        let visible = fetched.filter { !blockedUserIds.contains($0.partnerId) }
        hiddenByBlockCount = fetched.count - visible.count
        pairs = visible
    }

    // MARK: - Accept invite

    /// Returns the accepted pair on success so the caller can navigate to it.
    ///
    /// An invite is the sibling entry point into ``pairs``: it appends straight
    /// to the list, so the filter `load()` applies to a fetched list never sees
    /// it. A blocked person who sends an invite code or an invite deep link
    /// would otherwise walk back onto this surface — name, avatar, streak, and,
    /// being `.active`, a live Send-a-Nudge — until the next `load()`, which is
    /// precisely the guarantee this package's red proof was built around.
    ///
    /// So an invite from someone the user has blocked is REFUSED and the reason
    /// is said out loud, rather than silently swallowed: the user chose to keep
    /// this person away, and a partnership that exists but is invisible is its
    /// own kind of lie. The durable set is re-read here rather than trusted from
    /// the last `load()`, because this screen is reachable by deep link before
    /// any load has run.
    @discardableResult
    public func acceptInvite(code: String) async throws -> ReadingPair {
        isAccepting = true
        operationError = nil
        defer { isAccepting = false }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppError.invalidInput("Please enter an invite code.")
        }
        let pair = try await repository.acceptInvite(code: trimmed)
        blockedUserIds = await repository.blockedUserIds()
        guard !blockedUserIds.contains(pair.partnerId) else {
            // Never rendered, and counted as hidden so the empty state says it is
            // empty BECAUSE of a block rather than for want of a partner.
            if pairs.contains(where: { $0.partnerId == pair.partnerId }) {
                pairs.removeAll { $0.partnerId == pair.partnerId }
            }
            hiddenByBlockCount += 1
            throw AppError.invalidInput(
                "You blocked this person. Unblock them in Settings › Blocked People before pairing."
            )
        }
        // Refresh the full list after accepting.
        if let idx = pairs.firstIndex(where: { $0.partnerId == pair.partnerId }) {
            pairs[idx] = pair
        } else {
            pairs.append(pair)
        }
        acceptedPair = pair
        return pair
    }

    /// Retires the post-accept confirmation. The partnership is untouched — this
    /// closes a sheet, it does not undo an accept.
    public func dismissAcceptedPair() { acceptedPair = nil }

    // MARK: - Nudge

    public func nudge(partnerId: String) async {
        guard nudgingPartnerId == nil else { return }
        nudgingPartnerId = partnerId
        operationError = nil
        defer { nudgingPartnerId = nil }
        do {
            try await repository.nudgePartner(partnerId: partnerId)
            lastNudgedPartnerId = partnerId
        } catch let appError as AppError {
            operationError = appError.errorDescription ?? appError.code
        } catch {
            operationError = error.localizedDescription
        }
    }

    // MARK: - Unpair

    public func unpair(partnerId: String) async {
        guard unpairingPartnerId == nil else { return }
        unpairingPartnerId = partnerId
        operationError = nil
        defer { unpairingPartnerId = nil }
        do {
            try await repository.deletePair(partnerId: partnerId)
            pairs.removeAll { $0.partnerId == partnerId }
        } catch let appError as AppError {
            operationError = appError.errorDescription ?? appError.code
        } catch {
            operationError = error.localizedDescription
        }
    }

    // MARK: - Safety

    /// Blocks a partner. The row disappears from this list at once and stays
    /// gone across relaunch, because the repository records the block durably
    /// before this returns. If it could not be recorded, nothing is hidden and
    /// the user is told — a hide the app cannot keep is worse than no hide.
    ///
    /// Returns whether the block was actually written down, so the surface that
    /// asked for it can close its confirmation sheet on a write that happened
    /// and keep it open — showing ``safetyError`` — on one that did not.
    ///
    /// The partner's name is written down first. It is what
    /// ``BlockedPeopleView`` uses to describe this person afterwards, and it has
    /// to be captured now: the block removes them from `pairs`, and nothing that
    /// runs later knows who "partner-7" was. Recording it never gates the block
    /// — a lost label costs a name, a lost block costs the user's safety.
    @discardableResult
    public func block(partnerId: String, displayName: String? = nil) async -> Bool {
        guard !isSubmittingBlock else { return false }
        isSubmittingBlock = true
        safetyError = nil
        defer { isSubmittingBlock = false }
        do {
            let name = displayName
                ?? pairs.first { $0.partnerId == partnerId }?.partnerDisplayName
            await repository.rememberBlockedPerson(userId: partnerId, displayName: name)
            try await repository.blockUser(userId: partnerId)
            blockedUserIds.insert(partnerId)
            if pairs.contains(where: { $0.partnerId == partnerId }) {
                pairs.removeAll { $0.partnerId == partnerId }
                hiddenByBlockCount += 1
            }
            // The post-accept confirmation names this person. It goes with the
            // block, on the surface the block was placed from — "blocked content
            // disappears straight away" has to hold there too, not only on the
            // list behind it.
            if acceptedPair?.partnerId == partnerId { acceptedPair = nil }
            blockTarget = nil
            return true
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        return false
    }

    /// Lifts a block. The partner reappears only after the unblock is recorded
    /// durably; a failed unblock leaves them hidden and says why.
    @discardableResult
    public func unblock(partnerId: String) async -> Bool {
        guard !isSubmittingBlock else { return false }
        isSubmittingBlock = true
        safetyError = nil
        defer { isSubmittingBlock = false }
        do {
            try await repository.unblockUser(userId: partnerId)
            blockedUserIds.remove(partnerId)
            return true
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        return false
    }

    /// Files a report against a partner. Returns having recorded it durably —
    /// never having claimed the server received it. ``lastReportState`` carries
    /// what the server actually said, once it says anything.
    @discardableResult
    public func report(partnerId: String, reason: ReportReason, details: String) async -> Bool {
        guard !isSubmittingReport else { return false }
        isSubmittingReport = true
        safetyError = nil
        defer { isSubmittingReport = false }
        do {
            let key = try await repository.submitReport(
                targetUserId: partnerId,
                contentId: nil,
                contentType: "reading_pair",
                reason: reason,
                details: details.isEmpty ? nil : details
            )
            lastReportKey = key
            lastReportState = await repository.reportDeliveryState(reportKey: key)
            reportTarget = nil
            return true
        } catch let appError as AppError {
            safetyError = appError.errorDescription ?? appError.code
        } catch {
            safetyError = error.localizedDescription
        }
        return false
    }

    /// Re-reads what the server said about the most recent report. Safe to call
    /// on appear; does nothing when no report has been filed.
    public func refreshReportState() async {
        guard let key = lastReportKey else { return }
        lastReportState = await repository.reportDeliveryState(reportKey: key)
    }

    /// Picks up the account's most recent report — filed on this screen or a
    /// previous launch — and reads its current state.
    ///
    /// The drain that carries a report runs somewhere else entirely and may well
    /// finish while this screen is closed or the app is backgrounded. Nothing
    /// here would ever notice on its own, which is why every appearance and every
    /// return to the foreground asks again.
    private func adoptLatestReport() async {
        if lastReportKey == nil {
            lastReportKey = await repository.latestReportKey(targetUserId: nil)
        }
        await refreshReportState()
    }

    /// Re-reads everything the server may have settled while this screen was
    /// away: the blocked set and the last report's delivery state.
    public func refreshSafetyState() async {
        blockedUserIds = await repository.blockedUserIds()
        await adoptLatestReport()
    }

    /// Retries a refused report, then re-reads its state.
    ///
    /// This is not a re-read dressed as a retry: a refused row is held out of the
    /// drainable set, so the repository re-arms it first. When there was nothing
    /// to re-arm the state is simply read again and the banner keeps telling the
    /// truth.
    public func retryLastReport() async {
        guard let key = lastReportKey else { return }
        _ = await repository.retryReport(reportKey: key)
        lastReportState = await repository.reportDeliveryState(reportKey: key)
    }

    /// Retires the account-wide report banner.
    ///
    /// This surface's banner is sourced from the account's most recent report
    /// WHOEVER it named, and nothing ever consumed that pointer, so the first
    /// report a user ever files pinned a banner to the top of Reading Partners
    /// for good — about a person who need not be a partner at all. Dismissing
    /// retires the pointer durably; the report itself, its record and the
    /// reported person's own banner are untouched unless the server applied it,
    /// in which case nothing is owed and all three go together.
    ///
    /// The banner is cleared here only if the retirement actually landed. A
    /// dismissal that will not survive the launch must not look like one that
    /// will.
    @discardableResult
    public func dismissLastReport() async -> Bool {
        guard let key = lastReportKey else { return false }
        guard await repository.retireLatestReport(reportKey: key) else { return false }
        lastReportKey = nil
        lastReportState = .unknown
        return true
    }

    /// What the server said about blocking one partner.
    public func blockState(partnerId: String) async -> SafetyDeliveryState {
        await repository.blockDeliveryState(userId: partnerId)
    }

    /// Retries a refused block and returns its state afterwards.
    public func retryBlock(partnerId: String) async -> SafetyDeliveryState {
        _ = await repository.retryBlock(userId: partnerId)
        return await repository.blockDeliveryState(userId: partnerId)
    }

    /// What became of the last report filed against ONE partner.
    ///
    /// A screen about one person must not report on a report about somebody
    /// else, so the partner detail asks this rather than reading
    /// ``lastReportState``, which is the account's most recent report whoever it
    /// named.
    public func reportState(partnerId: String) async -> SafetyDeliveryState {
        guard let key = await repository.latestReportKey(targetUserId: partnerId) else {
            return .unknown
        }
        return await repository.reportDeliveryState(reportKey: key)
    }

    /// Retries a refused report about one partner and returns its state after.
    public func retryReport(partnerId: String) async -> SafetyDeliveryState {
        guard let key = await repository.latestReportKey(targetUserId: partnerId) else {
            return .unknown
        }
        _ = await repository.retryReport(reportKey: key)
        return await repository.reportDeliveryState(reportKey: key)
    }

    public func dismissSafetyError() { safetyError = nil }

    // MARK: - Helpers

    var activePairs: [ReadingPair] { pairs.filter { $0.status == .active } }
    var pendingPairs: [ReadingPair] { pairs.filter { $0.status == .pending } }
    var expiredPairs: [ReadingPair] { pairs.filter { $0.status == .expired } }
}
