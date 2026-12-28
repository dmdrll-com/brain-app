@preconcurrency import AVFoundation
import BrainCore
import CoreGraphics
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

public struct MeetingCaptureStart: Equatable, Sendable {
    public let channels: [AudioChannel]
    public let warnings: [String]

    public init(channels: [AudioChannel], warnings: [String]) {
        self.channels = channels
        self.warnings = warnings
    }
}

public enum LocalMeetingCaptureError: Error, LocalizedError, Sendable {
    case alreadyRecording
    case notRecording
    case noCaptureChannel(String)
    case microphoneRecorderFailed
    case noDisplay

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording: "A recording is already active."
        case .notRecording: "No recording is active."
        case let .noCaptureChannel(reason): "No audio source could be recorded. \(reason)"
        case .microphoneRecorderFailed: "The microphone recorder could not start."
        case .noDisplay: "No display is available for system-audio capture."
        }
    }
}

enum MicrophoneCaptureDecision: Equatable, Sendable {
    case record
    case unavailable(String)
}

@MainActor
public protocol MeetingCaptureProviding: AnyObject {
    var liveTranscript: [TranscriptSegment]? { get }
    var hasCaptureFailure: Bool { get }
    var stopWarnings: [String] { get }
    func start(packageURL: URL, offset: TimeInterval, automatic: Bool) async throws -> MeetingCaptureStart
    func stop() async throws -> [AudioEvidence]
}

extension MeetingCaptureProviding {
    public var liveTranscript: [TranscriptSegment]? { nil }
    public var stopWarnings: [String] { [] }
}

@MainActor
public final class LocalMeetingCaptureService: MeetingCaptureProviding {
    public private(set) var stopWarnings: [String] = []
    public private(set) var liveTranscript: [TranscriptSegment]? = []
    private var microphone = false
    private var systemCapture: SystemAudioCapture?
    private var packageURL: URL?
    private var startedAt: Date?
    private var globalOffset: TimeInterval = 0

    public init() {}

    public static var automaticPermissionsReady: Bool {
        let microphoneReady = AVCaptureDevice.default(for: .audio) == nil || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        return microphoneReady && CGPreflightScreenCaptureAccess()
    }

    public static func requestAutomaticRecordingPermissions() async {
        if AVCaptureDevice.default(for: .audio) != nil, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    }

    public var hasCaptureFailure: Bool {
        (microphone && !LivePreview.shared.micRunning) || (systemCapture?.hasFailed ?? false)
    }

    public func start(packageURL: URL, offset: TimeInterval = 0, automatic: Bool = false) async throws -> MeetingCaptureStart {
        guard self.packageURL == nil else { throw LocalMeetingCaptureError.alreadyRecording }

        if automatic && !Self.automaticPermissionsReady {
            throw LocalMeetingCaptureError.noCaptureChannel("Grant audio permissions using manual recording before enabling Meet automation.")
        }
        stopWarnings = []
        liveTranscript = []
        let model = try SpeechModel.selected.url()
        globalOffset = offset
        var channels: [AudioChannel] = []
        var warnings: [String] = []

        switch await Self.microphoneCaptureDecision(
            hasInputDevice: AVCaptureDevice.default(for: .audio) != nil,
            authorization: AVCaptureDevice.authorizationStatus(for: .audio),
            requestAccess: { automatic ? false : await AVCaptureDevice.requestAccess(for: .audio) }
        ) {
        case .record:
            microphone = true
            channels.append(.microphone)
        case let .unavailable(reason):
            warnings.append(reason)
        }

        do {
            if automatic && !CGPreflightScreenCaptureAccess() {
                throw LocalMeetingCaptureError.noCaptureChannel("System audio permission was revoked.")
            }
            let capture = try await SystemAudioCapture.start()
            systemCapture = capture
            channels.append(.systemAudio)
        } catch {
            warnings.append("System audio is unavailable: \(error.localizedDescription)")
        }

        guard !channels.isEmpty else {
            throw LocalMeetingCaptureError.noCaptureChannel(warnings.joined(separator: " "))
        }

        do {
            try LivePreview.shared.start(url: model, microphone: microphone, system: systemCapture?.preview)
        } catch {
            await systemCapture?.stop()
            systemCapture = nil
            microphone = false
            throw error
        }
        self.packageURL = packageURL
        startedAt = Date()
        return MeetingCaptureStart(channels: channels, warnings: warnings)
    }

    public func stop() async throws -> [AudioEvidence] {
        guard packageURL != nil, startedAt != nil else { throw LocalMeetingCaptureError.notRecording }
        defer { packageURL = nil; startedAt = nil; microphone = false }
        await systemCapture?.stop()
        if systemCapture?.hasFailed == true { stopWarnings.append("System audio was interrupted.") }
        systemCapture = nil
        let result = await LivePreview.shared.stop()
        if result.incomplete { stopWarnings.append("Some speech could not be transcribed.") }
        liveTranscript = result.segments.map {
            TranscriptSegment(id: UUID(), channel: $0.system ? .systemAudio : .microphone,
                              startTime: globalOffset + $0.start, endTime: globalOffset + $0.end,
                              text: $0.text, confidence: nil, isFinal: true)
        }
        return []
    }

    static func microphoneCaptureDecision(
        hasInputDevice: Bool,
        authorization: AVAuthorizationStatus,
        requestAccess: () async -> Bool
    ) async -> MicrophoneCaptureDecision {
        guard hasInputDevice else {
            return .unavailable("No microphone input is available; only system audio will be attempted.")
        }
        switch authorization {
        case .authorized: return .record
        case .notDetermined:
            return await requestAccess()
                ? .record
                : .unavailable("Microphone permission is unavailable; only system audio will be attempted.")
        default:
            return .unavailable("Microphone permission is unavailable; only system audio will be attempted.")
        }
    }

}

private final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let preview = PreviewFeed()
    private let queue = DispatchQueue(label: "brain.capture.system-audio")
    private var stream: SCStream?
    private let errorLock = NSLock()
    private var stoppedError: Error?
    var hasFailed: Bool { errorLock.withLock { stoppedError != nil } }

    static func start() async throws -> SystemAudioCapture {
        let capture = SystemAudioCapture()
        try await capture.start()
        return capture
    }

    private func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw LocalMeetingCaptureError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 3
        configuration.capturesAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.captureMicrophone = false

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        self.stream = stream
        do { try await stream.startCapture() }
        catch {
            try? await stream.stopCapture()
            self.stream = nil
            throw error
        }
    }

    func stop() async {
        do { try await stream?.stopCapture() }
        catch { errorLock.withLock { stoppedError = error } }
        stream = nil
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let count = sampleBuffer.numSamples
        guard count > 0, let description = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(count),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return }
        preview.accept(buffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        errorLock.withLock { stoppedError = error }
    }
}
