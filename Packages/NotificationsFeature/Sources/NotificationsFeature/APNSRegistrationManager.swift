import Foundation
import Observation
import CoreKit

#if canImport(UIKit)
import UIKit
#endif

/// Privacy-safe registration failures suitable for user-facing status UI.
public enum APNSRegistrationError: Error, LocalizedError, Sendable, Equatable {
    case systemRegistrationFailed
    case backendRegistrationFailed
    case backendUnregistrationFailed

    public var errorDescription: String? {
        switch self {
        case .systemRegistrationFailed:
            return "Push notifications could not be enabled. Please try again."
        case .backendRegistrationFailed:
            return "Push notifications could not be connected. Please try again."
        case .backendUnregistrationFailed:
            return "Push notifications could not be disconnected. Please try again."
        }
    }
}

/// The privacy-safe result of transitioning APNs registration during sign-out.
public enum APNSSignOutTransition: Sendable, Equatable {
    case noRegisteredToken
    case unregistered
    case unregistrationFailed
}

/// Orchestrates APNs token registration for one authenticated session scope.
///
/// The caller supplies an opaque, privacy-safe storage namespace. Tokens from
/// legacy global storage are deliberately ignored so they cannot be attributed
/// to the current account.
@Observable
@MainActor
public final class APNSRegistrationManager {

    // MARK: - Observable state

    public private(set) var pushStatus: NotificationPermissionStatus = .notDetermined
    public private(set) var registrationError: Error?

    /// What this device's registration is known to be for this account.
    /// Reaches ``DeviceRegistrationState/registered`` only on backend
    /// acknowledgement — never from a permission grant or an APNs token.
    public private(set) var registrationState: DeviceRegistrationState = .unknown

    /// The user-facing summary that combines OS permission with the
    /// acknowledged registration state. Screens must render this rather than
    /// deriving a delivery claim from ``pushStatus`` alone.
    public var deliverySummary: PushDeliverySummary {
        PushDeliverySummary(permission: pushStatus, registration: registrationState)
    }

    // MARK: - Private

    private let authorizer: any NotificationAuthorizerProtocol
    private let repository: any DeviceRegistrationRepository
    private let defaults: UserDefaults
    private let tokenDefaultsKey: String
    private let pendingDefaultsKey: String
    private let removalDefaultsKey: String
    private let bridgeOwnerID = UUID()
    let log = AppLog(category: .notifications)

    private var isStarted = false
    private var isPaused = false
    private var isRequestingPermission = false
    private var lifecycleGeneration = 0
    private var statusObserverTask: Task<Void, Never>?
    private var authorizationRefreshTask: Task<Void, Never>?
    private var tokenRegistrationTask: Task<Void, Never>?
    private var allowedPendingRegistrationGeneration: Int?

    /// True once the backend has acknowledged this device token **during this
    /// launch of this scope**. A stored token proves only that the server said
    /// yes once, at an unbounded time in the past: the row may have been pruned
    /// on an APNs `410`/`BadDeviceToken` or evicted by the per-user device cap
    /// since. Nothing may claim delivery from the stored token alone.
    private var hasFreshAcknowledgement = false

    /// True while an owed removal is being drained. A token delivered in that
    /// window is held here rather than posted, so a register can never race the
    /// unregister of the same token.
    private var isDrainingRemoval = false
    private var tokenDeferredDuringRemoval: Data?

    // MARK: - Init

    public init(
        authorizer: any NotificationAuthorizerProtocol,
        repository: any DeviceRegistrationRepository,
        storageNamespace: String,
        defaults: UserDefaults = .standard
    ) {
        precondition(!storageNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        self.authorizer = authorizer
        self.repository = repository
        self.defaults = defaults
        self.tokenDefaultsKey = "com.chapterflow.apns.v2.\(storageNamespace).last-token"
        self.pendingDefaultsKey = "com.chapterflow.apns.v2.\(storageNamespace).pending-registration"
        self.removalDefaultsKey = "com.chapterflow.apns.v2.\(storageNamespace).pending-removal"
    }

    // MARK: - Lifecycle

    /// Starts the registration flow once. Repeated calls are idempotent.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        isPaused = false
        activate()
    }

    /// Reversibly quiesces this session's APNs work and detaches its bridge.
    public func pause() {
        pause(cancelPendingRegistration: true)
    }

