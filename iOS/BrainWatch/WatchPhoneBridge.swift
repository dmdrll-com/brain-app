import BrainMobileCore
import Foundation
import WatchConnectivity

final class WatchPhoneBridge: NSObject, WCSessionDelegate, @unchecked Sendable {
    var onAcknowledgement: (@Sendable (UUID) -> Void)?
    var onGlance: (@Sendable (BrainGlanceSnapshot) -> Void)?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func sendAudio(_ recording: RecordingManifest, url: URL) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let data = try? JSONEncoder().encode(recording) else { return }
        if WCSession.default.outstandingFileTransfers.contains(where: {
            guard let data = $0.file.metadata?["recording"] as? Data,
                  let queued = try? JSONDecoder().decode(RecordingManifest.self, from: data) else { return false }
            return queued.id == recording.id
        }) { return }
        WCSession.default.transferFile(url, metadata: ["recording": data])
    }

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in MobileRecordingController.shared.resumePending() }
    }

#if !os(watchOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
#endif

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        receive(userInfo)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }

    private func receive(_ dictionary: [String: Any]) {
        if let raw = dictionary["ack"] as? String, let id = UUID(uuidString: raw) {
            onAcknowledgement?(id)
        }
        if let data = dictionary["glance"] as? Data,
           let snapshot = try? JSONDecoder().decode(BrainGlanceSnapshot.self, from: data) {
            onGlance?(snapshot)
        }
    }
}

extension WatchPhoneBridge {
    static func fetch(_ request: NoteRequest) async throws -> NotePage {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { throw URLError(.notConnectedToInternet) }
        let message = try JSONEncoder().encode(request)
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            session.sendMessageData(message, replyHandler: { continuation.resume(returning: $0) },
                                    errorHandler: { continuation.resume(throwing: $0) })
        }
        return try JSONDecoder().decode(NotePage.self, from: data)
    }
}
