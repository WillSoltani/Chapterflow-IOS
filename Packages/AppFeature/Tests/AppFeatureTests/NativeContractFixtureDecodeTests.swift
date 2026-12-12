import Foundation
import Models
import Networking
@testable import SocialFeature
import Testing

private struct NativeContractCase: Sendable, CustomTestStringConvertible {
    let operationID: String
    let decode: @Sendable (Data) throws -> Void
    /// Decodes the payload and evaluates the row's field assertion; nil when the row has none.
    let fieldHolds: @Sendable (Data) throws -> Bool?

    var testDescription: String { operationID }
}

private func fixtureCase<Value: Decodable & Sendable>(
    _ operationID: String,
    _ type: Value.Type,
    field: (@Sendable (Value) -> Bool)? = nil
) -> NativeContractCase {
    NativeContractCase(
        operationID: operationID,
        decode: { data in
            _ = try JSONDecoder.chapterFlow.decode(type, from: data)
        },
        fieldHolds: { data in
            guard let field else { return nil }
            return field(try JSONDecoder.chapterFlow.decode(type, from: data))
        }
    )
}

// Backend-owned success payloads from contracts/native-ios/v1/contract-bundle.json.
// These routes use the public response types also called by their production repositories
// (OwnProfilePatchResponse is SocialFeature-internal, read through @testable import).
// Each row's field assertion is a value the canonical fixture holds; the guard test below
// proves every row can fail (W8-CONTRACT-REPIN, OWNER_DECISIONS S106 (2)).
private let cases: [NativeContractCase] = [
    fixtureCase("mobile-config.get", IOSAppConfig.self) { $0.minSupportedVersion == "1.0.0" },
    fixtureCase("own-profile.get", OwnProfileResponse.self) { $0.profile.userId == "user-synthetic" },
    fixtureCase("pairs.get", PairsListResponse.self) { $0.pairs.map(\.partnerId) == ["partner-1"] },
    fixtureCase("reading-session.post", ReadingSessionAcceptedResponse.self) { $0.dayKey == "2026-09-26" },
    fixtureCase("reflection.post", PostReflectionResponse.self) {
        $0.reflection?.chapterN == 3 && $0.award?.awarded == true && $0.award?.amount == 5
    },
    fixtureCase("terms.get", TermsAcceptanceStatus.self) {
        $0.currentTermsVersion == "2026-10-01" && $0.requiresConductAcceptance == true
    },
    fixtureCase("terms.post", TermsAcceptanceStatus.self) {
        $0.conduct?.version == "2026-10-01" && $0.requiresConductAcceptance == false
    },
    fixtureCase("public-profile.get", PublicProfileResponse.self) { $0.profile.userId == "user-partner-synthetic" },
    fixtureCase("reflections.get", ReflectionsResponse.self) { $0.reflections.map(\.exampleId) == ["ex-cue-2"] },
    fixtureCase("blocked-users.get", BlockedUsersResponse.self) { $0.blockedUsers.map(\.userId) == ["userId-synthetic"] },
    fixtureCase("notebook.delete", NotebookDeleteResponse.self) { $0.deleted == true },
    fixtureCase("notebook.patch", NotebookUpdateResponse.self) {
        $0.entry.id == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"
    },
    fixtureCase("notebook.post", NotebookCreateResponse.self) {
        $0.entry.id == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"
    },
    fixtureCase("own-profile.patch", OwnProfilePatchResponse.self) { $0.update.storedDisplayName == "Synthetic Reader" },
]

private func successPayloads(_ operationID: String) throws -> [Data] {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let bundleURL = root.appending(path: "contracts/native-ios/v1/contract-bundle.json")
    let data = try Data(contentsOf: bundleURL)
    let bundle = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let operations = try #require(bundle["operations"] as? [[String: Any]])
    let operation = try #require(operations.first { $0["id"] as? String == operationID })
    let fixtures = try #require(operation["fixtures"] as? [String: Any])
    let canonical = try #require(fixtures["success"] as? [String: Any])
    let aliases = try #require(fixtures["deployedCompatibleSuccessAliases"] as? [[String: Any]])
    return try ([canonical] + aliases).map { success in
        let payload = try #require(success["payload"] as? [String: Any])
        try #require(payload["kind"] as? String == "json")
        let value = try #require(payload["value"])
        return try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
    }
}

@Suite("Production responses outside Models decode native contract fixtures")
struct NativeContractFixtureDecodeTests {
    @Test("canonical and deployed-compatible success payloads", arguments: cases)
    private func decodesSuccessAndAliases(_ fixture: NativeContractCase) throws {
        let payloads = try successPayloads(fixture.operationID)
        for payload in payloads {
            try fixture.decode(payload)
        }
        let canonical = try #require(payloads.first)
        let holds = try fixture.fieldHolds(canonical)
        #expect(holds == true, "\(fixture.operationID): the field assertion must hold on the canonical fixture")
    }

    @Test("every decode row can fail: its type throws on {} or its field assertion does", arguments: cases)
    private func everyDecodeRowCanFail(_ fixture: NativeContractCase) throws {
        let empty = Data("{}".utf8)
        guard (try? fixture.decode(empty)) != nil else { return }
        let holds = try fixture.fieldHolds(empty)
        #expect(holds == false, "\(fixture.operationID) decodes {}: its row needs a field assertion that {} fails")
    }
}
