import Foundation

// MARK: - Durable records

/// One collected signal exactly as it was recorded: its surface name, the
/// declared field values and the moment it happened.
///
/// This is the queue's storage record, never a request body. It is sent only
/// after ``AnalyticsWireMapping`` turns it into a deployed-valid request
/// (CL-067). The stored keys (`name`, `properties`, `timestamp`) are the ones
/// the base build wrote, so records queued before this build still load and
/// go through the same mapping, or are discarded and counted when they no
/// longer map (invariant 10).
struct AnalyticsSignalRecord: Codable, Sendable, Equatable {
    let name: String
    let properties: [String: String]
    let timestamp: Date
}

/// Durable queue identity kept separate from the wire contract.
struct QueuedAnalyticsEvent: Codable, Sendable, Equatable {
    let id: UUID
    let signal: AnalyticsSignalRecord

    private enum CodingKeys: String, CodingKey {
        case id, name, properties, timestamp
    }

    init(id: UUID = UUID(), signal: AnalyticsSignalRecord) {
        self.id = id
        self.signal = signal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        signal = try AnalyticsSignalRecord(
            name: container.decode(String.self, forKey: .name),
            properties: container.decode([String: String].self, forKey: .properties),
            timestamp: container.decode(Date.self, forKey: .timestamp)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(signal.name, forKey: .name)
        try container.encode(signal.properties, forKey: .properties)
        try container.encode(signal.timestamp, forKey: .timestamp)
    }
}

// MARK: - Queue

/// A crash-safe, disk-backed FIFO queue for ``QueuedAnalyticsEvent`` values.
///
/// Events are persisted atomically (via `Data.write(to:options:.atomic)`) so
/// a crash mid-write never corrupts the file. The queue holds at most
/// `maxSize` events and silently drops the oldest once the ceiling is reached,
/// ensuring bounded storage.
///
/// This is an `actor` so all file operations are serialised.
actor DiskQueue {
    private let fileURL: URL
    let maxSize: Int
    private let log = AppLog(category: .analytics)

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(fileURL: URL, maxSize: Int = 500) {
        self.fileURL = fileURL
        self.maxSize = maxSize
    }

    // MARK: - Public API

    /// Appends `events` to the queue and returns the new total count.
    /// Drops the oldest events if the count would exceed `maxSize`.
    @discardableResult
    func enqueue(_ events: [AnalyticsSignalRecord]) throws -> Int {
        try enqueueQueued(events.map { QueuedAnalyticsEvent(signal: $0) })
    }

    private func enqueueQueued(_ events: [QueuedAnalyticsEvent]) throws -> Int {
        var current = load()
        current.append(contentsOf: events)
        if current.count > maxSize {
            current.removeFirst(current.count - maxSize)
        }
        try save(current)
        return current.count
    }

    /// Session-bound enqueue. The file mutation participates in the same
    /// generation barrier as the owning account scope.
    @discardableResult
    func enqueue(
        _ events: [QueuedAnalyticsEvent],
        permit: SessionWorkPermit,
        ticket: UInt64
    ) throws -> Int {
        try permit.commit(ticket) {
            try enqueueQueued(events)
        }
    }

    /// Returns the current queue without removing it. Delivery removes the
    /// prefix only after the transport succeeds, so a boundary during send
    /// cannot strand a dequeued batch.
    func snapshot(permit: SessionWorkPermit, ticket: UInt64) throws -> [QueuedAnalyticsEvent] {
        try permit.commit(ticket) {
            load()
        }
    }

    /// Removes only entries whose queue-local identities were resolved: sent
    /// with a 2xx (delivered or declined), dropped after a non-retryable 4xx,
    /// or discarded as unmappable. Never called for a retained event.
    /// A blocked send may allow max-size rollover to evict part of its original
    /// snapshot; identity reconciliation preserves every newly enqueued tail.
    func removeDelivered(
        _ delivered: [QueuedAnalyticsEvent],
        permit: SessionWorkPermit,
        ticket: UInt64
    ) throws {
        try permit.commit(ticket) {
            guard !delivered.isEmpty else { return }
            let deliveredIDs = Set(delivered.map(\.id))
            var current = load()
            while let first = current.first, deliveredIDs.contains(first.id) {
                current.removeFirst()
            }
            try save(current)
        }
    }

    /// Removes and returns all queued events atomically.
    /// Returns an empty array if the queue is empty or the file cannot be read.
    func dequeueAll() -> [AnalyticsSignalRecord] {
        let events = load()
        if !events.isEmpty {
            try? save([])
        }
        return events.map(\.signal)
    }

    /// Discards all queued events.
    func clear() throws {
        try save([])
    }

    func clear(permit: SessionWorkPermit, ticket: UInt64) throws {
        try permit.commit(ticket) {
            try clear()
        }
    }

    /// The current number of queued events (0 on read failure).
    var count: Int { load().count }

    /// Whether the queue is empty.
    var isEmpty: Bool { load().isEmpty }

    // MARK: - Private

    private func load() -> [QueuedAnalyticsEvent] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: fileURL)
            return try Self.decoder.decode([QueuedAnalyticsEvent].self, from: data)
        } catch {
            log.error("disk queue load failed")
            return []
        }
    }

    private func save(_ events: [QueuedAnalyticsEvent]) throws {
        let data = try Self.encoder.encode(events)
        // `.atomic` writes to a temp file then renames — crash-safe.
        try data.write(to: fileURL, options: .atomic)
    }
}
