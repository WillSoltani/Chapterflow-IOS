import Testing
import Foundation
// CoreKitTests links only CoreKit; Sentry is reachable as CoreKit's transitive
// dependency, so the event type the reporter's `beforeSend` sees can be built
// here without changing any Package.swift.
import Sentry
@testable import CoreKit

/// CL-143 — Sentry's `beforeSend` runs the redaction pass over every event
/// field `SentryCrashReporter.cleanEvent` names, not only breadcrumbs and
/// extras. An event that carries an email and a `Bearer` credential in each of
/// those fields must leave with neither, and with no account identity added
/// (OD-15).
@Suite("Sentry event scrub")
struct SentryEventScrubTests {

    private static let email = "reader@example.com"
    private static let secret = "eyJhbGciOiJIUzI1NiJ9.c2VjcmV0LXBheWxvYWQ.abc123def456"
    private static let bearer = "Bearer \(secret)"
    private static let dirty = "failed for \(email) with \(bearer)"

    /// True when `value` still carries the email or the credential.
    private static func leaks(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.contains(email) || value.contains(secret)
    }

    private static func dirtyEvent() -> Event {
        let event = Event(level: .error)
        let message = SentryMessage(formatted: dirty)
        message.message = "raw \(dirty)"
        message.params = [dirty]
        event.message = message
        event.exceptions = [Exception(value: dirty, type: "Error<\(email)>")]
        event.tags = ["account": email, "auth": bearer]
        event.context = [
            "app": ["note": dirty, "nested": ["deep": email], "list": [bearer, 3]],
            "device": ["count": 2]
        ]
        let request = SentryRequest()
        request.url = "https://app.chapterflow.ca/app/api/book/me?email=\(email)"
        request.queryString = "email=\(email)"
        request.headers = ["Authorization": bearer]
        event.request = request
        let user = User()
        user.email = email
        user.username = email
        user.name = dirty
        user.ipAddress = "203.0.113.7 \(email)"
        event.user = user
        let crumb = Breadcrumb(level: .info, category: "net")
        crumb.message = dirty
        crumb.data = ["who": email, "count": 1]
        event.breadcrumbs = [crumb]
        event.extra = ["auth": bearer, "count": 4]
        return event
    }

    @Test("message, exceptions, tags, contexts, request and user are scrubbed")
    func scrubsMessageExceptionsTagsContextsRequestAndUser() throws {
        let event = Self.dirtyEvent()
        SentryCrashReporter.cleanEvent(event)

        let message = try #require(event.message)
        #expect(!Self.leaks(message.formatted), "message.formatted: \(message.formatted)")
        #expect(!Self.leaks(message.message), "message.message: \(message.message ?? "nil")")
        #expect(!(message.params ?? []).contains(where: Self.leaks), "message.params: \(message.params ?? [])")

        let exception = try #require(event.exceptions?.first)
        #expect(!Self.leaks(exception.value), "exception.value: \(exception.value)")
        #expect(!Self.leaks(exception.type), "exception.type: \(exception.type)")

        #expect(!(event.tags ?? [:]).values.contains(where: Self.leaks), "tags: \(event.tags ?? [:])")

        let context = try #require(event.context)
        #expect(!Self.leaks("\(context)"), "context: \(context)")
        // Non-string leaves survive untouched.
        #expect(context["device"]?["count"] as? Int == 2)

        let request = try #require(event.request)
        #expect(!Self.leaks(request.url), "request.url: \(request.url ?? "nil")")
        #expect(!Self.leaks(request.queryString), "request.queryString: \(request.queryString ?? "nil")")
        #expect(!(request.headers ?? [:]).values.contains(where: Self.leaks), "headers: \(request.headers ?? [:])")

        let user = try #require(event.user)
        #expect(!Self.leaks(user.email), "user.email: \(user.email ?? "nil")")
        #expect(!Self.leaks(user.username), "user.username: \(user.username ?? "nil")")
        #expect(!Self.leaks(user.name), "user.name: \(user.name ?? "nil")")
        #expect(!Self.leaks(user.ipAddress), "user.ipAddress: \(user.ipAddress ?? "nil")")
        // No identity is added (OD-15).
        #expect(user.userId == nil)

        // Breadcrumb and extra scrubbing is unchanged.
        let crumb = try #require(event.breadcrumbs?.first)
        #expect(!Self.leaks(crumb.message), "breadcrumb.message: \(crumb.message ?? "nil")")
        #expect(!Self.leaks("\(crumb.data ?? [:])"), "breadcrumb.data: \(crumb.data ?? [:])")
        #expect(crumb.data?["count"] as? Int == 1)
        #expect(!Self.leaks("\(event.extra ?? [:])"), "extra: \(event.extra ?? [:])")
        #expect(event.extra?["count"] as? Int == 4)
    }

    @Test("an event with no user gains none")
    func scrubAddsNoIdentity() {
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: Self.dirty)
        SentryCrashReporter.cleanEvent(event)
        #expect(event.user == nil)
        #expect(event.request == nil)
        #expect(event.tags == nil)
    }
}
