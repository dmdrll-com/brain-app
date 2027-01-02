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
    private var prefix: WatchDrivePrefix
    private var expires = Date.distantPast
    private var file: String?
    private var pending: Task<Void, Never>?
    private var cancelled = false
    private var grantTask: Task<WatchDriveGrant?, Never>?

    init(session: UUID, started: Date) {
        self.session = session
        self.started = started
        prefix = WatchDrivePrefix(session: session, started: started)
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
    private var nextAttempt = Date.distantPast
    private func writer(until deadline: ContinuousClock.Instant) async throws -> WatchDriveStream {
        guard !cancelled else { throw CancellationError() }
        if grantTask == nil, WCSession.default.isReachable {
            if stream == nil, nextAttempt <= Date() {
                grantTask = Self.request(prefix.request(file: file))
            } else if stream != nil, let file, expires.timeIntervalSinceNow < 480, nextRenewal <= Date() {
                nextRenewal = Date().addingTimeInterval(30)
                grantTask = Self.request(WatchDriveRequest(session: session, started: started, renewing: file))
            }
        }
        if let request = grantTask {
            grantTask = nil
            // A renewal timeout must not displace a still usable writer.
            let timeout = stream == nil ? deadline : min(deadline, .now + .seconds(1))
            let result = try? await WatchDeliveryBudget.run(until: timeout) {
                await withTaskCancellationHandler { await request.value } onCancel: { request.cancel() }
            }
            request.cancel()
            guard !cancelled else { throw CancellationError() }
            if let grant = result {
                if let stream { try await stream.renew(grant) }
                else {
                    let fresh = WatchDriveStream(grant)
                    if prefix.count > 0 { try await fresh.resume(prefix) }
                    stream = fresh
                }
                file = grant.file
                expires = grant.expires
            } else if stream == nil {
                nextAttempt = Date().addingTimeInterval(3)
            }
        }
        guard !cancelled, let stream else { throw CancellationError() }
        return stream
    }

    func submit(_ part: DictationPart, queue: DictationQueue,
                release: @escaping @MainActor (WatchDriveProof?, WatchDeliveryStats.Fallback?) -> Void) {
        let previous = pending
        let deadline = ContinuousClock.now + .seconds(WCSession.default.isReachable ? 5 : 8)
        pending = Task {
            await previous?.value
            guard !cancelled, part.id == session, part.created == started, prefix.count == part.index else {
                release(nil, .inactive)
                return
            }
            var phase = WatchDeliveryStats.Fallback.grant
            do {
                let client = try await writer(until: deadline)
                phase = .drive
                let commit = try await WatchDeliveryBudget.run(until: deadline) {
                    try await client.write(index: part.index, text: part.text, final: part.final,
                                           from: part.phraseStart, to: part.phraseEnd)
                }
                guard !cancelled else { throw CancellationError() }
                phase = .storage
                try queue.confirm(part, proof: commit.proof)
                // The durable proof lets the phone retry the same event if the
                // app exits now. Do not hold up the next Drive write on MCP.
                Task { @MainActor in
                    guard !self.cancelled else { release(commit.proof, nil); return }
                    let proof = await commit.notifying(until: .now + .seconds(2))
                    if proof.alerted { try? queue.markAlerted(part, pending: commit.proof, accepted: proof) }
                    release(proof, nil)
                }
            } catch {
                if let stream { await stream.cancel() }
                stream = nil
                if phase == .drive && (error as? URLError)?.code == .timedOut { phase = .deadline }
                // Keep the local prefix, but require iPhone to confirm this
                // exact revision before letting Watch take the next write.
                release(nil, phase)
            }
            prefix.record(index: part.index, text: part.text, final: part.final,
                          from: part.phraseStart, to: part.phraseEnd)
        }
    }
}
