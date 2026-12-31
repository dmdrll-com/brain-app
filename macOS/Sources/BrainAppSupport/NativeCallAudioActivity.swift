import BrainCore
import CoreAudio
import Foundation

/// Reads HAL process metadata only. It neither creates taps nor captures samples.
/// Shared system daemons are deliberately excluded from app attribution because their audio cannot be
/// attributed to FaceTime rather than another calling application.
public enum NativeCallAudioActivity {
    public static func activeApplications() throws -> NativeCallAudioSnapshot {
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size))
        guard size > 0 else { return NativeCallAudioSnapshot() }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try processes.withUnsafeMutableBytes { bytes in
            try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, bytes.baseAddress!))
        }
        var input: Set<NativeCallApplication> = []
        var output: Set<NativeCallApplication> = []
        var zoomMeetingIO = false
        var telegramDuplex = false
        var faceTimeProcessPresent = false
        var systemInput = false
        var systemOutput = false
        for process in processes {
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddress = property(kAudioProcessPropertyBundleID)
            // A process can disappear between enumeration and reading metadata.
            guard AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &bundleSize, &bundle) == noErr,
                  let bundle = bundle?.takeRetainedValue() else { continue }
            let identifier = bundle as String
            if identifier == "com.apple.FaceTime" { faceTimeProcessPresent = true }
            if identifier == "com.apple.avconferenced" {
                systemInput = systemInput || running(process, selector: kAudioProcessPropertyIsRunningInput)
                systemOutput = systemOutput || running(process, selector: kAudioProcessPropertyIsRunningOutput)
            }
            guard let app = NativeCallApplication(bundleIdentifier: identifier) else { continue }
            let reads = running(process, selector: kAudioProcessPropertyIsRunningInput)
            let plays = running(process, selector: kAudioProcessPropertyIsRunningOutput)
            if identifier == "us.zoom.ZoomMeeting" && (reads || plays) { zoomMeetingIO = true }
            if reads { input.insert(app) }
            if plays { output.insert(app) }
            if app == .telegram && reads && plays { telegramDuplex = true }
        }
        // Never combine a voice message in one Telegram client with playback in the other.
        if !telegramDuplex && output.contains(.telegram) { input.remove(.telegram) }
        var snapshot = NativeCallAudioSnapshot(input: input, output: output, faceTimeProcessPresent: faceTimeProcessPresent,
            unattributedSystemInput: systemInput, unattributedSystemOutput: systemOutput)
        snapshot.zoomMeetingIO = zoomMeetingIO
        return snapshot
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func running(_ process: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool {
        var address = property(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr && value == 1
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
