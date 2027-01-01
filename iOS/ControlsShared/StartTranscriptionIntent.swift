import AppIntents

enum BrainDestination: String, AppEnum {
    case transcription

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Brain"
    static let caseDisplayRepresentations: [BrainDestination: DisplayRepresentation] = [
        .transcription: "Start Transcription"
    ]
}

/// The system opens the containing app. The extension only supplies the control,
/// and never instantiates a recorder, accesses the microphone or reads notes.
struct StartTranscriptionIntent: OpenIntent {
    static let title: LocalizedStringResource = "Start Transcription"
    static let openAppWhenRun = true
    // Keep RecordVoiceCommandIntent as the single Shortcuts action.
    static let isDiscoverable = false

    @available(iOS 27, watchOS 27, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Destination") var target: BrainDestination

    init() { target = .transcription }

    #if !BRAIN_CONTROLS_EXTENSION
    @MainActor
    func perform() async throws -> some IntentResult {
        BrainTranscriptionAction.start()
        return .result()
    }
    #endif
}
