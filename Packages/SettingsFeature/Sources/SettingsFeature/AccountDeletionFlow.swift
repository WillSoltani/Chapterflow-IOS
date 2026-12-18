import Foundation
import AuthKit
import CoreKit
import Persistence

// MARK: - Disclosure

/// What the user stands to lose, measured before the destructive act.
///
/// Every field distinguishes a measured value from an unanswerable one: `nil`
/// means the device could not check, and the surface must say so rather than
/// print a zero it never measured.
public struct AccountDeletionDisclosure: Sendable, Equatable {
    /// Writes this account made that the server has not accepted, or `nil` when
    /// the device could not read its outbox.
    public let unsyncedWriteCount: Int?
    /// Books holding bytes on this device, or `nil` when downloads could not be
    /// inventoried.
    public let downloadedBookCount: Int?
    /// Bytes those downloads occupy, or `nil` when they could not be measured.
    public let downloadedBytes: Int64?

    public init(
        unsyncedWriteCount: Int?,
        downloadedBookCount: Int?,
        downloadedBytes: Int64?
    ) {
        self.unsyncedWriteCount = unsyncedWriteCount
        self.downloadedBookCount = downloadedBookCount
        self.downloadedBytes = downloadedBytes
    }

    /// True only when the device positively established there is unsynced work.
    public var hasUnsyncedWork: Bool { (unsyncedWriteCount ?? 0) > 0 }
    /// True when the outbox could not be read at all.
    public var unsyncedWorkIsUnknown: Bool { unsyncedWriteCount == nil }
}

// MARK: - Blocked reasons

/// Why a deletion did not complete. Every case means the same thing about the
/// device — nothing on it was removed — and all but one mean the same thing
/// about the account: it is still there. ``unconfirmed`` is the exception and
/// says so, because a request abandoned in flight leaves the server's answer
/// genuinely unknown, and claiming otherwise would be a state nothing measured.
public enum AccountDeletionBlock: Sendable, Equatable {
    /// The deployed route requires a sign-in within the last 10 minutes and
    /// this session's is older (`401 reauth_required`), and the reader did not
    /// confirm who they are (cancelled, or the confirmation could not finish).
    case needsFreshSignIn
    /// The session is not usable at all.
    case signedOut
    /// No answer came back, so whether the server acted is unknown. Raised by
    /// an unreachable server and by a request abandoned in flight.
    case unconfirmed(AppError)
    /// The server answered, and its answer was no.
    case refused(AppError)

    /// The single sentence a destructive surface owes the user, per G-3: what
    /// happened, and what it means for their account and their device.
    public var message: String {
        switch self {
        case .needsFreshSignIn:
            return """
            Deleting an account needs a recent sign-in, and who you are was \
            not confirmed. Your account has not been deleted and nothing on \
            this device was removed.
            """
        case .signedOut:
            return """
            You are signed out, so nothing was deleted. Sign in again to delete \
            your account.
            """
        case .unconfirmed(let error):
            return """
            We did not get a confirmation, so we cannot tell whether your \
            account was deleted, and nothing on this device was removed. \
            \(error.errorDescription ?? "Try again.")
            """
        case .refused(let error):
            return """
            The server declined to delete your account, so nothing was removed. \
            \(error.errorDescription ?? "Try again.")
            """
        }
    }

    /// The heading the destructive surface puts above ``message``.
    ///
    /// "Nothing was deleted" is a claim, and for ``unconfirmed`` it is one the
    /// app cannot make: the request never came back, so the account's state is
    /// unknown. The heading says which of the two situations this is.
    public var headline: String {
        switch self {
        case .unconfirmed: return "We could not confirm"
        case .needsFreshSignIn, .signedOut, .refused: return "Nothing was deleted"
        }
    }

    /// Whether offering the same button again could plausibly work.
    public var isRetryable: Bool {
        switch self {
        case .needsFreshSignIn, .signedOut: return false
        case .unconfirmed, .refused: return true
        }
    }

