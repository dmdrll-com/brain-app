import BrainMobileCore
import Foundation
import SwiftUI

#if os(watchOS)
import WatchKit

@MainActor
final class MobileVoiceCaptureController: ObservableObject {
    nonisolated static let pendingTriggerKey = "brain.mobile.pending-voice-capture"
    @Published private(set) var session = VoiceCommandCaptureSession()
    @Published private(set) var status = "Ready"
    @Published var draft = ""
    var onCommand: ((String) -> MobileVoiceCommandDisposition)?

    func start() {
        switch session.state {
        case .idle, .completed, .routed, .cancelled, .failed:
            session = VoiceCommandCaptureSession()
        case .requestingPermission, .recording, .processing:
            return
        }
        session.beginRecording(at: Date())
        status = "Use Watch dictation for one command"
        WKInterfaceDevice.current().play(.start)
    }

    func stop() {
        guard case .recording = session.state else { return }
        session.beginProcessing()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            session.fail(.noCommandRecognized)
            status = "No command entered"
            WKInterfaceDevice.current().play(.failure)
            return
        }
        switch onCommand?(text) ?? .rejected {
        case .saved(let eventID):
            session.complete(eventID: eventID)
            status = "Queued for iPhone"
            draft = ""
            WKInterfaceDevice.current().play(.success)
        case .previewReady:
            session.routeWithoutCapture()
            status = "Home action preview ready"
            draft = ""
            WKInterfaceDevice.current().play(.success)
        case .meetingRecordingRequested:
            session.routeWithoutCapture()
            status = "Open visible meeting controls"
            draft = ""
            WKInterfaceDevice.current().play(.success)
        case .rejected:
            session.fail(.noCommandRecognized)
            status = "Could not save command"
            WKInterfaceDevice.current().play(.failure)
        }
    }

    func cancel() {
        guard case .recording = session.state else { return }
        session.cancel()
        status = "Recording cancelled"
        draft = ""
        WKInterfaceDevice.current().play(.failure)
    }

    func complete(eventID: UUID) {
        session.complete(eventID: eventID)
        status = "Queued for iPhone"
        WKInterfaceDevice.current().play(.success)
    }
}

#else

import AVFoundation
import Speech
import UIKit

/// Owns the speech request independently of the @MainActor controller.
/// AVAudioEngine invokes tap callbacks on its realtime messenger queue, so the
/// callback must not capture actor-isolated controller state.
final class MobileVoiceAudioTapHandler: @unchecked Sendable {
    private let appendBuffer: (AVAudioPCMBuffer) -> Void

    init(appendBuffer: @escaping (AVAudioPCMBuffer) -> Void) {
        self.appendBuffer = appendBuffer
    }

    init(request: SFSpeechAudioBufferRecognitionRequest) {
        self.appendBuffer = { buffer in
            request.append(buffer)
        }
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        appendBuffer(buffer)
    }

    /// A method reference created here remains nonisolated when AVAudioEngine
    /// invokes it from its realtime messenger queue. Creating an inline
    /// closure in the @MainActor controller can otherwise retain an implicit
    /// actor hop even when the closure only calls this nonisolated sink.
    nonisolated func handle(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        append(buffer)
    }
}

/// Speech recognition may deliver results on the same realtime messenger used
/// by AVAudioEngine. The callback must only enqueue a Sendable event; it must
/// never capture the @MainActor controller or create an actor-isolated closure.
struct MobileVoiceRecognitionEvent: @unchecked Sendable {
    let transcript: String?
    let isFinal: Bool
    let hasError: Bool
}

final class MobileVoiceRecognitionResultHandler: @unchecked Sendable {
    private let enqueue: @Sendable (MobileVoiceRecognitionEvent) -> Void

    init(enqueue: @escaping @Sendable (MobileVoiceRecognitionEvent) -> Void) {
        self.enqueue = enqueue
    }

    nonisolated func receive(result: SFSpeechRecognitionResult?, error: Error?) {
        // Materialize Foundation/Speech values before crossing queues. Only
        // immutable value data is sent to the MainActor consumer.
        enqueue(MobileVoiceRecognitionEvent(
            transcript: result?.bestTranscription.formattedString,
            isFinal: result?.isFinal == true,
            hasError: error != nil
        ))
    }
}

@MainActor
final class MobileVoiceCaptureController: NSObject, ObservableObject {
    nonisolated static let pendingTriggerKey = "brain.mobile.pending-voice-capture"
    @Published private(set) var session = VoiceCommandCaptureSession()
    @Published private(set) var status = "Ready"
    @Published var draft = ""
    var onCommand: ((String) -> MobileVoiceCommandDisposition)?

    private let audioEngine = AVAudioEngine()
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var timeoutTask: Task<Void, Never>?
    private var latestTranscript = ""
    private var isFinishing = false
    private var inputTapInstalled = false
    private var audioTapHandler: MobileVoiceAudioTapHandler?
    private var recognitionResultContinuation: AsyncStream<MobileVoiceRecognitionEvent>.Continuation?
    private var recognitionResultHandler: MobileVoiceRecognitionResultHandler?
    private var recognitionResultTask: Task<Void, Never>?

