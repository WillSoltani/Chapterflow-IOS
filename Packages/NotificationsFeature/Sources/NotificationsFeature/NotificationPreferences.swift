import Foundation

// MARK: - NotificationPreferences

/// The server's notification preference block, `settings.notifications` of
/// `GET /book/me/settings` (deployed `app/app/api/book/me/settings/route.ts:81-91`,
/// backend `f6c776d` `:45-55`: `{"settings": {...} | null, "updatedAt": ... | null}`).
///
/// A value of this type is always either server-confirmed (decoded from a GET or
/// PATCH response) or a server-confirmed value with this device's retained,
/// not-yet-synced changes laid over it (``NotificationSettingsModel``). The client
/// never invents one: a key the server did not send takes the value the server
/// itself enforces when that key is absent (``NotificationPreferences/AbsentKey``),
/// and a failed load produces no value at all.
///
/// Property names are the server's key names (OD-14), except
/// ``reviewReminderEnabled``, which has no server key and lives on this device.
public struct NotificationPreferences: Sendable, Equatable {

    // MARK: - Sub-types

    /// `settings.notifications.channels`. The web client also stores `inApp`
    /// (`notifications-repo.ts:114`); iOS neither renders nor sends it.
    public struct Channels: Sendable, Equatable {
        /// Server key `channels.push`.
        public var push: Bool
        /// Server key `channels.email`.
        public var email: Bool

        public init(push: Bool = AbsentKey.channelsPush, email: Bool = AbsentKey.channelsEmail) {
            self.push = push
            self.email = email
        }
    }

    // MARK: - Properties (server keys)

    public var channels: Channels
    /// Server key `readingReminderEnabled`.
    public var readingReminderEnabled: Bool
    /// Server key `reminderTimeLocal`: 24-hour `"HH:MM"` local time, e.g. `"20:00"`.
    public var reminderTimeLocal: String
    /// Server key `reminderTimezone`: the IANA zone `reminderTimeLocal` and the
    /// quiet-hours window are read in.
    public var reminderTimezone: String
    /// Server key `streakReminderEnabled`.
    public var streakReminderEnabled: Bool
    /// Server key `weeklyDigestEnabled`.
    public var weeklyDigestEnabled: Bool
    /// Server key `badgeCelebrationEnabled`. On the server it gates the
    /// celebration email category (`email-compliance-core.ts:263-268`), not
    /// badge pushes.
    public var badgeCelebrationEnabled: Bool
    /// Server key `achievementAlertsEnabled`. The celebration email category is
    /// sent only while it AND ``badgeCelebrationEnabled`` are not `false`
    /// (`email-compliance-core.ts:263-269`); the "celebration" unsubscribe link
    /// sets both `false` (`email/unsubscribe/route.ts:92-94`).
    public var achievementAlertsEnabled: Bool
    /// Server key `quietHoursEnabled` (native addition, `settings-patch-core.ts:40-43`).
    /// The server suppresses a push only while this is `true` and both times are
    /// well-formed `HH:MM` (`push-fanout-core.ts:102-112`).
    public var quietHoursEnabled: Bool
    /// Server key `quietHoursStart` (`HH:MM`, inclusive); `nil` when the server stores none.
    public var quietHoursStart: String?
    /// Server key `quietHoursEnd` (`HH:MM`, exclusive); `nil` when the server stores none.
    /// May be earlier than ``quietHoursStart`` to span midnight (e.g. 22:00 → 08:00).
    public var quietHoursEnd: String?
    /// Server key `marketingPush` (native addition, `settings-patch-core.ts:40-43`):
    /// the separate opt-in for promotional (announcement) pushes
    /// (`push-fanout-core.ts:115,184`).
    public var marketingPush: Bool

    // MARK: - Device-local

    /// Whether this device schedules local review-due reminders. There is no
    /// server key (`settings-patch-core.ts:54-65` has none), so the value is
    /// never decoded from or sent to the server: ``NotificationSettingsModel``
    /// keeps it in the signed-in account's namespaced store on this device.
    public var reviewReminderEnabled: Bool

    // MARK: - Init