    private func pause(cancelPendingRegistration: Bool) {
        guard isStarted, !isPaused else { return }
        isPaused = true
        lifecycleGeneration &+= 1
        cancelTasks(cancelPendingRegistration: cancelPendingRegistration)
        APNSRegistrationBridge.shared.detach(ownerID: bridgeOwnerID)
    }

    /// Resumes the exact same session manager after a reversible pause.
    public func resume() {
        guard isStarted else {
            start()
            return
        }
        guard isPaused else { return }
        isPaused = false
        activate()
    }

    /// Permanently stops this scope and clears its in-memory presentation state.
    /// Persisted token state is retained unless backend unregistration succeeded.
    public func stopAndReset() {
        allowedPendingRegistrationGeneration = nil
        lifecycleGeneration &+= 1
        cancelTasks()
        APNSRegistrationBridge.shared.detach(ownerID: bridgeOwnerID)
        isStarted = false
        isPaused = false
        isDrainingRemoval = false
        tokenDeferredDuringRemoval = nil
        // The next launch of this scope must re-establish authority from the
        // backend rather than inherit this one's acknowledgement.
        hasFreshAcknowledgement = false
        pushStatus = .notDetermined
        registrationError = nil
        registrationState = .unknown
    }

    // MARK: - User-initiated actions

    /// Asks iOS for permission, once per tap; only while iOS says it was never
    /// asked. The answer then runs the same refresh as every start and foreground.
    public func requestPermission() async {
        let generation = lifecycleGeneration
        guard isCurrent(generation), !isRequestingPermission, deliverySummary.showsTurnOn else { return }
        isRequestingPermission = true
        defer { isRequestingPermission = false }
        _ = await authorizer.requestAuthorization()
        let answer = await authorizer.currentStatus()
        guard isCurrent(generation) else { return }
        pushStatus = answer
        scheduleAuthorizationRefresh(generation: generation)
    }

    /// Re-attempts the retained registration claim after a failure.
    ///
    /// Honest by construction: it can only move the state to `registered` via
    /// the same acknowledgement path, and leaves the durable claim in place when
    /// the backend still does not answer.
    public func retryRegistration() async {
        guard isStarted, !isPaused else { return }
        let generation = lifecycleGeneration
        guard let pending = pendingRegistration() else {
            // Nothing retained: ask APNs for a token again and re-read authority.
            scheduleAuthorizationRefresh(generation: generation)
            await authorizationRefreshTask?.value
            return
        }
        await runTokenRegistration(hex: pending.apnsToken, generation: generation)
    }

    // MARK: - Sign-out / revocation

    /// Quiesces APNs and unregisters this account's scoped token.
    ///
    /// A failed backend acknowledgement leaves the token intact so the same
    /// account scope can resume or retry without falsely claiming success.
    @discardableResult
    public func handleSignOut() async -> APNSSignOutTransition {
        let pendingRegistration = tokenRegistrationTask
        allowedPendingRegistrationGeneration = lifecycleGeneration
        // Detach every producer immediately, but join an already accepted
        // registration instead of cancelling it. The backend may have committed
        // that request; once it acknowledges, handleTokenReceived persists the
        // candidate and this method can deterministically unregister it.
        pause(cancelPendingRegistration: false)
        await pendingRegistration?.value
        allowedPendingRegistrationGeneration = nil
        tokenRegistrationTask = nil
        guard let token = defaults.string(forKey: tokenDefaultsKey) else {
            return .noRegisteredToken
        }

        // Record the removal claim BEFORE any transport, for the same reason the
        // register direction records one: an offline sign-out is common, and the
        // device row that is left behind keeps receiving THIS account's pushes on
        // a device the next account is already using.
        let claim = retainRemovalClaim(hex: token)
        // Sign-out supersedes any unfinished register: replaying it later would
        // re-create the row this claim exists to delete.
        clearPendingRegistration()

        do {
            try await repository.unregister(apnsToken: token)
            defaults.removeObject(forKey: tokenDefaultsKey)
            clearRemovalClaim(ifMatching: claim)
            hasFreshAcknowledgement = false
            registrationState = .unknown
            log.info("APNs token unregistered on sign-out")
            return .unregistered
        } catch {
            log.error("APNs token unregistration failed on sign-out")
            // The claim stays retained and outlives this scope's in-memory state,
            // which teardown resets moments later. The next start of THIS account
            // drains it — only this account's credentials can delete its own row.
            registrationError = APNSRegistrationError.backendUnregistrationFailed
            registrationState = .failed
            return .unregistrationFailed
        }
    }

