import BrainMobileCore
import Testing

@Test func microphoneRequiresFreshAudio() {
    var monitor = MicrophoneMonitor()
    #expect(monitor.check(buffers: 0, running: true) == .wait)
    #expect(monitor.check(buffers: 1, running: true) == .show)
    for i in 2...30 { #expect(monitor.check(buffers: UInt32(i), running: true) == .wait) }
    #expect(monitor.check(buffers: 31, running: true) == .renew)
    #expect(monitor.check(buffers: 31, running: false) == .recover)
    #expect(monitor.check(buffers: 32, running: true) == .show)
}

@Test func stalledMicrophoneCannotRenewForever() {
    var monitor = MicrophoneMonitor()
    #expect(monitor.check(buffers: 1, running: true) == .show)
    let actions = (0..<6).map { _ in monitor.check(buffers: 1, running: true) }
    #expect(actions == [.wait, .wait, .recover, .wait, .wait, .stop])
}

@Test func onlyCapturedFramesAdvanceTime() {
    var meter = CaptureMeter()
    meter.sample(frames: 72000, rate: 48000)
    #expect(meter.receiving && meter.time == "00:01")
    meter.sample(frames: 72000, rate: 48000)
    #expect(!meter.receiving && meter.seconds == 1.5)
    meter.sample(frames: 96000, rate: 48000)
    #expect(meter.time == "00:02")
    meter.sample(frames: 172800000, rate: 48000)
    #expect(meter.time == "1:00:00")
    meter.sample(frames: .max, rate: 48000)
    let before = meter.seconds
    meter.sample(frames: 47999, rate: 48000)
    #expect(meter.seconds == before + 1)
}

@Test func actionButtonStartWaitsForForegroundAndDoesNotToggle() {
    var gate = CaptureLaunch()
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: false, busy: false) == false)
    #expect(gate.update(request: false, foreground: true, busy: false) == true)
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: true, busy: true) == false)
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: true, busy: false) == true)
}

@Test func staleActionButtonRequestDoesNotStartLater() {
    var gate = CaptureLaunch()
    let start = ContinuousClock.now
    #expect(gate.update(request: true, foreground: false, busy: false, now: start) == false)
    #expect(gate.update(request: false, foreground: true, busy: false, now: start + .seconds(11)) == false)
}

import BrainCore
import Foundation

@Test func allDaySkipsQuietAndRearms() {
    var gate = AllDayGate()
    let quiet = [Float](repeating: 0, count: 800)
    let voiced = (0..<800).map { Float(sin(Double($0) * 0.08) * 0.04) }
    for _ in 0..<2 {
        for _ in 0..<200 {
            let part = quiet.withUnsafeBufferPointer { gate.process($0) }
            #expect(part.pcm.isEmpty && !part.close)
        }
        let opened = voiced.withUnsafeBufferPointer { gate.process($0) }
        #expect(opened.pcm.count == 16800)
        #expect(opened.pcm.suffix(800).elementsEqual(voiced))
        for n in 1...18 {
            let tail = quiet.withUnsafeBufferPointer { gate.process($0) }
            #expect(tail.pcm.count == 800)
            #expect(tail.close == (n == 18))
        }
    }
}

@Test("All Day resumes local Russian decoding after silence",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"] != nil))
func allDayRussian() throws {
    let path = try #require(ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"])
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("../TinyASR/.tinyasr/models/en-ru-uk.tzf")
    let model = try TinyRecognizer(url: url, threads: 1)
    let speech = try Data(contentsOf: URL(fileURLWithPath: path)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let silence = [Float](repeating: 0, count: 160000)
    let samples = silence + speech + silence + speech + silence
    var gate = AllDayGate()
    var stream: TinyRecognizer.Stream?
    var lines = [String]()
    var frames = 0
    for i in stride(from: 0, to: samples.count, by: 683) {
        let block = samples[i..<min(i + 683, samples.count)].withUnsafeBufferPointer { gate.process($0) }
        if block.pcm.isEmpty { continue }
        frames += block.pcm.count
        if stream == nil { stream = try TinyRecognizer.Stream(owner: model, language: "ru") }
        _ = try block.pcm.withUnsafeBufferPointer { try stream?.push($0) }
        if block.close, let decoder = stream {
            lines.append(try decoder.finish().lowercased())
            stream = nil
        }
    }
    print("All Day decoded", frames, "of", samples.count, "frames")
    #expect(frames < samples.count / 2)
    #expect(lines.count == 2)
    #expect(lines.allSatisfy { $0.contains("сегодня") && $0.contains("пятниц") })
}

@Test func actionButtonCoalescesLaunchAndNeverQueuesARestartWhileBusy() {
    var launch = CaptureLaunch()
    let t = ContinuousClock.now
    for _ in 0..<2 {
        #expect(launch.update(request: true, foreground: false, busy: false, now: t) == false)
    }
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(1)) == true)
    #expect(launch.update(request: true, foreground: false, busy: true, now: t + .seconds(2)) == false)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(3)) == false)
    #expect(launch.update(request: true, foreground: false, busy: false, now: t + .seconds(4)) == false)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(14)) == false)
}

@Test func actionButtonDuringControlCenterDismissalStartsOnceAndCancelsIfAbandoned() {
    var launch = CaptureLaunch()
    let t = ContinuousClock.now
    #expect(launch.update(request: true, foreground: false, busy: false, activating: true, now: t) == false)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(21)) == true)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(22)) == false)

    #expect(launch.update(request: true, foreground: false, busy: false, now: t + .seconds(23)) == false)
    #expect(launch.update(request: false, foreground: false, busy: false, activating: true, now: t + .seconds(24)) == false)
    #expect(launch.update(request: false, foreground: false, busy: false, now: t + .seconds(25)) == false)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(26)) == false)

    #expect(launch.update(request: true, foreground: false, busy: false, activating: true, now: t + .seconds(27)) == false)
    #expect(launch.update(request: false, foreground: true, busy: false, now: t + .seconds(57)) == false)
}

@Test func actionButtonTogglesAndIgnoresReplayedControlTargets() {
    for running in [true, false] {
        let change: CaptureLaunch.Action = running ? .stop : .start
        #expect(CaptureLaunch.action(requested: nil, running: running, starting: false) == change)
        #expect(CaptureLaunch.action(requested: !running, running: running, starting: false) == change)
        #expect(CaptureLaunch.action(requested: running, running: running, starting: false) == .ignore)
        #expect(CaptureLaunch.action(requested: nil, running: running, starting: true) == .ignore)
    }
}

@Test func actionButtonOnWatchUsesRecorderAcrossStartStopAndFinalization() {
    #expect(CaptureLaunch.watchPress(active: false, finishing: false) == .start)
    #expect(CaptureLaunch.watchPress(active: true, finishing: false) == .stop)
    #expect(CaptureLaunch.watchPress(active: false, finishing: true) == .ignore)
    #expect(CaptureLaunch.watchPress(active: false, finishing: false) == .start)
}

@Test func actionButtonSecondPressCanCancelWhileWaitingForActivation() {
    var gate = CaptureLaunch()
    #expect(gate.update(request: true, foreground: false, busy: false) == false)
    #expect(gate.hasRequest)
    #expect(CaptureLaunch.watchPress(active: gate.hasRequest, finishing: false) == .stop)
    gate = CaptureLaunch()
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(!gate.hasRequest)
}
