import Foundation

// MARK: - Widget snapshot ownership (WP-ID-01B)
//
// The rule that decides whether a home-screen widget may draw the App Group
// snapshot at all: only when the snapshot names the account that is signed in
// on this device right now.
//
// The app's `SharedStateWriter` commits the producing account's fingerprint
// under `shared.ownerStamp` LAST on every flush, and removes it FIRST. The app
// publishes the signed-in account's fingerprint under
// `capture.accountFingerprint` when a session scope activates and clears it on
// every path out. A snapshot is the reader's only when both are well formed and
// equal; everything else — a legacy snapshot with no stamp, another account's
// stamp, nobody signed in, a malformed value, a suite this process cannot open
// — is the widget's unavailable presentation.
//
// The widget target compiles this file directly (it links no package, RF4), so
// this is the rule's second spelling; `Persistence.SharedSnapshotOwnership` is
// the first. `swift test --package-path SharedExtensionKit` runs THIS file, and
// `AppGroupSurfaceGuardTests.widgetAndPersistenceSpellTheOwnerRuleKeysTheSame`
// pins its literals to Persistence's. Nothing here writes, and nothing logs.
//
// Only the widget target ships this file; the Share and Action extensions do
// not compile it (see `SharedExtensionKit/Package.swift`).

enum WidgetSnapshotOwnership {

    /// Must equal `Persistence.SharedStateKeys.ownerStamp`.
    static let ownerStampKey = "shared.ownerStamp"
    /// Must equal `Persistence.SharedCaptureIdentityStore.fingerprintKey`.
    static let publishedIdentityKey = "capture.accountFingerprint"
    /// Must equal `Persistence.SharedStateKeys.unknownFields`.
    static let unknownFieldsKey = "shared.unknownFields"

    /// What the owner check found.
    enum Verdict: Equatable, Sendable {
        /// The stamp names the published account.
        case owned(account: String)
        /// Anything else; every reason draws the same unavailable view.
        case unavailable(Reason)
    }

    enum Reason: Equatable, Sendable {
        case suiteUnreadable
        case noOwnerStamp
        case malformedOwnerStamp
        case noPublishedIdentity
        case malformedPublishedIdentity
        case anotherAccountsSnapshot
    }

    /// The snapshot fields a publish could not vouch for. Mirrors
    /// `Persistence.SharedAppStateUnknownField`'s raw values.
    enum UnknownField: String, CaseIterable, Sendable {
        case dueReviewCount
        case goalProgressMinutes
        case continueReading
    }

    /// Whose snapshot `defaults` holds, measured against who is signed in.
    static func verdict(in defaults: UserDefaults?) -> Verdict {
        guard let defaults else { return .unavailable(.suiteUnreadable) }
        guard let stamp = defaults.object(forKey: ownerStampKey) else {
            return .unavailable(.noOwnerStamp)
        }
        guard let stamp = stamp as? String, isAccountFingerprint(stamp) else {
            return .unavailable(.malformedOwnerStamp)
        }
        guard let published = defaults.object(forKey: publishedIdentityKey) else {
            return .unavailable(.noPublishedIdentity)
        }
        guard let published = published as? String, isAccountFingerprint(published) else {
            return .unavailable(.malformedPublishedIdentity)
        }
        guard stamp == published else { return .unavailable(.anotherAccountsSnapshot) }
        return .owned(account: stamp)
    }

    /// 64 lowercase ASCII hex digits: a SHA-256 the app computed. The widget
    /// never sees the subject a fingerprint was made from.
    static func isAccountFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// The fields the stored marker names as unknown.
    ///
    /// No marker: nothing is unknown. A marker this build cannot read is not
    /// "nothing unknown" — every field it could have named is. A name this
    /// build does not know is ignored: it can only widen what a newer writer
    /// left unknown, never claim a value.
    static func unknownFields(in defaults: UserDefaults) -> Set<UnknownField> {
        guard let stored = defaults.object(forKey: unknownFieldsKey) else { return [] }
        guard let names = stored as? [String] else { return Set(UnknownField.allCases) }
        return Set(names.compactMap(UnknownField.init(rawValue:)))
    }

    // MARK: - Goal minutes belong to one device day (V4-05)

    /// Whether goal minutes published at `lastUpdated` may be stated at
    /// `instant`: only while both fall on the same calendar day in `zone` (the
    /// device's). The app publishes minutes only for the device's current day
    /// (`DailyGoalModel.publishableTodayMinutes`), so minutes stamped on an
    /// earlier day — yesterday's, or "Goal met!" from yesterday — are unknown.
    /// A stamp this day has not reached yet (a clock set back) is unknown too.
    static func goalMinutesAreCurrent(lastUpdated: Date, at instant: Date, in zone: TimeZone) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.isDate(lastUpdated, inSameDayAs: instant)
    }

    /// The goal timeline's entry dates from `now`: `now`, and the next start of
    /// day in `zone`, so the ring turns unknown at midnight without an app
    /// publish. A calendar day is added, never 24 hours: on a DST day those differ.
    static func goalTimelineDates(from now: Date, in zone: TimeZone) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else {
            return [now]
        }
        return [now, nextDay]
    }

    /// A count the server confirmed, or `nil` — never `0` — when it is unknown.
    ///
    /// Unknown means the marker names `field`, or the key is absent, or what is
    /// stored is not a whole number: the writer removes an unknown count's key,
    /// so absence carries no number either. A negative count is clamped to 0.
    static func confirmedCount(
        forKey key: String,
        field: UnknownField,
        in defaults: UserDefaults
    ) -> Int? {
        guard !unknownFields(in: defaults).contains(field),
              let value = defaults.object(forKey: key) as? Int else { return nil }
        return max(0, value)
    }
}
