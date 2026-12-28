import Foundation

public struct MeetingID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public init() {
        self.rawValue = UUID()
    }

    public var description: String { rawValue.uuidString.lowercased() }
}

public enum AudioChannel: String, Codable, CaseIterable, Sendable {
    case microphone
    case systemAudio
}

public struct AudioEvidence: Codable, Equatable, Sendable {
    public let channel: AudioChannel
    public let relativePath: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let sha256: String?

    public init(
        channel: AudioChannel,
        relativePath: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        sha256: String? = nil
    ) {
        self.channel = channel
        self.relativePath = relativePath
        self.startTime = startTime
        self.endTime = endTime
        self.sha256 = sha256
    }
}

public struct TranscriptSegment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let channel: AudioChannel
    public var speakerLabel: String?
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public var text: String
    public var confidence: Double?
    public var isFinal: Bool

    public init(
        id: UUID = UUID(),
        channel: AudioChannel,
        speakerLabel: String? = nil,
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        confidence: Double? = nil,
        isFinal: Bool = true
    ) {
        self.id = id
        self.channel = channel
        self.speakerLabel = speakerLabel
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.confidence = confidence
        self.isFinal = isFinal
    }
}

public struct TranscriptCitation: Codable, Equatable, Sendable {
    public let segmentIDs: [UUID]
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(segmentIDs: [UUID], startTime: TimeInterval, endTime: TimeInterval) {
        self.segmentIDs = segmentIDs
        self.startTime = startTime
        self.endTime = endTime
    }
}

public enum InsightKind: String, Codable, CaseIterable, Sendable {
    case decision
    case actionItem
    case openQuestion
    case risk
    case fact
    case project
}

public struct MeetingInsight: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: InsightKind
    public var text: String
    public var owner: String?
    public var dueDate: Date?
    public var confidence: Double?
    public let citations: [TranscriptCitation]

    public init(
        id: UUID = UUID(),
        kind: InsightKind,
        text: String,
        owner: String? = nil,
        dueDate: Date? = nil,
        confidence: Double? = nil,
        citations: [TranscriptCitation]
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.owner = owner
        self.dueDate = dueDate
        self.confidence = confidence
        self.citations = citations
    }
}

public struct MeetingSynthesis: Codable, Equatable, Sendable {
    public var overview: String
    public var insights: [MeetingInsight]
    public var generatedAt: Date
    public var modelIdentifier: String

    public init(
        overview: String,
        insights: [MeetingInsight],
        generatedAt: Date = Date(),
        modelIdentifier: String
    ) {
        self.overview = overview
        self.insights = insights
        self.generatedAt = generatedAt
        self.modelIdentifier = modelIdentifier
    }
}

public struct MeetingRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: MeetingID
    public var title: String
    public let startedAt: Date
    public var endedAt: Date?
    public var participants: [String]
    public var audioEvidence: [AudioEvidence]
    public var transcript: [TranscriptSegment]
    public var captureContext: MeetCaptureContext?
    public var recognitionModel: String?
    public var recognitionDuration: Double?
    public var synthesis: MeetingSynthesis?

    public init(
        schemaVersion: Int = MeetingRecord.currentSchemaVersion,
        id: MeetingID = MeetingID(),
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        participants: [String] = [],
        audioEvidence: [AudioEvidence] = [],
        transcript: [TranscriptSegment] = [],
        captureContext: MeetCaptureContext? = nil,
        synthesis: MeetingSynthesis? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.participants = participants
        self.audioEvidence = audioEvidence
        self.transcript = transcript
        self.captureContext = captureContext
        self.synthesis = synthesis
    }
}

