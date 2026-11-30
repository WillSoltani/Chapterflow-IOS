import Foundation
import Models
import Networking
import SocialFeature
import Testing

private struct NativeContractCase: Sendable, CustomTestStringConvertible {
    let operationID: String
    let decode: @Sendable (Data) throws -> Void

    var testDescription: String { operationID }
}

private func fixtureCase<Value: Decodable & Sendable>(
    _ operationID: String,
    _ type: Value.Type
) -> NativeContractCase {
    NativeContractCase(operationID: operationID) { data in
        _ = try JSONDecoder.chapterFlow.decode(type, from: data)
    }
}

// Backend-owned success payloads from contracts/native-ios/v1/contract-bundle.json.
// These routes use the public response types also called by their production repositories.
private let cases: [NativeContractCase] = [
    fixtureCase("mobile-config.get", IOSAppConfig.self),
    fixtureCase("notebook.post", NotebookCreateResponse.self),
    fixtureCase("own-profile.get", OwnProfileResponse.self),
    fixtureCase("pair-accept.post", PairAcceptResponse.self),
    fixtureCase("pair-nudge.post", PairAckResponse.self),
    fixtureCase("pair.delete", PairAckResponse.self),
    fixtureCase("pairs.get", PairsListResponse.self),
    fixtureCase("reading-session.post", ReadingSessionAcceptedResponse.self),
    fixtureCase("reflection.post", PostReflectionResponse.self),
    fixtureCase("share-event.post", ShareEventResponse.self)
]

@Suite("Production responses outside Models decode native contract fixtures")
struct NativeContractFixtureDecodeTests {
    @Test("canonical and deployed-compatible success payloads", arguments: cases)
    private func decodesSuccessAndAliases(_ fixture: NativeContractCase) throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let bundleURL = root.appending(path: "contracts/native-ios/v1/contract-bundle.json")
        let data = try Data(contentsOf: bundleURL)
        let bundle = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let operations = try #require(bundle["operations"] as? [[String: Any]])
        let operation = try #require(operations.first { $0["id"] as? String == fixture.operationID })
        let fixtures = try #require(operation["fixtures"] as? [String: Any])
        let canonical = try #require(fixtures["success"] as? [String: Any])
        let aliases = try #require(fixtures["deployedCompatibleSuccessAliases"] as? [[String: Any]])
        for success in [canonical] + aliases {
            let payload = try #require(success["payload"] as? [String: Any])
            try #require(payload["kind"] as? String == "json")
            let value = try #require(payload["value"])
            try fixture.decode(JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
        }
    }
}
