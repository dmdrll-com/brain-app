import AppIntents
import Foundation
import Security
import WidgetKit

#if os(iOS)
import ActivityKit

struct TranscriptionAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let started: Date
    }
}

#if !BRAIN_CONTROLS_EXTENSION
@MainActor enum BrainLiveTimer {
    private typealias Timer = Activity<TranscriptionAttributes>
    private static var current: String?

    static func clearPreviousSession() {
        BrainControlStatus.publish(nil)
        for id in Timer.activities.map(\.id) {
            Task { await dismiss(id: id) }
        }
    }

    static func begin(at date: Date) -> Bool {
        if current != nil { return true }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        let content = ActivityContent(state: TranscriptionAttributes.ContentState(started: date),
                                      staleDate: date.addingTimeInterval(90))
        current = try? Timer.request(attributes: TranscriptionAttributes(), content: content, pushType: nil).id
        return current != nil
    }

    static func renew() async {
        if let current { await update(id: current) }
    }

    static func end() {
        guard let id = current else { return }
        current = nil
        Task { await dismiss(id: id) }
    }

    // Pass IDs across the isolation boundary. Activity itself is not Sendable.
    nonisolated private static func update(id: String) async {
        guard let timer = Timer.activities.first(where: { $0.id == id }) else { return }
        await timer.update(ActivityContent(state: timer.content.state, staleDate: Date().addingTimeInterval(90)))
    }

    nonisolated private static func dismiss(id: String) async {
        let timer = Timer.activities.first(where: { $0.id == id })
        await timer?.end(nil, dismissalPolicy: .immediate)
    }
}
#endif
#endif

/// The app and its control share only a session start and a short-lived heartbeat.
enum BrainControlStatus {
    static let kind = "brain.start-transcription"
    private struct Stamp: Codable {
        let started: Date
        let expires: Date
    }
    private static var query: [String:Any]? {
        var item: [String:Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kind, kSecAttrAccount as String: "timer"]
        #if os(iOS)
        guard let group = Bundle.main.object(forInfoDictionaryKey: "BrainControlAccessGroup") as? String,
              !group.isEmpty else { return nil }
        item[kSecAttrAccessGroup as String] = group
        #endif
        return item
    }

    static func started() -> Date? {
        guard var item = query else { return nil }
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let stamp = try? JSONDecoder().decode(Stamp.self, from: data),
              stamp.started <= .now, stamp.expires > .now else { return nil }
        return stamp.started
    }

    static func publish(_ started: Date?) {
        guard let item = query else { return }
        if let started {
            let stamp = Stamp(started: started, expires: Date().addingTimeInterval(75))
            guard let data = try? JSONEncoder().encode(stamp) else { return }
            let values: [String:Any] = [kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            if SecItemUpdate(item as CFDictionary, values as CFDictionary) == errSecItemNotFound {
                SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil)
            }
        } else { SecItemDelete(item as CFDictionary) }
        if #available(watchOS 26, *) { ControlCenter.shared.reloadControls(ofKind: kind) }
    }
}

#if os(watchOS)
/// Keep the installed shortcut identifier and run the same command from Controls.
/// A foreground stop needs no new microphone session or recording intent.
struct RecordVoiceCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Transcription"
    static let description = IntentDescription("Start or stop transcription on this device.")
    static var openAppWhenRun: Bool { true }
    @available(watchOS 26, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    @available(watchOS 27, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async -> some IntentResult {
        #if !BRAIN_CONTROLS_EXTENSION
        LiveNote.shared.handleActionButton()
        #endif
        return .result()
    }
}
#endif

// Retain the earlier SetValue intent for saved controls and iPhone.
struct StartTranscriptionIntent: SetValueIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Toggle Transcription"
    static let isDiscoverable = false
    @Parameter(title: "Transcribing") var value: Bool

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
        #if !BRAIN_CONTROLS_EXTENSION
        try await BrainTranscriptionAction.run(requested: value, intent: self)
        #endif
        return .result()
    }
}

#if os(iOS)
extension StartTranscriptionIntent: LiveActivityIntent {}
#endif
