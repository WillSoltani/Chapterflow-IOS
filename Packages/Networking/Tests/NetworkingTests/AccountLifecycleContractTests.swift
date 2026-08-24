import Foundation
import Testing
@testable import Networking

/// The two deployed account-lifecycle routes, pinned to what the backend source
/// actually requires (`app/app/api/book/me/account/{delete,deactivate}/route.ts`
/// at backend revision `ef6f6a7ee`).
@Suite("Account lifecycle endpoints")
struct AccountLifecycleContractTests {

    private func jsonBody(_ endpoint: Endpoint) throws -> [String: Any] {
        let data = try #require(endpoint.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("delete carries the confirmation the deployed route refuses to act without")
    func deleteCarriesServerSideConfirmation() throws {
        let endpoint = try Endpoints.deleteAccount()
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/account/delete")
        #expect(endpoint.requiresAuth)
        // The route rejects any body whose `confirm` is not exactly "DELETE"
        // with 400 `confirmation_required`, so a request without it can never
        // delete an account — it can only ever fail.
        #expect(try jsonBody(endpoint)["confirm"] as? String == "DELETE")
    }

    @Test("deactivate sends the bodyless POST the deployed route reads nothing from")
    func deactivateSendsEmptyBody() throws {
        let endpoint = try Endpoints.deactivateAccount()
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/account/deactivate")
        #expect(endpoint.requiresAuth)
        #expect(try jsonBody(endpoint).isEmpty)
    }
}
