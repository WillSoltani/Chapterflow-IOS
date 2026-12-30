import Foundation

// MARK: - NotificationPreferencesPatch

/// The notification keys a user changed on this device and the server has not
/// yet confirmed: the body of `PATCH /book/me/settings` and the durable,
/// account-namespaced snapshot ``NotificationSettingsModel`` retains until the
/// server confirms it.
///
/// Only changed keys are carried. The server deep-merges the body into the
/// stored item (`settings/route.ts:28-43,109-121` at backend `f6c776d`), so an
/// unsent key keeps the value another client (the web) stored. Every key is a
/// server key: the deployed allowlist (`settings/route.ts:44-53` at `ef6f6a7ee`)
/// plus the native additions `quietHoursEnabled` and `marketingPush`
/// (`settings-patch-core.ts:40-65`). It never carries `readingReminderTime`,
/// `reviewReminderEnabled` or `badgeAlertsEnabled`.
public struct NotificationPreferencesPatch: Codable, Sendable, Equatable {
    public var channelsPush: Bool?
    public var channelsEmail: Bool?
    public var readingReminderEnabled: Bool?
    public var reminderTimeLocal: String?
    public var reminderTimezone: String?
    public var streakReminderEnabled: Bool?
    public var weeklyDigestEnabled: Bool?
    public var badgeCelebrationEnabled: Bool?
    public var achievementAlertsEnabled: Bool?
    public var quietHoursEnabled: Bool?
    public var quietHoursStart: String?
    public var quietHoursEnd: String?
    public var marketingPush: Bool?

    public init(
        channelsPush: Bool? = nil,
        channelsEmail: Bool? = nil,
        readingReminderEnabled: Bool? = nil,
        reminderTimeLocal: String? = nil,
        reminderTimezone: String? = nil,
        streakReminderEnabled: Bool? = nil,
        weeklyDigestEnabled: Bool? = nil,
        badgeCelebrationEnabled: Bool? = nil,
        achievementAlertsEnabled: Bool? = nil,
        quietHoursEnabled: Bool? = nil,
        quietHoursStart: String? = nil,
        quietHoursEnd: String? = nil,
        marketingPush: Bool? = nil
    ) {
        self.channelsPush = channelsPush
        self.channelsEmail = channelsEmail
        self.readingReminderEnabled = readingReminderEnabled
        self.reminderTimeLocal = reminderTimeLocal
        self.reminderTimezone = reminderTimezone
        self.streakReminderEnabled = streakReminderEnabled
        self.weeklyDigestEnabled = weeklyDigestEnabled
        self.badgeCelebrationEnabled = badgeCelebrationEnabled
        self.achievementAlertsEnabled = achievementAlertsEnabled
        self.quietHoursEnabled = quietHoursEnabled
        self.quietHoursStart = quietHoursStart
        self.quietHoursEnd = quietHoursEnd
        self.marketingPush = marketingPush
    }

    public var isEmpty: Bool { self == NotificationPreferencesPatch() }

    // MARK: - Diff

    /// The server keys whose values differ between `old` and `new`. A change to
    /// the reminder time or to any quiet-hours key also carries
    /// `reminderTimezone` = `deviceTimeZone` (the device's IANA zone), because the
    /// server reads both in that zone (`reading-reminder-cron.ts:322-323`,
    /// `push-fanout-core.ts:110`). ``NotificationPreferences/reviewReminderEnabled``
    /// is device-local and never part of a patch.
    public static func changes(
        from old: NotificationPreferences,
        to new: NotificationPreferences,
        deviceTimeZone: String
    ) -> NotificationPreferencesPatch {
        var patch = NotificationPreferencesPatch()
        if old.channels.push != new.channels.push { patch.channelsPush = new.channels.push }
        if old.channels.email != new.channels.email { patch.channelsEmail = new.channels.email }
        if old.readingReminderEnabled != new.readingReminderEnabled {
            patch.readingReminderEnabled = new.readingReminderEnabled
        }
        if old.reminderTimeLocal != new.reminderTimeLocal { patch.reminderTimeLocal = new.reminderTimeLocal }
        if old.streakReminderEnabled != new.streakReminderEnabled {
            patch.streakReminderEnabled = new.streakReminderEnabled
        }
        if old.weeklyDigestEnabled != new.weeklyDigestEnabled { patch.weeklyDigestEnabled = new.weeklyDigestEnabled }
        if old.badgeCelebrationEnabled != new.badgeCelebrationEnabled {
            patch.badgeCelebrationEnabled = new.badgeCelebrationEnabled
        }
        if old.achievementAlertsEnabled != new.achievementAlertsEnabled {
            patch.achievementAlertsEnabled = new.achievementAlertsEnabled
        }
        if old.quietHoursEnabled != new.quietHoursEnabled { patch.quietHoursEnabled = new.quietHoursEnabled }
        if old.quietHoursStart != new.quietHoursStart { patch.quietHoursStart = new.quietHoursStart }
        if old.quietHoursEnd != new.quietHoursEnd { patch.quietHoursEnd = new.quietHoursEnd }
        if old.marketingPush != new.marketingPush { patch.marketingPush = new.marketingPush }
        let zoneBearingChange = patch.reminderTimeLocal != nil || patch.quietHoursEnabled != nil
            || patch.quietHoursStart != nil || patch.quietHoursEnd != nil
        if zoneBearingChange {
            patch.reminderTimezone = deviceTimeZone
        } else if old.reminderTimezone != new.reminderTimezone {
            patch.reminderTimezone = new.reminderTimezone
        }
        return patch
    }

