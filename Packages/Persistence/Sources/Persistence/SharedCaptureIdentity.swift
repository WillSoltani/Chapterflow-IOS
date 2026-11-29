import Foundation

// MARK: - SharedCaptureIdentityStore

/// The token-free signal the Share and Action extensions read to name the
/// account a capture belongs to (D2-EXTENSION-ATTRIBUTION).
///
/// ### Why this exists at all
///
/// An extension is a separate process with its own entitlements. It is
/// deliberately not entitled to the app-private Keychain group the Cognito
/// token triple lives in — D2-AUTH-KEYCHAIN is `NO_EXTENSION_TOKEN_SHARING`,
/// and routing the tokens into the App Group Keychain to make a read work would
/// invert that decision rather than satisfy it. So the extension is told who is
/// signed in through the one surface it legitimately shares with the app: the
/// App Group.
///
/// ### What is published
///
/// The account's ``AccountFingerprint`` and nothing else. The App Group suite is
/// readable by both extensions and the widgets, so the Cognito subject itself
/// never goes in it; a domain-separated digest answers the only question a
/// capture needs answered — which account was signed in when it was made — and
/// leaves no reversible identifier behind. Nothing here is logged.
///
/// ### Lifetime
///
/// Published when a session scope activates, cleared on every path that leaves
/// a signed-out app, and removed by ``AppGroupAccountPurge`` with the rest of
/// the account's App Group content. A fingerprint must not outlive the session
/// that put it there: a stale one would let an extension stamp a capture with an
/// account nobody is signed into, which is the guess D2-EXTENSION-ATTRIBUTION
/// forbids. Absence is the fail-closed state — the capture is staged
/// unattributed, to be placed by asking on import (WP-EXT-02) and never by
/// assignment.
///
/// Absence is not evidence of a signed-out reader, and nothing may report it as
/// one: publishing happens when a scope activates, so the key is also missing on
/// a build that has never been cold-launched since upgrading and after a scope
/// failure clears it under a still-valid session. See
/// ``UnattributedCaptureReason/noPublishedIdentity``.
///
/// ### Capture session windows (CL-029)
///
/// Publishing also records the account's capture session window
/// (``CaptureSessionWindow``; OWNER_DECISIONS §O O10 addendum), which outlives
/// ``clear()``: the key answers "whom may a capture be stamped with now", the
/// window answers "whose session was this device in then", and an account's
/// erasure purges the unattributed captures staged inside its windows.
public struct SharedCaptureIdentityStore: Sendable {

    /// The App Group `UserDefaults` key. `SharedExtensionKit/ExtensionTokenCheck.swift`
    /// spells the same literal — the extension targets cannot link this package —
    /// and `ExtensionCaptureTests` fails when the two drift.
    public static let fingerprintKey = "capture.accountFingerprint"

    /// A published fingerprint is the lowercase hex of a SHA-256: 64 hex digits.
    /// Anything else in the key is a value this build did not write, and it is
    /// not an account.
    static func isWellFormed(_ fingerprint: String) -> Bool {
        fingerprint.count == 64
            && fingerprint.allSatisfy { $0.isNumber || ("a"..."f").contains($0) }
    }

    private let suiteName: String
    private let now: @Sendable () -> Date

    /// - Parameter suiteName: override for tests; the App Group suite by default.
    /// - Parameter now: the clock a window opens and closes by; a test fixes it.
    public init(suiteName: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.suiteName = suiteName ?? AppGroup.identifier
        self.now = now
    }

    private func suite() -> UserDefaults? { UserDefaults(suiteName: suiteName) }

    // MARK: - Publishing

