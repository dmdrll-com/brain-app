import BrainCore
import Foundation
import Testing

@Test func nativeCallStartsOnceAndStopsAfterSessionEnds() {
    var policy = NativeCallRecordingPolicy()
    let now = Date(timeIntervalSince1970: 100)
    let call = NativeCallAudioSnapshot(input: [.zoom], output: [.zoom])
    #expect(policy.update(audio: call, enabled: [.zoom], ready: true, canStart: true, at: now) == nil)
    #expect(policy.update(audio: call, enabled: [.zoom], ready: true, canStart: true, at: now.addingTimeInterval(3)) == .start(.zoom))
    // Muting the microphone leaves output IO alive and must not end the session.
    let muted = NativeCallAudioSnapshot(output: [.zoom])
    #expect(policy.update(audio: muted, enabled: [.zoom], ready: true, canStart: false, at: now.addingTimeInterval(20)) == nil)
    #expect(policy.update(audio: .init(), enabled: [.zoom], ready: true, canStart: false, at: now.addingTimeInterval(21)) == nil)
    #expect(policy.update(audio: .init(), enabled: [.zoom], ready: true, canStart: false, at: now.addingTimeInterval(29)) == .finish)
    #expect(policy.suppressed.isEmpty)
    #expect(policy.update(audio: call, enabled: [.zoom], ready: true, canStart: true, at: now.addingTimeInterval(30)) == nil)
    #expect(policy.update(audio: call, enabled: [.zoom], ready: true, canStart: true, at: now.addingTimeInterval(33)) == .start(.zoom))
}

@Test func nativeCallManualStopAndRestartSuppression() {
    let now = Date(timeIntervalSince1970: 100)
    let call = NativeCallAudioSnapshot(input: [.faceTime], output: [.faceTime])
    var policy = NativeCallRecordingPolicy()
    _ = policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now)
    _ = policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(3))
    policy.ownerStopped()
    #expect(policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(30)) == nil)
    var restored = NativeCallRecordingPolicy(suppressed: policy.suppressed)
    #expect(restored.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(60)) == nil)
    // A failed observation must not re-arm a manually stopped call.
    _ = restored.update(audio: .init(), observationAvailable: false, enabled: [.faceTime], ready: false, canStart: true, at: now.addingTimeInterval(80))
    #expect(restored.suppressed == [.faceTime])
}

@Test func nativeCallPrivacyAndConflictGates() {
    let now = Date(timeIntervalSince1970: 100)
    var policy = NativeCallRecordingPolicy()
    let call = NativeCallAudioSnapshot(input: [.faceTime], output: [.faceTime])
    #expect(policy.update(audio: call, enabled: [], ready: true, canStart: true, at: now) == nil)
    #expect(policy.update(audio: call, enabled: [.faceTime], ready: false, canStart: true, at: now) == nil)
    #expect(policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: false, at: now) == nil)
    let conflict = NativeCallAudioSnapshot(input: [.faceTime, .zoom], output: [.faceTime, .zoom])
    #expect(policy.update(audio: conflict, enabled: [.faceTime, .zoom], ready: true, canStart: true, at: now) == nil)
    _ = policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now)
    #expect(policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(3)) == .start(.faceTime))
    #expect(policy.update(audio: call, enabled: [], ready: true, canStart: false, at: now.addingTimeInterval(4)) == .finish)
    #expect(policy.update(audio: call, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(10)) == nil)
    #expect(NativeCallApplication(bundleIdentifier: "com.apple.avconferenced") == nil)
    #expect(NativeCallApplication(bundleIdentifier: "com.apple.FaceTime") == .faceTime)
}

@Test func sharedFaceTimeLinkAudioStaysUnattributed() {
    let now = Date(timeIntervalSince1970: 100)
    var policy = NativeCallRecordingPolicy()
    let preview = NativeCallAudioSnapshot(faceTimeProcessPresent: true, unattributedSystemInput: true)
    let joined = NativeCallAudioSnapshot(faceTimeProcessPresent: true,
        unattributedSystemInput: true, unattributedSystemOutput: true)
    #expect(preview.duplex.isEmpty && joined.duplex.isEmpty && joined.running.isEmpty)
    #expect(preview.faceTimeDetectionDescription.contains("System microphone activity"))
    #expect(joined.faceTimeDetectionDescription.contains("cannot confirm"))
    #expect(policy.update(audio: preview, enabled: [.faceTime], ready: true, canStart: true, at: now) == nil)
    #expect(policy.update(audio: joined, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(3)) == nil)
    #expect(policy.update(audio: joined, enabled: [.faceTime], ready: true, canStart: true, at: now.addingTimeInterval(30)) == nil)
    #expect(policy.suppressed.isEmpty)
}