    // MARK: - Merge and apply

    /// `self` with every key `newer` carries replaced by `newer`'s value.
    public func merging(_ newer: NotificationPreferencesPatch) -> NotificationPreferencesPatch {
        NotificationPreferencesPatch(
            channelsPush: newer.channelsPush ?? channelsPush,
            channelsEmail: newer.channelsEmail ?? channelsEmail,
            readingReminderEnabled: newer.readingReminderEnabled ?? readingReminderEnabled,
            reminderTimeLocal: newer.reminderTimeLocal ?? reminderTimeLocal,
            reminderTimezone: newer.reminderTimezone ?? reminderTimezone,
            streakReminderEnabled: newer.streakReminderEnabled ?? streakReminderEnabled,
            weeklyDigestEnabled: newer.weeklyDigestEnabled ?? weeklyDigestEnabled,
            badgeCelebrationEnabled: newer.badgeCelebrationEnabled ?? badgeCelebrationEnabled,
            achievementAlertsEnabled: newer.achievementAlertsEnabled ?? achievementAlertsEnabled,
            quietHoursEnabled: newer.quietHoursEnabled ?? quietHoursEnabled,
            quietHoursStart: newer.quietHoursStart ?? quietHoursStart,
            quietHoursEnd: newer.quietHoursEnd ?? quietHoursEnd,
            marketingPush: newer.marketingPush ?? marketingPush
        )
    }

    /// `base` with every key this patch carries laid over it.
    public func applied(to base: NotificationPreferences) -> NotificationPreferences {
        var result = base
        if let channelsPush { result.channels.push = channelsPush }
        if let channelsEmail { result.channels.email = channelsEmail }
        if let readingReminderEnabled { result.readingReminderEnabled = readingReminderEnabled }
        if let reminderTimeLocal { result.reminderTimeLocal = reminderTimeLocal }
        if let reminderTimezone { result.reminderTimezone = reminderTimezone }
        if let streakReminderEnabled { result.streakReminderEnabled = streakReminderEnabled }
        if let weeklyDigestEnabled { result.weeklyDigestEnabled = weeklyDigestEnabled }
        if let badgeCelebrationEnabled { result.badgeCelebrationEnabled = badgeCelebrationEnabled }
        if let achievementAlertsEnabled { result.achievementAlertsEnabled = achievementAlertsEnabled }
        if let quietHoursEnabled { result.quietHoursEnabled = quietHoursEnabled }
        if let quietHoursStart { result.quietHoursStart = quietHoursStart }
        if let quietHoursEnd { result.quietHoursEnd = quietHoursEnd }
        if let marketingPush { result.marketingPush = marketingPush }
        return result
    }

    // MARK: - Confirmation

    /// Whether `server` (the PATCH response's `settings.notifications`) holds
    /// every value this patch sent. Only then is the save confirmed.
    public func isConfirmed(by server: NotificationPreferences) -> Bool {
        applied(to: server) == server
    }

