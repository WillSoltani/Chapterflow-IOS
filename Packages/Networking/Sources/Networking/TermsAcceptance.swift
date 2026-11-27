import CoreKit
import Foundation

// MARK: - Terms of Service and Code of Conduct acceptance (OD-20)
//
// The one client implementation of `GET`/`POST /book/me/terms` (backend
// `app/app/api/book/me/terms/route.ts`, `app/app/api/book/_lib/terms-consent-core.ts`
// :208-231). Onboarding, pairing and scenario submission all read the server's
// status through ``TermsAcceptanceStatus`` and decide through
// ``TermsAcceptanceStatus/decision(for:)``, so "accepted" means one thing
// everywhere and fails closed in one place.
//
// The version a reader accepts is always the server's `currentTermsVersion` from
// the status they were shown. No version is ever written into the app: the
// route answers 409 `terms_version_mismatch` for any other value.

/// A legal document a reader accepts through `POST /book/me/terms`.
///
/// Raw values are the route's wire names. Request-only: the status never sends
/// a document name back, so there is no server enum here to evolve. Case order
/// is the order a request names them in: Terms before Conduct.
public enum TermsDocument: String, Sendable, Hashable, CaseIterable, Encodable {
    case terms
    case conduct
}

/// One document's recorded acceptance, as the status reports it.
///
/// Both fields are `null` until the reader accepts. `acceptedAt` stays a string:
/// the app never displays it and must not fail a status over its format.
public struct TermsDocumentRecord: Decodable, Sendable, Equatable {
    public let acceptedAt: String?
    public let version: String?

    public init(acceptedAt: String?, version: String?) {
        self.acceptedAt = acceptedAt
        self.version = version
    }
}

/// The body of a `200` from `GET` or `POST /book/me/terms`.
///
/// Every field decodes as optional. A missing `requires*` flag is **unknown**,
/// never "not required": ``decision(for:)`` holds the gate for it.
public struct TermsAcceptanceStatus: Decodable, Sendable, Equatable {
    public let currentTermsVersion: String?
    public let terms: TermsDocumentRecord?
    public let conduct: TermsDocumentRecord?
    public let requiresTermsAcceptance: Bool?
    public let requiresConductAcceptance: Bool?

    public init(
        currentTermsVersion: String?,
        terms: TermsDocumentRecord? = nil,
        conduct: TermsDocumentRecord? = nil,
        requiresTermsAcceptance: Bool?,
        requiresConductAcceptance: Bool?
    ) {
        self.currentTermsVersion = currentTermsVersion
        self.terms = terms
        self.conduct = conduct
        self.requiresTermsAcceptance = requiresTermsAcceptance
        self.requiresConductAcceptance = requiresConductAcceptance
    }

    /// Whether the server still requires `document`; `nil` when its flag is absent.
    public func requires(_ document: TermsDocument) -> Bool? {
        switch document {
        case .terms: requiresTermsAcceptance
        case .conduct: requiresConductAcceptance
        }
    }

    /// The one "confirmed for these documents" decision, fail-closed.
    ///
    /// - ``TermsAcceptanceDecision/confirmed`` only when every document in
    ///   `documents` has its flag present and `false`. An empty set confirms
    ///   nothing.
    /// - ``TermsAcceptanceDecision/required(_:)`` with the exact request an
    ///   "I Agree" must send: this status's version and only the documents of
    ///   `documents` the server still requires, Terms before Conduct.
    /// - ``TermsAcceptanceDecision/unknown`` when a flag is missing, or a
    ///   document is required but the status names no usable version.
    public func decision(for documents: Set<TermsDocument>) -> TermsAcceptanceDecision {
        guard !documents.isEmpty else { return .unknown }
        var required: [TermsDocument] = []
        for document in TermsDocument.allCases where documents.contains(document) {
            switch requires(document) {
            case nil: return .unknown
            case true?: required.append(document)
            case false?: continue
            }
        }
        if required.isEmpty { return .confirmed }
        guard let version = currentTermsVersion,
              let request = TermsAcceptanceBody(version: version, documents: required)
        else { return .unknown }
        return .required(request)
    }
}

/// What ``TermsAcceptanceStatus/decision(for:)`` concluded.
public enum TermsAcceptanceDecision: Sendable, Equatable {
    /// The server reports none of the asked documents as required.
    case confirmed
    /// Acceptance is required; the associated body is what "I Agree" sends.
    case required(TermsAcceptanceBody)
    /// The status cannot prove either: hold the gate and offer Retry.
    case unknown
}

/// Body for `POST /book/me/terms`: `{"version","documents":[...]}`.
///
/// The route rejects an empty, duplicated or unknown document list and a blank
/// version with 400 `invalid_input`; this type cannot express any of them.
public struct TermsAcceptanceBody: Encodable, Sendable, Equatable {
    public let version: String
    public let documents: [TermsDocument]

    /// `nil` for a blank version or no documents. Duplicates collapse and the
    /// order is always Terms before Conduct.
    public init?(version: String, documents: some Sequence<TermsDocument>) {
        let named = Set(documents)
        let ordered = TermsDocument.allCases.filter { named.contains($0) }
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !ordered.isEmpty else {
            return nil
        }
        self.version = version
        self.documents = ordered
    }
}

extension TermsAcceptanceBody {
    /// The error code of the route's 409: the version shown is no longer
    /// current. The client re-fetches the status and waits for a new tap.
    public static let versionMismatchCode = "terms_version_mismatch"

    /// `true` when `error` is the route's 409 `terms_version_mismatch`.
    public static func isVersionMismatch(_ error: any Error) -> Bool {
        if case .server(let code, _, _, _)? = error as? AppError {
            return code == versionMismatchCode
        }
        return false
    }
}
