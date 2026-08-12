import Testing
import Foundation
import CoreKit
import Models
import Networking
@testable import SocialFeature

// MARK: - Stub client

private final class SafetyStubClient: APIClientProtocol, @unchecked Sendable {
    var sentPaths: [String] = []
    var failWith: (any Error)?

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        sentPaths.append(endpoint.path)
        if let failWith { throw failWith }
        let data = Data("{}".utf8)
        do {
            return try JSONCoding.decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decoding(error)
        }
    }
}

private func testNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "a", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

// MARK: - Red proof

@Suite("WP-SAFE-02 red proof")
struct SafetyRedProofTests {

    static func pair(_ id: String) -> ReadingPair {
        ReadingPair(
            partnerId: id,
            partnerDisplayName: "Partner \(id)",
            partnerAvatarUrl: nil,
            partnerAvatarEmoji: nil,
            partnerTier: .reader,
            partnerCurrentStreak: 3,
            partnerBooksFinished: 1,
            status: .active,
            pairedAt: nil
        )
    }

    @Test("a blocked partner does not reappear in the pairs list")
    @MainActor
    func blockedPartnerDoesNotReappearInPairs() async {
        let repo = FakeSocialRepository(pairs: [Self.pair("partner-1"), Self.pair("partner-2")])
        try? await repo.blockUser(userId: "partner-1")
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(
            !model.pairs.contains { $0.partnerId == "partner-1" },
            "a blocked author's content reappeared on the pairs surface"
        )
    }

    @Test("a block survives relaunch")
    func blockSurvivesRelaunch() async throws {
        let namespace = testNamespace()
        let client = SafetyStubClient()
        let first = try LiveSocialRepository(client: client, storageNamespace: namespace)
        try await first.blockUser(userId: "partner-1")
        #expect(await first.isBlocked(userId: "partner-1"))

        // Relaunch: a fresh repository over the same account storage.
        let second = try LiveSocialRepository(client: client, storageNamespace: namespace)
        #expect(
            await second.isBlocked(userId: "partner-1"),
            "the block did not survive relaunch"
        )
    }
}