    // MARK: - Token receipt

    /// Processes a token delivered for the current session scope.
    /// The token is persisted only after backend acknowledgement.
    func handleTokenReceived(_ data: Data) async {
        await handleTokenReceived(data, generation: lifecycleGeneration)
    }

    func handleRegistrationFailed(_: Error) {
        log.error("APNs system registration failed")
        registrationError = APNSRegistrationError.systemRegistrationFailed
        registrationState = .failed
    }

    // MARK: - Test synchronization

    func waitForPendingOperations() async {
        let refreshTask = authorizationRefreshTask
        let registrationTask = tokenRegistrationTask
        await refreshTask?.value
        await registrationTask?.value
    }

    var storedToken: String? {
        defaults.string(forKey: tokenDefaultsKey)
    }

    var retainedRegistrationClaim: PendingDeviceRegistration? {
        pendingRegistration()
    }

    var retainedRemovalClaim: PendingDeviceRemoval? {
        retainedRemoval()
    }

    var isPausedForTesting: Bool {
        isPaused
    }

    // MARK: - Private helpers

    private func activate() {
        let generation = lifecycleGeneration
        wireBridge()
        statusObserverTask = Task { [weak self] in
            await self?.observeAppForeground(generation: generation)
        }
        scheduleAuthorizationRefresh(generation: generation)
    }

    private func cancelTasks(cancelPendingRegistration: Bool = true) {
        statusObserverTask?.cancel()
        statusObserverTask = nil
        authorizationRefreshTask?.cancel()
        authorizationRefreshTask = nil
        if cancelPendingRegistration {
            tokenRegistrationTask?.cancel()
            tokenRegistrationTask = nil
        }
    }

    private func wireBridge() {
        APNSRegistrationBridge.shared.attach(
            ownerID: bridgeOwnerID,
            onTokenReceived: { [weak self] data in
                self?.scheduleTokenRegistration(data)
            },
            onRegistrationFailed: { [weak self] error in
                self?.handleRegistrationFailed(error)
            }
        )
    }

    private func scheduleAuthorizationRefresh(generation: Int) {
        authorizationRefreshTask?.cancel()
        authorizationRefreshTask = Task { [weak self] in
            await self?.refreshAndRegisterIfNeeded(generation: generation)
        }
    }

    private func scheduleTokenRegistration(_ data: Data) {
        guard isStarted, !isPaused else { return }
        guard !isDrainingRemoval else {
            // Hold it: registering this token now could race the unregister of
            // the very same token and leave the row in whichever state answered
            // last. The drain replays it the moment it finishes.
            tokenDeferredDuringRemoval = data
            return
        }
        tokenRegistrationTask?.cancel()
        let generation = lifecycleGeneration
        tokenRegistrationTask = Task { [weak self] in
            await self?.handleTokenReceived(data, generation: generation)
        }
    }

    private func handleTokenReceived(_ data: Data, generation: Int) async {
        await registerToken(hex: data.apnsHex, generation: generation)
    }

