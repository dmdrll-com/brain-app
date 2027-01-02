import AppIntents
import BrainMobileCore

// Retain the original identifier for Action Button assignments and saved shortcuts.
struct RecordVoiceCommandIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Toggle Transcription"
    static let description = IntentDescription("Start or stop transcription on this device.")
    // Pre-26 systems have no dynamic foreground continuation for microphone consent.
    static var openAppWhenRun: Bool { true }
    @available(iOS 26, watchOS 26, *)
    static var supportedModes: IntentModes {
        #if os(watchOS)
        // Start the watch app directly. Shortcuts can reject dynamic continuations.
        .foreground(.immediate)
        #else
        [.background, .foreground(.dynamic)]
        #endif
    }
    @available(iOS 27, watchOS 27, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await BrainTranscriptionAction.run(requested: nil, intent: self)
        return .result()
    }
}

#if os(iOS)
extension RecordVoiceCommandIntent: LiveActivityIntent {}
#endif

struct BrainAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RecordVoiceCommandIntent(),
            phrases: ["Toggle transcription in \(.applicationName)"],
            shortTitle: "Toggle Transcription",
            systemImageName: "mic.circle.fill"
        )
    }
}

@MainActor
enum BrainTranscriptionAction {
    // SetValueIntent sends an explicit target. Retrying the same target must
    // never toggle a live session or restart a session that just ended.
    static func run<I: AppIntent>(requested: Bool?, intent: I) async throws {
        #if os(iOS)
        let recorder = MobileRecordingController.shared
        let action = CaptureLaunch.action(requested: requested, running: recorder.isRecording,
                                          starting: recorder.isStarting)
        #else
        let recorder = LiveNote.shared
        let action = CaptureLaunch.action(requested: requested, running: recorder.active, starting: false)
        #endif
        switch action {
        case .ignore: return
        case .stop:
            recorder.stop()
            return
        case .start: break
        }
        #if os(iOS)
        if #available(iOS 26, *), intent.systemContext.currentMode != .foreground {
            if recorder.startFromControlIfPermitted() { return }
            try await intent.continueInForeground(alwaysConfirm: false)
        }
        #endif
        try Task.checkCancellation()
        recorder.handleCaptureLaunch()
    }
}
