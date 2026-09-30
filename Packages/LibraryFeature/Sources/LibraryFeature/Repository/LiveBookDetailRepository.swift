import CoreKit
import Foundation
import Models
import Networking

/// Production ``BookDetailRepository`` that fetches from the ChapterFlow REST API.
public actor LiveBookDetailRepository: BookDetailRepository {

    private let client: any APIClientProtocol

    public init(client: any APIClientProtocol) {
        self.client = client
    }

    public func getBook(id: String) async throws -> BookManifest {
        try await client.send(Endpoints.getBook(id: id))
    }

    public func getBookState(id: String) async throws -> BookStateGetResponse {
        try await client.send(Endpoints.getBookState(bookId: id))
    }

    public func startBook(id: String) async throws -> StartBookResponse {
        do {
            return try await client.send(Endpoints.startBook(bookId: id))
        } catch AppError.decoding {
            // The client decodes only a response it accepted as `2xx`, so an
            // unreadable body (empty, not JSON, not an object) still means the
            // server confirmed the start; only the chapter it named is unknown.
            return .unreadableBody
        }
    }

    public func getEntitlements() async throws -> EntitlementResponse {
        try await client.send(Endpoints.getEntitlements())
    }
}
