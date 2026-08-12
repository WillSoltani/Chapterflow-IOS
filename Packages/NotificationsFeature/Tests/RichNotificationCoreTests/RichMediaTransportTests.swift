import Testing
import Foundation
@testable import RichNotificationCore

/// The privacy and time bounds of the shipping media fetch, asserted on the
/// exact `URLSessionConfiguration` and `URLRequest` it uses.
///
/// No test here performs a network call.
@Suite("RichMedia — transport bounds and privacy")
struct RichMediaTransportTests {

    // MARK: - Privacy: what the fetch does not carry

    @Test("session stores no cookies and refuses to accept them")
    func sessionCarriesNoCookies() {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)
        #expect(config.httpCookieStorage == nil)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
    }

    @Test("session holds no credential storage")
    func sessionCarriesNoCredentials() {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)
        #expect(config.urlCredentialStorage == nil)
    }

    @Test("session persists nothing: no cache, no reuse of a cached body")
    func sessionPersistsNothing() {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
    }

    @Test("session sends fixed identity headers, never the device locale list")
    func sessionSendsFixedIdentityHeaders() throws {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)
        let headers = try #require(config.httpAdditionalHeaders as? [String: String])

        #expect(headers["User-Agent"] == RichMediaTransport.userAgent)
        #expect(headers["Accept-Language"] == RichMediaTransport.acceptLanguage)
        #expect(headers["Accept"] == "image/*")
        // No authorization, no account/device identifier, no cookie header.
        #expect(headers["Authorization"] == nil)
        #expect(headers["Cookie"] == nil)
        #expect(headers.count == 3, "the media fetch sends exactly these three headers")
    }

    @Test("request is a bare cookie-less GET with no body")
    func requestIsBareGet() {
        let request = RichMediaTransport.makeRequest(url: RichMediaFixtures.allowedURL, budget: .standard)
        #expect(request.httpMethod == "GET")
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
    }

    @Test("request URL is exactly the payload URL — no identifiers are appended")
    func requestDoesNotDecorateTheURL() {
        let request = RichMediaTransport.makeRequest(url: RichMediaFixtures.allowedURL, budget: .standard)
        #expect(request.url == RichMediaFixtures.allowedURL)
    }

    // MARK: - Time bounds

    @Test("session and request timeouts come from the budget, not a default")
    func timeoutsComeFromTheBudget() {
        let budget = RichMediaBudget(
            maxByteCount: 1,
            maxDecodedByteCount: 1,
            deadline: 3,
            connectTimeout: 2,
            allowedHostSuffixes: ["chapterflow.ca"],
            allowedMIMETypes: ["image/png"]
        )
        let config = RichMediaTransport.sessionConfiguration(budget: budget)
        #expect(config.timeoutIntervalForRequest == 2)
        #expect(config.timeoutIntervalForResource == 3)
        #expect(config.waitsForConnectivity == false, "waiting for connectivity would outlive the extension")

        let request = RichMediaTransport.makeRequest(url: RichMediaFixtures.allowedURL, budget: budget)
        #expect(request.timeoutInterval == 2)
    }

    @Test("transport requires TLS 1.2 or better")
    func transportRequiresModernTLS() {
        let config = RichMediaTransport.sessionConfiguration(budget: .standard)
        #expect(config.tlsMinimumSupportedProtocolVersion == .TLSv12)
    }

    // MARK: - The budget itself is discoverable, not a magic number

    @Test("the shipping budget states every bound explicitly")
    func shippingBudgetIsExplicit() {
        let budget = RichMediaBudget.standard
        #expect(budget.maxByteCount == 2_000_000)
        #expect(budget.maxDecodedByteCount == 12_000_000)
        #expect(budget.deadline == 5)
        #expect(budget.connectTimeout == 5)
        #expect(budget.allowedHostSuffixes == ["chapterflow.ca"])
        #expect(budget.allowedMIMETypes == ["image/jpeg", "image/png", "image/gif", "image/webp"])
    }

    @Test("every bound stays well inside the notification service extension limits")
    func budgetStaysInsideExtensionLimits() {
        let budget = RichMediaBudget.standard
        let extensionMemoryLimitBytes = 24 * 1_000_000
        let extensionWallClockSeconds: TimeInterval = 30

        #expect(budget.maxByteCount + budget.maxDecodedByteCount < extensionMemoryLimitBytes,
                "compressed body plus decode must not approach the extension memory limit")
        #expect(budget.deadline < extensionWallClockSeconds / 2,
                "the fetch deadline must leave the extension time to deliver")
        #expect(budget.connectTimeout <= budget.deadline)
    }

    // MARK: - MIME normalisation

    @Test("MIME comparison ignores parameters and case", arguments: [
        "image/png", "IMAGE/PNG", "image/png; charset=binary", " image/png ",
    ])
    func mimeNormalisation(raw: String) {
        #expect(RichMediaBudget.standard.allowsMIMEType(raw))
    }

    @Test("absent or unrelated MIME types are never allowed", arguments: [
        nil, "", "text/html", "application/octet-stream", "image/svg+xml",
    ])
    func mimeRejection(raw: String?) {
        #expect(RichMediaBudget.standard.allowsMIMEType(raw) == false)
    }
}
