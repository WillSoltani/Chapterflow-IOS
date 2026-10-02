import Foundation
import Testing
import CoreKit
import Networking
import os
@testable import SocialFeature

// MARK: - Live HTTP support
//
// Social surfaces are proved here through the REAL networking stack: a live
// `APIClient` over a `URLSession` whose only protocol class is
// ``SocialHTTPStub``. A refusal therefore arrives as an HTTP status and body,
// is mapped by the live `ErrorMapper` (`ErrorEnvelope.swift`), and reaches the
// model through `LiveSocialRepository`. No `AppError` is built by hand, so a
// change to the error mapping shows up here as a red test (invariant 17).
// (`MockAPIClient` has no HTTP path: its stubs are typed `AppError`s.)

/// One canned HTTP answer.
struct SocialHTTPAnswer: Sendable {
    let status: Int
    let body: Data
    /// The request never gets an HTTP answer: it fails in transport as it does
    /// with no network (`URLError.notConnectedToInternet`).
    let failsInTransport: Bool

    init(_ status: Int, _ body: String) {
        self.status = status
        self.body = Data(body.utf8)
        self.failsInTransport = false
    }

    private init(transportFailure: Void) {
        status = 0
        body = Data()
        failsInTransport = true
    }

    /// No network.
    static let offline = SocialHTTPAnswer(transportFailure: ())
}

/// One request the stub received.
struct SocialHTTPRequest: Sendable {
    let method: String
    let path: String
    let body: Data?

    /// The body as a JSON object, or `nil`.
    var jsonBody: [String: Any]? {
        guard let body, let object = try? JSONSerialization.jsonObject(with: body) else { return nil }
        return object as? [String: Any]
    }
}

/// Serves canned answers per test, keyed by a host unique to that test, so
/// suites running in parallel never read each other's answers.
final class SocialHTTPStub: URLProtocol, @unchecked Sendable {
    // `@unchecked`: URLProtocol instances are created and driven by the URL
    // loading system; the only shared state is `answers`, guarded by its lock.
    private static let answers = OSAllocatedUnfairLock(
        initialState: [String: [String: SocialHTTPAnswer]]()
    )
    private static let requests = OSAllocatedUnfairLock(initialState: [String: [SocialHTTPRequest]]())

