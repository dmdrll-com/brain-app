import BrainMobileCore
import Foundation
import WatchConnectivity

final class PhoneWatchBridge: NSObject, WCSessionDelegate, @unchecked Sendable {
    var onAudioRecording: (@Sendable (RecordingManifest, URL) -> Void)?

    private let incoming = RecordingArchive(root:
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Brain/WatchIncoming", isDirectory: true)
    )

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func resumeAudioImports() {
        for record in incoming.recordings() {
            onAudioRecording?(record, incoming.audio(for: record.id))
        }
    }

    func finishAudioImport(_ id: UUID) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        acknowledge(id)
        // The archive owns the audio after import. Remove only the inbox journal.
        try? FileManager.default.removeItem(at: incoming.directory(for: id).appendingPathComponent("manifest.json"))
    }

    func publishGlance(_ snapshot: BrainGlanceSnapshot) {
        guard WCSession.isSupported(), let data = try? JSONEncoder().encode(snapshot) else { return }
        try? WCSession.default.updateApplicationContext(["glance": data])
    }

    func acknowledge(_ eventID: UUID) {
        guard WCSession.isSupported() else { return }
        WCSession.default.transferUserInfo(["ack": eventID.uuidString.lowercased()])
    }

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if activationState == .activated { resumeAudioImports() }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let data = file.metadata?["recording"] as? Data,
              let record = try? JSONDecoder().decode(RecordingManifest.self, from: data),
              record.duration.isFinite, record.duration >= 0 else { return }
        let archived = RecordingArchive(root: incoming.root.deletingLastPathComponent()
            .appendingPathComponent("Recordings", isDirectory: true))
        do {
            if (try? archived.load(record.id)) == nil ||
                !FileManager.default.fileExists(atPath: archived.audio(for: record.id).path) {
                try incoming.stageWatchRecording(record, copyingAudioFrom: file.fileURL)
            }
            onAudioRecording?(record, incoming.audio(for: record.id))
        } catch { /* No ack: the Watch retains its original and can retry. */ }
    }

}

// WCSession supplies a non-Sendable completion. Transfer it exactly once to the main actor.
private struct WatchReply: @unchecked Sendable {
    let handler: (Data) -> Void
    func send(_ data: Data) { handler(data) }
}

extension PhoneWatchBridge {
    func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                 replyHandler: @escaping (Data) -> Void) {
        let reply = WatchReply(handler: replyHandler)
        Task { @MainActor in
            do {
                let request = try JSONDecoder().decode(NoteRequest.self, from: messageData)
                let page = try await InboxController().watchPage(request)
                reply.send(try JSONEncoder().encode(page))
            } catch {
                reply.send(Data())
            }
        }
    }
}
