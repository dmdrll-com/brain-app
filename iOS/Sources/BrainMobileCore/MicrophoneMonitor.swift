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

/// A start shortcut can arrive before the iPhone or Watch scene becomes active.
public struct CaptureLaunch: Sendable {
    public enum Action: Sendable { case start, stop, ignore }

    /// A shortcut toggles, while Controls request a specific value that may be retried.
    public static func action(requested: Bool?, running: Bool, starting: Bool) -> Action {
        guard !starting, requested != running else { return .ignore }
        return running ? .stop : .start
    }

    /// The Watch Action Button is a command. A second press stops even
    /// if the control has not received the first microphone heartbeat yet.
    public static func watchPress(active: Bool, finishing: Bool) -> Action {
        guard !finishing else { return .ignore }
        return active ? .stop : .start
    }

    private var pending: (time: ContinuousClock.Instant, activating: Bool)?
    public var hasRequest: Bool {
        guard let pending else { return false }
        return pending.time.duration(to: .now) < .seconds(pending.activating ? 30 : 10)
    }
    public init() {}

    public mutating func update(request: Bool, foreground: Bool, busy: Bool,
                                activating: Bool = false, now: ContinuousClock.Instant = .now) -> Bool {
        if busy {
            pending = nil
            return false
        }
        if request { pending = (now, activating) }
        guard let launch = pending else { return false }

        // Control Center can hold the newly opened app inactive while dismissing.
        // Only extend a launch that actually reached the foreground transition.
        // Going back to the background cancels it, even before the timeout.
        guard launch.time.duration(to: now) < .seconds(launch.activating ? 30 : 10) else {
            pending = nil
            return false
        }
        if foreground {
            pending = nil
            return true
        }
        if activating { pending?.activating = true }
        else if launch.activating { pending = nil }
        return false
    }
}

/// Low-cost speech activity estimate for mono 16 kHz samples.
/// Keep a short pre-roll only in RAM. Never gate the microphone heartbeat.
public struct AllDayGate {
    private var noise: Float = 0.001
    private var onset = 0
    private var remaining = 0
    private var history = [Float](repeating: 0, count: 16000)
    private var cursor = 0
    private var retained = 0
    public init() {}

    public mutating func process(_ samples: UnsafeBufferPointer<Float>) -> (pcm: [Float], close: Bool) {
        guard !samples.isEmpty else { return ([], false) }
        var triggered = false
        for start in stride(from: 0, to: samples.count, by: 320) {
            let frame = samples[start..<min(start + 320, samples.count)]
            // Remove DC and reject very low frequency rumble and broadband hiss.
            var sum: Float = 0, power: Float = 0, difference: Float = 0
            var last = frame.first ?? 0
            for x in frame {
                sum += x
                power += x * x
                difference += (x - last) * (x - last)
                last = x
            }
            let n = Float(frame.count)
            let energy = max(0, power - sum * sum / n)
            let rms = (energy / n).squareRoot()
            let voice = rms > max(0.0016, noise * 2.6) && difference > energy * 0.001 && difference < energy * 1.65
            if remaining == 0 {
                noise += (min(rms, 0.02) - noise) * (rms < noise ? 0.08 : 0.005)
            }
            onset = voice ? min(640, onset + frame.count) : max(0, onset - frame.count)
            if onset >= 480 { triggered = true }
        }
        if !triggered && remaining == 0 {
            for sample in samples {
                history[cursor] = sample
                cursor = (cursor + 1) % history.count
            }
            retained = min(history.count, retained + samples.count)
            return ([], false)
        }
        var pcm = [Float]()
        pcm.reserveCapacity(retained + samples.count)
        if retained > 0 {
            if retained == history.count { pcm += history[cursor...] }
            pcm += history[..<cursor]
            retained = 0
            cursor = 0
        }
        pcm += samples
        // At 16 kHz a 900 ms pause seals a phrase for delivery.
        remaining = triggered ? 14400 : max(0, remaining - samples.count)
        return (pcm, remaining == 0)
    }
}
