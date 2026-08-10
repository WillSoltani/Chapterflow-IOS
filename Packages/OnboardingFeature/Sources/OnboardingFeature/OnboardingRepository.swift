import CoreKit
import Networking

// MARK: - Protocol

/// Persists onboarding progress and final choices to the server.
public protocol OnboardingRepository: Sendable {
    /// Fetches the server's view of this account's onboarding.
    ///
    /// Returns ``OnboardingRemoteState/unknown`` when the server holds nothing —
    /// which is distinct from the server stating that onboarding is incomplete.
    func fetchRemoteState() async throws -> OnboardingRemoteState

    /// Saves the current step and accumulated choices mid-flow.
    func saveProgress(_ body: OnboardingProgressBody) async throws

    /// Finalises onboarding with the user's complete set of choices.
    ///
    /// The route is idempotent server-side (the completion profile is a
    /// read-modify-write and the reward grant is keyed), so a replayed queued
    /// completion cannot double-award.
    func complete(_ body: OnboardingCompleteBody) async throws
}

// MARK: - Live implementation

/// The network-backed onboarding repository.
public actor LiveOnboardingRepository: OnboardingRepository {
    private let apiClient: any APIClientProtocol

    public init(apiClient: some APIClientProtocol) {
        self.apiClient = apiClient
    }

    public func fetchRemoteState() async throws -> OnboardingRemoteState {
        do {
            let resp: OnboardingGetProgressResponse = try await apiClient.send(
                Endpoints.getOnboardingProgress()
            )
            return OnboardingRemoteState(
                isCompleted: resp.onboardingCompleted,
                progress: resp.progress
            )
        } catch AppError.notFound {
            return .unknown
        }
    }

    public func saveProgress(_ body: OnboardingProgressBody) async throws {
        let endpoint = try Endpoints.postOnboardingProgress(body)
        let _: OnboardingAckResponse = try await apiClient.send(endpoint)
    }

    public func complete(_ body: OnboardingCompleteBody) async throws {
        let endpoint = try Endpoints.postOnboardingComplete(body)
        let _: OnboardingAckResponse = try await apiClient.send(endpoint)
    }
}

// MARK: - Mock (previews and tests)

/// An in-memory onboarding repository for previews and unit tests.
public actor MockOnboardingRepository: OnboardingRepository {
    public var stubbedProgress: OnboardingServerProgress?
    public var stubbedCompleted: Bool?
    public var savedProgressBodies: [OnboardingProgressBody] = []
    public var completeBodies: [OnboardingCompleteBody] = []
    public var fetchShouldThrow: (any Error)?
    public var saveShouldThrow: (any Error)?
    public var completeShouldThrow: (any Error)?

    public init(
        stubbedProgress: OnboardingServerProgress? = nil,
        stubbedCompleted: Bool? = nil
    ) {
        self.stubbedProgress = stubbedProgress
        self.stubbedCompleted = stubbedCompleted
    }

    public func fetchRemoteState() async throws -> OnboardingRemoteState {
        if let error = fetchShouldThrow { throw error }
        return OnboardingRemoteState(isCompleted: stubbedCompleted, progress: stubbedProgress)
    }

    public func saveProgress(_ body: OnboardingProgressBody) async throws {
        if let error = saveShouldThrow { throw error }
        savedProgressBodies.append(body)
    }

    public func complete(_ body: OnboardingCompleteBody) async throws {
        if let error = completeShouldThrow { throw error }
        completeBodies.append(body)
    }
}
