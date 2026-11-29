import Foundation
import os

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
/// The recorder observes the outcome after the write: applied, failed with
/// the original error, or not enforced on this platform. A store reports failure
/// if any of its file writes fails, and every failure is logged through
/// `os.Logger` at error level with the location kind and the error's domain and
/// code; the path, which can hold an account namespace, is logged `.private`.
/// Protection remains best effort and does not fail the open.
public enum StoreProtection {
    /// The class requested for every store and download root.
    public static let storeClass: FileProtectionType = .completeUntilFirstUserAuthentication

    /// What a location is, for the record a test reads.
    public enum Location: String, Sendable, Equatable {
        /// A SwiftData store's `.store`, `-wal` and `-shm` files.
        case store
        /// A directory the app creates and owns.
        case directory
    }

    /// The result of asking the file system to set the class.
    public enum Outcome: Sendable {
        case applied
        case failed(any Error)
        case notEnforced
    }

    /// The requested path and class, with the result of the write.
    public struct Application: Sendable, Equatable {
        public let path: String
        public let location: Location
        public let protection: FileProtectionType
        public let outcome: Outcome

        init(path: String, location: Location, protection: FileProtectionType, outcome: Outcome = .notEnforced) {
            self.path = path
            self.location = location
            self.protection = protection
            self.outcome = outcome
        }

        /// Equality matches the requested target and class. Inspect the outcome separately.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.location == rhs.location && lhs.protection == rhs.protection
        }
    }

    /// Records applications made on the current task (tests only).
    public final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Application] = []
        private var logged: [Location] = []

        public init() {}

        public var applications: [Application] {
            lock.withLock { stored }
        }

        /// The location of every failed write that reached the error log.
        public var loggedFailures: [Location] {
            lock.withLock { logged }
        }

        fileprivate func record(_ application: Application) {
            lock.withLock { stored.append(application) }
        }

        fileprivate func recordLoggedFailure(_ location: Location) {
            lock.withLock { logged.append(location) }
        }
    }

    /// The recorder for the current task, if a test installed one with
    /// `StoreProtection.$recorder.withValue(_:operation:)`.
    @TaskLocal public static var recorder: Recorder?

    typealias Protector = @Sendable (String, FileProtectionType) throws -> Void

    /// A task-local replacement for the attribute write, including on non-iOS test hosts.
    @TaskLocal static var protector: Protector?

    /// Requests the store class on a directory after creation.
    static func protectDirectory(at url: URL) {
        apply(to: url.path, location: .directory, files: [url.path])
    }

    /// Requests the class on an opened store and any existing SQLite sidecars.
    static func protectStore(at url: URL) {
        let path = url.path
        let sidecars = [path + "-wal", path + "-shm"].filter { FileManager.default.fileExists(atPath: $0) }
        apply(to: path, location: .store, files: [path] + sidecars)
    }

    private static let log = Logger(subsystem: "com.chapterflow.ios", category: "StoreProtection")

    private static func apply(to path: String, location: Location, files: [String]) {
        let outcome = writeProtection(to: files)
        if case .failed(let error) = outcome {
            logFailure(at: path, location: location, error: error)
        }
        recorder?.record(Application(path: path, location: location, protection: storeClass, outcome: outcome))
    }

    /// A failed write is never silent: the unified log carries the location kind
    /// and the error's domain and code in clear, and the path only `.private`.
    private static func logFailure(at path: String, location: Location, error: any Error) {
        let failure = error as NSError
        log.error("Data protection not applied to a \(location.rawValue, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public) at \(path, privacy: .private)")
        recorder?.recordLoggedFailure(location)
    }

    private static func writeProtection(to files: [String]) -> Outcome {
        guard let write = protector ?? platformProtector else { return .notEnforced }
        var firstFailure: (any Error)?
        for file in files {
            do {
                try write(file, storeClass)
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { return .failed(firstFailure) }
        return .applied
    }

    private static let platformProtector: Protector? = {
        #if os(iOS)
        return { path, protection in
            try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: path)
        }
        #else
        return nil
        #endif
    }()
}