    /// A live repository whose requests are answered from `routes`, keyed by
    /// the path after the API base (e.g. `/book/users/u1/profile`), or by
    /// `"<METHOD> <path>"` when one path answers methods differently (that key
    /// wins). A path with no answer gets the deployed server's 404 for a route
    /// it does not have. `storageNamespace` names the account outbox to open;
    /// a fresh one by default.
    static func liveRepository(
        _ routes: [String: SocialHTTPAnswer],
        storageNamespace: String = freshStorageNamespace()
    ) throws -> (repository: LiveSocialRepository, host: String) {
        let host = "social-\(UUID().uuidString.lowercased()).test"
        answers.withLock { $0[host] = routes }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SocialHTTPStub.self]
        let client = APIClient(
            baseURL: try #require(URL(string: "https://\(host)/app/api")),
            tokenProvider: StubTokenProvider(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        let repository = try LiveSocialRepository(
            client: client,
            storageNamespace: storageNamespace
        )
        return (repository, host)
    }

    /// Replaces the answer `host` gives for `path`, so a later request reads
    /// what the server says by then.
    static func setAnswer(_ answer: SocialHTTPAnswer, for path: String, host: String) {
        answers.withLock { $0[host, default: [:]][path] = answer }
    }

    /// The paths requested on `host`, in order.
    static func requestedPaths(host: String) -> [String] {
        requests.withLock { ($0[host] ?? []).map(\.path) }
    }

    /// The requests received on `host`, in order, with method and body.
    static func requests(host: String) -> [SocialHTTPRequest] {
        requests.withLock { $0[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let path = url.path.hasPrefix("/app/api") ? String(url.path.dropFirst("/app/api".count)) : url.path
        let method = request.httpMethod ?? "GET"
        let received = SocialHTTPRequest(method: method, path: path, body: Self.body(of: request))
        Self.requests.withLock { $0[host, default: []].append(received) }
        let answer = Self.answers.withLock { $0[host]?["\(method) \(path)"] ?? $0[host]?[path] }
            ?? SocialHTTPAnswer(404, "<!DOCTYPE html><html><body>404: This page could not be found.</body></html>")
        if answer.failsInTransport {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if let response = HTTPURLResponse(
            url: url,
            statusCode: answer.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The request body, which URLSession may hand over as a stream.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// A namespace in the shape `ReflectionOutbox` accepts, fresh per repository.
func freshStorageNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    return "account-v1-\((digest + String(repeating: "d", count: 64)).prefix(64))"
}

private struct StubTokenProvider: TokenProviding {
    func validToken() async throws -> String? { "test-token" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

// MARK: - Public profile failure states (CL-115, invariant 12)

@MainActor
@Suite("CL-115: public-profile refusals render distinct, honest states")
struct PublicProfileFailureStateTests {

    private static let profilePath = "/book/users/user-partner/profile"
    private static let emptyBlocks = SocialHTTPAnswer(200, #"{"blockedUsers":[]}"#)

    /// Loads the profile of `user-partner` against a server answering the
    /// profile route with `answer`.
    private func load(_ answer: SocialHTTPAnswer?) async throws -> PublicProfileModel {
        var routes = ["/book/me/blocks": Self.emptyBlocks]
        if let answer { routes[Self.profilePath] = answer }
        let (repository, host) = try SocialHTTPStub.liveRepository(routes)
        let model = PublicProfileModel(userId: "user-partner", repository: repository)
        await model.load()
        #expect(SocialHTTPStub.requestedPaths(host: host).contains(Self.profilePath))
        return model
    }

    /// Target M. Each body is the W1 route's own refusal (backend base e2326db):
    /// 403 `blocked` from `_lib/safety-core.ts` `blockRefusalError` (`:54-56`,
    /// message `BLOCK_REFUSAL_MESSAGE` `:51`); 403 `account_deleted` from
    /// `_lib/account-guard.ts:104-108`; 404 `not_found` "Profile not found." from
    /// `_lib/public-profile-core.ts` `publicProfileNotFoundError`; 400
    /// `invalid_user_id` from `parsePublicProfileUserId`. The deployed server
    /// (`ef6f6a7ee`) has no such route and answers a 404 with no envelope.
    @Test("403 reads 'can't view', 404/400 read 'not available', neither as data nor as the other")
    func forbiddenAndNotFoundRenderDistinctStates() async throws {
        let forbiddenBodies = [
            SocialHTTPAnswer(403, #"{"error":{"code":"blocked","message":"This action isn't available between these accounts.","requestId":"req-1"}}"#),
            SocialHTTPAnswer(403, #"{"error":{"code":"account_deleted","message":"This account has been deleted and is no longer accessible.","requestId":"req-2"}}"#),
        ]
        let unavailableBodies: [SocialHTTPAnswer?] = [
            SocialHTTPAnswer(404, #"{"error":{"code":"not_found","message":"Profile not found.","requestId":"req-3"}}"#),
            SocialHTTPAnswer(400, #"{"error":{"code":"invalid_user_id","message":"userId is required.","requestId":"req-4"}}"#),
            nil, // the deployed server: no route, a 404 without an envelope
        ]

        for answer in forbiddenBodies {
            let model = try await load(answer)
            #expect(model.phase == .forbidden, "status \(answer.status)")
            #expect(model.profile == nil, "a refused profile rendered data")
            #expect(PublicProfileView.refusalTitle(for: model.phase) == "You can't view this profile")
        }
        for answer in unavailableBodies {
            let model = try await load(answer)
            #expect(model.phase == .unavailable, "status \(answer?.status ?? 404) (deployed no-route)")
            #expect(model.profile == nil, "a missing profile rendered data")
            #expect(PublicProfileView.refusalTitle(for: model.phase) == "Profile not available")
        }

        // A failure that is neither stays the retryable error, never a refusal.
        let outage = try await load(
            SocialHTTPAnswer(500, #"{"error":{"code":"internal_error","message":"Something broke.","requestId":"req-5"}}"#)
        )
        if case .error = outage.phase {} else {
            Issue.record("a 500 read as a refusal: \(outage.phase)")
        }
        #expect(PublicProfileView.refusalTitle(for: outage.phase) == nil)
    }

    /// A refusal that arrives after the profile had loaded takes the profile
    /// down with it: once a block stands, nothing about the person stays drawn.
    @Test("a refusal on refresh drops the profile that was on screen")
    func refusalOnRefreshDropsTheLoadedProfile() async throws {
        let (repository, host) = try SocialHTTPStub.liveRepository([
            "/book/me/blocks": Self.emptyBlocks,
            Self.profilePath: SocialHTTPAnswer(200, DeployedPublicProfileTests.w1Fixture),
        ])
        let model = PublicProfileModel(userId: "user-partner", repository: repository)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.profile?.displayName == "Synthetic Partner")

        SocialHTTPStub.setAnswer(
            SocialHTTPAnswer(403, #"{"error":{"code":"blocked","message":"This action isn't available between these accounts."}}"#),
            for: Self.profilePath,
            host: host
        )
        await model.load()
        #expect(model.phase == .forbidden)
        #expect(model.profile == nil, "the profile of a person behind a block stayed on screen")
    }
}

// MARK: - CL-115: pair detail → the partner's public profile (target N)
//
// Here rather than in PairsTests.swift, which would exceed swiftlint's
// 600-line file_length with them.

@Suite("CL-115: pair detail opens the partner's public profile")
@MainActor
struct PairDetailProfileEntryTests {

    private static let partnerProfile = #"{"profile":{"userId":"u-inviter","displayName":"Ada","avatarUrl":null,"avatarEmoji":null,"tier":"reader","currentStreak":null,"booksFinished":null,"equippedFrame":null,"equippedTheme":null,"badgeCount":1,"joinedAt":null}}"#

    private func pair(_ status: PairStatus, partnerId: String = "u-inviter") -> ReadingPair {
        ReadingPair(
            partnerId: partnerId, partnerDisplayName: "Ada", partnerAvatarUrl: nil,
            partnerAvatarEmoji: nil, partnerCurrentStreak: nil, status: status, pairedAt: nil
        )
    }

    /// Target N. An active, unblocked pair offers "View profile"; the profile
    /// it opens is `pair.partnerId`'s, read through the pairs screen's own
    /// session repository (the same live client answers the profile route).
    @Test("an active, unblocked pair offers its partner's profile, by partnerId, on the session repository")
    func pairDetailOffersPartnerProfileForActiveUnblockedPair() async throws {
        let (repository, host) = try SocialHTTPStub.liveRepository([
            "/book/me/blocks": SocialHTTPAnswer(200, #"{"blockedUsers":[]}"#),
            "/book/me/pairs": SocialHTTPAnswer(200, DeployedPairFixtures.pairsForAccepter),
            "/book/users/u-inviter/profile": SocialHTTPAnswer(200, Self.partnerProfile),
        ])
        let model = PairsModel(repository: repository)
        await model.load()
        let active = try #require(model.pairs.first)
        #expect(active.status == .active)

        let screen = PairDetailView(pair: active, model: model)
        let entry = try #require(screen.partnerProfileEntry(active), "no profile entry on an active pair")
        #expect(entry.partnerId == "u-inviter")

        let profileModel = entry.destinationModel()
        #expect(profileModel.userId == active.partnerId)
        await profileModel.load()
        #expect(profileModel.phase == .loaded)
        #expect(profileModel.profile?.userId == "u-inviter")
        #expect(
            SocialHTTPStub.requestedPaths(host: host).contains("/book/users/u-inviter/profile"),
            "the profile was not read through the pairs screen's session repository"
        )
    }

    /// Target N. No entry for a partner the user blocked, nor for a pair that
    /// is not active (ended, pending, or a status this app does not know).
    @Test("no profile entry for a blocked partner or a pair that is not active")
    func profileEntryAbsentForBlockedOrEndedPair() async throws {
        let repo = FakeSocialRepository(pairs: [pair(.active)])
        let model = PairsModel(repository: repo)
        await model.load()
        let active = try #require(model.pairs.first)
        let screen = PairDetailView(pair: active, model: model)
        #expect(screen.partnerProfileEntry(active) != nil)

        for status in [PairStatus.expired, .pending, .unknown("paused")] {
            #expect(
                screen.partnerProfileEntry(pair(status)) == nil,
                "a profile entry was offered for a \(status) pair"
            )
        }

        await model.block(partnerId: "u-inviter")
        #expect(
            screen.partnerProfileEntry(active) == nil,
            "a profile entry was offered for a blocked partner"
        )
    }
}

// MARK: - Refusal finality after W2-AI-ASK (W2-SOCIAL-SURFACES integration note 7)

/// Since W2-AI-ASK the live `ErrorMapper` maps a typed 403
/// (`AppError.ForbiddenReason`) to `.server(code:, refusal: .forbidden)`, not to
/// `.forbidden`. A refusal code neither helper lists must still be final.
@MainActor
@Suite("Integration note 7: an unlisted typed 403 is final on both social surfaces")
struct TypedRefusalFinalityTests {

    private static let reflectionPath = "/book/me/reflections/atomic-habits/3"

    /// Typed 403 bodies the reflection POST can answer that `finalCodes` does
    /// not list, backend e37a8b2: `email_verification_required` from
    /// `ensureUserBookStarted` (`_lib/ensure-book-started.ts:185`) →
    /// `assertFreeUnlockAllowed` (`_lib/abuse.ts:234-238`); `book_not_started`
    /// (`_lib/content-service.ts:228-232`, listed for `ensureUserBookStarted` at
    /// `_lib/ensure-book-started.ts:457-458`).
    static let unlistedTyped403s: [(code: String, message: String)] = [
        ("email_verification_required", "Please verify your email before claiming free access on this browser."),
        ("book_not_started", "We couldn't prepare this book yet. Try opening it again."),
    ]

    private static func body(_ code: String, _ message: String) -> SocialHTTPAnswer {
        SocialHTTPAnswer(403, #"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-n7"}}"#)
    }

    @Test("a reflection refused with an unlisted typed 403 is rejected with its reason, never queued or re-sent")
    func unlistedTyped403RejectsTheReflection() async throws {
        for refusal in Self.unlistedTyped403s {
            #expect(!ReflectionSaveFailure.finalCodes.contains(refusal.code), "\(refusal.code) is listed")
            let namespace = freshStorageNamespace()
            let outboxDirectory = try FileManager.default
                .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appending(path: "com.chapterflow/accounts/\(namespace)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: outboxDirectory) }
            let (repo, host) = try SocialHTTPStub.liveRepository(
                ["POST \(Self.reflectionPath)": Self.body(refusal.code, refusal.message)],
                storageNamespace: namespace
            )

            let outcome = try await repo.postReflection(
                bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
                text: "I stack the cue onto brushing my teeth."
            )
            guard case .rejected(let rejection) = outcome else {
                Issue.record("\(refusal.code): expected rejected, got \(outcome)")
                continue
            }
            #expect(rejection.code == refusal.code)
            #expect(rejection.message == refusal.message)
            #expect(await repo.getPendingReflections(bookId: "atomic-habits", chapterN: 3).isEmpty, "\(refusal.code) was queued")

            _ = try await repo.syncPendingReflections(bookId: "atomic-habits", chapterN: 3)
            let posts = SocialHTTPStub.requests(host: host).filter { $0.method == "POST" }
            #expect(posts.count == 1, "\(refusal.code) was re-sent on load")
        }
    }

    @Test("a public profile refused with an unlisted typed 403 reads 'can't view', not a retryable error")
    func unlistedTyped403ReadsForbiddenOnTheProfile() async throws {
        for refusal in Self.unlistedTyped403s {
            let path = "/book/users/user-partner/profile"
            let (repository, host) = try SocialHTTPStub.liveRepository([
                "/book/me/blocks": SocialHTTPAnswer(200, #"{"blockedUsers":[]}"#),
                path: Self.body(refusal.code, refusal.message),
            ])
            let model = PublicProfileModel(userId: "user-partner", repository: repository)
            await model.load()
            #expect(SocialHTTPStub.requestedPaths(host: host).contains(path))
            #expect(model.phase == .forbidden, "\(refusal.code): \(model.phase)")
            #expect(model.profile == nil)
            #expect(PublicProfileView.refusalTitle(for: model.phase) == "You can't view this profile")
        }
    }
}
