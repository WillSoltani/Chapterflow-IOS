import Foundation

/// Reads the current ``SharedAppStateSnapshot`` from the App Group `UserDefaults` suite.
///
/// Two reads, and only one of them is for showing values:
///
/// - ``loadOwned()`` (WP-ID-01B) answers with the snapshot only when the App
///   Group proves the account that wrote it is the account published as signed
///   in on this device right now (``SharedSnapshotOwnership``). Every production
///   reader outside this package calls it; `AppGroupSurfaceGuardTests` scans the
///   sources for anything that does not.
/// - ``load()`` reads the stored keys with no owner check at all. It is this
///   package's own view of what is on disk — the writer's tests and the erasure's
///   re-reads use it — and it must never reach a screen: it will happily return
///   a signed-out account's book, or the previous account's streak.
///
/// Reading is always synchronous and non-throwing: any missing, corrupt, or
/// unrecognised field degrades to a safe default rather than crashing.
public struct SharedStateReader: @unchecked Sendable { // UserDefaults is thread-safe

    private let defaults: UserDefaults
    /// The suite as opened, or `nil` when this process cannot open it. The
    /// owned read answers from this, never from the `.standard` fallback.
    private let suite: UserDefaults?

    /// Creates a reader backed by the given `UserDefaults` suite name.
    ///
    /// - Parameter suiteName: Override for tests; uses the App Group suite by default.
    public init(suiteName: String? = nil) {
        self.suite = UserDefaults(suiteName: suiteName ?? AppGroup.identifier)
        self.defaults = suite ?? .standard
    }

    // MARK: - Public API

    /// Whose snapshot the App Group holds, measured against who is signed in.
    public func ownership() -> SharedSnapshotOwnership {
        SharedSnapshotOwnership.evaluate(in: suite)
    }

    /// The snapshot, when — and only when — it is the signed-in account's own.
    ///
    /// `nil` is the unavailable answer: no stamp (a legacy, ownerless snapshot),
    /// a stamp for another account, no published identity (signed out, or a
    /// scope that has not activated), a malformed value in either key, or a
    /// suite this process cannot open. A caller draws nothing from it.
    ///
    /// The owner is measured before AND after the fields are read, so a flush
    /// for a different account that starts while this reads — it removes the
    /// stamp first — makes the answer `nil` rather than a mix of two accounts.
    ///
    /// Unknown is not zero: a count the writer marked unknown, or whose key is
    /// absent, comes back named in ``SharedAppStateSnapshot/unknownFields``, so
    /// ``SharedAppStateSnapshot/confirmedDueReviewCount`` and
    /// ``SharedAppStateSnapshot/confirmedGoalProgressMinutes`` answer `nil`.
    public func loadOwned() -> SharedAppStateSnapshot? {
        guard case .owned(let owner) = ownership() else { return nil }
        var snapshot = load()
        guard ownership() == .owned(accountFingerprint: owner) else { return nil }
        if defaults.object(forKey: SharedStateKeys.dueReviewCount) as? Int == nil {
            snapshot.unknownFields.insert(.dueReviewCount)
        }
        if defaults.object(forKey: SharedStateKeys.goalProgressMinutes) as? Int == nil {
            snapshot.unknownFields.insert(.goalProgressMinutes)
        }
        return snapshot
    }

    /// Loads and returns the stored snapshot with NO owner check.
    ///
    /// Every field is read leniently — a missing or invalid value degrades to a
    /// sane default. This method never throws, never force-unwraps, never
    /// crashes. Production code outside Persistence calls ``loadOwned()``.
    public func load() -> SharedAppStateSnapshot {
        let streakDays = max(0, defaults.integer(forKey: SharedStateKeys.streakDays))
        let longestStreak = max(0, defaults.integer(forKey: SharedStateKeys.longestStreak))
        let streakShieldsHeld = max(0, defaults.integer(forKey: SharedStateKeys.streakShieldsHeld))
        let streakAtRisk = defaults.bool(forKey: SharedStateKeys.streakAtRisk)
        let dueReviewCount = max(0, defaults.integer(forKey: SharedStateKeys.dueReviewCount))
        let rawGoal = defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int
        let dailyGoalMinutes = rawGoal.map {
            DailyGoalStore.tiers.contains($0) ? $0 : DailyGoalStore.defaultGoalMinutes
        } ?? DailyGoalStore.defaultGoalMinutes
        let goalProgressMinutes = max(0, defaults.integer(forKey: SharedStateKeys.goalProgressMinutes))
        let rawTimestamp = defaults.object(forKey: SharedStateKeys.lastUpdated) as? Double
        let lastUpdated = rawTimestamp.map { Date(timeIntervalSince1970: $0) } ?? .distantPast

        // Read the card as it was STORED, before any clamping: the stamp the
        // writer committed covers the stored values, so recomputing it from
        // corrected ones would fail an intact card.
        var snapshot = SharedAppStateSnapshot(
            streakDays: streakDays,
            longestStreak: longestStreak,
            streakShieldsHeld: streakShieldsHeld,
            streakAtRisk: streakAtRisk,
            continueBookId: defaults.string(forKey: SharedStateKeys.continueBookId),
            continueBookTitle: defaults.string(forKey: SharedStateKeys.continueBookTitle),
            continueBookCoverEmoji: defaults.string(forKey: SharedStateKeys.continueBookCoverEmoji),
            continueBookCoverColor: defaults.string(forKey: SharedStateKeys.continueBookCoverColor),
            continueBookArtworkFingerprint: defaults.string(
                forKey: SharedStateKeys.continueBookArtworkFingerprint
            ),
            continueChapterNumber: defaults.object(
                forKey: SharedStateKeys.continueChapterNumber
            ) as? Int,
            continueProgress: defaults.object(forKey: SharedStateKeys.continueProgress) as? Double,
            dueReviewCount: dueReviewCount,
            dailyGoalMinutes: dailyGoalMinutes,
            goalProgressMinutes: goalProgressMinutes,
            lastUpdated: lastUpdated,
            unknownFields: Self.storedUnknownFields(in: defaults)
        )

        // A stamp that disagrees with the fields around it means those fields
        // do not belong to one another — a write this reader arrived in the
        // middle of, or one a suspended process never finished. The values are
        // individually well-formed and jointly a lie, so the card goes rather
        // than the widget rendering a title over the previous book's cover.
        //
        // No stamp at all is a snapshot written before this key existed. It is
        // read as it always was; the widget treats an unstamped card as having
        // no artwork, so the worst it can show is the generated cover.
        if let stored = defaults.string(forKey: SharedStateKeys.continueIdentityStamp),
           stored != snapshot.continueIdentityStamp {
            snapshot.dropContinueIdentity()
        }
        snapshot.continueProgress = snapshot.continueProgress.map { max(0, min(1, $0)) }
        return snapshot
    }

