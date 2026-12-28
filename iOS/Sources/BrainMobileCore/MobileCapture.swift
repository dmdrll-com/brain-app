import BrainCore
import CryptoKit
import Foundation

public enum MobileCaptureError: Error, Equatable, Sendable {
    case emptyText
    case textTooLong
    case payloadHashMismatch
    case missingPayload(UUID)
}

public struct MobileCapturePayload: Codable, Equatable, Sendable {
    public static let maximumCharacters = 500

    public let text: String

    public init(text: String) throws {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw MobileCaptureError.emptyText }
        guard normalized.count <= Self.maximumCharacters else { throw MobileCaptureError.textTooLong }
        self.text = normalized
    }

    public var sha256: String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct MobileCaptureRecord: Codable, Equatable, Identifiable, Sendable {
    public let event: DeviceEventEnvelope
    public let payload: MobileCapturePayload

    public var id: UUID { event.id }

    public init(event: DeviceEventEnvelope, payload: MobileCapturePayload) throws {
        guard event.payloadSHA256 == payload.sha256 else { throw MobileCaptureError.payloadHashMismatch }
        try DeviceEventValidator.validate(event)
        self.event = event
        self.payload = payload
    }

    public static func make(
        text: String,
        kind: DeviceEventKind,
        origin: BrainClientPlatform,
        originDeviceID: String,
        id: UUID = UUID(),
        createdAt: Date = Date()
    ) throws -> MobileCaptureRecord {
        let payload = try MobileCapturePayload(text: text)
        let event = DeviceEventEnvelope(
            id: id,
            originDeviceID: originDeviceID,
            origin: origin,
            kind: kind,
            createdAt: createdAt,
            payloadSHA256: payload.sha256,
            idempotencyKey: "\(origin.rawValue):\(originDeviceID):\(id.uuidString.lowercased())"
        )
        return try MobileCaptureRecord(event: event, payload: payload)
    }
}

public struct MobileCaptureOutbox: Codable, Equatable, Sendable {
    public private(set) var queue: DeviceEventQueue
    public private(set) var payloads: [UUID: MobileCapturePayload]
    public private(set) var pendingUndoEventIDs: Set<UUID>

    public init() {
        queue = DeviceEventQueue()
        payloads = [:]
        pendingUndoEventIDs = []
    }

    public init(
        queue: DeviceEventQueue,
        payloads: [UUID: MobileCapturePayload],
        pendingUndoEventIDs: Set<UUID> = []
    ) throws {
        for entry in queue.entries {
            guard let payload = payloads[entry.event.id] else {
                throw MobileCaptureError.missingPayload(entry.event.id)
            }
            guard payload.sha256 == entry.event.payloadSHA256 else {
                throw MobileCaptureError.payloadHashMismatch
            }
        }
        self.queue = queue
        self.payloads = payloads
        self.pendingUndoEventIDs = pendingUndoEventIDs
    }

    @discardableResult
    public mutating func enqueue(_ record: MobileCaptureRecord) throws -> DeviceEventEnqueueResult {
        let result = try queue.enqueue(record.event)
        switch result {
        case .inserted:
            payloads[record.id] = record.payload
            if pendingUndoEventIDs.remove(record.id) != nil {
                try queue.undo(eventID: record.id)
            }
        case .duplicate(let existingEventID):
            guard payloads[existingEventID] == record.payload else {
                throw MobileCaptureError.payloadHashMismatch
            }
        }
        return result
    }

    public var records: [MobileCaptureRecord] {
        queue.entries.compactMap { entry in
            guard let payload = payloads[entry.event.id] else { return nil }
            return try? MobileCaptureRecord(event: entry.event, payload: payload)
        }
    }

    public var pendingRecords: [MobileCaptureRecord] {
        queue.pendingEvents.compactMap { event in
            guard let payload = payloads[event.id] else { return nil }
            return try? MobileCaptureRecord(event: event, payload: payload)
        }
    }

    public func state(for eventID: UUID) -> DeviceEventDeliveryState? {
        queue.entries.first(where: { $0.event.id == eventID })?.state
    }

    public mutating func markDelivered(eventID: UUID, at date: Date = Date()) throws {
        try queue.markDelivered(eventID: eventID, at: date)
    }

    public mutating func reject(eventID: UUID, reason: String, at date: Date = Date()) throws {
        try queue.reject(eventID: eventID, reason: reason, at: date)
    }

    public mutating func undo(eventID: UUID, at date: Date = Date()) throws {
        try queue.undo(eventID: eventID, at: date)
    }

    /// Applies an undo even when WatchConnectivity delivers it before the original event.
    /// The tombstone is bounded by the outbox lifecycle and consumed when the event arrives.
    public mutating func requestUndo(eventID: UUID, at date: Date = Date()) throws {
        if state(for: eventID) == nil {
            pendingUndoEventIDs.insert(eventID)
            return
        }
        try queue.undo(eventID: eventID, at: date)
    }

    private enum CodingKeys: String, CodingKey { case queue, payloads, pendingUndoEventIDs }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let queue = try container.decode(DeviceEventQueue.self, forKey: .queue)
        let payloads = try container.decode([UUID: MobileCapturePayload].self, forKey: .payloads)
        let pendingUndoEventIDs = try container.decodeIfPresent(
            Set<UUID>.self,
            forKey: .pendingUndoEventIDs
        ) ?? []
        try self.init(queue: queue, payloads: payloads, pendingUndoEventIDs: pendingUndoEventIDs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(queue, forKey: .queue)
        try container.encode(payloads, forKey: .payloads)
        try container.encode(pendingUndoEventIDs, forKey: .pendingUndoEventIDs)
    }
}

public enum MobileTransportMessage: Codable, Equatable, Sendable {
    case capture(MobileCaptureRecord)
    case undo(eventID: UUID)
    case voiceIntent(MobileVoiceIntentRoute)
}

public enum MobileOutboxPersistence {
    public static func load(from url: URL) throws -> MobileCaptureOutbox {
        guard FileManager.default.fileExists(atPath: url.path) else { return MobileCaptureOutbox() }
        return try JSONDecoder().decode(MobileCaptureOutbox.self, from: Data(contentsOf: url))
    }

    public static func save(_ outbox: MobileCaptureOutbox, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(outbox).write(to: url, options: [.atomic])
    }
}

public struct BrainGlanceSnapshot: Codable, Equatable, Sendable {
    public let pendingInboxCount: Int
    public let meetingActive: Bool
    public let nextActionAvailable: Bool

    public init(pendingInboxCount: Int, meetingActive: Bool, nextActionAvailable: Bool) {
        self.pendingInboxCount = max(0, pendingInboxCount)
        self.meetingActive = meetingActive
        self.nextActionAvailable = nextActionAvailable
    }
}
