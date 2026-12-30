/// The account's push switch (the server's `channels.push`), as far as this device
/// knows it. The server sends pushes only while its own value is on.
public enum AccountPushSwitch: Sendable, Equatable {
    /// The server's values are not loaded.
    case unknown
    /// The server has it off.
    case off
    /// The reader turned it on; the server has not confirmed that yet.
    case turningOn
    /// The server has it on.
    case on

    /// What Settings says when this device is ready and only the switch is
    /// missing. `nil`: the switch changes nothing on that row.
    var pendingText: (status: String, detail: String)? {
        switch self {
        case .off:
            return (
                "Reminders only",
                "Reminders set on this device can still arrive. "
                    + "Other notifications, such as partner nudges, are off for your account."
            )
        case .turningOn:
            return ("Turning on", "Waiting for ChapterFlow's server to confirm this change.")
        case .on, .unknown:
            return nil
        }
    }
}

extension NotificationSettingsModel {
    /// The switch by what the server confirmed, so a change that is only kept on
    /// this device is never shown as done.
    public var accountPushSwitch: AccountPushSwitch {
        guard let shown = preferences, let confirmed = confirmedPreferences else { return .unknown }
        if confirmed.channels.push { return .on }
        return shown.channels.push ? .turningOn : .off
    }
}
