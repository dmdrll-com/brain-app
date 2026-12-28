import BrainCore
import CryptoKit
import Foundation

#if os(iOS)
import AVFoundation

public enum MobileVoiceAudioFormat {
    public static func isUsable(_ format: AVAudioFormat) -> Bool {
        isUsable(sampleRate: format.sampleRate, channelCount: format.channelCount)
    }

    public static func isUsable(sampleRate: Double, channelCount: AVAudioChannelCount) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    /// AVAudioEngine may abort inside Core Audio when the session is authorized
    /// but the current route has no input. Keep this check pure so the mobile
    /// start path can reject that state before touching `inputNode`.
    public static func isInputUsable(
        isInputAvailable: Bool,
        inputChannelCount: Int,
        sampleRate: Double
    ) -> Bool {
        isInputAvailable && isUsable(sampleRate: sampleRate, channelCount: AVAudioChannelCount(inputChannelCount))
    }
}
#endif

public enum VoiceCommandCaptureState: Codable, Equatable, Sendable {
    case idle
    case requestingPermission
    case recording(startedAt: Date)
    case processing
    case completed(eventID: UUID)
    case routed
    case cancelled
    case failed(reason: VoiceCommandCaptureFailure)
}

public enum VoiceCommandCaptureFailure: String, Codable, Equatable, Sendable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case onDeviceRecognitionUnavailable
    case noCommandRecognized
    case audioSessionUnavailable
    case interrupted
}

/// Bridges callback-only permission APIs into async code without running
/// actor-isolated work on the queue chosen by TCC.
public enum MobilePermissionCallbackBridge {
    public static func awaitCallback<Value: Sendable>(
        _ register: @escaping @Sendable (@escaping @Sendable (Value) -> Void) -> Void
    ) async -> Value {
        await withCheckedContinuation { continuation in
            register { value in
                continuation.resume(returning: value)
            }
        }
    }
}

public struct VoiceCommandCaptureSession: Equatable, Sendable {
    public static let maximumDuration: TimeInterval = 10

    public private(set) var state: VoiceCommandCaptureState = .idle

    public init() {}

    public mutating func beginPermissionRequest() {
        state = .requestingPermission
    }

    public mutating func beginRecording(at date: Date) {
        state = .recording(startedAt: date)
    }

    public mutating func beginProcessing() {
        guard case .recording = state else { return }
        state = .processing
    }

    public mutating func complete(eventID: UUID) {
        state = .completed(eventID: eventID)
    }

    public mutating func routeWithoutCapture() {
        guard case .processing = state else { return }
        state = .routed
    }

    public mutating func cancel() {
        guard case .recording = state else { return }
        state = .cancelled
    }

    public mutating func fail(_ reason: VoiceCommandCaptureFailure) {
        state = .failed(reason: reason)
    }

    public var hasTimedOut: Bool {
        hasTimedOut(at: Date())
    }

    public func hasTimedOut(at date: Date) -> Bool {
        guard case .recording(let startedAt) = state else { return false }
        return date.timeIntervalSince(startedAt) >= Self.maximumDuration
    }
}

public enum MobileVoiceCommandClassification: Equatable, Sendable {
    case thought(String)
    case shoppingItem(String)

    public init(text: String) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = normalized.lowercased()
        let shoppingPrefixes = [
            "buy ", "покупки ", "купить ", "add ", "добавь "
        ]
        if let prefix = shoppingPrefixes.first(where: { lowercased.hasPrefix($0) }) {
            let item = String(normalized.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self = item.isEmpty ? .thought(normalized) : .shoppingItem(item)
        } else {
            self = .thought(normalized)
        }
    }

    public var text: String {
        switch self {
        case .thought(let text), .shoppingItem(let text): text
        }
    }

    public var kind: DeviceEventKind {
        switch self {
        case .thought: .quickCapture
        case .shoppingItem: .shoppingListAdd
        }
    }
}

public enum MobileVoiceIntent: Codable, Equatable, Sendable {
    case thought(String)
    case shoppingAdd(item: String)
    case startMeetingRecording
    case smartHomeLightOn(room: String)
    case ambiguous(reason: String)
}

public struct MobileHomeActionPreview: Equatable, Sendable {
    public let id: UUID
    public let room: String
    public let action: String
    public let confidence: Double
    public let idempotencyKey: String

    public init(
        id: UUID = UUID(),
        room: String,
        action: String = "turn_light_on",
        confidence: Double,
        idempotencyKey: String
    ) {
        self.id = id
        self.room = room
        self.action = action
        self.confidence = min(max(confidence, 0), 1)
        self.idempotencyKey = idempotencyKey
    }
}

public struct MobileVoiceIntentRoute: Codable, Equatable, Sendable {
    public let intent: MobileVoiceIntent
    public let confidence: Double
    public let idempotencyKey: String

    public init(intent: MobileVoiceIntent, confidence: Double, idempotencyKey: String) {
        self.intent = intent
        self.confidence = min(max(confidence, 0), 1)
        self.idempotencyKey = idempotencyKey
    }
}

public enum MobileVoiceCommandDisposition: Equatable, Sendable {
    case saved(eventID: UUID)
    case previewReady
    case meetingRecordingRequested
    case rejected
}

