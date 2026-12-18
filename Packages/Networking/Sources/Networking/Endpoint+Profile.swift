import Foundation

// MARK: - Own-profile write

public extension Endpoints {

    /// `PATCH /book/me/profile` — saves fields of the reader's own profile.
    ///
    /// The deployed route (`me/profile/route.ts:306` onward) reads the body as
    /// `{"profile":{...}}` (or bare, `:320-323`), trims `displayName` and cuts it
    /// to 80 characters (`cleanDisplayName`, `:114-116`), silently drops keys it
    /// does not know, and answers with the same `{profile, identity,
    /// inferredLocation, updatedAt}` body as `GET` (`:490`). A 200 therefore
    /// confirms only the fields its `profile` echoes.
    ///
    /// Registry id `own-profile.patch` (reserved; registered by the backend once
    /// this producer exists).
    static func patchMyProfile<Body: Encodable & Sendable>(_ body: Body) throws -> Endpoint {
        try Endpoint(method: .patch, path: "/book/me/profile", body: body)
    }
}