    /// Names `accountSubject` as the account captures belong to on this device.
    ///
    /// Returns whether a RE-READ found the fingerprint published, not whether
    /// the write returned. An empty subject is not an account: it clears
    /// instead and reports that nothing was published, so a capture made
    /// afterwards is held rather than stamped with nothing.
    ///
    /// It also opens this account's capture session window, or keeps the one
    /// already open for it (a relaunch inside the same session), and closes any
    /// window still open for ANOTHER fingerprint: two accounts' sessions never
    /// overlap on one device. The window is recorded first, so a capture
    /// stamped with this fingerprint is never staged before its window opens.
    /// The return value speaks for the key only; a window that could not be
    /// recorded can only keep a capture from being purged, never purge one.
    @discardableResult
    public func publish(accountSubject: String) -> Bool {
        guard !accountSubject.isEmpty else {
            _ = clear()
            return false
        }
        guard let defaults = suite() else { return false }
        let fingerprint = AccountFingerprint.of(accountSubject: accountSubject)
        CaptureSessionWindows.open(for: fingerprint, at: now(), in: defaults)
        defaults.set(fingerprint, forKey: Self.fingerprintKey)
        return defaults.string(forKey: Self.fingerprintKey) == fingerprint
    }

    /// Closes every open capture session window at this instant, and returns
    /// whether a RE-READ found none still open.
    ///
    /// Called ONLY where an account's session ends authoritatively: a
    /// confirmed sign-out, a deleted or deactivated account's end, a switch to
    /// another account, an authoritative signed-out state. Never from
    /// ``clear()``: a scope that failed to build under a still-valid session
    /// clears the key, and a capture staged unattributed meanwhile was still
    /// staged inside that account's session.
    @discardableResult
    public func closeSessionWindows() -> Bool {
        guard let defaults = suite() else { return false }
        return CaptureSessionWindows.closeAll(at: now(), in: defaults)
    }

    /// The capture session windows recorded on this device, oldest first, or
    /// `nil` when the record cannot be read (unknown, never empty).
    public func sessionWindows() -> [CaptureSessionWindow]? {
        guard let defaults = suite() else { return nil }
        return CaptureSessionWindows.read(in: defaults)
    }

    /// Removes the published fingerprint and returns whether a RE-READ found it
    /// gone. A suite this process cannot open is unanswerable, which is never a
    /// cleared one.
    ///
    /// Never closes a capture session window (``closeSessionWindows()``).
    @discardableResult
    public func clear() -> Bool {
        guard let defaults = suite() else { return false }
        defaults.removeObject(forKey: Self.fingerprintKey)
        return defaults.object(forKey: Self.fingerprintKey) == nil
    }

    /// The fingerprint currently published, or `nil` when nothing well-formed is.
    public func publishedFingerprint() -> String? {
        guard let value = suite()?.string(forKey: Self.fingerprintKey),
              Self.isWellFormed(value) else { return nil }
        return value
    }
}

// MARK: - Capture session windows (CL-029)

/// One account's session on this device, as the capture purge sees it: when a
/// session scope first published the account's fingerprint, and when that
/// session ended authoritatively (`nil` while it has not).
///
/// A fingerprint digest and two timestamps, nothing else: no subject, no text.
/// It lives in the App Group suite beside the staged captures it scopes
/// (``CaptureSessionWindows/key``).
public struct CaptureSessionWindow: Codable, Sendable, Equatable {
    /// The account's ``AccountFingerprint``.
    public let fingerprint: String
    public let openedAt: Date
    /// When the session ended authoritatively; `nil` while it is open.
    public let closedAt: Date?

    public init(fingerprint: String, openedAt: Date, closedAt: Date?) {
        self.fingerprint = fingerprint
        self.openedAt = openedAt
        self.closedAt = closedAt
    }

    /// Whether `instant` lies inside this window, both ends included. An open
    /// window ends at `openWindowEnd`, the purge's own time. No widening for
    /// clock skew: the extension's `createdAt` is taken as written.
    public func contains(_ instant: Date, openWindowEnd: Date) -> Bool {
        instant >= openedAt && instant <= (closedAt ?? openWindowEnd)
    }
}

/// The capture session window record in the App Group suite.
///
/// Opened by ``SharedCaptureIdentityStore/publish(accountSubject:)``, closed by
/// ``SharedCaptureIdentityStore/closeSessionWindows()``, read by the account
/// purge through its own `staging` suite, and narrowed by it: only the erased
/// fingerprint's windows are removed, and only after the purge of its captures
/// was confirmed by a re-read (``AppGroupAccountPurge``).
public enum CaptureSessionWindows {