    /// Every parameter defaults to the value the server enforces when that key is
    /// absent (``AbsentKey``), so `NotificationPreferences()` is exactly what the
    /// server applies to a user with no stored notification settings.
    public init(
        channels: Channels = Channels(),
        readingReminderEnabled: Bool = AbsentKey.readingReminderEnabled,
        reminderTimeLocal: String = AbsentKey.reminderTimeLocal,
        reminderTimezone: String = AbsentKey.reminderTimezone,
        streakReminderEnabled: Bool = AbsentKey.streakReminderEnabled,
        reviewReminderEnabled: Bool = DeviceLocalDefault.reviewReminderEnabled,
        badgeCelebrationEnabled: Bool = AbsentKey.badgeCelebrationEnabled,
        achievementAlertsEnabled: Bool = AbsentKey.achievementAlertsEnabled,
        weeklyDigestEnabled: Bool = AbsentKey.weeklyDigestEnabled,
        quietHoursEnabled: Bool = AbsentKey.quietHoursEnabled,
        quietHoursStart: String? = AbsentKey.quietHoursStart,
        quietHoursEnd: String? = AbsentKey.quietHoursEnd,
        marketingPush: Bool = AbsentKey.marketingPush
    ) {
        self.channels = channels
        self.readingReminderEnabled = readingReminderEnabled
        self.reminderTimeLocal = reminderTimeLocal
        self.reminderTimezone = reminderTimezone
        self.streakReminderEnabled = streakReminderEnabled
        self.reviewReminderEnabled = reviewReminderEnabled
        self.badgeCelebrationEnabled = badgeCelebrationEnabled
        self.achievementAlertsEnabled = achievementAlertsEnabled
        self.weeklyDigestEnabled = weeklyDigestEnabled
        self.quietHoursEnabled = quietHoursEnabled
        self.quietHoursStart = quietHoursStart
        self.quietHoursEnd = quietHoursEnd
        self.marketingPush = marketingPush
    }

    /// What the server enforces for a user whose settings item, or whose
    /// `notifications` block, is absent (`{"settings": null}` from a user with no
    /// settings item, `settings/route.ts:51`).
    public static let serverEnforcedWhenAbsent = NotificationPreferences()

    /// The Celebration Emails row: on only while the server would send the
    /// celebration category, i.e. both of its keys are on
    /// (`email-compliance-core.ts:263-269`). Turning it on turns both on (a key
    /// already on is not re-sent, ``NotificationPreferencesPatch``); turning it
    /// off turns ``badgeCelebrationEnabled`` off, which alone stops the category.
    public var celebrationEmailsEnabled: Bool {
        get { badgeCelebrationEnabled && achievementAlertsEnabled }
        set {
            badgeCelebrationEnabled = newValue
            if newValue { achievementAlertsEnabled = true }
        }
    }

    /// Whether quiet hours are in force: the flag is `true` and both times are
    /// well-formed `HH:MM`, the same rule the server's push gate applies
    /// (`push-fanout-core.ts:102-112`). An absent or `false` flag never suppresses,
    /// even with both times stored.
    public var quietHoursInForce: Bool {
        guard quietHoursEnabled,
              let start = quietHoursStart, let end = quietHoursEnd else { return false }
        return Self.isWellFormedTime(start) && Self.isWellFormedTime(end)
    }

    /// `^([01]\d|2[0-3]):[0-5]\d$`, the server's quiet-hours time pattern
    /// (`settings-patch-core.ts:68`).
    public static func isWellFormedTime(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]) else { return false }
        return (0...23).contains(hour) && (0...59).contains(minute)
    }
}

// MARK: - Absent-key table (the ONE place client code decides what absence means)

extension NotificationPreferences {

    /// The value the server enforces for each notification key when the stored
    /// block lacks it. Every row cites the backend source at the W5 backend base
    /// `f6c776d` (branch `wave-backend-integration`, which carries
    /// W1-BE-PROFILE-PREFS and W1-BE-INFRA-IAP). Absence is not one thing: some
    /// readers test `=== true` (absent = off), others `=== false` / `!== false`
    /// (absent = on). A change to any row needs a matching server citation.
    public enum AbsentKey {
        /// Off: the push gate is `channels?.push === true`
        /// (`app/app/api/book/_lib/push-fanout-core.ts:114`).
        public static let channelsPush = false
        /// Off: `emailChannelConsented` is `channels?.email === true`
        /// (`infra/lambda/lib/email-consent.ts:10`; in-app path
        /// `app/app/api/book/_lib/notifications-repo.ts:158`).
        public static let channelsEmail = false
        /// Off: the cron skips `!notifPrefs.readingReminderEnabled`
        /// (`infra/lambda/reading-reminder-cron.ts:317`).
        public static let readingReminderEnabled = false
        /// `"20:00"`: `reminderTimeLocal ?? "20:00"` (`infra/lambda/reading-reminder-cron.ts:322`).
        public static let reminderTimeLocal = "20:00"
        /// `"UTC"`: `reminderTimezone ?? "UTC"` (`infra/lambda/reading-reminder-cron.ts:323`).
        public static let reminderTimezone = "UTC"
        /// On: skipped only when `streakReminderEnabled === false`
        /// (`infra/lambda/lib/streak-at-risk.ts:64`).
        public static let streakReminderEnabled = true
        /// On: skipped only when `weeklyDigestEnabled === false`
        /// (`infra/lambda/lib/weekly-digest.ts:48`).
        public static let weeklyDigestEnabled = true
        /// On: `badgeCelebrationEnabled !== false`
        /// (`app/app/api/book/_lib/email-compliance-core.ts:267`;
        /// `infra/lambda/lib/commitment-followup.ts:106`).
        public static let badgeCelebrationEnabled = true
        /// On: `achievementAlertsEnabled !== false`
        /// (`app/app/api/book/_lib/email-compliance-core.ts:268`).
        public static let achievementAlertsEnabled = true
        /// Off, even when both times are stored: quiet hours apply only when
        /// `quietHoursEnabled === true` (`app/app/api/book/_lib/push-fanout-core.ts:102`;
        /// W1-BE-INFRA-IAP invariant 7).
        public static let quietHoursEnabled = false
        /// None stored: the server reads only what is stored and requires a
        /// well-formed `HH:MM` (`push-fanout-core.ts:103-105`).
        public static let quietHoursStart: String? = nil
        /// None stored (`push-fanout-core.ts:103-105`).
        public static let quietHoursEnd: String? = nil
        /// Off: promotional pushes need `marketingPush === true`
        /// (`app/app/api/book/_lib/push-fanout-core.ts:115,184`; W1-BE-INFRA-IAP invariant 8).
        public static let marketingPush = false
    }

