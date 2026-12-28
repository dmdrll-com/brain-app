import Foundation

public enum CaptureState: Equatable, Sendable {
    case idle
    case recording(meetingID: MeetingID, startedAt: Date)
    case finalizing(meetingID: MeetingID)
    case ready(meetingID: MeetingID)
    case failed(meetingID: MeetingID?, message: String)
}

public enum CaptureTransitionError: Error, Equatable, Sendable {
    case recordingAlreadyActive
    case noActiveRecording
    case notFinalizing
}

public struct CaptureStateMachine: Sendable {
    public private(set) var state: CaptureState = .idle

    public init() {}

    @discardableResult
    public mutating func start(at date: Date = Date(), meetingID: MeetingID = MeetingID()) throws -> MeetingID {
        guard case .idle = state else {
            throw CaptureTransitionError.recordingAlreadyActive
        }
        state = .recording(meetingID: meetingID, startedAt: date)
        return meetingID
    }

    public mutating func stop() throws {
        guard case let .recording(meetingID, _) = state else {
            throw CaptureTransitionError.noActiveRecording
        }
        state = .finalizing(meetingID: meetingID)
    }

    public mutating func finish() throws {
        guard case let .finalizing(meetingID) = state else {
            throw CaptureTransitionError.notFinalizing
        }
        state = .ready(meetingID: meetingID)
    }

    public mutating func reset() {
        state = .idle
    }

    public mutating func fail(_ message: String) {
        let meetingID: MeetingID?
        switch state {
        case let .recording(id, _), let .finalizing(id), let .ready(id):
            meetingID = id
        case let .failed(id, _):
            meetingID = id
        case .idle:
            meetingID = nil
        }
        state = .failed(meetingID: meetingID, message: message)
    }
}

