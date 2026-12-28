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

@Test func widgetLaunchWaitsForForegroundAndDoesNotToggle() {
    var gate = CaptureLaunch()
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: false, busy: false) == false)
    #expect(gate.update(request: false, foreground: true, busy: false) == true)
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: true, busy: true) == false)
    #expect(gate.update(request: false, foreground: true, busy: false) == false)
    #expect(gate.update(request: true, foreground: true, busy: false) == true)
}

@Test func staleWidgetRequestDoesNotStartLater() {
    var gate = CaptureLaunch()
    let start = ContinuousClock.now
    #expect(gate.update(request: true, foreground: false, busy: false, now: start) == false)
    #expect(gate.update(request: false, foreground: true, busy: false, now: start + .seconds(11)) == false)
}
