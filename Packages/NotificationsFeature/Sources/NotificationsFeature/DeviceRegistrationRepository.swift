import Foundation
import CoreKit
import Networking

// MARK: - Protocol

/// Registers and unregisters APNs device tokens with the ChapterFlow backend
/// (POST /book/me/devices/register and /book/me/devices/unregister).
///
/// Implementations must be `Sendable` so they can be called from any actor context.
public protocol DeviceRegistrationRepository: Sendable {
    /// Registers an APNs device token with the backend.
    /// Safe to call repeatedly — the server upserts by (userId, token).
    func register(apnsToken: String) async throws
    /// Removes an APNs device token from the backend.
    /// Safe to call even if the token was never registered.
    func unregister(apnsToken: String) async throws
}

// MARK: - Live implementation

/// Production implementation backed by `APIClient`.
public struct LiveDeviceRegistrationRepository: DeviceRegistrationRepository {

    private let apiClient: any APIClientProtocol
    private let log = AppLog(category: .notifications)

    public init(apiClient: any APIClientProtocol) {
        self.apiClient = apiClient
    }

    public func register(apnsToken: String) async throws {
        do {
            let endpoint = try Endpoints.registerDevice(
                apnsToken: apnsToken,
                bundleId: Bundle.main.bundleIdentifier ?? "com.chapterflow.ios",
                locale: Locale.current.identifier,
                timeZone: TimeZone.current.identifier
            )
            let response: DeviceRegistrationResponse = try await apiClient.send(endpoint)
            // `POST /book/me/devices/register` answers `{ "registered": true }`
            // on a persisted device row and `{ "registered": false, "reason": … }`
            // on a soft rejection that is still HTTP 200
            // (backend `devices/register/route.ts:33,101`). A 200 is therefore
            // NOT an acknowledgement — only the flag is. An absent flag is an
            // unknown authority and is treated as not acknowledged.
            guard response.registered == true else {
                log.error("APNs registration was not acknowledged by the backend")
                throw DeviceRegistrationRejection.notAcknowledged
            }
            log.info("APNs token registered with backend")
        } catch {
            log.error("APNs token registration failed")
            throw error
        }
    }

    public func unregister(apnsToken: String) async throws {
        do {
            let endpoint = try Endpoints.unregisterDevice(apnsToken: apnsToken)
            let response: DeviceUnregistrationResponse = try await apiClient.send(endpoint)
            // `{ "unregistered": true }` is the only proof the device row is
            // gone (backend `devices/unregister/route.ts:27`). Without it the
            // caller must keep the token so it can retry rather than claim the
            // device stopped receiving this account's notifications.
            guard response.unregistered == true else {
                log.error("APNs unregistration was not acknowledged by the backend")
                throw DeviceRegistrationRejection.removalNotAcknowledged
            }
            log.info("APNs token unregistered from backend")
        } catch {
            log.error("APNs token unregistration failed")
            throw error
        }
    }
}

// MARK: - Rejection

/// A backend reply that returned successfully but did not acknowledge the
/// device mutation. Carries no server text, token, or identifier.
public enum DeviceRegistrationRejection: Error, LocalizedError, Sendable, Equatable {
    /// The register call completed without `registered: true`.
    case notAcknowledged
    /// The unregister call completed without `unregistered: true`.
    case removalNotAcknowledged

    public var errorDescription: String? {
        switch self {
        case .notAcknowledged:
            return "This device isn't set up for notifications yet. Please try again."
        case .removalNotAcknowledged:
            return "This device is still set up for notifications. Please try again."
        }
    }
}

#if DEBUG
// MARK: - Fake (for tests / previews)

/// In-memory fake for unit tests and SwiftUI previews.
public final class FakeDeviceRegistrationRepository: DeviceRegistrationRepository, @unchecked Sendable {
    public private(set) var registeredTokens: [String] = []
    public private(set) var unregisteredTokens: [String] = []
    public var shouldFailRegistration = false
    public var shouldFailUnregistration = false

    public init() {}

    public func register(apnsToken: String) async throws {
        if shouldFailRegistration { throw AppError.offline }
        registeredTokens.append(apnsToken)
    }

    public func unregister(apnsToken: String) async throws {
        if shouldFailUnregistration { throw AppError.offline }
        unregisteredTokens.append(apnsToken)
    }
}
#endif

// MARK: - Wire responses

/// The register acknowledgement. Optional so an older/newer server shape decodes
/// rather than throwing — but an absent flag never reads as success.
private struct DeviceRegistrationResponse: Decodable, Sendable {
    let registered: Bool?
}

/// The unregister acknowledgement, decoded under the same unknown-is-not-success
/// rule.
private struct DeviceUnregistrationResponse: Decodable, Sendable {
    let unregistered: Bool?
}
