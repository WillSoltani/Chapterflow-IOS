import Models
import CoreKit

#if DEBUG
/// In-memory ``BookDetailRepository`` for unit tests and SwiftUI previews.
///
/// Seed it with fixture data and configure operation-specific errors to exercise
/// partial Book Detail failures without affecting the public manifest.
public actor FakeBookDetailRepository: BookDetailRepository {

    private let manifestStub: BookManifest
    private let stateStub: BookStateGetResponse?
    private let startReplyStub: StartBookResponse?
    private let entitlementStub: EntitlementResponse
    private let forcedError: AppError?
    private let stateError: AppError?
    private let entitlementError: AppError?
    private let startError: AppError?

    public init(
        manifest: BookManifest,
        state: BookStateGetResponse? = nil,
        stateError: AppError? = nil,
        startReply: StartBookResponse? = nil,
        startError: AppError? = nil,
        entitlement: EntitlementResponse,
        entitlementError: AppError? = nil,
        error: AppError? = nil
    ) {
        self.manifestStub = manifest
        self.stateStub = state
        self.stateError = stateError
        self.startReplyStub = startReply
        self.startError = startError
        self.entitlementStub = entitlement
        self.entitlementError = entitlementError
        self.forcedError = error
    }

    public func getBook(id: String) async throws -> BookManifest {
        if let e = forcedError { throw e }
        return manifestStub
    }

    public func getBookState(id: String) async throws -> BookStateGetResponse {
        if let e = forcedError { throw e }
        if let e = stateError { throw e }
        guard let state = stateStub else { throw AppError.notFound }
        return state
    }

    /// Answers like the deployed route (`start/route.ts:37-51`): a confirmed
    /// start naming the manifest's first chapter, and no reading state.
    public func startBook(id: String) async throws -> StartBookResponse {
        if let e = forcedError { throw e }
        if let e = startError { throw e }
        if let startReplyStub { return startReplyStub }
        return StartBookResponse(currentChapterNumber: manifestStub.chapters.first?.number)
    }

    public func getEntitlements() async throws -> EntitlementResponse {
        if let e = forcedError { throw e }
        if let e = entitlementError { throw e }
        return entitlementStub
    }
}
#endif
