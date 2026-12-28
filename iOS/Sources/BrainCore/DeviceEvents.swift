import Foundation

public enum BrainClientPlatform: String, Codable, CaseIterable, Sendable {
    case mac
    case iPhone
    case appleWatch
}

public enum DeviceEventKind: String, Codable, CaseIterable, Sendable {
    case quickCapture
    case shoppingListAdd
    case voiceEvidence
}

public struct DeviceEventEnvelope: Identifiable, Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: UUID
    public let originDeviceID: String
    public let origin: BrainClientPlatform
    public let kind: DeviceEventKind
    public let createdAt: Date
    public let payloadSHA256: String
    public let idempotencyKey: String

    public init(
        schemaVersion: Int = DeviceEventEnvelope.currentSchemaVersion,
        id: UUID = UUID(),
        originDeviceID: String,
        origin: BrainClientPlatform,
        kind: DeviceEventKind,
        createdAt: Date = Date(),
        payloadSHA256: String,
        idempotencyKey: String
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.originDeviceID = originDeviceID
        self.origin = origin
        self.kind = kind
        self.createdAt = createdAt
        self.payloadSHA256 = payloadSHA256
        self.idempotencyKey = idempotencyKey
    }
}

public enum DeviceEventValidationError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case emptyOriginDeviceID
    case invalidPayloadSHA256
    case emptyIdempotencyKey
}

public enum DeviceEventValidator {
    public static func validate(_ event: DeviceEventEnvelope) throws {
        guard event.schemaVersion == DeviceEventEnvelope.currentSchemaVersion else {
            throw DeviceEventValidationError.unsupportedSchemaVersion(event.schemaVersion)
        }
        guard !event.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceEventValidationError.emptyOriginDeviceID
        }
        guard isLowercaseSHA256(event.payloadSHA256) else {
            throw DeviceEventValidationError.invalidPayloadSHA256
        }
        guard !event.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceEventValidationError.emptyIdempotencyKey
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }
}

public enum DeviceEventDeliveryState: Codable, Equatable, Sendable {
    case pending
    case delivered(at: Date)
    case rejected(at: Date, reason: String)
    case undone(at: Date)
}

public struct QueuedDeviceEvent: Codable, Equatable, Sendable {
    public let event: DeviceEventEnvelope
    public var state: DeviceEventDeliveryState

    public init(event: DeviceEventEnvelope, state: DeviceEventDeliveryState = .pending) {
        self.event = event
        self.state = state
    }
}

public enum DeviceEventEnqueueResult: Equatable, Sendable {
    case inserted(eventID: UUID)
    case duplicate(existingEventID: UUID)
}

public enum DeviceEventQueueError: Error, Equatable, Sendable {
    case eventIDConflict(UUID)
    case idempotencyConflict(String)
    case eventNotFound(UUID)
    case invalidTransition(eventID: UUID)
}

public struct DeviceEventQueue: Codable, Equatable, Sendable {
    public private(set) var entries: [QueuedDeviceEvent]

    public init() {
        self.entries = []
    }

    public init(entries: [QueuedDeviceEvent]) throws {
        self.entries = []
        for entry in entries {
            let result = try enqueue(entry.event)
            guard case .inserted = result,
                  let index = self.entries.firstIndex(where: { $0.event.id == entry.event.id }) else {
                throw DeviceEventQueueError.eventIDConflict(entry.event.id)
            }
            self.entries[index].state = entry.state
        }
    }

    @discardableResult
    public mutating func enqueue(_ event: DeviceEventEnvelope) throws -> DeviceEventEnqueueResult {
        try DeviceEventValidator.validate(event)

        if let existing = entries.first(where: { $0.event.id == event.id }) {
            guard existing.event == event else {
                throw DeviceEventQueueError.eventIDConflict(event.id)
            }
            return .duplicate(existingEventID: existing.event.id)
        }

        if let existing = entries.first(where: { $0.event.idempotencyKey == event.idempotencyKey }) {
            guard existing.event.originDeviceID == event.originDeviceID,
                  existing.event.origin == event.origin,
                  existing.event.kind == event.kind,
                  existing.event.payloadSHA256 == event.payloadSHA256 else {
                throw DeviceEventQueueError.idempotencyConflict(event.idempotencyKey)
            }
            return .duplicate(existingEventID: existing.event.id)
        }

        entries.append(QueuedDeviceEvent(event: event))
        return .inserted(eventID: event.id)
    }

    public var pendingEvents: [DeviceEventEnvelope] {
        entries
            .filter { $0.state == .pending }
            .map(\.event)
            .sorted { lhs, rhs in
                if lhs.createdAt == rhs.createdAt {
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                return lhs.createdAt < rhs.createdAt
            }
    }

    public mutating func markDelivered(eventID: UUID, at date: Date = Date()) throws {
        try transition(eventID: eventID) { state in
            switch state {
            case .pending:
                return .delivered(at: date)
            case .delivered:
                return state
            case .rejected, .undone:
                throw DeviceEventQueueError.invalidTransition(eventID: eventID)
            }
        }
    }

    public mutating func reject(eventID: UUID, reason: String, at date: Date = Date()) throws {
        try transition(eventID: eventID) { state in
            switch state {
            case .pending:
                return .rejected(at: date, reason: reason)
            case .rejected:
                return state
            case .delivered, .undone:
                throw DeviceEventQueueError.invalidTransition(eventID: eventID)
            }
        }
    }

    public mutating func undo(eventID: UUID, at date: Date = Date()) throws {
        try transition(eventID: eventID) { state in
            switch state {
            case .pending, .delivered:
                return .undone(at: date)
            case .undone:
                return state
            case .rejected:
                throw DeviceEventQueueError.invalidTransition(eventID: eventID)
            }
        }
    }

    private mutating func transition(
        eventID: UUID,
        update: (DeviceEventDeliveryState) throws -> DeviceEventDeliveryState
    ) throws {
        guard let index = entries.firstIndex(where: { $0.event.id == eventID }) else {
            throw DeviceEventQueueError.eventNotFound(eventID)
        }
        entries[index].state = try update(entries[index].state)
    }

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedEntries = try container.decode([QueuedDeviceEvent].self, forKey: .entries)
        do {
            try self.init(entries: decodedEntries)
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .entries,
                in: container,
                debugDescription: "Invalid or conflicting device-event queue: \(error)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }
}
