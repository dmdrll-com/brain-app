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
        if state == .activated { Task { @MainActor in LiveNote.shared.flush(); self.sendReports() } }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable { Task { @MainActor in LiveNote.shared.flush(); self.sendReports() } }
    }

    @MainActor func sendReports() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let outstanding = Set(session.outstandingUserInfoTransfers.compactMap { $0.userInfo["reportID"] as? String })
        for report in SessionArchive().reports(pendingOnly:true).prefix(12) {
            guard !outstanding.contains(report.id.uuidString),
                  let bytes = try? JSONEncoder().encode(report) else { continue }
            session.transferUserInfo(["reportID":report.id.uuidString, "sessionReport":bytes])
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if let key = userInfo["reportSaved"] as? String, let id = UUID(uuidString:key) {
            Task { @MainActor in
                try? SessionArchive().acknowledge(id)
                self.sendReports()
            }
            return
        }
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
