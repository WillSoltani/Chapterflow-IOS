import Foundation

// MARK: - DeviceRegistrationState

/// What this device's push registration is known to be **for the active account**.
///
/// The only value that claims delivery is ``registered``, and it is reachable
/// only from a backend acknowledgement (`registered: true`). An OS permission
/// grant, an APNs token, or an unacknowledged POST all stop short of it.
/// ``unknown`` is a real answer — it means the app has not established authority
/// yet and must say so rather than guessing on or off.
public enum DeviceRegistrationState: Sendable, Equatable {
    /// No authority yet: the scope has not started, or permission has not been read.
    case unknown
    /// The OS has not granted permission, so no device row can exist.
    case permissionMissing
    /// Permission is granted but APNs has not delivered a token to register.
    case awaitingToken
    /// A register call is in flight; nothing may be claimed until it answers.
    case registering
    /// The backend acknowledged this device token for this account.
    case registered
    /// The last attempt failed. The claim is retained durably and is retryable.
    case failed
}

// MARK: - PendingDeviceRegistration

/// A retained, account-scoped registration claim.
///
/// Written before the register call is transported and removed only after the
/// backend acknowledges it, so a kill, crash, or offline failure leaves work to
/// resume instead of a silently dropped user choice.
struct PendingDeviceRegistration: Codable, Sendable, Equatable {
    /// The APNs token this claim is about.
    let apnsToken: String
    /// Stable identity for this claim, minted once and reused by every retry so
    /// a replay is the same logical mutation. Per account and per claim — never
    /// a shared literal.
    let mutationId: String
}

// MARK: - PendingDeviceRemoval

/// A retained, account-scoped **de**registration claim.
///
/// Written when a sign-out unregister is not acknowledged, and removed only when
/// the backend confirms the device row is gone. Until then that row still exists
/// under this account and still receives this account's pushes on a device that
/// may already belong to somebody else, so the removal is owed work rather than
/// a discarded attempt.
///
/// Only the credentials of the owning account can delete its own device row
/// (`PK=BOOK_USER#<sub>`), so the claim is drained on the next start of the same
/// account scope — never by whoever signs in next.
struct PendingDeviceRemoval: Codable, Sendable, Equatable {
    /// The APNs token whose device row is still owed a removal.
    let apnsToken: String
    /// Stable identity for this claim, minted once and reused by every retry so
    /// a replay is the same logical mutation. Per account and per claim — never
    /// a shared literal.
    let mutationId: String
}

// MARK: - Push delivery summary

/// The user-facing summary of push delivery for one account, derived from the OS
/// permission status, the acknowledged registration state **and** the account's
/// push switch together.
///
/// This is the single place the three are combined, so no screen can render
/// "notifications on" from a permission grant alone.
/// The switch is the server's `channels.push`: a reader who allowed notifications
/// in iOS Settings, or before the app turned the switch on, still has it off.
public struct PushDeliverySummary: Sendable, Equatable {

    /// Short status word for a settings row value.
    public let statusLabel: String
    /// One human sentence explaining the status. `nil` when the status word says
    /// everything (`registered`).
    public let detail: String?
    /// SF Symbol name for the row.
    public let symbolName: String
    /// True only when the backend has acknowledged this device for this account and
    /// the account's push switch is not known to be off or unconfirmed.
    public let isDelivering: Bool
    /// True when the user can act to move the state forward inside the app.
    public let showsRetry: Bool
    /// True when a tap in the app can turn notifications on: iOS has been read and
    /// was never asked, or iOS allows them and only the account's push switch is
    /// off. False before the first read: unknown offers nothing.
    public let showsTurnOn: Bool
    /// True when the only way forward is the iOS Settings app.
    public let showsSystemSettings: Bool

    /// - Parameter accountPush: the account's push switch. Unknown never changes
    ///   the answer.
    public init(
        permission: NotificationPermissionStatus,
        registration: DeviceRegistrationState,
        accountPush: AccountPushSwitch = .unknown
    ) {
        let deviceIsReady = (permission == .authorized || permission == .provisional) && registration == .registered
        showsTurnOn = (deviceIsReady && accountPush == .off) || (permission == .notDetermined && registration != .unknown)
        // Permission is checked first: without it the backend row is irrelevant.
        switch permission {
        case .denied:
            statusLabel = "Off"
            detail = "ChapterFlow can't send notifications until you allow them in iOS Settings."
            symbolName = "bell.slash"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = true
            return
        case .notDetermined:
            statusLabel = "Not set"
            detail = "Turn on notifications to get reminders and review nudges."
            symbolName = "bell"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = false
            return
        case .ephemeral:
            statusLabel = "Limited"
            detail = "Notifications are available only for this session."
            symbolName = "bell"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = false
            return
        case .authorized, .provisional:
            break
        }

        if deviceIsReady, let pending = accountPush.pendingText {
            statusLabel = pending.status
            detail = pending.detail
            symbolName = "bell"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = false
            return
        }

        switch registration {
        case .registered:
            statusLabel = permission == .provisional ? "On, quietly" : "On"
            detail = permission == .provisional
                ? "Notifications arrive quietly until you allow them from a banner."
                : nil
            symbolName = "bell.badge"
            isDelivering = true
            showsRetry = false
            showsSystemSettings = false
        case .registering:
            statusLabel = "Turning on"
            detail = "Setting this device up for notifications."
            symbolName = "bell"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = false
        case .failed:
            statusLabel = "Not set up"
            detail = "We couldn't set this device up for notifications. Your choice is saved and we'll try again."
            symbolName = "bell.badge.slash"
            isDelivering = false
            showsRetry = true
            showsSystemSettings = false
        case .awaitingToken:
            statusLabel = "Not set up"
            detail = "This device isn't set up for notifications yet."
            symbolName = "bell"
            isDelivering = false
            showsRetry = true
            showsSystemSettings = false
        case .unknown, .permissionMissing:
            // Permission says yes, registration authority is not established.
            // Unknown is reported as unknown — never as on, never as off.
            statusLabel = "Checking"
            detail = "Checking whether this device is set up for notifications."
            symbolName = "bell"
            isDelivering = false
            showsRetry = false
            showsSystemSettings = false
        }
    }

    /// The VoiceOver sentence for the settings row.
    public var accessibilityLabel: String {
        guard let detail else { return "Notifications: \(statusLabel)" }
        return "Notifications: \(statusLabel). \(detail)"
    }
}
