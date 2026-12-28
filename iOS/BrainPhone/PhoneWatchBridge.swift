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
    private static let writer = DispatchQueue(label: "Brain.WatchMarkdown")

    private func write(_ part: DictationPart, reply: WatchReply? = nil) {
        Task { @MainActor in
            guard let destination = try? RecordingDestinations.inboxFolder() else {
                reply?.send(Data())
                return
            }
            Self.writer.async {
                do {
                    let scoped = destination.scope?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { destination.scope?.stopAccessingSecurityScopedResource() } }
                    try part.write(in: destination.folder)
                    if let reply { reply.send(Data([1])) }
                    else { WCSession.default.transferUserInfo(["written": part.key]) }
                } catch { reply?.send(Data()) }
            }
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let bytes = userInfo["dictation"] as? Data,
              let part = try? JSONDecoder().decode(DictationPart.self, from: bytes) else { return }
        write(part)
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                 replyHandler: @escaping (Data) -> Void) {
        let reply = WatchReply(handler: replyHandler)
        if let part = try? JSONDecoder().decode(DictationPart.self, from: messageData) {
            write(part, reply: reply)
            return
        }
        Task { @MainActor in
            do {
                if let note = try? JSONDecoder().decode(WatchTextNote.self, from: messageData) {
                    guard !note.text.isEmpty, note.created.timeIntervalSince1970.isFinite else { reply.send(Data()); return }
                    let destination = try RecordingDestinations.inboxFolder()
                    let scoped = destination.scope?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { destination.scope?.stopAccessingSecurityScopedResource() } }
                    let stamp = DateFormatter()
                    stamp.locale = Locale(identifier: "en_US_POSIX")
                    stamp.timeZone = TimeZone(secondsFromGMT: 0)
                    stamp.dateFormat = "yyyy-MM-dd HHmm"
                    let filename = "\(stamp.string(from: note.created)) Watch note \(note.id.uuidString.lowercased()).md"
                    let file = destination.folder.appendingPathComponent(filename)
                    let content = Data(("# Watch note\n\n" + note.text + "\n\n*Telegram TinyASR · Apple Watch · Text only*\n").utf8)
                    if !FileManager.default.fileExists(atPath: file.path) {
                        try content.write(to: file, options: .withoutOverwriting)
                    }
                    reply.send(try Data(contentsOf: file) == content ? Data([1]) : Data())
                    return
                }
                let request = try JSONDecoder().decode(NoteRequest.self, from: messageData)
                let page = try await InboxController().watchPage(request)
                reply.send(try JSONEncoder().encode(page))
            } catch {
                reply.send(Data())
            }
        }
    }
}