    /// The fields the stored marker names. A marker this build cannot read is
    /// not "nothing unknown": every field it could have named is unknown.
    static func storedUnknownFields(in defaults: UserDefaults) -> Set<SharedAppStateUnknownField> {
        guard let stored = defaults.object(forKey: SharedStateKeys.unknownFields) else { return [] }
        guard let names = stored as? [String] else { return Set(SharedAppStateUnknownField.allCases) }
        return Set(names.compactMap(SharedAppStateUnknownField.init(rawValue:)))
    }
}

// MARK: - The owner rule (WP-ID-01B)

/// Whether the App Group snapshot is the signed-in account's own.
///
/// The writer commits ``SharedStateKeys/ownerStamp`` — the producing account's
/// ``AccountFingerprint`` — LAST on every flush, and removes it FIRST. The app
/// publishes the signed-in account's fingerprint under
/// ``SharedCaptureIdentityStore/fingerprintKey`` when a session scope activates
/// and clears it on every path out. A snapshot is the reader's only when both
/// are well formed (64 lowercase hex digits) and equal.
///
/// This is Persistence's spelling of the rule. The widget target cannot link
/// this package (RF4), so `SharedExtensionKit/WidgetSnapshotOwnership.swift`
/// spells it a second time, behaviour-tested by `SharedExtensionKitTests`;
/// `AppGroupSurfaceGuardTests` pins the key literals of the two together.
public enum SharedSnapshotOwnership: Equatable, Sendable {
    /// The stamp names the published account.
    case owned(accountFingerprint: String)
    /// Anything else. The reason is for diagnostics and tests; every reason
    /// draws the same unavailable presentation.
    case unavailable(SharedSnapshotUnavailability)

    static func evaluate(in suite: UserDefaults?) -> SharedSnapshotOwnership {
        guard let suite else { return .unavailable(.suiteUnreadable) }
        guard let stamp = suite.object(forKey: SharedStateKeys.ownerStamp) else {
            return .unavailable(.noOwnerStamp)
        }
        guard let stamp = stamp as? String, isAccountFingerprint(stamp) else {
            return .unavailable(.malformedOwnerStamp)
        }
        guard let published = suite.object(forKey: SharedCaptureIdentityStore.fingerprintKey) else {
            return .unavailable(.noPublishedIdentity)
        }
        guard let published = published as? String, isAccountFingerprint(published) else {
            return .unavailable(.malformedPublishedIdentity)
        }
        guard stamp == published else { return .unavailable(.anotherAccountsSnapshot) }
        return .owned(accountFingerprint: stamp)
    }

    /// The fingerprint published as signed in, or `nil` when none is, or when
    /// what is there is not one.
    static func publishedIdentity(in suite: UserDefaults) -> String? {
        guard let value = suite.object(forKey: SharedCaptureIdentityStore.fingerprintKey) as? String,
              isAccountFingerprint(value) else { return nil }
        return value
    }

    /// 64 lowercase ASCII hex digits — the shape `AccountFingerprint.of` writes.
    static func isAccountFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

/// Why a snapshot is not the signed-in account's.
public enum SharedSnapshotUnavailability: Equatable, Sendable {
    /// This process cannot open the App Group suite. Unanswerable, not empty.
    case suiteUnreadable
    /// No owner stamp: a snapshot written before WP-ID-01B, or a flush that
    /// stopped before its commit. Quarantined, never attributed.
    case noOwnerStamp
    case malformedOwnerStamp
    /// Nobody is published as signed in.
    case noPublishedIdentity
    case malformedPublishedIdentity
    /// The stamp names a different account from the one signed in.
    case anotherAccountsSnapshot
}

/// Where a ``SharedStateWriter`` learns which account it writes for (WP-ID-01B).
public enum SharedStateOwnerBinding: Sendable {
    /// The account published under ``SharedCaptureIdentityStore/fingerprintKey``
    /// in the writer's own suite — the App Group, in production. Read when a
    /// write is enqueued and again when it lands; a write whose account is no
    /// longer the published one is dropped.
    case publishedCaptureIdentity
    /// No owner: a test or a preview writing a suite of its own. It commits no
    /// owner stamp, so nothing it writes is ever shown by an owned reader.
    case unowned
}