public enum MobileVoiceIntentRouter {
    public static let minimumConfidence = 0.80

    private static let standaloneShoppingVerbs = [
        "нужно купить", "купи", "купить", "кончился", "закончился", "buy"
    ]
    private static let destinationShoppingVerbs = [
        "добавь", "добавить", "положи", "внеси", "занеси", "add"
    ]
    private static let shoppingVerbs = standaloneShoppingVerbs + destinationShoppingVerbs

    public static func route(_ text: String) -> MobileVoiceIntentRoute {
        let normalized = normalize(text)
        let key = "voice-intent:" + SHA256.hash(data: Data(normalized.utf8))
            .map { String(format: "%02x", $0) }.joined()
        guard !normalized.isEmpty else {
            return MobileVoiceIntentRoute(intent: .ambiguous(reason: "empty_command"), confidence: 0, idempotencyKey: key)
        }

        let hasShoppingDestination = containsAny(normalized, ["список покупок", "список", "shopping list", "groceries"])
        let hasShoppingVerb = shoppingVerbs.contains { verb in
            (" " + normalized + " ").contains(" " + verb + " ")
        }
        let hasShopping = hasShoppingDestination || hasShoppingVerb
        let hasMeeting = containsAny(normalized, ["запись встречи", "запись совещания", "запусти запись", "начни запись", "включи запись", "запиши встречу", "start meeting recording", "record meeting"])
        let hasHome = containsAny(normalized, ["включи свет", "включить свет", "зажги свет", "включи освещение", "включить лампу", "зажги лампу", "turn on the light", "turn on light"])
        let matches = [hasShopping, hasMeeting, hasHome].filter { $0 }.count
        guard matches <= 1 else {
            return MobileVoiceIntentRoute(intent: .ambiguous(reason: "multiple_actions"), confidence: 0.45, idempotencyKey: key)
        }

        if hasMeeting {
            return MobileVoiceIntentRoute(intent: .startMeetingRecording, confidence: 0.96, idempotencyKey: key)
        }
        if hasHome {
            guard let room = roomAfterPreposition(in: normalized), !room.isEmpty else {
                return MobileVoiceIntentRoute(intent: .ambiguous(reason: "home_room_missing"), confidence: 0.55, idempotencyKey: key)
            }
            return MobileVoiceIntentRoute(intent: .smartHomeLightOn(room: room), confidence: 0.93, idempotencyKey: key)
        }
        if hasShopping {
            guard !normalized.hasPrefix("не "), !containsAny(normalized, [" не ", "не нужен", "не надо", "don't", "not "]) else {
                return MobileVoiceIntentRoute(intent: .ambiguous(reason: "shopping_negation"), confidence: 0.35, idempotencyKey: key)
            }
            guard normalized.count <= 250,
                  let verb = shoppingVerbs.first(where: { normalized.hasPrefix($0 + " ") }) else {
                return MobileVoiceIntentRoute(intent: .thought(text.trimmingCharacters(in: .whitespacesAndNewlines)), confidence: 0.88, idempotencyKey: key)
            }
            guard hasShoppingDestination || standaloneShoppingVerbs.contains(verb) else {
                return MobileVoiceIntentRoute(intent: .ambiguous(reason: "shopping_destination_missing"), confidence: 0.55, idempotencyKey: key)
            }
            guard let item = shoppingItem(in: String(normalized.dropFirst(verb.count)), removingDestination: hasShoppingDestination) else {
                return MobileVoiceIntentRoute(intent: .ambiguous(reason: "shopping_item_missing"), confidence: 0.55, idempotencyKey: key)
            }
            return MobileVoiceIntentRoute(intent: .shoppingAdd(item: item), confidence: 0.94, idempotencyKey: key)
        }

        return MobileVoiceIntentRoute(intent: .thought(text.trimmingCharacters(in: .whitespacesAndNewlines)), confidence: 0.88, idempotencyKey: key)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func containsAny(_ text: String, _ phrases: [String]) -> Bool {
        phrases.contains(where: text.contains)
    }

    private static func roomAfterPreposition(in text: String) -> String? {
        let words = text.split(separator: " ").map(String.init)
        guard let index = words.firstIndex(where: { $0 == "в" || $0 == "во" || $0 == "in" }) else { return nil }
        let roomWords = words.dropFirst(index + 1).prefix { word in
            !["и", "а", "then", "please"].contains(word)
        }
        return roomWords.joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
    }

    private static func shoppingItem(in text: String, removingDestination: Bool) -> String? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard removingDestination else { return candidate.isEmpty ? nil : candidate }

        let destinations = ["в список покупок", "в список", "to the shopping list", "to shopping list", "to groceries"]
        let suffixes = destinations + ["список покупок"]
        guard !suffixes.contains(candidate) else { return nil }
        for destination in destinations where candidate.hasPrefix(destination + " ") {
            return String(candidate.dropFirst(destination.count + 1))
        }
        for destination in suffixes where candidate.hasSuffix(" " + destination) {
            return String(candidate.dropLast(destination.count + 1))
        }
        return candidate.isEmpty ? nil : candidate
    }
}