    /// Defaults for values that live only on this device (no server source).
    public enum DeviceLocalDefault {
        /// On: the local review-due reminder's behaviour before any choice is
        /// made on this device (the scheduler's own default since `ea093c9`).
        public static let reviewReminderEnabled = true
    }
}

// MARK: - Decoding (server shape → value, through the absent-key table)

extension NotificationPreferences: Decodable {

    private enum CodingKeys: String, CodingKey {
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

    /// `channels` as stored: either key may be absent (absent-key table).
    private struct ChannelsWire: Decodable {
        let push: Bool?
        let email: Bool?
    }

    /// Decodes a stored block. A missing or `null` key takes its ``AbsentKey``
    /// row. A key with the wrong type is a decode failure (the load is unknown),
    /// never a silent default. Keys iOS does not render (the web's
    /// `notificationsEnabled`, `reminderSchedule`, ...) are ignored.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let channelBlock = try container.decodeIfPresent(ChannelsWire.self, forKey: .channels)
        channels = Channels(
            push: channelBlock?.push ?? AbsentKey.channelsPush,
            email: channelBlock?.email ?? AbsentKey.channelsEmail
        )
        readingReminderEnabled = try container.decodeIfPresent(Bool.self, forKey: .readingReminderEnabled)
            ?? AbsentKey.readingReminderEnabled
        reminderTimeLocal = try container.decodeIfPresent(String.self, forKey: .reminderTimeLocal)
            ?? AbsentKey.reminderTimeLocal
        reminderTimezone = try container.decodeIfPresent(String.self, forKey: .reminderTimezone)
            ?? AbsentKey.reminderTimezone
        streakReminderEnabled = try container.decodeIfPresent(Bool.self, forKey: .streakReminderEnabled)
            ?? AbsentKey.streakReminderEnabled
        weeklyDigestEnabled = try container.decodeIfPresent(Bool.self, forKey: .weeklyDigestEnabled)
            ?? AbsentKey.weeklyDigestEnabled
        badgeCelebrationEnabled = try container.decodeIfPresent(Bool.self, forKey: .badgeCelebrationEnabled)
            ?? AbsentKey.badgeCelebrationEnabled
        achievementAlertsEnabled = try container.decodeIfPresent(Bool.self, forKey: .achievementAlertsEnabled)
            ?? AbsentKey.achievementAlertsEnabled
        quietHoursEnabled = try container.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled)
            ?? AbsentKey.quietHoursEnabled
        quietHoursStart = try container.decodeIfPresent(String.self, forKey: .quietHoursStart)
            ?? AbsentKey.quietHoursStart
        quietHoursEnd = try container.decodeIfPresent(String.self, forKey: .quietHoursEnd)
            ?? AbsentKey.quietHoursEnd
        marketingPush = try container.decodeIfPresent(Bool.self, forKey: .marketingPush)
            ?? AbsentKey.marketingPush
        reviewReminderEnabled = DeviceLocalDefault.reviewReminderEnabled
    }
}

// MARK: - UserSettingsResponse (GET and PATCH /book/me/settings)

/// The settings response: `{"settings": {"notifications": {...}, ...} | null,
/// "updatedAt": "<iso>" | null}` for GET (`settings/route.ts:45-55` at `f6c776d`)
/// and `{"settings": <merged>, "updatedAt": "<iso>"}` for PATCH (`:123-126`).
/// Other top-level settings blocks are ignored.
struct UserSettingsResponse: Decodable, Sendable {
    struct SettingsBlock: Decodable, Sendable {
        let notifications: NotificationPreferences?
    }

    let settings: SettingsBlock?

    /// The notification block the server holds, through the absent-key table
    /// when the item or the block is absent. Only a decode failure (thrown by
    /// `init(from:)`) is unknown.
    var notificationPreferences: NotificationPreferences {
        settings?.notifications ?? .serverEnforcedWhenAbsent
    }
}
