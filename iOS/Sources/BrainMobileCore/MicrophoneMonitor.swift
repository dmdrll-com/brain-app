/// Sample once a second, using audio callbacks rather than recognized words.
/// Silence is valid audio. Only an absent stream should trigger recovery.
public struct MicrophoneMonitor: Sendable {
    public enum Decision: Equatable, Sendable {
        case wait, show, renew, recover, stop
    }
    private var previous: UInt32 = 0
    private var misses = 0
    private var healthy = 0
    private var visible = false
    private var recovering = false
    public init() {}

    public mutating func check(buffers: UInt32, running: Bool) -> Decision {
        defer { previous = buffers }
        if running && buffers != previous {
            misses = 0
            recovering = false
            if !visible {
                visible = true
                healthy = 0
                return .show
            }
            healthy += 1
            if healthy >= 30 {
                healthy = 0
                return .renew
            }
            return .wait
        }
        misses += 1
        if misses < 3 && (running || recovering) { return .wait }
        if recovering { return .stop }
        recovering = true
        visible = false
        misses = 0
        return .recover
    }
}

import Foundation

/// One sample per second from a wrapping frame counter on the audio thread.
public struct CaptureMeter: Sendable {
    private var last: UInt32 = 0
    public private(set) var seconds: Double = 0
    public private(set) var receiving = false
    public init() {}
    public mutating func sample(frames: UInt32, rate: Double) {
        let delta = frames &- last
        last = frames
        receiving = delta > 0 && rate.isFinite && rate > 0
        if receiving { seconds += Double(delta) / rate }
    }
    public var time: String {
        let n = Int(seconds)
        return n < 3600 ? String(format: "%02d:%02d", n / 60, n % 60)
            : String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }
}

/// WidgetKit may deliver the URL before the Watch scene is active.
public struct CaptureLaunch: Sendable {
    private var requestedAt: ContinuousClock.Instant?
    public init() {}

    public mutating func update(request: Bool, foreground: Bool, busy: Bool,
                                now: ContinuousClock.Instant = .now) -> Bool {
        if busy {
            requestedAt = nil
            return false
        }
        if request { requestedAt = now }
        guard let timestamp = requestedAt, foreground else { return false }
        requestedAt = nil
        return timestamp.duration(to: now) < .seconds(10)
    }
}
