@preconcurrency import AVFoundation
import BrainCore
import CoreGraphics
import CoreMedia
import CryptoKit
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
public final class LocalMeetingCaptureService {
    private var microphoneRecorder: AVAudioRecorder?
    private var systemCapture: SystemAudioCapture?
    private var packageURL: URL?
    private var startedAt: Date?

    public init() {}

    public func start(packageURL: URL) async throws -> MeetingCaptureStart {
        guard self.packageURL == nil else { throw LocalMeetingCaptureError.alreadyRecording }

        var channels: [AudioChannel] = []
        var warnings: [String] = []

        switch await Self.microphoneCaptureDecision(
            hasInputDevice: AVCaptureDevice.default(for: .audio) != nil,
            authorization: AVCaptureDevice.authorizationStatus(for: .audio),
            requestAccess: { await AVCaptureDevice.requestAccess(for: .audio) }
        ) {
        case .record:
            let url = packageURL.appendingPathComponent("microphone.m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.prepareToRecord(), recorder.record() else {
                throw LocalMeetingCaptureError.microphoneRecorderFailed
            }
            microphoneRecorder = recorder
            channels.append(.microphone)
        case let .unavailable(reason):
            warnings.append(reason)
        }

        do {
            let capture = try await SystemAudioCapture.start(
                outputURL: packageURL.appendingPathComponent("system-audio.m4a")
            )
            systemCapture = capture
            channels.append(.systemAudio)
        } catch {
            warnings.append("System audio is unavailable: \(error.localizedDescription)")
        }

        guard !channels.isEmpty else {
            microphoneRecorder?.stop()
            microphoneRecorder = nil
            throw LocalMeetingCaptureError.noCaptureChannel(warnings.joined(separator: " "))
        }

        self.packageURL = packageURL
        startedAt = Date()
        return MeetingCaptureStart(channels: channels, warnings: warnings)
    }

    public func stop() async throws -> [AudioEvidence] {
        guard let packageURL, let startedAt else { throw LocalMeetingCaptureError.notRecording }

        microphoneRecorder?.stop()
        let microphoneURL = microphoneRecorder?.url
        microphoneRecorder = nil

        let systemResult = try await systemCapture?.stop()
        systemCapture = nil

        let elapsed = max(0.01, Date().timeIntervalSince(startedAt))
        var evidence: [AudioEvidence] = []
        if let microphoneURL, FileManager.default.fileExists(atPath: microphoneURL.path) {
            evidence.append(AudioEvidence(
                channel: .microphone,
                relativePath: relativePath(for: microphoneURL, packageURL: packageURL),
                startTime: 0,
                endTime: await audioDuration(microphoneURL) ?? elapsed,
                sha256: try fileSHA256(microphoneURL)
            ))
        }
        if let systemResult {
            evidence.append(AudioEvidence(
                channel: .systemAudio,
                relativePath: relativePath(for: systemResult.url, packageURL: packageURL),
                startTime: 0,
                endTime: max(0.01, systemResult.duration),
                sha256: try fileSHA256(systemResult.url)
            ))
        }

        self.packageURL = nil
        self.startedAt = nil
        return evidence
    }

    static func microphoneCaptureDecision(
        hasInputDevice: Bool,
        authorization: AVAuthorizationStatus,
        requestAccess: () async -> Bool
    ) async -> MicrophoneCaptureDecision {
        // A granted permission does not imply that an input device is currently
        // present (headless Macs, disconnected USB mics, and remote sessions can
        // all have an authorized but empty audio-input list). AVAudioRecorder can
        // crash inside CoreAudio on that combination, so never construct it
        // without a concrete input device.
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

    private func relativePath(for url: URL, packageURL: URL) -> String {
        String(url.path.dropFirst(packageURL.path.count + 1))
    }

    private func audioDuration(_ url: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    private func fileSHA256(_ url: URL) throws -> String {
        let digest = SHA256.hash(data: try Data(contentsOf: url))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private struct SystemAudioResult: Sendable {
    let url: URL
    let duration: TimeInterval
}

private final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let outputURL: URL
    private let queue = DispatchQueue(label: "brain.capture.system-audio")
    private let writer: AudioSampleWriter
    private var stream: SCStream?
    private var stoppedError: Error?

    private init(outputURL: URL) {
        self.outputURL = outputURL
        writer = AudioSampleWriter(outputURL: outputURL)
    }

    static func start(outputURL: URL) async throws -> SystemAudioCapture {
        let capture = SystemAudioCapture(outputURL: outputURL)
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
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async throws -> SystemAudioResult? {
        if let stream { try await stream.stopCapture() }
        self.stream = nil
        if let stoppedError { throw stoppedError }
        guard let duration = try await writer.finish() else { return nil }
        return SystemAudioResult(url: outputURL, duration: duration)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        writer.append(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        stoppedError = error
    }
}

private final class AudioSampleWriter: @unchecked Sendable {
    private let outputURL: URL
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstTime: CMTime?
    private var lastTime: CMTime?
    private var failure: Error?

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil else { return }

        do {
            if writer == nil { try configure(using: sampleBuffer) }
            guard let writer, let input, writer.status == .writing, input.isReadyForMoreMediaData else { return }
            if input.append(sampleBuffer) {
                let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                firstTime = firstTime ?? timestamp
                lastTime = CMTimeAdd(timestamp, CMSampleBufferGetDuration(sampleBuffer))
            } else if let error = writer.error {
                failure = error
            }
        } catch {
            failure = error
        }
    }

    func finish() async throws -> TimeInterval? {
        guard let (writer, firstTime, lastTime) = try prepareToFinish() else { return nil }

        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        if let error = writer.error { throw error }
        return max(0.01, CMTimeGetSeconds(CMTimeSubtract(lastTime, firstTime)))
    }

    private func prepareToFinish() throws -> (AVAssetWriter, CMTime, CMTime)? {
        try lock.withLock {
            if let failure { throw failure }
            guard let writer, let input, let firstTime, let lastTime else { return nil }
            input.markAsFinished()
            return (writer, firstTime, lastTime)
        }
    }

    private func configure(using sampleBuffer: CMSampleBuffer) throws {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw LocalWhisperError.malformedOutput
        }
        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: streamDescription.mSampleRate,
            AVNumberOfChannelsKey: max(1, Int(streamDescription.mChannelsPerFrame)),
            AVEncoderBitRateKey: 128_000
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: description)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw LocalWhisperError.malformedOutput }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? LocalWhisperError.malformedOutput }
        let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        writer.startSession(atSourceTime: start)
        self.writer = writer
        self.input = input
    }
}
