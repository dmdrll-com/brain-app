import AppIntents

// Keep the original identifier so existing Shortcuts and button assignments survive updates.
struct RecordVoiceCommandIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start Transcription"
    static let description = IntentDescription(
        "Start transcribing on this device. Running again leaves the current transcription active."
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        BrainTranscriptionAction.start()
        return .result()
    }
}

struct BrainAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RecordVoiceCommandIntent(),
            phrases: ["Start transcription in \(.applicationName)", "Record in \(.applicationName)"],
            shortTitle: "Start Transcription",
            systemImageName: "mic.circle.fill"
        )
    }
}

@MainActor
enum BrainTranscriptionAction {
    static func start() {
        #if os(iOS)
        MobileRecordingController.shared.handleCaptureLaunch()
        #else
        LiveNote.shared.handleCaptureLaunch()
        #endif
    }
}
