import Foundation

public enum NativeCallApplication: String, CaseIterable, Codable, Sendable {
    case faceTime
    case zoom
    case telegram

    public var name: String {
        switch self {
        case .faceTime: "FaceTime"
        case .zoom: "Zoom"
        case .telegram: "Telegram"
        }
    }
    public var preferenceKey: String { "BrainAutomaticallyRecord\(name)" }

    public init?(bundleIdentifier: String) {
        switch bundleIdentifier {
        case "com.apple.FaceTime": self = .faceTime
        case "us.zoom.xos", "us.zoom.CptHost", "us.zoom.ZoomMeeting": self = .zoom
        case "ru.keepcoder.Telegram", "com.tdesktop.Telegram": self = .telegram
        default: return nil
        }
    }
}

public struct NativeCallAudioSnapshot: Sendable {
    public var input: Set<NativeCallApplication>
    public var output: Set<NativeCallApplication>
    /// The dedicated meeting process, separate from Zoom Workplace notifications.
    public var zoomMeetingIO = false
    public var faceTimeProcessPresent: Bool
    /// Shared daemon activity is diagnostic evidence only. It does not identify
    /// a calling application and must never enter `duplex` or `running`.
    public var unattributedSystemInput: Bool
    public var unattributedSystemOutput: Bool

    public init(input: Set<NativeCallApplication> = [], output: Set<NativeCallApplication> = [],
                faceTimeProcessPresent: Bool = false,
                unattributedSystemInput: Bool = false, unattributedSystemOutput: Bool = false) {
        self.input = input
        self.output = output
        self.faceTimeProcessPresent = faceTimeProcessPresent
        self.unattributedSystemInput = unattributedSystemInput
        self.unattributedSystemOutput = unattributedSystemOutput
    }
    public var duplex: Set<NativeCallApplication> { input.intersection(output) }
    public var running: Set<NativeCallApplication> { input.union(output) }

    public var faceTimeDetectionDescription: String {
        if duplex.contains(.faceTime) { return "FaceTime microphone and output detected." }
        if faceTimeProcessPresent && unattributedSystemOutput {
            return "System audio activity detected. Brain cannot confirm that it belongs to FaceTime. If you joined a FaceTime link, use Start and Stop in Brain."
        }
        if faceTimeProcessPresent && unattributedSystemInput {
            return "System microphone activity detected. Waiting for a confirmed FaceTime call. If you joined a link, use Start and Stop in Brain."
        }
        if input.contains(.faceTime) || output.contains(.faceTime) {
            return "Waiting for FaceTime microphone and output activity. Use Start in Brain to record manually."
        }
        return "Waiting for FaceTime call audio. If you have joined a link and recording does not begin, use Start and Stop in Brain."
    }
}

/// Audio-session detection, not a provider's joined-call API. A sustained duplex
/// audio session qualifies, including the provider's microphone/speaker test.
public struct NativeCallRecordingPolicy: Sendable {
    public enum Action: Equatable, Sendable {
        case start(NativeCallApplication)
        case finish
    }

    public private(set) var activeApplication: NativeCallApplication?
    public private(set) var suppressed: Set<NativeCallApplication>
    private var sawZoomMeetingIO = false
    private var candidate: NativeCallApplication?
    private var candidateSince: Date?
    private var absentSince: [NativeCallApplication: Date] = [:]

    public init(suppressed: Set<NativeCallApplication> = []) { self.suppressed = suppressed }

    private static func endGrace(_ app: NativeCallApplication) -> TimeInterval { app == .zoom ? 4 : 8 }

    public mutating func ownerStopped() { activeApplication = nil }

    public mutating func update(
        audio: NativeCallAudioSnapshot, observationAvailable: Bool = true, enabled: Set<NativeCallApplication>,
        ready: Bool, canStart: Bool, confirmedJoinedCalls: Set<NativeCallApplication> = [],
        confirmedEndedCalls: Set<NativeCallApplication> = [],
        callLifecycleObserved: Set<NativeCallApplication> = [],
        startBlockedApplications: Set<NativeCallApplication> = [], at now: Date
    ) -> Action? {
        // UI/provider proof is supplied only by adapters that can confirm a
        // joined/ended call. Shared daemon IO never supplies this proof.
        let active = audio.duplex.union(confirmedJoinedCalls).subtracting(confirmedEndedCalls)
        var running = audio.running.union(confirmedJoinedCalls).subtracting(confirmedEndedCalls)
        // An unrelated Telegram notification must not prevent an opted-in Zoom or FaceTime start.
        if !enabled.contains(.telegram) && !suppressed.contains(.telegram) { running.remove(.telegram) }
        if activeApplication == .zoom {
            // Muting still leaves the meeting output running. Only discount a
            // lingering one-way host stream after observing dedicated meeting IO.
            if audio.zoomMeetingIO { sawZoomMeetingIO = true }
            if sawZoomMeetingIO && !audio.zoomMeetingIO && !active.contains(.zoom) {
                running.remove(.zoom)
            }
        }
        for app in NativeCallApplication.allCases where observationAvailable {
            if confirmedEndedCalls.contains(app) {
                suppressed.remove(app)
                absentSince[app] = now.addingTimeInterval(-8)
            } else if running.contains(app) { absentSince[app] = nil }
            else if absentSince[app] == nil { absentSince[app] = now }
            if !callLifecycleObserved.contains(app), let absent = absentSince[app],
               now.timeIntervalSince(absent) >= Self.endGrace(app) {
                suppressed.remove(app)
            }
        }
        if let app = activeApplication {
            let ended = absentSince[app].map { now.timeIntervalSince($0) >= Self.endGrace(app) } ?? false
            if !observationAvailable || !ready || !enabled.contains(app) || ended {
                activeApplication = nil
                candidate = nil
                candidateSince = nil
                return .finish
            }
            return nil
        }
        let eligible = active.intersection(enabled).subtracting(suppressed).subtracting(startBlockedApplications)
        guard observationAvailable, ready, canStart, running.count == 1, eligible.count == 1, let app = eligible.first else {
            candidate = nil
            candidateSince = nil
            return nil
        }
        if candidate != app {
            candidate = app
            candidateSince = now
            return nil
        }
        guard let since = candidateSince, now.timeIntervalSince(since) >= 3 else { return nil }
        sawZoomMeetingIO = app == .zoom && audio.zoomMeetingIO
        activeApplication = app
        suppressed.insert(app)
        candidate = nil
        candidateSince = nil
        return .start(app)
    }
}

extension NativeCallApplication {
    public static func isZoomSettingsTitle(_ title: String) -> Bool {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["settings", "preferences", "zoom settings", "zoom workplace settings",
                "настройки", "настройки zoom", "параметры", "налаштування"].contains(name)
    }
}
