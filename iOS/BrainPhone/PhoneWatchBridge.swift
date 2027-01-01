import BrainCore
import BrainMobileCore
import Foundation
import WatchConnectivity
import UIKit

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

    // Only text updates from Watch are accepted. Do not stage legacy audio transfers.

}

// WCSession supplies a non-Sendable completion. Transfer it exactly once to the main actor.
private struct WatchReply: @unchecked Sendable {
    let handler: (Data) -> Void
    func send(_ data: Data) { handler(data) }
}

extension PhoneWatchBridge {
    private static let writer = DispatchQueue(label: "Brain.WatchMarkdown")

    // Let a provider finish after a background WCSession wake. Expiry leaves
    // the durable queue intact for the next delivery or foreground launch.
    @MainActor private final class DeliveryTime {
        private var task = UIBackgroundTaskIdentifier.invalid
        init() {
            task = UIApplication.shared.beginBackgroundTask(withName: "Save Watch text") { [weak self] in
                self?.finish()
            }
        }
        func finish() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }

    private func write(_ part: DictationPart, reply: WatchReply? = nil) {
        Task { @MainActor in
            guard let destination = try? RecordingDestinations.inboxFolder() else {
                reply?.send(Data())
                return
            }
            let background = DriveTranscriptCopies.enabled ? DeliveryTime() : nil
            Self.writer.async {
                var staged = false
                defer {
                    Task { @MainActor [staged] in
                        if staged { await DriveTranscriptCopies.shared.retry() }
                        background?.finish()
                    }
                }
                do {
                    let scoped = destination.scope?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { destination.scope?.stopAccessingSecurityScopedResource() } }
                    try part.write(in: destination.folder)
                    let copies = DriveTranscriptCopies.shared
                    if try copies.stageWatch(id: part.id, started: part.created, index: part.index, text: part.text,
                                             final: part.final, from: part.phraseStart, to: part.phraseEnd) {
                        staged = true
                    } else if part.final, DriveTranscriptCopies.enabled, let text = try? part.completedText(in: destination.folder) {
                        Task { await DriveTranscriptCopies.shared.enqueue(id: part.id, started: part.created, source: "Apple Watch", text: text) }
                    }
                    if let reply { reply.send(Data([1])) }
                    else { WCSession.default.transferUserInfo(["written": part.key]) }
                } catch { reply?.send(Data()) }
            }
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if let bytes = userInfo["sessionReport"] as? Data, bytes.count < 4096,
           let item = try? JSONDecoder().decode(SessionReport.self,from:bytes),
           userInfo["reportID"] as? String == item.id.uuidString {
            do {
                try SessionArchive().save(item)
                session.transferUserInfo(["reportSaved":item.id.uuidString])
                NotificationCenter.default.post(name:Notification.Name("BrainSessionSaved"),object:nil)
            } catch { return } // No acknowledgement. Watch will retry.
            return
        }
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
                    guard try Data(contentsOf: file) == content else { reply.send(Data()); return }
                    Task { await DriveTranscriptCopies.shared.enqueue(id: note.id, started: note.created, source: "Apple Watch", text: note.text) }
                    reply.send(Data([1]))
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
