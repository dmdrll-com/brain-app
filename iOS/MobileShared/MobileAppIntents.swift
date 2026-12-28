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
        "Start or stop a recording and transcribe it locally after Stop."
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if os(iOS)
        let active = UIApplication.shared.applicationState == .active
        #else
        let active = WKExtension.shared().applicationState == .active
        #endif
        if active { MobileRecordingController.shared.toggle() }
        else {
            let key = MobileRecordingController.pendingToggleKey
            UserDefaults.standard.set(UserDefaults.standard.integer(forKey: key) + 1, forKey: key)
        }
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
