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
            privateStateRefreshError = nil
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
            if hasAuthoritativeProgress {
                // A transient refresh failure never erases reading state the
                // server already confirmed: the chapter list stays interactive,
                // the resume target survives, and the staleness is recorded as a
                // non-destructive notice instead (AGENTS §15).
                privateStateRefreshError = error
            } else {
                privateState = .unavailable(error)
            }
        case .cancelled:
            break
        }
    }

    func applyEntitlement(_ outcome: EntitlementOutcome) {
        switch outcome {
        case .value(let entitlement):
            // A successful fetch of `GET /book/me/entitlements` IS a server
            // verification; record when it happened so the ENT-02 lease can be
            // evaluated against it later. Held in memory only — persisting
            // entitlement authority belongs to the app's entitlement service.
            recordVerifiedEntitlement(entitlement)
            entitlementState = .available(entitlement)
        case .failure(let error):
            entitlementState = leaseFallback(for: error)
        case .cancelled:
            break
        }
    }

    /// What the entitlement lane shows when a live check cannot be reached.
    ///
    /// Honors a previously server-verified entitlement while the ENT-02 lease is
    /// still valid (evaluated live against the injected clock), and fails closed
    /// to `.unavailable` once it lapses — which the primary action turns into a
    /// paywall route, never a dead end.
    ///
    /// The authority considered is the *later* of what this screen verified itself
    /// and what the app's account-scoped entitlement authority persisted. Without
    /// the persisted half, the first open of Book Detail in an offline session
    /// would show "Unlock Book" to a user the app already considers entitled — a
    /// gate the server never asserted (AGENTS §15).
    func leaseFallback(for error: UserFacingError) -> BookDetailEntitlementState {
        let candidates: [(entitlement: Entitlement, verifiedAt: Date)] = [
            verifiedEntitlement,
            entitlementLease.loadVerifiedAuthority()
                .map { ($0.entitlement, $0.verifiedAt) }
        ].compactMap { $0 }
        guard let verified = candidates.max(by: { $0.verifiedAt < $1.verifiedAt }) else {
            return .unavailable(error)
        }
        // The floor never drops below the highest instant either this screen or
        // the app's persisted authority has already observed, so a backward clock
        // jump cannot make a stale verification look recent.
        let floor = [leaseHighWaterMark, entitlementLease.loadRecord()?.highWaterMark]
            .compactMap { $0 }
            .max()
        let evaluation = entitlementLease.policy.evaluate(
            lastVerifiedAt: verified.verifiedAt,
            highWaterMark: floor,
            now: entitlementLease.now()
        )
        leaseHighWaterMark = evaluation.highWaterMark
        switch evaluation.verdict {
        case .honored:
            return .leased(verified.entitlement, error)
        case .expired:
            // Degrade to unentitled without destroying anything: the next
            // successful server contact revalidates.
            return .unavailable(error)
        }
    }
}
