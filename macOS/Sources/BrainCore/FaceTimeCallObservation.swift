import Foundation

public enum FaceTimeCallState: String, Codable, Sendable {
    case disabled
    case accessRequired
    case notRunning
    case preview
    case joined
    case inactive
    case unavailable

    public var confirmsEnd: Bool { self == .preview || self == .inactive || self == .notRunning }
}

public struct FaceTimeCallObservation: Sendable {
    public let state: FaceTimeCallState
    public let allowsStart: Bool

    public init(state: FaceTimeCallState, allowsStart: Bool = false) {
        self.state = state
        self.allowsStart = allowsStart && state == .joined
    }
}

/// Positive system eligibility plus call audio can confirm an answered contact
/// call without depending on the link-only Waiting for Others control. A false
/// eligibility value is not by itself evidence that a call ended (SharePlay may
/// be unavailable); the window adapter remains a separate fallback.
public struct FaceTimeSystemCallTracker: Sendable {
    private var confirmed = false

    public init() {}

    public mutating func update(eligible: Bool, appRunning: Bool,
                                audio: NativeCallAudioSnapshot?) -> FaceTimeCallObservation? {
        guard appRunning else {
            confirmed = false
            return .init(state: .notRunning)
        }
        guard let audio else { return nil }
        // Muting the microphone must not revoke a positively identified call.
        // Output is session activity, not measured speech or sample amplitude.
        let hasCallAudio = audio.output.contains(.faceTime) || audio.unattributedSystemOutput
        if eligible && hasCallAudio {
            confirmed = true
            return .init(state: .joined, allowsStart: true)
        }
        // Ringing/preview can use the shared daemon too, so audio alone must
        // never start. Only loss of both positive proofs ends a confirmed call.
        if confirmed && !eligible && !hasCallAudio {
            confirmed = false
            return .init(state: .inactive)
        }
        return nil
    }
}

public struct FaceTimeWindowState: Sendable {
    public let id: UInt32
    public let active: Bool
    public let onScreen: Bool

    public init(id: UInt32, active: Bool, onScreen: Bool) {
        self.id = id
        self.active = active
        self.onScreen = onScreen
    }
    public var visibleOrActive: Bool { active || onScreen }
}

/// Only closed-set OCR flags survive frame processing. Image data and all
/// recognized strings remain transient inside the visual adapter.
public struct FaceTimeFrameEvidence: Sendable {
    public let windowID: UInt32
    public let joinVisible: Bool
    public let waitingForOthersVisible: Bool

    public init(windowID: UInt32, joinVisible: Bool, waitingForOthersVisible: Bool) {
        self.windowID = windowID
        self.joinVisible = joinVisible
        self.waitingForOthersVisible = waitingForOthersVisible
    }
}

public enum FaceTimeControlText {
    public static func isWaitingForOthers(_ text: String) -> Bool {
        let normalized = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let label = "waiting for others"
        guard normalized.hasPrefix(label) else { return false }
        let suffix = String(normalized.dropFirst(label.count)).trimmingCharacters(in:
            CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
        // Vision can read the disclosure chevron as the letter v.
        return suffix.isEmpty || suffix == "v"
    }
}

public struct FaceTimeCallTracker: Sendable {
    public private(set) var confirmedWindowID: UInt32?

    public init() {}

    public mutating func reset() { confirmedWindowID = nil }

    public mutating func update(windows: [FaceTimeWindowState], frame: FaceTimeFrameEvidence?,
                                systemOutputActive: Bool) -> FaceTimeCallObservation {
        if let id = confirmedWindowID {
            let current = windows.first { $0.id == id }
            let anotherWindowActive = windows.contains { $0.id != id && $0.visibleOrActive }
            if current == nil || (current?.visibleOrActive != true && anotherWindowActive) {
                reset()
                return .init(state: .inactive)
            }
        }
        // Revalidate the captured window against the latest window list. A frame
        // returned after End/close may still contain old Waiting for Others text.
        if let frame, windows.contains(where: { $0.id == frame.windowID && $0.visibleOrActive }) {
            if frame.joinVisible {
                reset()
                return .init(state: .preview)
            }
            if frame.waitingForOthersVisible && systemOutputActive {
                if let previous = confirmedWindowID, previous != frame.windowID {
                    reset()
                    return .init(state: .inactive)
                }
                confirmedWindowID = frame.windowID
                return .init(state: .joined, allowsStart: true)
            }
        }
        if let id = confirmedWindowID, let window = windows.first(where: { $0.id == id }), systemOutputActive {
            // Hidden controls retain fresh proof for the same active call
            // window. An inactive/hidden window can only retain a recording.
            return .init(state: .joined, allowsStart: window.visibleOrActive)
        }
        return .init(state: .unavailable)
    }
}
