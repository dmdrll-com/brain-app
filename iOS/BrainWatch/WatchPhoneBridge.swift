import BrainMobileCore
import Foundation
import WatchConnectivity

final class WatchPhoneBridge: NSObject, WCSessionDelegate, @unchecked Sendable {
    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        if state == .activated { Task { @MainActor in LiveNote.shared.flush() } }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable { Task { @MainActor in LiveNote.shared.flush() } }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if let key = userInfo["written"] as? String {
            Task { @MainActor in LiveNote.shared.received(key) }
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
