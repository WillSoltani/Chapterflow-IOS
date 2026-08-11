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
    private let bridgeOwnerID = UUID()
    private let log = AppLog(category: .notifications)

    private var isStarted = false
    private var isPaused = false
    private var lifecycleGeneration = 0
    private var statusObserverTask: Task<Void, Never>?
    private var authorizationRefreshTask: Task<Void, Never>?
    private var tokenRegistrationTask: Task<Void, Never>?
    private var allowedPendingRegistrationGeneration: Int?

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
        pushStatus = .notDetermined
        registrationError = nil
        registrationState = .unknown
    }

    // MARK: - User-initiated retry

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

        do {
            try await repository.unregister(apnsToken: token)
            defaults.removeObject(forKey: tokenDefaultsKey)
            clearPendingRegistration()
            registrationState = .unknown
            log.info("APNs token unregistered on sign-out")
            return .unregistered
        } catch {
            log.error("APNs token unregistration failed on sign-out")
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

        guard hex != previous else {
            // This exact token is already acknowledged for this account, so any
            // retained claim for a different token is obsolete.
            clearPendingRegistration()
            registrationError = nil
            registrationState = .registered
            log.info("APNs token unchanged — skipping registration")
            return
        }

        // Record the claim BEFORE any transport. A kill, a crash, or an offline
        // failure between here and the acknowledgement leaves a durable row that
        // the next start drains, so the user's "notifications on" is never lost.
        let claim = retainRegistrationClaim(hex: hex)
        registrationState = .registering

        do {
            if let previous {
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

    /// Establishes registration authority for a permitted scope: drain a
    /// retained claim, else report the last acknowledgement, else say the device
    /// is still waiting for a token. No branch guesses.
    private func reconcileRegistration(generation: Int) async {
        if let pending = pendingRegistration() {
            await runTokenRegistration(hex: pending.apnsToken, generation: generation)
            return
        }
        if defaults.string(forKey: tokenDefaultsKey) != nil {
            registrationState = .registered
        } else if registrationState == .unknown {
            registrationState = .awaitingToken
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

    private func clearPendingRegistration(ifMatching claim: PendingDeviceRegistration? = nil) {
        if let claim, let current = pendingRegistration(), current != claim { return }
        defaults.removeObject(forKey: pendingDefaultsKey)
    }

    private func unregisterForPermissionRevocation(generation: Int) async {
        // A revoked permission can never be delivered to, so a retained claim
        // for it is obsolete and must not be replayed later.
        clearPendingRegistration()
        guard let token = defaults.string(forKey: tokenDefaultsKey) else { return }
        do {
            try await repository.unregister(apnsToken: token)
            guard isCurrent(generation), !Task.isCancelled else { return }
            defaults.removeObject(forKey: tokenDefaultsKey)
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
