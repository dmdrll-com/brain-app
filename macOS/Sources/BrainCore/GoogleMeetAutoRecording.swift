import Foundation

/// Local, ephemeral identity. Never log the URL, query parameters, or meeting code.
public struct GoogleMeetContext: Equatable, Sendable {
    public let meetingCode: String

    public init?(url: URL) {
        guard url.scheme == "https", url.host?.lowercased() == "meet.google.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        guard path.range(of: "^/(?:meet/)?[a-z]{3}-[a-z]{4}-[a-z]{3}/?$", options: .regularExpression) != nil else {
            return nil
        }
        meetingCode = String(path.split(separator: "/").last!)
    }
}

/// A browser adapter must establish joined-call state separately from URL presence.
/// An open tab, calendar event, pre-join page, or microphone use alone is insufficient.
public struct GoogleMeetObservation: Equatable, Sendable {
    public let context: GoogleMeetContext
    public let observedAt: Date
    public let isJoined: Bool

    public init(context: GoogleMeetContext, observedAt: Date, isJoined: Bool) {
        self.context = context
        self.observedAt = observedAt
        self.isJoined = isJoined
    }
}

/// Decision layer only: no permissions, browser access, audio, persistence, or network.
/// Consume the returned context through the existing visible capture workflow.
public struct GoogleMeetAutoRecordingPolicy: Sendable {
    public static let maximumObservationAge: TimeInterval = 10
    private var handledMeetingCodes: Set<String> = []

    public init() {}

    /// A request is consumed before asynchronous capture starts. Failures and manual
    /// Stop must not restart recording on the next poll. Re-arm only after an explicit
    /// owner action by creating a new policy; missing observations never re-arm it.
    public mutating func requestStart(
        observation: GoogleMeetObservation?,
        at now: Date,
        optedIn: Bool,
        captureReady: Bool,
        visibleControlsAvailable: Bool
    ) -> GoogleMeetContext? {
        guard optedIn, captureReady, visibleControlsAvailable,
              let observation, observation.isJoined else { return nil }
        let age = now.timeIntervalSince(observation.observedAt)
        guard age >= 0, age <= Self.maximumObservationAge,
              handledMeetingCodes.insert(observation.context.meetingCode).inserted else { return nil }
        return observation.context
    }
}
