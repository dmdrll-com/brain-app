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
public protocol MeetingCaptureProviding: AnyObject {
    var hasCaptureFailure: Bool { get }
    var stopWarnings: [String] { get }
    func start(packageURL: URL, offset: TimeInterval, automatic: Bool) async throws -> MeetingCaptureStart
    func stop() async throws -> [AudioEvidence]
}

extension MeetingCaptureProviding {
    public var stopWarnings: [String] { [] }
}

@MainActor
public final class LocalMeetingCaptureService: MeetingCaptureProviding {
    public private(set) var stopWarnings: [String] = []
    private var microphoneRecorder: AVAudioRecorder?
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
        (microphoneRecorder.map { !$0.isRecording } ?? false) || (systemCapture?.hasFailed ?? false)
    }

    public func start(packageURL: URL, offset: TimeInterval = 0, automatic: Bool = false) async throws -> MeetingCaptureStart {
        guard self.packageURL == nil else { throw LocalMeetingCaptureError.alreadyRecording }

        if automatic && !Self.automaticPermissionsReady {
            throw LocalMeetingCaptureError.noCaptureChannel("Grant audio permissions using manual recording before enabling Meet automation.")
        }
        stopWarnings = []
        let segment = UUID().uuidString.lowercased()
        globalOffset = offset
        var channels: [AudioChannel] = []
        var warnings: [String] = []

        switch await Self.microphoneCaptureDecision(
            hasInputDevice: AVCaptureDevice.default(for: .audio) != nil,
            authorization: AVCaptureDevice.authorizationStatus(for: .audio),
            requestAccess: { automatic ? false : await AVCaptureDevice.requestAccess(for: .audio) }
        ) {
        case .record:
            let url = packageURL.appendingPathComponent("microphone-\(segment).m4a")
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
            if automatic && !CGPreflightScreenCaptureAccess() {
                throw LocalMeetingCaptureError.noCaptureChannel("System audio permission was revoked.")
            }
            let capture = try await SystemAudioCapture.start(
                outputURL: packageURL.appendingPathComponent("system-audio-\(segment).m4a")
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
        if let url = try? SpeechModel.selected.url() {
            LivePreview.shared.start(url: url, microphone: microphoneRecorder != nil, system: systemCapture?.preview)
        }
        startedAt = Date()
        return MeetingCaptureStart(channels: channels, warnings: warnings)
    }

    public func stop() async throws -> [AudioEvidence] {
        guard let packageURL, let startedAt else { throw LocalMeetingCaptureError.notRecording }

        LivePreview.shared.stop()
        microphoneRecorder?.stop()
        let microphoneURL = microphoneRecorder?.url
        microphoneRecorder = nil

        let system = systemCapture
        systemCapture = nil
        // Release lifecycle state even if finalization fails; no orphan capture.
        defer { self.packageURL = nil; self.startedAt = nil }
        let systemResult: SystemAudioResult?
        do {
            systemResult = try await system?.stop()
            if system != nil && systemResult == nil {
                stopWarnings.append("System audio produced no finalized samples. The local package retains any raw file for recovery.")
            }
            if systemResult?.interrupted == true {
                stopWarnings.append("System audio was interrupted. Finalized audio was preserved; coverage may be incomplete.")
            }
        } catch {
            systemResult = nil
            stopWarnings.append("System audio could not be finalized. Its raw file remains in the local package for recovery; microphone evidence is preserved separately.")
        }

        let elapsed = max(0.01, Date().timeIntervalSince(startedAt))
        var evidence: [AudioEvidence] = []
        if let microphoneURL, FileManager.default.fileExists(atPath: microphoneURL.path) {
            do {
                evidence.append(AudioEvidence(
                    channel: .microphone,
                    relativePath: relativePath(for: microphoneURL, packageURL: packageURL),
                    startTime: globalOffset,
                    endTime: globalOffset + (await audioDuration(microphoneURL) ?? elapsed),
                    sha256: try await Self.fileSHA256(microphoneURL)
                ))
            } catch {
                stopWarnings.append("Microphone evidence metadata could not be finalized. Its raw file remains local for recovery.")
            }
        }
        if let systemResult {
            do {
                evidence.append(AudioEvidence(
                    channel: .systemAudio,
                    relativePath: relativePath(for: systemResult.url, packageURL: packageURL),
                    startTime: globalOffset,
                    endTime: globalOffset + max(0.01, systemResult.duration),
                    sha256: try await Self.fileSHA256(systemResult.url)
                ))
            } catch {
                stopWarnings.append("System-audio evidence metadata could not be finalized. Its raw file remains local for recovery.")
            }
        }

        guard !evidence.isEmpty else {
            throw LocalMeetingCaptureError.noCaptureChannel(stopWarnings.joined(separator: " "))
        }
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

    @concurrent private static func fileSHA256(_ url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private struct SystemAudioResult: Sendable {
    let url: URL
    let duration: TimeInterval
    let interrupted: Bool
}

private final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let outputURL: URL
    let preview = PreviewFeed()
    private let queue = DispatchQueue(label: "brain.capture.system-audio")
    private let writer: AudioSampleWriter
    private var stream: SCStream?
    private let errorLock = NSLock()
    private var stoppedError: Error?
    var hasFailed: Bool { errorLock.withLock { stoppedError != nil } }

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
        self.stream = stream
        do { try await stream.startCapture() }
        catch {
            try? await stream.stopCapture()
            _ = try? await writer.finish()
            self.stream = nil
            throw error
        }
    }

    func stop() async throws -> SystemAudioResult? {
        let activeStream = stream
        stream = nil
        let result = try await AudioCaptureFinalization.finish(
            stopStream: { if let activeStream { try await activeStream.stopCapture() } },
            finishWriter: { try await self.writer.finish() }
        )
        guard let duration = result.value else { return nil }
        return SystemAudioResult(url: outputURL, duration: duration, interrupted: result.stopFailed || hasFailed)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        writer.append(sampleBuffer)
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

private final class AudioSampleWriter: @unchecked Sendable {
    private let outputURL: URL
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstTime: CMTime?
    private var lastTime: CMTime?
    private var failure: Error?
    private var finishing = false

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil, !finishing else { return }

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
            guard let writer, let input, let firstTime, let lastTime else {
                if let failure { throw failure }
                return nil
            }
            guard writer.status == .writing else {
                throw writer.error ?? failure ?? LocalSpeechError.malformedOutput
            }
            finishing = true
            input.markAsFinished()
            return (writer, firstTime, lastTime)
        }
    }

    private func configure(using sampleBuffer: CMSampleBuffer) throws {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw LocalSpeechError.malformedOutput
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
        guard writer.canAdd(input) else { throw LocalSpeechError.malformedOutput }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? LocalSpeechError.malformedOutput }
        let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        writer.startSession(atSourceTime: start)
        self.writer = writer
        self.input = input
    }
}
