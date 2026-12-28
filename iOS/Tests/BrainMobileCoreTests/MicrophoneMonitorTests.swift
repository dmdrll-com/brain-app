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