    /// The keys of `self` that still need sending after `sent` was confirmed:
    /// a key is dropped only when `self` still holds the value that was sent
    /// (a newer change to the same key, made while `sent` was in flight, stays).
    public func removingConfirmed(_ sent: NotificationPreferencesPatch) -> NotificationPreferencesPatch {
        func keep<Value: Equatable>(_ current: Value?, _ sentValue: Value?) -> Value? {
            current == sentValue ? nil : current
        }
        return NotificationPreferencesPatch(
            channelsPush: keep(channelsPush, sent.channelsPush),
            channelsEmail: keep(channelsEmail, sent.channelsEmail),
            readingReminderEnabled: keep(readingReminderEnabled, sent.readingReminderEnabled),
            reminderTimeLocal: keep(reminderTimeLocal, sent.reminderTimeLocal),
            reminderTimezone: keep(reminderTimezone, sent.reminderTimezone),
            streakReminderEnabled: keep(streakReminderEnabled, sent.streakReminderEnabled),
            weeklyDigestEnabled: keep(weeklyDigestEnabled, sent.weeklyDigestEnabled),
            badgeCelebrationEnabled: keep(badgeCelebrationEnabled, sent.badgeCelebrationEnabled),
            achievementAlertsEnabled: keep(achievementAlertsEnabled, sent.achievementAlertsEnabled),
            quietHoursEnabled: keep(quietHoursEnabled, sent.quietHoursEnabled),
            quietHoursStart: keep(quietHoursStart, sent.quietHoursStart),
            quietHoursEnd: keep(quietHoursEnd, sent.quietHoursEnd),
            marketingPush: keep(marketingPush, sent.marketingPush)
        )
    }
}

// MARK: - NotificationSettingsUpdate (wire body for PATCH /book/me/settings)

/// `{"notifications": {...}}` carrying exactly the patch's keys, under the
/// server's names; `channels` is present only when a channel changed, and holds
/// only the changed channel. The canonical producer body is the W1 registry
/// fixture `settings.patch:patchnotificationsettings`
/// (`native-contract-registry.ts:2513-2531` at backend `f6c776d`).
struct NotificationSettingsUpdate: Encodable, Sendable {
    let patch: NotificationPreferencesPatch

    private enum TopKeys: String, CodingKey {
        case notifications
    }

    /// The server's notification key names (`settings-patch-core.ts:54-65`).
    enum NotificationKeys: String, CodingKey, CaseIterable {
        case channels
        case readingReminderEnabled
        case reminderTimeLocal
        case reminderTimezone
        case streakReminderEnabled
        case weeklyDigestEnabled
        case badgeCelebrationEnabled
        case achievementAlertsEnabled
        case quietHoursEnabled
        case quietHoursStart
        case quietHoursEnd
        case marketingPush
    }

    private enum ChannelKeys: String, CodingKey {
        case push
        case email
    }

    func encode(to encoder: any Encoder) throws {
        var top = encoder.container(keyedBy: TopKeys.self)
        var body = top.nestedContainer(keyedBy: NotificationKeys.self, forKey: .notifications)
        if patch.channelsPush != nil || patch.channelsEmail != nil {
            var channels = body.nestedContainer(keyedBy: ChannelKeys.self, forKey: .channels)
            try channels.encodeIfPresent(patch.channelsPush, forKey: .push)
            try channels.encodeIfPresent(patch.channelsEmail, forKey: .email)
        }
        try body.encodeIfPresent(patch.readingReminderEnabled, forKey: .readingReminderEnabled)
        try body.encodeIfPresent(patch.reminderTimeLocal, forKey: .reminderTimeLocal)
        try body.encodeIfPresent(patch.reminderTimezone, forKey: .reminderTimezone)
        try body.encodeIfPresent(patch.streakReminderEnabled, forKey: .streakReminderEnabled)
        try body.encodeIfPresent(patch.weeklyDigestEnabled, forKey: .weeklyDigestEnabled)
        try body.encodeIfPresent(patch.badgeCelebrationEnabled, forKey: .badgeCelebrationEnabled)
        try body.encodeIfPresent(patch.achievementAlertsEnabled, forKey: .achievementAlertsEnabled)
        try body.encodeIfPresent(patch.quietHoursEnabled, forKey: .quietHoursEnabled)
        try body.encodeIfPresent(patch.quietHoursStart, forKey: .quietHoursStart)
        try body.encodeIfPresent(patch.quietHoursEnd, forKey: .quietHoursEnd)
        try body.encodeIfPresent(patch.marketingPush, forKey: .marketingPush)
    }
}

// MARK: - Retained change record

/// The durable record of a change the server has not confirmed: the changed server keys to send, and the
/// keys the server permanently refused (``held``, with its ``rejection``), which stay shown and unsent across
/// launches. A record an earlier build wrote with a rejection and no `held` holds its whole patch refused.
struct PendingPreferenceChange: Codable, Equatable {
    var patch: NotificationPreferencesPatch
    var rejection: NotificationSettingsModel.Failure?
    var held: NotificationPreferencesPatch?
    /// What the screen lays over the confirmed values: a later edit wins over a refused value.
    var shown: NotificationPreferencesPatch { (held ?? NotificationPreferencesPatch()).merging(patch) }
}