@Test(arguments: ["ru.keepcoder.Telegram", "com.tdesktop.Telegram"])
func telegramRequiresOptInAndSustainedCall(bundle: String) throws {
    let app = try #require(NativeCallApplication(bundleIdentifier: bundle))
    #expect(app == .telegram)
    #expect(app.preferenceKey == "BrainAutomaticallyRecordTelegram")
    var policy = NativeCallRecordingPolicy()
    let call = NativeCallAudioSnapshot(input: [app], output: [app])
    func poll(_ seconds: TimeInterval, _ audio: NativeCallAudioSnapshot, enabled: Bool = true) -> NativeCallRecordingPolicy.Action? {
        policy.update(audio: audio, enabled: enabled ? [app] : [], ready: true,
                      canStart: true, at: Date(timeIntervalSince1970: seconds))
    }
    #expect(poll(0, call, enabled: false) == nil)
    #expect(poll(5, call, enabled: false) == nil)
    #expect(poll(6, .init(output: [app])) == nil)
    #expect(poll(12, .init(output: [app])) == nil)
    #expect(poll(14, .init(input: [app])) == nil)
    #expect(poll(18, .init(input: [app])) == nil)
    #expect(poll(20, call) == nil)
    #expect(poll(22, call) == nil)
    #expect(poll(23, call) == .start(.telegram))
    #expect(poll(35, .init(output: [app])) == nil)
    #expect(poll(36, .init()) == nil)
    #expect(poll(44, .init()) == .finish)
}

@Test func zoomMeetingProcessesAreExplicitlyRecognized() {
    for id in ["us.zoom.xos", "us.zoom.CptHost", "us.zoom.ZoomMeeting"] {
        #expect(NativeCallApplication(bundleIdentifier: id) == .zoom)
    }
    #expect(NativeCallApplication(bundleIdentifier: "us.zoom.unrelated") == nil)
}

@Test func zoomAudioSettingsCannotPrimeAnAutomaticStart() {
    for title in ["Settings", "Zoom Settings", "Настройки", "Налаштування"] {
        #expect(NativeCallApplication.isZoomSettingsTitle(title))
    }
    #expect(!NativeCallApplication.isZoomSettingsTitle("Zoom Meeting"))
    let audio = NativeCallAudioSnapshot(input: [.zoom], output: [.zoom])
    var policy = NativeCallRecordingPolicy()
    func poll(_ second: TimeInterval, settings: Bool) -> NativeCallRecordingPolicy.Action? {
        policy.update(audio: audio, enabled: [.zoom], ready: true, canStart: true,
                      startBlockedApplications: settings ? [.zoom] : [], at: Date(timeIntervalSince1970: second))
    }
    #expect(poll(0, settings: false) == nil)
    #expect(poll(1, settings: true) == nil)
    #expect(poll(15, settings: true) == nil)
    #expect(poll(16, settings: false) == nil)
    #expect(poll(19, settings: false) == .start(.zoom))
    #expect(poll(20, settings: true) == nil)
    #expect(policy.activeApplication == .zoom)
}

@Test func zoomStopsAfterMeetingHelperLeavesDespiteWorkplaceSounds() {
    var policy = NativeCallRecordingPolicy()
    let start = Date()
    func observe(_ time: Double, mic: Bool, helper: Bool) -> NativeCallRecordingPolicy.Action? {
        var snapshot = NativeCallAudioSnapshot(input: mic ? [.zoom] : [], output: [.zoom])
        snapshot.zoomMeetingIO = helper
        return policy.update(audio: snapshot, enabled: [.zoom], ready: true,
                             canStart: true, at: start.addingTimeInterval(time))
    }
    #expect(observe(0, mic: true, helper: true) == nil)
    #expect(observe(3, mic: true, helper: true) == .start(.zoom))
    #expect(observe(5, mic: false, helper: true) == nil)
    #expect(observe(60, mic: false, helper: true) == nil)
    #expect(observe(61, mic: false, helper: false) == nil)
    #expect(observe(64, mic: false, helper: true) == nil)
    #expect(observe(70, mic: false, helper: false) == nil)
    #expect(observe(74, mic: false, helper: false) == .finish)
    #expect(observe(75, mic: false, helper: false) == nil)
    #expect(observe(76, mic: true, helper: true) == nil)
    #expect(observe(79, mic: true, helper: true) == .start(.zoom))
}