    private func registerToken(hex: String, generation: Int) async {
        guard isCurrent(generation), !Task.isCancelled else { return }
        let previous = defaults.string(forKey: tokenDefaultsKey)

        if hex == previous, hasFreshAcknowledgement {
            // This exact token was acknowledged by the backend during THIS launch,
            // so a redelivery adds nothing. Any retained claim for a different
            // token is obsolete.
            clearPendingRegistration()
            registrationError = nil
            registrationState = .registered
            log.info("APNs token unchanged and freshly acknowledged — skipping registration")
            return
        }

        // Record the claim BEFORE any transport. A kill, a crash, or an offline
        // failure between here and the acknowledgement leaves a durable row that
        // the next start drains, so the user's "notifications on" is never lost.
        let claim = retainRegistrationClaim(hex: hex)
        registrationState = .registering

        do {
            // Only a genuine rotation retires the old row. Re-asserting the SAME
            // token must never unregister it first: the register route is an
            // idempotent upsert on sha256(token).
            if let previous, previous != hex {
                try await repository.unregister(apnsToken: previous)
                guard isCurrent(generation), !Task.isCancelled else { return }
            }

            try await repository.register(apnsToken: hex)
            // Persist every acknowledged registration, even if this scope was
            // paused while the request was in flight. Sign-out waits for this
            // task and can then truthfully unregister the scoped token.
            guard isCurrent(generation)
                    || allowedPendingRegistrationGeneration == generation else { return }
            defaults.set(hex, forKey: tokenDefaultsKey)
            clearPendingRegistration(ifMatching: claim)
            hasFreshAcknowledgement = true
            // An acknowledged registration is the newer intent for this token, so
            // an older owed removal of the same token no longer applies.
            if retainedRemoval()?.apnsToken == hex { clearRemovalClaim() }
            guard isCurrent(generation), !Task.isCancelled else { return }
            registrationError = nil
            registrationState = .registered
        } catch {
            guard isCurrent(generation), !Task.isCancelled else { return }
            log.error("APNs backend registration transition failed")
            registrationError = APNSRegistrationError.backendRegistrationFailed
            // The claim stays retained: a failure is a retry, not a discard.
            registrationState = .failed
        }
    }

    /// Runs one registration through the single registration task slot so a
    /// drain and a freshly delivered token can never post concurrently.
    private func runTokenRegistration(hex: String, generation: Int) async {
        tokenRegistrationTask?.cancel()
        let task = Task<Void, Never> { [weak self] in
            await self?.registerToken(hex: hex, generation: generation)
        }
        tokenRegistrationTask = task
        await task.value
    }

    private func refreshAndRegisterIfNeeded(generation: Int) async {
        let current = await authorizer.currentStatus()
        guard isCurrent(generation), !Task.isCancelled else { return }
        pushStatus = current

        switch current {
        case .authorized, .provisional:
            await reconcileRegistration(generation: generation)
            guard isCurrent(generation), !Task.isCancelled else { return }
            triggerAPNSRegistration()
        case .denied:
            registrationState = .permissionMissing
            await unregisterForPermissionRevocation(generation: generation)
        case .notDetermined, .ephemeral:
            registrationState = .permissionMissing
        }
    }

    /// Establishes registration authority for a permitted scope by asking the
    /// backend, never by reading local storage: drain an owed removal, drain a
    /// retained registration claim, else re-assert the stored token. No branch
    /// guesses, and no branch claims delivery without an acknowledgement from
    /// this launch.
    private func reconcileRegistration(generation: Int) async {
        await drainRetainedRemoval(generation: generation)
        guard isCurrent(generation), !Task.isCancelled else { return }

        if let pending = pendingRegistration() {
            await runTokenRegistration(hex: pending.apnsToken, generation: generation)
            return
        }
        guard let stored = defaults.string(forKey: tokenDefaultsKey) else {
            if registrationState == .unknown { registrationState = .awaitingToken }
            return
        }
        guard !hasFreshAcknowledgement else { return }
        // The stored token is a receipt for one POST at an unbounded time in the
        // past. The backend prunes rows on APNs `410`/`BadDeviceToken` and evicts
        // by `lastSeenAt`, which only a register writes — so re-assert, and let
        // the acknowledgement rather than the receipt decide what is claimed.
        await runTokenRegistration(hex: stored, generation: generation)
    }

    // MARK: - Durable removal claim

    /// Settles this account's owed device-row removal before any other work.
    ///
    /// The row named by the claim still exists under this account, so it keeps
    /// receiving this account's pushes on a device that may now belong to
    /// somebody else. Only these credentials can delete it, so it is retried on
    /// every start of this scope until the backend acknowledges the removal.
    private func drainRetainedRemoval(generation: Int) async {
        guard let claim = retainedRemoval() else { return }
        isDrainingRemoval = true
        defer {
            isDrainingRemoval = false
            if let deferred = tokenDeferredDuringRemoval {
                tokenDeferredDuringRemoval = nil
                scheduleTokenRegistration(deferred)
            }
        }

        do {
            try await repository.unregister(apnsToken: claim.apnsToken)
            // Acknowledged: settle the durable state even if this scope was torn
            // down mid-flight, so the claim is never replayed against a row the
            // backend has already deleted.
            clearRemovalClaim(ifMatching: claim)
            if defaults.string(forKey: tokenDefaultsKey) == claim.apnsToken {
                defaults.removeObject(forKey: tokenDefaultsKey)
                hasFreshAcknowledgement = false
            }
            guard isCurrent(generation), !Task.isCancelled else { return }
            registrationState = .unknown
            log.info("Retained APNs removal drained")
        } catch {
            guard isCurrent(generation), !Task.isCancelled else { return }
            // Still owed: the claim is kept so a later start tries again. Nothing
            // is claimed about delivery from an unremoved row.
            log.error("Retained APNs removal could not be drained")
        }
    }

