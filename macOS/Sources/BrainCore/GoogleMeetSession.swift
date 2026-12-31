import Foundation

/// Browser integrations use opaque per-call IDs. No room URL, chat ID or invite token.
public enum WebCallService: String, CaseIterable, Sendable {
    case zoom, telegram, teams

    public var name: String {
        switch self {
        case .zoom: "Zoom Web"
        case .telegram: "Telegram Web"
        case .teams: "Teams Web"
        }
    }

    public init?(code: String) {
        let parts = code.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let service = Self(rawValue: String(parts[0])),
              parts[1].utf8.count == 32,
              parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self = service
    }
}

/// Native-host-stamped snapshot, scoped to one Chrome profile and tab.
public struct MeetBridgeSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var profile: String
    public var tab: Int
    public var code: String
    public var state: String
    public var title: String
    public var participants: [String]
    public var receivedAt: TimeInterval

    public init(version: Int, profile: String, tab: Int, code: String, state: String,
                title: String, participants: [String], receivedAt: TimeInterval) {
        self.version = version; self.profile = profile; self.tab = tab; self.code = code
        self.state = state; self.title = title; self.participants = participants; self.receivedAt = receivedAt
    }

    public var webService: WebCallService? { WebCallService(code: code) }

    public var validIdentity: Bool {
        if let webService { return title == webService.name && participants.isEmpty }
        return code.utf8.count == 12 && context != nil
    }

    public var context: GoogleMeetContext? {
        guard code.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil,
              let url = URL(string: "https://meet.google.com/\(code)") else { return nil }
        return GoogleMeetContext(url: url)
    }
    public func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - receivedAt
        return version == 1 && validIdentity && age >= 0 && age <= 8
    }
}

public enum MeetSessionAction: Equatable, Sendable {
    case start(MeetBridgeSnapshot)
    case pause
    case resume(MeetBridgeSnapshot)
    case finish
}

/// Pure reducer; the caller serializes audio transitions and checks readiness again
/// after every await. No URL-only signal can enter the joined state.
public struct MeetSessionLifecycle: Sendable {
    public static let reconnectWindow: TimeInterval = 90
    public private(set) var activeCode: String?
    public private(set) var pausedAt: Date?
    public private(set) var suppressed = false
    private var absentSince: Date?
    private var suppressedCaptureOpen = false

    public init() {}

    /// Restore an owner's Stop across application restarts.
    public init?(suppressing meetingCode: String) {
        guard WebCallService(code: meetingCode) != nil || meetingCode.utf8.count == 12 && meetingCode.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil else { return nil }
        activeCode = meetingCode
        suppressed = true
    }

    public mutating func suppress(captureOpen: Bool = false) {
        suppressed = true
        suppressedCaptureOpen = suppressedCaptureOpen || captureOpen
    }

    public mutating func update(
        snapshots: [MeetBridgeSnapshot], profile: String?, enabled: Bool,
        ready: Bool, at now: Date
    ) -> MeetSessionAction? {
        let fresh = snapshots.filter { $0.profile == profile && $0.isFresh(at: now) }
        let joined = fresh.filter { $0.state == "joined" }
        let codes = Set(joined.map(\.code))
        if let activeCode {
            let same = joined.first { $0.code == activeCode }
            // A second call is ambiguous: pause rather than record unrelated audio.
            let proven = enabled && ready && codes.count == 1 && same != nil
            let explicitlyLeft = fresh.contains { $0.code == activeCode && $0.state == "left" } && same == nil
            if suppressed {
                if !enabled && suppressedCaptureOpen {
                    suppressedCaptureOpen = false
                    return .finish
                }
                if same == nil { absentSince = absentSince ?? now } else { absentSince = nil }
                if explicitlyLeft || absentSince.map({ now.timeIntervalSince($0) >= Self.reconnectWindow }) == true {
                    let needsFinish = suppressedCaptureOpen
                    self = Self()
                    return needsFinish ? .finish : nil
                }
                return nil
            }
            if explicitlyLeft || !enabled {
                suppressed = true
                return .finish
            }
            if let pausedAt {
                if now.timeIntervalSince(pausedAt) >= Self.reconnectWindow {
                    suppressed = true
                    return .finish
                }
                if proven, let same {
                    self.pausedAt = nil
                    return .resume(same)
                }
            } else if !proven {
                pausedAt = now
                return .pause
            }
            return nil
        }
        guard enabled, ready, codes.count == 1, let candidate = joined.first else { return nil }
        activeCode = candidate.code
        return .start(candidate)
    }
}

public struct MeetCaptureGap: Codable, Equatable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval?
    public var reason: String
    public init(start: TimeInterval, end: TimeInterval?, reason: String) {
        self.start = start; self.end = end; self.reason = reason
    }
}

public struct MeetCaptureContext: Codable, Equatable, Sendable {
    public var source = "Google Meet visible DOM via local Chrome native bridge"
    public var title: String
    public var participants: [String]
    public var gaps: [MeetCaptureGap] = []
    public var captureWarnings: [String]?

    public init(title: String, participants: [String]) {
        self.title = title
        self.participants = participants
    }
}

/// Titles containing only the product name or room identity carry no meeting topic.
public enum MeetMeetingTitle {
    public static func metadata(_ value: String) -> String? {
        let title = value.replacingOccurrences(
            of: "^(?:Google\\s+)?Meet\\s*[-–—]\\s*|\\s*[-–—]\\s*(?:Google\\s+)?Meet$",
            with: "", options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = title.trimmingCharacters(in: CharacterSet(charactersIn: "()[]").union(.whitespacesAndNewlines))
        guard !identity.isEmpty,
              !["meet", "google meet", "untitled meeting"].contains(identity.lowercased()),
              identity.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return title
    }
}
