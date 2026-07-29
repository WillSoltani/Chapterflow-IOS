import CoreKit
import Foundation
import Models

// MARK: - Independent load lanes

/// Metadata, private reading state and entitlement each resolve into their own
/// outcome value and are applied separately, so one failing lane can never
/// blank or overwrite another (WP-DISCOVER-01 lane isolation, AGENTS §15).
/// Extracted from ``BookDetailModel`` to keep that file inside the 600-line
/// budget; behaviour is unchanged.
@MainActor
extension BookDetailModel {

    enum ManifestOutcome: Sendable {
        case value(BookManifest)
        case failure(UserFacingError)
        case cancelled
    }

    enum PrivateStateOutcome: Sendable {
        case value(BookStateGetResponse)
        case failure(UserFacingError)
        case cancelled
    }

    enum EntitlementOutcome: Sendable {
        case value(Entitlement)
        case failure(UserFacingError)
        case cancelled
    }

    func fetchManifestOutcome() async -> ManifestOutcome {
        do {
            return .value(try await repository.getBook(id: bookId))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(UserFacingError.mapping(error)
                ?? UserFacingError(category: .serviceUnavailable))
        }
    }

    func fetchPrivateStateOutcome() async -> PrivateStateOutcome {
        do {
            return .value(try await repository.getBookState(id: bookId))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(UserFacingError.mapping(error)
                ?? UserFacingError(category: .serviceUnavailable))
        }
    }

    func fetchEntitlementOutcome() async -> EntitlementOutcome {
        do {
            return .value(try await repository.getEntitlements().entitlement)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(UserFacingError.mapping(error)
                ?? UserFacingError(category: .serviceUnavailable))
        }
    }

    func applyManifest(_ outcome: ManifestOutcome) {
        switch outcome {
        case .value(let manifest):
            self.manifest = manifest
            metadataError = nil
            loadState = .loaded
            loadDepthRecommendation()

        case .failure(let error) where error.category == .contentUnavailable:
            // The book itself is gone. That is authoritative, not transient, so
            // a stale copy must not stay readable — and the screen must offer a
            // way out instead of a retry that can never succeed.
            manifest = nil
            metadataError = nil
            loadState = .error(UserFacingError(
                category: .contentUnavailable,
                recovery: .none,
                requestId: error.requestId
            ))

        case .failure(let error):
            if manifest == nil {
                loadState = .error(error)
            } else {
                // Transient refresh failure over cached content: keep the
                // rendered detail and surface a quiet notice (AGENTS §15).
                metadataError = error
            }

        case .cancelled:
            break
        }
    }

    func applyPrivateState(_ outcome: PrivateStateOutcome) {
        switch outcome {
        case .value(let response):
            switch response.stateStatus {
            case .started?:
                privateState = .started(
                    state: response.state,
                    applicationStates: response.applicationStates ?? [:]
                )
            case .notStarted?:
                privateState = .notStarted
            case .unknown?, nil:
                privateState = .compatibilityUnknown
            }
        case .failure(let error):
            privateState = .unavailable(error)
        case .cancelled:
            break
        }
    }

    func applyEntitlement(_ outcome: EntitlementOutcome) {
        switch outcome {
        case .value(let entitlement):
            entitlementState = .available(entitlement)
        case .failure(let error):
            entitlementState = .unavailable(error)
        case .cancelled:
            break
        }
    }
}