    /// Two reasons are the same when they are the same case carrying the same
    /// machine error code. `AppError` is not `Equatable` (its `.decoding` case
    /// carries an arbitrary `Error`), and its human message is not identity.
    public static func == (lhs: AccountDeletionBlock, rhs: AccountDeletionBlock) -> Bool {
        switch (lhs, rhs) {
        case (.needsFreshSignIn, .needsFreshSignIn), (.signedOut, .signedOut):
            return true
        case let (.unconfirmed(left), .unconfirmed(right)):
            return left.code == right.code
        case let (.refused(left), .refused(right)):
            return left.code == right.code
        default:
            return false
        }
    }

    /// Maps a transport failure onto a reason, keeping "the server said no"
    /// apart from "we never heard".
    public static func from(_ error: AppError) -> AccountDeletionBlock {
        switch error {
        case .reauthRequired: return .needsFreshSignIn
        case .unauthenticated: return .signedOut
        case .offline, .verifierUnavailable, .decoding: return .unconfirmed(error)
        default: return .refused(error)
        }
    }
}

// MARK: - Stage

/// The one place the delete flow's truth lives.
public enum AccountDeletionStage: Sendable, Equatable {
    /// Nothing has been attempted.
    case idle
    /// The request is in flight. Nothing is deleted yet, here or on the server.
    case requesting
    /// The server asked for a recent sign-in: the reader confirms who they are
    /// in this sheet, for this account, and the deletion is sent once more.
    /// Nothing is deleted yet.
    case confirmingIdentity(AccountStepUp)
    /// Nothing happened, for a stated reason.
    case blocked(AccountDeletionBlock)
    /// The SERVER confirmed the deletion, and the local purge produced this
    /// receipt. Reached only in that order.
    case deleted(AccountErasureReceipt)

    /// What the terminal surface says after a confirmed deletion.
    ///
    /// The same sentence the signed-out entry surface will show, taken from the
    /// same place (``AccountLifecycleNotice``): this sheet is torn down by the
    /// sign-out that follows, and the two surfaces claiming different things
    /// about the same receipt is how a partial purge became a clean one.
    public var completionMessage: String? {
        guard case .deleted(let receipt) = self else { return nil }
        return AccountLifecycleNotice.deletion(isComplete: receipt.isComplete).message
    }
}

// MARK: - Disclosure copy

extension AccountDeletionDisclosure {

    /// The measured facts, as sentences, and an explicit "we could not check"
    /// for anything the device could not answer. An unknown is never printed as
    /// a zero.
    ///
    /// `AttributedString(localized:)` rather than `String`: these lines carry
    /// `^[…](inflect: true)`, and only a localized `AttributedString` (or a
    /// literal at a `LocalizedStringKey` sink) resolves the markup. Built as
    /// `String` and handed to `Text`, SwiftUI picks `Text.init<S: StringProtocol>`
    /// and prints the markup at the reader — on the one surface whose whole job
    /// is disclosing what a destructive act will cost.
    ///
    /// The sentences carry their agreement inside the inflected span and keep
    /// every verb outside it. Agreement follows the number in the span, so a
    /// lone `^[has](inflect: true)` has nothing to agree with and stays "has"
    /// next to a plural subject.
    public var deviceDisclosureLines: [AttributedString] {
        var lines: [AttributedString] = []
        switch unsyncedWriteCount {
        case .none:
            lines.append(AttributedString(
                localized: "We could not check whether anything on this device is still waiting to sync."
            ))
        case .some(0):
            lines.append(AttributedString(
                localized: "Everything you have done on this device has synced."
            ))
        case .some(let count):
            lines.append(AttributedString(
                localized: "This device has ^[\(count) unsynced change](inflect: true) that will be lost."
            ))
        }
        switch (downloadedBookCount, downloadedBytes) {
        case (.none, _), (_, .none):
            lines.append(AttributedString(
                localized: "We could not check what is downloaded on this device."
            ))
        case (.some(0), _):
            lines.append(AttributedString(
                localized: "No books are downloaded on this device."
            ))
        case (.some(let books), .some(let bytes)):
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            lines.append(AttributedString(
                localized: "^[\(books) downloaded book](inflect: true) (\(size)) will be removed."
            ))
        }
        return lines
    }
}
