import Foundation

public protocol TranscriptionProvider: Sendable {
    var identifier: String { get }
    func transcribe(record: MeetingRecord, packageURL: URL) async throws -> [TranscriptSegment]
}

public protocol SummaryProvider: Sendable {
    var identifier: String { get }
    func synthesize(record: MeetingRecord) async throws -> MeetingSynthesis
}

public enum MeetingValidationError: Error, Equatable, Sendable {
    case invalidAudioRange(path: String)
    case invalidTranscriptRange(segmentID: UUID)
    case unsupportedCitation(insightID: UUID)
    case missingCitation(insightID: UUID)
}

public enum MeetingValidator {
    public static func validate(_ record: MeetingRecord) throws {
        for evidence in record.audioEvidence where evidence.startTime < 0 || evidence.endTime <= evidence.startTime {
            throw MeetingValidationError.invalidAudioRange(path: evidence.relativePath)
        }

        let transcriptIDs = Set(record.transcript.map(\.id))
        for segment in record.transcript where segment.startTime < 0 || segment.endTime <= segment.startTime {
            throw MeetingValidationError.invalidTranscriptRange(segmentID: segment.id)
        }

        for insight in record.synthesis?.insights ?? [] {
            guard !insight.citations.isEmpty else {
                throw MeetingValidationError.missingCitation(insightID: insight.id)
            }
            let citedIDs = insight.citations.flatMap(\.segmentIDs)
            guard !citedIDs.isEmpty, citedIDs.allSatisfy(transcriptIDs.contains) else {
                throw MeetingValidationError.unsupportedCitation(insightID: insight.id)
            }
        }
    }
}

