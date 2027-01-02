import BrainCore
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

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        if let stamp = message["driveRevokedAt"] as? Double {
            Task { @MainActor in LiveNote.shared.revokeDrive(at: stamp) }
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if let stamp = userInfo["driveRevokedAt"] as? Double {
            Task { @MainActor in LiveNote.shared.revokeDrive(at: stamp) }
            return
        }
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

/// Only the initial handshake and credential renewal require a running phone.
/// The watch can use its own network while WC transfers to iPhone are suspended.
@MainActor final class WatchLiveUpload {
    private let session: UUID
    private let started: Date
    private var stream: WatchDriveStream?
    private var expires = Date.distantPast
    private var file: String?
    private var pending: Task<Void, Never>?
    private var cancelled = false
    private var grantTask: Task<WatchDriveGrant?, Never>?

    init(session: UUID, started: Date) {
        self.session = session
        self.started = started
        grantTask = Self.request(WatchDriveRequest(session: session, started: started))
    }

    private static func request(_ request: WatchDriveRequest) -> Task<WatchDriveGrant?, Never> {
        Task {
            // A cold launch can start the audio engine before WC activation.
            let wc = WCSession.default
            for _ in 0..<15 where wc.activationState != .activated || !wc.isReachable {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
            }
            guard wc.activationState == .activated, wc.isReachable, !Task.isCancelled,
                  let bytes = try? JSONEncoder().encode(request) else { return nil }
            let (replies, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let timeout = Task {
                try? await Task.sleep(for: .seconds(5))
                sink.finish()
            }
            defer { timeout.cancel(); sink.finish() }
            wc.sendMessageData(bytes, replyHandler: { @Sendable data in
                sink.yield(data)
                sink.finish()
            }, errorHandler: { @Sendable _ in sink.finish() })
            for await data in replies {
                guard let grant = try? JSONDecoder().decode(WatchDriveGrant.self, from: data),
                      grant.matches(request) else { return nil }
                return grant
            }
            return nil
        }
    }

    func cancel() {
        cancelled = true
        grantTask?.cancel()
        grantTask = nil
        if let stream { Task { await stream.cancel() } }
        stream = nil
    }

    private var nextRenewal = Date.distantPast
    private func writer() async throws -> WatchDriveStream {
        guard !cancelled else { throw CancellationError() }
        if grantTask == nil, let file, expires.timeIntervalSinceNow < 480,
           nextRenewal <= Date(), WCSession.default.isReachable {
            nextRenewal = Date().addingTimeInterval(30)
            grantTask = Self.request(WatchDriveRequest(session: session, started: started, renewing: file))
        }
        if let request = grantTask {
            let result = await request.value
            grantTask = nil
            guard !cancelled else { throw CancellationError() }
            if let grant = result {
                if let stream { try await stream.renew(grant) }
                else { stream = WatchDriveStream(grant) }
                file = grant.file
                expires = grant.expires
            }
        }
        guard !cancelled, let stream else { throw CancellationError() }
        return stream
    }

    func submit(_ part: DictationPart, queue: DictationQueue, release: @escaping @MainActor (WatchDriveProof?) -> Void) {
        let previous = pending
        pending = Task {
            await previous?.value
            var result: WatchDriveProof?
            defer { release(result) }
            guard !cancelled, part.id == session, part.created == started else { return }
            do {
                let client = try await writer()
                let proof = try await client.append(index: part.index, text: part.text, final: part.final,
                                                    from: part.phraseStart, to: part.phraseEnd)
                try queue.confirm(part, proof: proof)
                result = proof
            } catch {
                // No further writes from Watch once iPhone takes over. If the
                // response was lost, DriveRemote recognizes the identical bytes.
                cancel()
            }
        }
    }
}
