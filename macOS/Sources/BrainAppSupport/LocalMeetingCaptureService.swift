@preconcurrency import AVFoundation
import BrainCore
import CoreAudio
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
    var hasCaptureFailure: Bool { get }
    var stopWarnings: [String] { get }
    func start(offset: TimeInterval, automatic: Bool) async throws -> MeetingCaptureStart
    func stop() async throws -> [TranscriptSegment]
}

extension MeetingCaptureProviding {
    public var stopWarnings: [String] { [] }
}

@MainActor
public final class LocalMeetingCaptureService: MeetingCaptureProviding {
    public private(set) var stopWarnings: [String] = []
    private var microphone = false
    private var systemCapture: SystemAudioCapture?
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

    public func start(offset: TimeInterval = 0, automatic: Bool = false) async throws -> MeetingCaptureStart {
        guard startedAt == nil else { throw LocalMeetingCaptureError.alreadyRecording }

        if automatic && !Self.automaticPermissionsReady {
            throw LocalMeetingCaptureError.noCaptureChannel("Grant audio permissions using manual recording before enabling Meet automation.")
        }
        stopWarnings = []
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
        startedAt = Date()
        return MeetingCaptureStart(channels: channels, warnings: warnings)
    }

    public func stop() async throws -> [TranscriptSegment] {
        guard startedAt != nil else { throw LocalMeetingCaptureError.notRecording }
        defer { startedAt = nil; microphone = false }
        await systemCapture?.stop()
        if systemCapture?.wasInterrupted == true { stopWarnings.append("System audio was interrupted.") }
        systemCapture = nil
        let result = await LivePreview.shared.stop()
        if result.incomplete { stopWarnings.append("Some speech could not be transcribed.") }
        return result.segments.map {
            TranscriptSegment(id: UUID(), channel: $0.system ? .systemAudio : .microphone,
                              startTime: globalOffset + $0.start, endTime: globalOffset + $0.end,
                              text: $0.text, confidence: nil, isFinal: true)
        }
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

/// ScreenCaptureKit sends buffers even during silence. Never use speech,
/// VAD or transcript activity to infer a broken audio connection.
struct SystemStreamHealth {
    private var lastFrame: ContinuousClock.Instant
    private var attempted = false
    private var outputDevice: AudioDeviceID?
    private var pendingDevice: AudioDeviceID?
    // Call apps can switch output after the initial stream starts. Ignore
    // incomplete routes and require two matching observations before rebinding.
    mutating func observeOutput(_ id: AudioDeviceID?) {
        guard !terminal, let id, id != kAudioObjectUnknown else { pendingDevice = nil; return }
        guard let previous = outputDevice else { outputDevice = id; return }
        guard previous != id else { pendingDevice = nil; return }
        guard pendingDevice == id else { pendingDevice = id; return }
        pendingDevice = nil
        outputDevice = id
        retryPending = true
    }

    static func defaultOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                        &size, &id) == noErr else { return nil }
        return id
    }
    private var retryPending = false
    private(set) var terminal = false

    static func transient(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == SCStreamErrorDomain else { return false }
        switch SCStreamError.Code(rawValue: ns.code) {
        case .failedApplicationConnectionInvalid, .failedApplicationConnectionInterrupted,
             .internalError, .failedToStart, .failedToStartAudioCapture:
            return true
        default:
            return false
        }
    }

    // A transient disconnect gets one retry before Meet pauses the session.
    // User stops, denied permissions and unknown errors always stay stopped.
    mutating func stopped(_ error: Error) {
        retryPending = !terminal && !attempted && Self.transient(error)
        terminal = !retryPending
    }

    init(now: ContinuousClock.Instant = .now) { lastFrame = now }
    mutating func received(at now: ContinuousClock.Instant) {
        lastFrame = now
        attempted = false
    }
    mutating func needsReconnect(at now: ContinuousClock.Instant) -> Bool {
        guard !terminal, !attempted, retryPending || lastFrame.duration(to: now) >= .seconds(4) else { return false }
        retryPending = false
        attempted = true
        return true
    }
}

private final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let preview = PreviewFeed()
    private let queue = DispatchQueue(label: "brain.capture.system-audio")
    private var stream: SCStream?
    private let errorLock = NSLock()
    private var stoppedError: Error?
    private var monitor: Task<Void, Never>?
    private var health = SystemStreamHealth()
    private var current: SCStream?
    private var interrupted = false
    var wasInterrupted: Bool { errorLock.withLock { interrupted || stoppedError != nil } }
    var hasFailed: Bool { errorLock.withLock { stoppedError != nil } }

    static func start() async throws -> SystemAudioCapture {
        let capture = SystemAudioCapture()
        capture.health.observeOutput(SystemStreamHealth.defaultOutput())
        do { try await capture.start() }
        catch {
            guard SystemStreamHealth.transient(error), CGPreflightScreenCaptureAccess() else { throw error }
            try await Task.sleep(for: .milliseconds(500))
            guard CGPreflightScreenCaptureAccess() else { throw error }
            try await capture.start()
        }
        capture.monitor = Task { [weak capture] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let capture else { return }
                await capture.recoverIfStalled()
            }
        }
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
        try Task.checkCancellation()
        self.stream = stream
        errorLock.withLock { current = stream; stoppedError = nil }
        do { try await stream.startCapture() }
        catch {
            errorLock.withLock { current = nil }
            try? await stream.stopCapture()
            self.stream = nil
            throw error
        }
    }

    // Only the monitor replaces the stream. Stop joins it before draining
    // the decoder so an old callback cannot enter the next session.
    private func recoverIfStalled() async {
        let device = SystemStreamHealth.defaultOutput()
        guard !Task.isCancelled, errorLock.withLock({
            health.observeOutput(device)
            guard health.needsReconnect(at: .now) else { return false }
            current = nil
            interrupted = true
            return true
        }) else { return }
        try? await stream?.stopCapture()
        stream = nil
        guard !Task.isCancelled else { return }
        guard CGPreflightScreenCaptureAccess() else {
            errorLock.withLock { stoppedError = LocalMeetingCaptureError.noCaptureChannel("System audio permission was revoked.") }
            return
        }
        do { try await start() }
        catch { errorLock.withLock { stoppedError = error } }
    }

    func stop() async {
        monitor?.cancel()
        await monitor?.value
        monitor = nil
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
        guard errorLock.withLock({
            guard current === stream else { return false }
            health.received(at: .now)
            return true
        }) else { return }
        preview.accept(buffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        errorLock.withLock {
            guard current === stream else { return }
            current = nil
            interrupted = true
            health.stopped(error)
            if health.terminal { stoppedError = error }
        }
    }
}
