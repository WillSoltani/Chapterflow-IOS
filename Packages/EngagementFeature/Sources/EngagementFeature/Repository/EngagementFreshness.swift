import Foundation
import SwiftUI
import DesignSystem

// MARK: - EngagementRead

/// A value an engagement read returned, with how fresh it is (CL-111).
///
/// `fetchedAt` is when the SERVER answered — a cache read never re-stamps it.
/// `isFromCache` is `true` whenever the value was served from the in-memory or
/// disk cache rather than from this call's network answer.
public struct EngagementRead<Value: Sendable>: Sendable {
    public let value: Value
    public let fetchedAt: Date
    public let isFromCache: Bool

    public init(value: Value, fetchedAt: Date, isFromCache: Bool) {
        self.value = value
        self.fetchedAt = fetchedAt
        self.isFromCache = isFromCache
    }

    public var freshness: EngagementFreshness {
        EngagementFreshness(fetchedAt: fetchedAt, isFromCache: isFromCache)
    }

    func map<Other: Sendable>(_ transform: (Value) -> Other) -> EngagementRead<Other> {
        EngagementRead<Other>(value: transform(value), fetchedAt: fetchedAt, isFromCache: isFromCache)
    }
}

/// How fresh a screen's data is: shown as a non-blocking "as of" note.
public struct EngagementFreshness: Sendable, Equatable {
    public let fetchedAt: Date
    public let isFromCache: Bool

    public init(fetchedAt: Date, isFromCache: Bool) {
        self.fetchedAt = fetchedAt
        self.isFromCache = isFromCache
    }
}

// MARK: - EngagementFreshnessNote

/// The non-blocking freshness line an engagement screen draws above its
/// content: "As of 10:02 AM" when the data came from the cache, and "Couldn't
/// refresh" when a refresh after a successful load failed. Draws nothing when
/// the data is this call's network answer and nothing failed.
struct EngagementFreshnessNote: View {
    let freshness: EngagementFreshness?
    let refreshFailed: Bool

    var body: some View {
        if let text = Self.text(freshness: freshness, refreshFailed: refreshFailed) {
            Label(text, systemImage: refreshFailed ? "exclamationmark.arrow.circlepath" : "clock")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
        }
    }

    /// The line's words, or `nil` when there is nothing to say.
    nonisolated static func text(freshness: EngagementFreshness?, refreshFailed: Bool) -> String? {
        let asOf = freshness.map {
            String(localized: "As of \($0.fetchedAt.formatted(date: .abbreviated, time: .shortened))")
        }
        if refreshFailed {
            return asOf.map { String(localized: "Couldn't refresh. \($0)") } ?? String(localized: "Couldn't refresh.")
        }
        guard let freshness, freshness.isFromCache else { return nil }
        return asOf
    }
}
