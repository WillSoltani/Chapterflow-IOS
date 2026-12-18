import Foundation
import Testing

// MARK: - HostPreferencesDomain

/// Whether THIS host can keep a `UserDefaults` suite write at all.
///
/// The App Group outbox is a preferences domain, and a confirmed commit is a
/// write the suite reported as persisted and a re-read found. Both halves are
/// the host's to provide, and a host can stop providing them: on a machine
/// whose preferences daemon will not take a suite write, `set` is accepted,
/// `synchronize()` returns `false`, no property list appears, and a second
/// process reading the same suite sees nothing. `AppGroupOutboxStorage`
/// returns that `synchronize()`, so ``ExtensionOutbox/commit(_:)`` refuses —
/// correctly, because nothing was kept and the main app would never find the
/// row. A test that asserts `.committed` there fails for the host's reason
/// while naming the writer's.
///
/// So the capability is established first, and through the RAW suite API: this
/// probe never calls `ExtensionOutbox` or `AppGroupOutboxStorage`, so a writer
/// that broke cannot switch the tests that would catch it off.
///
/// Deliberately duplicated in `SharedExtensionKitTests`. The two test trees
/// cannot share a type — that is the whole reason the extension writer is a
/// package of its own — and each has to be able to say why it skipped.
enum HostPreferencesDomain {

    /// What a test says instead of blaming the writer.
    static let cannotPersist: Comment = """
    this host cannot persist a preferences domain: a sentinel written straight \
    through UserDefaults(suiteName:) was not reported persisted and did not read \
    back, so nothing here can tell a writer that wrongly refused a save from a \
    host that kept nothing
    """

    /// Probed once per run, on a suite of its own that is torn down again, so
    /// the answer is about the host and not about a suite a test is using.
    static let canPersist: Bool = probeAFreshSuite()

    private static func probeAFreshSuite() -> Bool {
        let name = "test.persistence.hostprobe.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return sentinelRoundTrips(inSuiteNamed: name)
    }

    /// Writes a sentinel through the raw suite, asks the host to persist it,
    /// and reads it back through a fresh open of the same suite.
    ///
    /// The sentinel key is not the outbox key, so running this against a suite a
    /// test is already using cannot disturb the staged rows.
    static func sentinelRoundTrips(inSuiteNamed name: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: name) else { return false }
        let key = "hostPreferencesDomain.sentinel"
        let sentinel = Data("sentinel-\(UUID().uuidString)".utf8)
        defaults.set(sentinel, forKey: key)
        // The same signal a commit through the App Group suite reports a save on.
        let persisted = defaults.synchronize()
        let readBack = UserDefaults(suiteName: name)?.data(forKey: key)
        defaults.removeObject(forKey: key)
        _ = defaults.synchronize()
        return persisted && readBack == sentinel
    }
}
