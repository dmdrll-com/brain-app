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

    static func publish(_ started: Date?, refreshControl: Bool = true) {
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
        #if os(watchOS)
        if #available(watchOS 26, *), refreshControl {
            // Let watchOS finish the current press before asking for the
            // next action hint. The recorder's state is already up to date.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(650))
                ControlCenter.shared.reloadControls(ofKind: kind)
            }
        }
        #else
        ControlCenter.shared.reloadControls(ofKind: kind)
        #endif
    }
}

#if os(watchOS)
import notify

/// An extension process has no audio engine. Hand its command to the
/// foreground app through the existing private keychain group. The Darwin
/// notification is only a wakeup, never authorization to open the microphone.
enum WatchTranscriptionAction {
    static let notification = "com.deemidroll.brain.watch.transcription"
    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: notification, kSecAttrAccount as String: "press"]
    }

    static func submit() -> Bool {
        let bytes = Data(String(Date.now.timeIntervalSince1970).utf8)
        let values: [String: Any] = [kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        guard status == errSecSuccess || (status == errSecItemNotFound &&
            SecItemAdd(key.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess) else { return false }
        notify_post(notification)
        return true
    }

    static func consume() -> Bool {
        var query = key
        query[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess,
              SecItemDelete(key as CFDictionary) == errSecSuccess, let bytes = raw as? Data,
              let stamp = Double(String(decoding: bytes, as: UTF8.self)) else { return false }
        return (0..<5).contains(Date.now.timeIntervalSince1970 - stamp)
    }

    @MainActor static func run() async -> IntentDialog {
        #if BRAIN_CONTROLS_EXTENSION
        return submit() ? "Opening Brain" : "Open Brain to transcribe"
        #else
        switch LiveNote.shared.handleActionButton() {
        case .start:
            // A cold launch can still be awaiting microphone consent. Only
            // claim On after the app has actually started the audio engine.
            for _ in 0..<10 {
                if LiveNote.shared.microphoneRunning { return "Transcription on" }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
            }
            return LiveNote.shared.startInProgress ? "Starting transcription" : "Check Brain on your watch"
        case .stop: return "Transcription off"
        case .ignore: return "Finishing transcription"
        }
        #endif
    }
}

struct RecordVoiceCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Transcription"
    static let description = IntentDescription("Start or stop transcription on this device.")
    static var openAppWhenRun: Bool { true }
    @available(watchOS 26, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    @available(watchOS 27, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async -> some IntentResult & ProvidesDialog {
        .result(dialog: await WatchTranscriptionAction.run())
    }
}
#endif

// Retain the earlier SetValue intent for saved controls and iPhone.
struct StartTranscriptionIntent: SetValueIntent {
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

    #if os(watchOS)
    @MainActor func perform() async -> some IntentResult & ProvidesDialog {
        // Previously installed Watch controls may still send an out-of-date
        // value. The active recorder owns the decision on a hardware press.
        .result(dialog: await WatchTranscriptionAction.run())
    }
    #else
    @MainActor func perform() async throws -> some IntentResult {
        #if !BRAIN_CONTROLS_EXTENSION
        try await BrainTranscriptionAction.run(requested: value, intent: self)
        #endif
        return .result()
    }
    #endif
}

#if os(iOS)
extension StartTranscriptionIntent: AudioRecordingIntent, LiveActivityIntent {}
#endif
