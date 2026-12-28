import AppKit
import BrainCore
import CoreGraphics
import GroupActivities
import ScreenCaptureKit
import Vision

public typealias FaceTimeCallObserving = @MainActor (@escaping @MainActor () -> Bool) async -> FaceTimeCallObservation

/// Reads one opted-in FaceTime window transiently. Neither the frame nor OCR
/// strings leave this adapter. Only closed-set call-state evidence is returned.
@MainActor
public final class FaceTimeCallVisualActivity {
    private var tracker = FaceTimeCallTracker()
    private var systemTracker = FaceTimeSystemCallTracker()
    private lazy var groupState = GroupStateObserver()
    private var processID: pid_t?
    private var generation = 0

    public init() {}

    public func invalidate() { generation += 1 }

    public func observe(isEnabled: @escaping @MainActor () -> Bool) async -> FaceTimeCallObservation {
        guard isEnabled(), !Task.isCancelled else { return .init(state: .disabled) }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.FaceTime").first else {
            tracker.reset()
            _ = systemTracker.update(eligible: false, appRunning: false, audio: nil)
            processID = nil
            return .init(state: .notRunning)
        }
        if let previous = processID, previous != app.processIdentifier {
            tracker.reset()
            systemTracker = FaceTimeSystemCallTracker()
            processID = app.processIdentifier
            return .init(state: .inactive)
        }
        processID = app.processIdentifier
        // The public system signal covers answered incoming/outgoing contact
        // calls, including a hidden/minimized call window. No SharePlay session
        // is created and no extra permission is requested.
        if let proof = systemTracker.update(eligible: groupState.isEligibleForGroupSession,
                appRunning: true, audio: try? NativeCallAudioActivity.activeApplications()) {
            if proof.state.confirmsEnd { tracker.reset() }
            return proof
        }
        guard CGPreflightScreenCaptureAccess() else { return .init(state: .accessRequired) }
        let epoch = generation
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard valid(epoch, isEnabled), !app.isTerminated else { return .init(state: .disabled) }
            let windows = faceTimeWindows(content, process: app.processIdentifier)
            let states = windows.map(windowState)
            let retained = tracker.update(windows: states, frame: nil, systemOutputActive: systemOutputActive())
            if retained.state == .inactive { return retained }
            let active = windows.filter { $0.isActive || $0.isOnScreen }
            let target: SCWindow?
            if let id = tracker.confirmedWindowID, let current = active.first(where: { $0.windowID == id }) {
                target = current
            } else { target = active.count == 1 ? active.first : nil }
            guard let target else { return retained }
            guard valid(epoch, isEnabled), CGPreflightScreenCaptureAccess() else { return .init(state: .disabled) }
            let configuration = SCStreamConfiguration()
            configuration.width = min(2_048, Int(target.frame.width * 2))
            configuration.height = min(2_048, Int(target.frame.height * 2))
            configuration.showsCursor = false
            configuration.capturesAudio = false
            let filter = SCContentFilter(desktopIndependentWindow: target)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            guard valid(epoch, isEnabled), CGPreflightScreenCaptureAccess() else { return .init(state: .disabled) }
            let id = target.windowID
            let frame = try await Task.detached(priority: .utility) {
                try Self.recognize(image, windowID: id)
            }.value
            guard valid(epoch, isEnabled), !app.isTerminated else { return .init(state: .disabled) }
            // A closed FaceTime window can remain in SCK's cached list. Fresh
            // active/on-screen state is required before accepting a start frame.
            let latest = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard valid(epoch, isEnabled), !app.isTerminated else { return .init(state: .disabled) }
            return tracker.update(windows: faceTimeWindows(latest, process: app.processIdentifier).map(windowState),
                frame: frame, systemOutputActive: systemOutputActive())
        } catch {
            return .init(state: valid(epoch, isEnabled) ? .unavailable : .disabled)
        }
    }

    private func valid(_ epoch: Int, _ isEnabled: @MainActor () -> Bool) -> Bool {
        epoch == generation && isEnabled() && !Task.isCancelled
    }

    private func faceTimeWindows(_ content: SCShareableContent, process: pid_t) -> [SCWindow] {
        content.windows.filter {
            $0.owningApplication?.bundleIdentifier == "com.apple.FaceTime" && $0.owningApplication?.processID == process &&
                $0.windowLayer == 0 && $0.frame.width >= 300 && $0.frame.height >= 200
        }
    }

    private func windowState(_ window: SCWindow) -> FaceTimeWindowState {
        FaceTimeWindowState(id: window.windowID, active: window.isActive, onScreen: window.isOnScreen)
    }

    private func systemOutputActive() -> Bool {
        guard let audio = try? NativeCallAudioActivity.activeApplications() else { return false }
        return audio.output.contains(.faceTime) || audio.unattributedSystemOutput
    }

    nonisolated private static func recognize(_ image: CGImage, windowID: UInt32) throws -> FaceTimeFrameEvidence {
        let join = VNRecognizeTextRequest()
        let waiting = VNRecognizeTextRequest()
        for request in [join, waiting] {
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false
        }
        // Real FaceTime controls were measured at bottom-right for Join and
        // top-left for Waiting for Others. Participant video is outside these ROIs.
        join.regionOfInterest = CGRect(x: 0.8, y: 0, width: 0.2, height: 0.18)
        waiting.regionOfInterest = CGRect(x: 0, y: 0.85, width: 0.6, height: 0.15)
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([join, waiting])
        func recognized(_ request: VNRecognizeTextRequest, text: String) -> Bool {
            (request.results ?? []).contains {
                $0.topCandidates(1).first?.string.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") == text
            }
        }
        return FaceTimeFrameEvidence(windowID: windowID,
            joinVisible: recognized(join, text: "join"),
            waitingForOthersVisible: (waiting.results ?? []).contains {
                $0.topCandidates(1).first.map { FaceTimeControlText.isWaitingForOthers($0.string) } == true
            })
    }
}