    func start() {
        switch session.state {
        case .idle, .completed, .routed, .cancelled, .failed:
            session = VoiceCommandCaptureSession()
        case .requestingPermission, .recording, .processing:
            return
        }
        session.beginPermissionRequest()
        status = "Requesting microphone"
        MobileCrashReportCollector.record(.recordRequested)
        MobileCrashReportCollector.record(.microphonePermissionRequested)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let microphoneGranted = await Self.requestMicrophonePermission()
            guard microphoneGranted else {
                MobileCrashReportCollector.record(.microphonePermissionDenied)
                self.fail(.microphonePermissionDenied, message: "Microphone permission is required")
                return
            }
            MobileCrashReportCollector.record(.microphonePermissionGranted)
            MobileCrashReportCollector.record(.speechPermissionRequested)
            let speechStatus = await Self.requestSpeechPermission()
            guard speechStatus == .authorized else {
                MobileCrashReportCollector.record(.speechPermissionDenied)
                self.fail(.speechPermissionDenied, message: "Speech permission is required")
                return
            }
            MobileCrashReportCollector.record(.speechPermissionGranted)
            self.beginRecording()
        }
    }

    func stop() {
        guard case .recording = session.state else { return }
        MobileCrashReportCollector.record(.recordingStopped)
        finish(transcript: latestTranscript)
    }

    func cancel() {
        guard case .recording = session.state else { return }
        isFinishing = true
        timeoutTask?.cancel()
        stopAudio()
        MobileCrashReportCollector.record(.recordingCancelled)
        session.cancel()
        status = "Recording cancelled"
        haptic(.failure)
    }

    func complete(eventID: UUID) {
        session.complete(eventID: eventID)
        status = "Saved locally"
        haptic(.success)
    }

    private func beginRecording() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            fail(.onDeviceRecognitionUnavailable, message: "On-device speech recognition is unavailable")
            return
        }
        do {
            MobileCrashReportCollector.record(.audioSessionConfiguring)
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            guard MobileVoiceAudioFormat.isInputUsable(
                isInputAvailable: audioSession.isInputAvailable,
                inputChannelCount: audioSession.inputNumberOfChannels,
                sampleRate: audioSession.sampleRate
            ) else {
                MobileCrashReportCollector.record(.audioSessionUnavailable)
                stopAudio()
                fail(.audioSessionUnavailable, message: "Microphone input is unavailable")
                return
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            recognitionRequest = request
            latestTranscript = ""
            isFinishing = false
            let inputNode = audioEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard MobileVoiceAudioFormat.isUsable(inputFormat) else {
                MobileCrashReportCollector.record(.audioSessionUnavailable)
                stopAudio()
                fail(.audioSessionUnavailable, message: "Microphone input is unavailable")
                return
            }
            let audioTapHandler = MobileVoiceAudioTapHandler(request: request)
            inputNode.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat, block: audioTapHandler.handle)
            self.audioTapHandler = audioTapHandler
            inputTapInstalled = true
            MobileCrashReportCollector.record(.recordingStarted)
            let (events, continuation) = AsyncStream<MobileVoiceRecognitionEvent>.makeStream()
            let recognitionResultHandler = MobileVoiceRecognitionResultHandler { event in
                continuation.yield(event)
            }
            self.recognitionResultContinuation = continuation
            self.recognitionResultHandler = recognitionResultHandler
            recognitionResultTask = Task { @MainActor [weak self] in
                for await event in events {
                    guard let self, !self.isFinishing else { continue }
                    if let transcript = event.transcript { self.latestTranscript = transcript }
                    if event.isFinal || event.hasError {
                        self.finish(transcript: self.latestTranscript)
                    }
                }
            }
            // Like the tap, Speech's ObjC callback has no Sendable annotation.
            // An inline closure here inherits MainActor and traps if Speech
            // delivers from its realtime queue, even without capturing self.
            recognitionTask = recognizer.recognitionTask(
                with: request, resultHandler: recognitionResultHandler.receive
            )
            audioEngine.prepare()
            try audioEngine.start()
            session.beginRecording(at: Date())
            status = "Listening — say one command"
            haptic(.start)
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(VoiceCommandCaptureSession.maximumDuration))
                guard !Task.isCancelled else { return }
                self?.stopAfterTimeout()
            }
        } catch {
            stopAudio()
            fail(.audioSessionUnavailable, message: "Could not start the microphone")
        }
    }

    private nonisolated static func requestMicrophonePermission() async -> Bool {
        await MobilePermissionCallbackBridge.awaitCallback { completion in
            AVAudioApplication.requestRecordPermission { granted in
                completion(granted)
            }
        }
    }

    private nonisolated static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await MobilePermissionCallbackBridge.awaitCallback { completion in
            SFSpeechRecognizer.requestAuthorization { status in
                completion(status)
            }
        }
    }

    private func stopAfterTimeout() {
        guard case .recording = session.state else { return }
        finish(transcript: latestTranscript)
    }

    private func finish(transcript: String) {
        guard case .recording = session.state, !isFinishing else { return }
        isFinishing = true
        timeoutTask?.cancel()
        stopAudio()
        session.beginProcessing()
        status = "Processing locally"
        let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            fail(.noCommandRecognized, message: "No command recognized")
            return
        }
        switch onCommand?(normalized) ?? .rejected {
        case .saved(let eventID):
            complete(eventID: eventID)
        case .previewReady:
            session.routeWithoutCapture()
            status = "Home action preview ready"
            haptic(.success)
        case .meetingRecordingRequested:
            session.routeWithoutCapture()
            status = "Open visible meeting controls"
            haptic(.success)
        case .rejected:
            fail(.noCommandRecognized, message: "Could not save command")
        }
    }

    private func stopAudio() {
        audioEngine.stop()
        if inputTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            inputTapInstalled = false
        }
        audioTapHandler = nil
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        recognitionResultContinuation?.finish()
        recognitionResultContinuation = nil
        recognitionResultHandler = nil
        recognitionResultTask?.cancel()
        recognitionResultTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func fail(_ reason: VoiceCommandCaptureFailure, message: String) {
        session.fail(reason)
        status = message
        haptic(.failure)
    }

    private enum Haptic { case start, success, failure }

    private func haptic(_ kind: Haptic) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(kind == .success ? .success : (kind == .failure ? .error : .warning))
    }
}

#endif
