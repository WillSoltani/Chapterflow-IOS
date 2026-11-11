import Foundation

/// The one seam that gives the app's persistent stores and download roots their
/// data-protection class (CR1-release-binary-hygiene-08).
///
/// The class is ``storeClass``, `completeUntilFirstUserAuthentication`, chosen
/// over `.complete` because background drains, lock-screen playback of
/// downloaded narration and widget refreshes read these files while the device
/// is locked after its first unlock; `.complete` would stop all three. Every
/// location `docs/ios/DATA-PROTECTION.md` lists is passed through here, and
/// `StoreProtectionTests` records each call.
///
/// iOS enforces the class; the Simulator and macOS do not, so device
/// enforcement is UNEVALUABLE in package tests: they prove the class is
/// requested for every listed path, not that a locked device refuses a read.
/// Applying is best effort: a file system that refuses the attribute leaves the
/// item on its inherited class (the container default on iOS is this same
/// class), and the open itself is never failed for it.
public enum StoreProtection {
    /// The class every store and download root is given.
    public static let storeClass: FileProtectionType = .completeUntilFirstUserAuthentication

    /// What a location is, for the record a test reads.
    public enum Location: String, Sendable, Equatable {
        /// A SwiftData store's `.store`, `-wal` and `-shm` files.
        case store
        /// A directory the app creates and owns.
        case directory
    }

    /// One application of the class.
    public struct Application: Sendable, Equatable {
        public let path: String
        public let location: Location
        public let protection: FileProtectionType
    }

    /// Records applications made on the current task (tests only).
    public final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Application] = []

        public init() {}

        public var applications: [Application] {
            lock.withLock { stored }
        }

        fileprivate func record(_ application: Application) {
            lock.withLock { stored.append(application) }
        }
    }

    /// The recorder for the current task, if a test installed one with
    /// `StoreProtection.$recorder.withValue(_:operation:)`.
    @TaskLocal public static var recorder: Recorder?

    /// Gives a directory the store class. Its new files inherit it on iOS.
    static func protectDirectory(at url: URL) {
        apply(to: url.path, location: .directory)
    }

    /// Gives an opened SwiftData store's files the store class.
    static func protectStore(at url: URL) {
        recorder?.record(Application(path: url.path, location: .store, protection: storeClass))
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            setClass(onPath: url.path + suffix)
        }
    }

    private static func apply(to path: String, location: Location) {
        recorder?.record(Application(path: path, location: location, protection: storeClass))
        setClass(onPath: path)
    }

    private static func setClass(onPath path: String) {
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: storeClass], ofItemAtPath: path)
        #endif
    }
}
