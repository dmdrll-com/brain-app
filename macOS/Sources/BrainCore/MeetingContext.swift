import Foundation

public enum MeetingContextSource: String, Codable, CaseIterable, Sendable {
    case calendarEvent
    case conferenceApplication
    case frontmostApplication
    case ambientVoiceActivity
    case manual
}

public struct MeetingContextSignal: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let source: MeetingContextSource
    public let observedAt: Date
    public let expiresAt: Date
    public let confidence: Double
    public let titleHint: String?
    public let participantHints: [String]
    public let projectHints: [String]
    public let reason: String

    public init(
        id: UUID = UUID(),
        source: MeetingContextSource,
        observedAt: Date,
        expiresAt: Date,
        confidence: Double,
        titleHint: String? = nil,
        participantHints: [String] = [],
        projectHints: [String] = [],
        reason: String
    ) {
        self.id = id
        self.source = source
        self.observedAt = observedAt
        self.expiresAt = expiresAt
        self.confidence = confidence
        self.titleHint = titleHint
        self.participantHints = participantHints
        self.projectHints = projectHints
        self.reason = reason
    }
}

public struct MeetingContextCandidate: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let generatedAt: Date
    public let title: String
    public let participantHints: [String]
    public let projectHints: [String]
    public let confidence: Double
    public let signals: [MeetingContextSignal]

    public init(
        id: UUID = UUID(),
        generatedAt: Date,
        title: String,
        participantHints: [String],
        projectHints: [String],
        confidence: Double,
        signals: [MeetingContextSignal]
    ) {
        self.id = id
        self.generatedAt = generatedAt
        self.title = title
        self.participantHints = participantHints
        self.projectHints = projectHints
        self.confidence = confidence
        self.signals = signals
    }
}

public struct BackgroundAwarenessPolicy: Codable, Equatable, Sendable {
    public static let maximumAmbientBufferDuration: TimeInterval = 5

    public var calendarContextEnabled: Bool
    public var applicationContextEnabled: Bool
    public var ambientVoiceActivityEnabled: Bool
    public var ambientBufferDuration: TimeInterval
    public var automaticRecordingEnabled: Bool

    public init(
        calendarContextEnabled: Bool = true,
        applicationContextEnabled: Bool = true,
        ambientVoiceActivityEnabled: Bool = false,
        ambientBufferDuration: TimeInterval = 0,
        automaticRecordingEnabled: Bool = false
    ) {
        self.calendarContextEnabled = calendarContextEnabled
        self.applicationContextEnabled = applicationContextEnabled
        self.ambientVoiceActivityEnabled = ambientVoiceActivityEnabled
        self.ambientBufferDuration = ambientBufferDuration
        self.automaticRecordingEnabled = automaticRecordingEnabled
    }
}

public enum BackgroundAwarenessPolicyError: Error, Equatable, Sendable {
    case automaticRecordingNotAllowed
    case invalidAmbientBufferDuration
}

public enum BackgroundAwarenessPolicyValidator {
    public static func validate(_ policy: BackgroundAwarenessPolicy) throws {
        guard !policy.automaticRecordingEnabled else {
            throw BackgroundAwarenessPolicyError.automaticRecordingNotAllowed
        }

        let duration = policy.ambientBufferDuration
        guard duration >= 0, duration <= BackgroundAwarenessPolicy.maximumAmbientBufferDuration else {
            throw BackgroundAwarenessPolicyError.invalidAmbientBufferDuration
        }
    }
}

public enum MeetingContextSignalError: Error, Equatable, Sendable {
    case invalidConfidence(signalID: UUID)
    case invalidLifetime(signalID: UUID)
}

public struct MeetingContextEngine: Sendable {
    public let suggestionThreshold: Double

    public init(suggestionThreshold: Double = 0.6) {
        self.suggestionThreshold = suggestionThreshold
    }

    public func candidate(
        from signals: [MeetingContextSignal],
        at date: Date = Date()
    ) throws -> MeetingContextCandidate? {
        for signal in signals {
            guard (0 ... 1).contains(signal.confidence) else {
                throw MeetingContextSignalError.invalidConfidence(signalID: signal.id)
            }
            guard signal.expiresAt >= signal.observedAt else {
                throw MeetingContextSignalError.invalidLifetime(signalID: signal.id)
            }
        }

        let activeSignals = signals
            .filter { $0.observedAt <= date && $0.expiresAt >= date }
            .sorted {
                if $0.confidence == $1.confidence {
                    return $0.observedAt > $1.observedAt
                }
                return $0.confidence > $1.confidence
            }

        guard !activeSignals.isEmpty else { return nil }

        let combinedConfidence = 1 - activeSignals.reduce(1.0) { partial, signal in
            partial * (1 - signal.confidence)
        }
        guard combinedConfidence >= suggestionThreshold else { return nil }

        let title = activeSignals
            .compactMap(\.titleHint)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? "Possible in-person meeting"

        return MeetingContextCandidate(
            generatedAt: date,
            title: title,
            participantHints: stableUnique(activeSignals.flatMap(\.participantHints)),
            projectHints: stableUnique(activeSignals.flatMap(\.projectHints)),
            confidence: combinedConfidence,
            signals: activeSignals
        )
    }

    private func stableUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