    /// The App Group `UserDefaults` key. In
    /// ``AppGroupAccountKeys/extensionStaging`` and NOT in
    /// ``AppGroupAccountKeys/removedWholesale``: another account's windows are
    /// its own and survive an erasure.
    public static let key = "capture.sessionWindows"

    /// The most windows kept. A capture staged inside a window dropped here is
    /// not purged by the window rule: it stays staged and is counted as
    /// residue, which keeps a receipt incomplete. Closed windows go first,
    /// oldest first; an open window is never dropped.
    public static let limit = 64

    /// The windows recorded in `defaults`, oldest first. `[]` when none was
    /// ever written; `nil` when the bytes cannot be read, which is unknown and
    /// never empty.
    public static func read(in defaults: UserDefaults) -> [CaptureSessionWindow]? {
        guard let object = defaults.object(forKey: key) else { return [] }
        guard let data = object as? Data,
              let windows = try? JSONDecoder().decode([CaptureSessionWindow].self, from: data)
        else { return nil }
        return windows
    }

    /// Opens a window for `fingerprint` at `instant` unless one is already
    /// open for it, and closes every window open for another fingerprint.
    /// Returns whether a re-read found the record written.
    ///
    /// An unreadable record is replaced: losing its windows can only keep a
    /// capture from being purged, never purge one.
    @discardableResult
    static func open(for fingerprint: String, at instant: Date, in defaults: UserDefaults) -> Bool {
        var alreadyOpen = false
        var windows = (read(in: defaults) ?? []).map { window in
            guard window.closedAt == nil else { return window }
            if window.fingerprint == fingerprint {
                alreadyOpen = true
                return window
            }
            return CaptureSessionWindow(fingerprint: window.fingerprint, openedAt: window.openedAt, closedAt: instant)
        }
        if !alreadyOpen {
            windows.append(CaptureSessionWindow(fingerprint: fingerprint, openedAt: instant, closedAt: nil))
        }
        return write(trimmed(windows), in: defaults)
    }

    /// Closes every open window at `instant`; returns whether a re-read found
    /// none open. A record that cannot be read has nothing this can close.
    @discardableResult
    static func closeAll(at instant: Date, in defaults: UserDefaults) -> Bool {
        guard let windows = read(in: defaults) else { return false }
        guard windows.contains(where: { $0.closedAt == nil }) else { return true }
        let closed = windows.map { window in
            window.closedAt == nil
                ? CaptureSessionWindow(fingerprint: window.fingerprint, openedAt: window.openedAt, closedAt: instant)
                : window
        }
        return write(closed, in: defaults)
    }

    /// Removes every window of `fingerprint` and keeps every other one;
    /// returns whether a re-read found none of its windows left and every
    /// other window still there. An unreadable record is refused (`false`):
    /// it may name the erased fingerprint, and overwriting it is not a removal
    /// this code can confirm.
    static func remove(of fingerprint: String, in defaults: UserDefaults) -> Bool {
        guard let windows = read(in: defaults) else { return false }
        let kept = windows.filter { $0.fingerprint != fingerprint }
        guard kept.count != windows.count else { return true }
        if kept.isEmpty {
            defaults.removeObject(forKey: key)
            return read(in: defaults) == []
        }
        return write(kept, in: defaults)
    }

    private static func trimmed(_ windows: [CaptureSessionWindow]) -> [CaptureSessionWindow] {
        var windows = windows
        while windows.count > limit, let oldestClosed = windows.firstIndex(where: { $0.closedAt != nil }) {
            windows.remove(at: oldestClosed)
        }
        return windows
    }

    /// Writes `windows` and returns whether a re-read found exactly them.
    private static func write(_ windows: [CaptureSessionWindow], in defaults: UserDefaults) -> Bool {
        guard let data = try? JSONEncoder().encode(windows) else { return false }
        defaults.set(data, forKey: key)
        return read(in: defaults) == windows
    }
}
