import Foundation
import Observation
import CoreKit

/// Observable model behind ``BlockedPeopleView`` — the one screen where a block
/// can be seen and lifted.
///
/// It exists because blocking was one-way. Every other surface filters blocked
/// people out (correctly), which took the unblock control out of reach along
/// with the person: the only Unblock in the app sat on a partner's detail
/// screen, and that screen is unreachable the moment the block hides them from
/// the list that leads to it. A safety control the user cannot undo is worse
/// than no control, because mis-taps are what swipe actions are for.
///
/// Everything here is read from durable state, so it answers offline, after a
/// relaunch, and while the server is refusing to speak.
@Observable
@MainActor
public final class BlockedPeopleModel {

    public enum Phase: Equatable {
        case idle
        case loading
        case loaded
    }

    // MARK: - State

    public private(set) var phase: Phase = .idle

    /// Who is blocked, newest first, with what may honestly be said about each.
    public private(set) var people: [BlockedPerson] = []

    /// True when the last load could not reach the server.
    ///
    /// Not an error state: the durable list is authoritative for this device and
    /// is exactly what the user needs to see. It is surfaced so the screen can
    /// say the list may be older than the account's, instead of implying it has
    /// just been checked.
    public private(set) var isServerUnreachable: Bool = false

    /// The person an action is running for, so one row can show progress and
    /// duplicates are impossible (AGENTS §14).
    public private(set) var busyUserId: String?

    /// The person the unblock confirmation is open for. Unblocking is not
    /// undoable by a second tap — it puts somebody back in touch — so it is
    /// confirmed, and the confirmation says what will happen.
    public var unblockTarget: BlockedPerson?

    /// Set when an unblock could not be recorded durably. Nothing is un-hidden
    /// when this is non-nil: the person stays blocked and is told so.
    public private(set) var errorMessage: String?

    // MARK: - Dependencies

    private let repository: any SocialRepository

    public init(repository: any SocialRepository) {
        self.repository = repository
    }

    // MARK: - Load

    /// Loads the list. Never fails: a server that cannot be reached changes what
    /// the screen SAYS, not whether it works.
    public func load() async {
        if people.isEmpty { phase = .loading }
        do {
            _ = try await repository.refreshBlockedUsers()
            isServerUnreachable = false
        } catch where error.isCancellation {
            return
        } catch {
            isServerUnreachable = true
        }
        people = await repository.blockedPeople()
        phase = .loaded
    }

    /// Re-reads durable state without asking the server — for returning to the
    /// foreground, where the point is that a drain may have settled while the
    /// screen was away.
    public func refresh() async {
        people = await repository.blockedPeople()
    }

    // MARK: - Unblock

    /// Lifts a block.
    ///
    /// The unblock goes through the same durable journal and the same per-person
    /// causal stream as the block it lifts, so it cannot overtake it and cannot
    /// be lost at a kill. The row is only removed from this screen once the
    /// repository has recorded the unblock; a failure leaves the person blocked
    /// and says why.
    ///
    /// - Returns: whether the unblock was written down.
    @discardableResult
    public func unblock(_ person: BlockedPerson) async -> Bool {
        guard busyUserId == nil else { return false }
        busyUserId = person.userId
        errorMessage = nil
        defer { busyUserId = nil }
        do {
            try await repository.unblockUser(userId: person.userId)
            unblockTarget = nil
            people = await repository.blockedPeople()
            return true
        } catch let appError as AppError {
            errorMessage = appError.errorDescription ?? appError.code
        } catch {
            errorMessage = error.localizedDescription
        }
        return false
    }

    /// Re-arms work the server refused, for either direction.
    ///
    /// A refused row is held out of the dispatcher's drainable set, so a retry
    /// that only re-read the verdict would be a control that does nothing. The
    /// repository re-arms it; the list is then re-read so the row tells the
    /// truth about what it now is.
    public func retry(_ person: BlockedPerson) async {
        guard busyUserId == nil else { return }
        busyUserId = person.userId
        defer { busyUserId = nil }
        _ = await repository.retryBlock(userId: person.userId)
        people = await repository.blockedPeople()
    }

    public func dismissError() { errorMessage = nil }

    // MARK: - Derived

    /// Whether the empty state is the right thing to show.
    ///
    /// A function of loaded state rather than of the view, so "you have not
    /// blocked anyone" can be proven never to appear while the list is still
    /// being read — which would tell a user their block was gone.
    public var showsEmptyState: Bool {
        phase == .loaded && people.isEmpty
    }
}
