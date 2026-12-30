/// The account's push switch (the server's `channels.push`), as far as this device
/// knows it. The server sends pushes only while its own value is on.
public enum AccountPushSwitch: Sendable, Equatable {
    /// The server's values are not loaded, and this device owes it no change.
    case unknown
    /// The server has it off, also after it refused to turn it on.
    case off
    /// The reader turned it on; that is on its way, or waits for a connection.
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
                    + "Other push notifications, such as partner nudges, are off for your account."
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
        // The stored change is not observable. Each write to it that the settings
        // screens can cause also changes one of these two, so reading them here
        // makes the screen redraw.
        _ = (loadState, syncState)
        let isOnItsWay = pendingChange()?.patch.channelsPush == true
        guard let confirmed = confirmedPreferences else { return isOnItsWay ? .turningOn : .unknown }
        if confirmed.channels.push { return .on }
        return isOnItsWay ? .turningOn : .off
    }
}