    // MARK: - Durable registration claim

    /// Writes (or reuses) this account's retained registration claim.
    ///
    /// The mutation id is minted once per claim and reused by every retry, so a
    /// replay is the same logical mutation rather than a new one. It is
    /// per-account and per-claim — never a shared literal.
    @discardableResult
    private func retainRegistrationClaim(hex: String) -> PendingDeviceRegistration {
        if let existing = pendingRegistration(), existing.apnsToken == hex {
            return existing
        }
        let claim = PendingDeviceRegistration(apnsToken: hex, mutationId: UUID().uuidString)
        if let data = try? JSONEncoder().encode(claim) {
            defaults.set(data, forKey: pendingDefaultsKey)
        } else {
            log.error("APNs registration claim could not be retained")
        }
        return claim
    }

    private func pendingRegistration() -> PendingDeviceRegistration? {
        guard let data = defaults.data(forKey: pendingDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(PendingDeviceRegistration.self, from: data)
    }

    func clearPendingRegistration(ifMatching claim: PendingDeviceRegistration? = nil) {
        if let claim, let current = pendingRegistration(), current != claim { return }
        defaults.removeObject(forKey: pendingDefaultsKey)
    }

    /// Writes (or reuses) this account's owed removal claim, under the same
    /// per-account, per-claim mutation identity as the register direction.
    @discardableResult
    func retainRemovalClaim(hex: String) -> PendingDeviceRemoval {
        if let existing = retainedRemoval(), existing.apnsToken == hex {
            return existing
        }
        let claim = PendingDeviceRemoval(apnsToken: hex, mutationId: UUID().uuidString)
        if let data = try? JSONEncoder().encode(claim) {
            defaults.set(data, forKey: removalDefaultsKey)
        } else {
            log.error("APNs removal claim could not be retained")
        }
        return claim
    }

    private func retainedRemoval() -> PendingDeviceRemoval? {
        guard let data = defaults.data(forKey: removalDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(PendingDeviceRemoval.self, from: data)
    }

    private func clearRemovalClaim(ifMatching claim: PendingDeviceRemoval? = nil) {
        if let claim, let current = retainedRemoval(), current != claim { return }
        defaults.removeObject(forKey: removalDefaultsKey)
    }

    private func unregisterForPermissionRevocation(generation: Int) async {
        // A revoked permission can never be delivered to, so a retained claim
        // for it is obsolete and must not be replayed later.
        clearPendingRegistration()
        guard let token = defaults.string(forKey: tokenDefaultsKey) else { return }
        do {
            try await repository.unregister(apnsToken: token)
            defaults.removeObject(forKey: tokenDefaultsKey)
            hasFreshAcknowledgement = false
            guard isCurrent(generation), !Task.isCancelled else { return }
        } catch {
            guard isCurrent(generation), !Task.isCancelled else { return }
            log.error("APNs token unregistration failed after permission revocation")
            registrationError = APNSRegistrationError.backendUnregistrationFailed
        }
    }

    private func observeAppForeground(generation: Int) async {
        #if canImport(UIKit)
        let notifications = NotificationCenter.default.notifications(
            named: UIApplication.didBecomeActiveNotification
        )
        for await _ in notifications {
            guard isCurrent(generation), !Task.isCancelled else { return }
            scheduleAuthorizationRefresh(generation: generation)
        }
        #endif
    }

    private func isCurrent(_ generation: Int) -> Bool {
        isStarted && !isPaused && lifecycleGeneration == generation
    }

    private func triggerAPNSRegistration() {
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }
}

// MARK: - Data → APNs hex

extension Data {
    /// Converts a raw APNs device token `Data` to its canonical hex string.
    var apnsHex: String {
        map { String(format: "%02.2hhx", $0) }.joined()
    }
}
