import AppIntents
import BrainCore
import BrainMobileCore
import Foundation
#if os(iOS)
import UIKit
#else
import WatchKit
#endif

struct RecordVoiceCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Record in Brain"
    static let description = IntentDescription(
        "Start or stop local transcription."
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if os(iOS)
        let active = UIApplication.shared.applicationState == .active
        if active { MobileRecordingController.shared.toggle() }
        else {
            let key = MobileRecordingController.pendingToggleKey
            UserDefaults.standard.set(UserDefaults.standard.integer(forKey: key) + 1, forKey: key)
        }
        #else
        LiveNote.shared.handleCaptureLaunch()
        #endif
        return .result()
    }
}

struct BrainAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RecordVoiceCommandIntent(),
            phrases: ["Record in \(.applicationName)"],
            shortTitle: "Record in Brain",
            systemImageName: "mic.circle.fill"
        )
    }
}
