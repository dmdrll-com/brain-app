import BrainCore
import Foundation

public enum MobileMetricAction: String, Codable, Sendable {
    case scenarioStarted = "scenario_started"
    case stepCompleted = "step_completed"
    case stepFailed = "step_failed"
    case scenarioCompleted = "scenario_completed"
    case recoveryAttempted = "recovery_attempted"
}

public struct MobileMetricEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let observedAt: Date
    public let platform: BrainClientPlatform
    public let action: MobileMetricAction
    public let scenario: String
    public let step: String
    public let outcome: String
    public let synthetic: Bool

    public init(
        id: UUID = UUID(),
        observedAt: Date = Date(),
        platform: BrainClientPlatform,
        action: MobileMetricAction,
        scenario: String = "mobile_capture",
        step: String,
        outcome: String,
        synthetic: Bool
    ) {
        self.id = id
        self.observedAt = observedAt
        self.platform = platform
        self.action = action
        self.scenario = Self.identifier(scenario)
        self.step = Self.identifier(step)
        self.outcome = Self.identifier(outcome)
        self.synthetic = synthetic
    }

    private static func identifier(_ value: String) -> String {
        String(value.lowercased().map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }.prefix(48))
    }
}

public struct MobileMetricJournal: Codable, Equatable, Sendable {
    public static let maximumCount = 300
    public private(set) var events: [MobileMetricEvent]

    public init(events: [MobileMetricEvent] = []) {
        self.events = Array(events.suffix(Self.maximumCount))
    }

    public mutating func append(_ event: MobileMetricEvent) {
        events.append(event)
        if events.count > Self.maximumCount {
            events.removeFirst(events.count - Self.maximumCount)
        }
    }
}
