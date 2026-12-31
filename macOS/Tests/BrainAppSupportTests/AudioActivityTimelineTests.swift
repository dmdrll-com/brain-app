import Foundation
import ScreenCaptureKit
@testable import BrainAppSupport
import Testing

@Test("audio activity timeline rejects TinyASR segments inside live-run digital silence")
func liveRunSilenceIsRejected() {
    let timeline = AudioActivityTimeline(
        silenceDetectionOutput: """
        [silencedetect] silence_start: 0
        [silencedetect] silence_end: 108.851625 | silence_duration: 108.851625
        [silencedetect] silence_start: 137.081479
        [silencedetect] silence_end: 151.36 | silence_duration: 14.278521
        """,
        duration: 151.36
    )

    #expect(timeline.intervals.count == 1)
    #expect(!timeline.hasActivity(from: 0, to: 2))
    #expect(timeline.hasActivity(from: 120, to: 137))
    #expect(!timeline.hasActivity(from: 150, to: 151.36))
    #expect(timeline.activityRange(from: 0, to: 120) == 108.851625 ..< 120)
}

@Test("continuous audio remains active when ffmpeg reports no silence")
func continuousAudioRemainsActive() {
    let timeline = AudioActivityTimeline(silenceDetectionOutput: "", duration: 6)

    #expect(timeline.intervals == [0 ..< 6])
    #expect(timeline.hasActivity(from: 1, to: 4))
}

@Test("an all-silent track produces no active interval")
func allSilentTrackHasNoActivity() {
    let timeline = AudioActivityTimeline(
        silenceDetectionOutput: """
        [silencedetect] silence_start: 0
        [silencedetect] silence_end: 8 | silence_duration: 8
        """,
        duration: 8
    )

    #expect(timeline.intervals.isEmpty)
    #expect(!timeline.hasActivity(from: 0, to: 8))
}

@Test("in-process PCM activity detection replaces the external ffmpeg gate")
func pcmActivityDetection() {
    let sampleRate = 100.0
    let silence = [Float](repeating: 0, count: 100)
    let speech = [Float](repeating: 0.1, count: 100)
    let timeline = AudioActivityTimeline(
        samples: silence + speech + silence,
        sampleRate: sampleRate
    )

    #expect(!timeline.hasActivity(from: 0, to: 0.9))
    #expect(timeline.hasActivity(from: 1, to: 2))
    #expect(!timeline.hasActivity(from: 2.1, to: 3))
}

@Test func streamWatchdogRecoversOnlyOncePerGapAndAcceptsSilentFrames() {
    let start = ContinuousClock.now
    var health = SystemStreamHealth(now: start)
    func reconnect(_ now: ContinuousClock.Instant) -> Bool { health.needsReconnect(at: now) }
    for second in 1...60 {
        let now = start.advanced(by: .seconds(second))
        health.received(at: now)
        #expect(!reconnect(now))
    }
    #expect(!reconnect(start.advanced(by: .seconds(63))))
    #expect(reconnect(start.advanced(by: .seconds(64))))
    #expect(!reconnect(start.advanced(by: .seconds(75))))
    health.received(at: start.advanced(by: .seconds(76)))
    #expect(reconnect(start.advanced(by: .seconds(80))))
}

@Test func transientAudioStopRecoversBeforeMeetSuspends() {
    let now = ContinuousClock.now
    var health = SystemStreamHealth(now: now)
    let error = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedApplicationConnectionInterrupted.rawValue)
    health.stopped(error)
    #expect(!health.terminal)
    let retry = health.needsReconnect(at: now)
    #expect(retry)
    health.stopped(error)
    #expect(health.terminal)
    let afterStop = health.needsReconnect(at: now.advanced(by: .seconds(10)))
    #expect(!afterStop)
}

@Test func userOrSystemStopCannotBecomeWatchdogRestart() {
    for code in [SCStreamError.Code.userStopped, .userDeclined, .systemStoppedStream, .missingEntitlements] {
        var health = SystemStreamHealth()
        health.stopped(NSError(domain: SCStreamErrorDomain, code: code.rawValue))
        #expect(health.terminal)
        let retry = health.needsReconnect(at: .now.advanced(by: .seconds(30)))
        #expect(!retry)
    }
    #expect(!SystemStreamHealth.transient(NSError(domain: "other", code: SCStreamError.Code.internalError.rawValue)))
}

@Test func stableOutputChangeRebindsOnceEvenWithSilentFrames() {
    let now = ContinuousClock.now
    var health = SystemStreamHealth(now: now)
    health.observeOutput(1)
    for value: UInt32? in [2, nil, 2, 0, 1, 2] {
        health.observeOutput(value)
        health.received(at: now)
        let retry = health.needsReconnect(at: now)
        #expect(!retry)
    }
    health.observeOutput(2)
    let changed = health.needsReconnect(at: now)
    #expect(changed)
    health.received(at: now)
    health.observeOutput(2)
    let repeated = health.needsReconnect(at: now)
    #expect(!repeated)
    health.stopped(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    health.observeOutput(3)
    health.observeOutput(3)
    let afterStop = health.needsReconnect(at: now)
    #expect(!afterStop)
}
