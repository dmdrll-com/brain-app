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
        NotificationCenter.default.addObserver(self, selector: #selector(revokeWatchDrive),
                                               name: DriveTranscriptCopies.watchRevocation, object: nil)
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    @objc private func revokeWatchDrive() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let message = ["driveRevokedAt": Date().timeIntervalSince1970]
        if session.isReachable { session.sendMessage(message, replyHandler: nil, errorHandler: nil) }
        session.transferUserInfo(message)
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
    private static let ingress = DispatchQueue(label: "Brain.WatchDelivery", qos: .userInitiated)
    private static let writer = DispatchQueue(label: "Brain.WatchMarkdown", qos: .utility)
    @MainActor private static var writing = Set<String>()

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

    @MainActor private final class PendingReply {
        private var reply: WatchReply?
        var inboxSaved = false
        init(_ reply: WatchReply?) { self.reply = reply }

        @discardableResult func send(_ receipt: DictationReceipt) -> Bool {
            guard let reply else { return false }
            self.reply = nil
            reply.send(receipt.data)
            return true
        }
    }

    private func write(_ part: DictationPart, reply: WatchReply? = nil) {
        Task { @MainActor in
            let background = DeliveryTime()
            let copies = DriveTranscriptCopies.shared
            let delivery = await withCheckedContinuation { continuation in
                Self.ingress.async {
                    continuation.resume(returning: part.prepareForPhone(copies: copies))
                }
            }
            let upload = delivery.staged ? Task { await copies.retry(prioritizing: part.id) } : nil
            defer {
                Task { @MainActor in
                    await upload?.value
                    background.finish()
                }
            }

            // A direct message and a queued WC transfer can deliver the same key.
            // A pending receipt frees the next phrase but preserves the Watch copy.
            guard Self.writing.insert(part.key).inserted else {
                reply?.send((delivery.staged ? DictationReceipt.inboxPending : .saveFailed).data)
                return
            }
            defer { Self.writing.remove(part.key) }
            let waiting = PendingReply(reply)
            let timeout = Task { @MainActor in
                guard delivery.staged, reply != nil else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                waiting.send(waiting.inboxSaved ? .drivePending : .inboxPending)
            }
            let result = await withCheckedContinuation { continuation in
                Self.writer.async {
                    let destination = try? RecordingDestinations.inboxFolder()
                    let scoped = destination?.scope?.startAccessingSecurityScopedResource() ?? false
                    defer { if scoped { destination?.scope?.stopAccessingSecurityScopedResource() } }
                    let result = delivery.write(in: destination?.folder, direct: reply != nil)
                    if result.receipt == .saved, !result.staged, part.final, DriveTranscriptCopies.enabled,
                       let destination, let text = try? part.completedText(in: destination.folder) {
                        Task { await copies.enqueue(id: part.id, started: part.created, source: "Apple Watch", text: text) }
                    }
                    continuation.resume(returning: result)
                }
            }
            var receipt = result.receipt
            if result.staged && !delivery.staged { await copies.retry(prioritizing: part.id) }
            if receipt == .saved && result.staged {
                waiting.inboxSaved = true
                await upload?.value
                if await copies.awaitingWatchConfirmation(id: part.id, started: part.created, index: part.index) {
                    receipt = .drivePending
                }
            }
            timeout.cancel()
            if !waiting.send(receipt) && receipt == .saved {
                WCSession.default.transferUserInfo(["written": part.key])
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
        if let request = try? JSONDecoder().decode(WatchDriveRequest.self, from: messageData) {
            // Interactive reply only. No access tokens in background transfers,
            // application context, notifications or either device's queue.
            Task { @MainActor in
                let background = DeliveryTime()
                defer { background.finish() }
                let drive = DriveTranscriptCopies.shared
                guard let grant = try? await drive.liveGrant(for: request) else { reply.send(Data()); return }
                let approved = await BrainTrigger.authorizeWatch(grant)
                guard drive.valid(approved) else { reply.send(Data()); return }
                reply.send((try? JSONEncoder().encode(approved)) ?? Data())
            }
            return
        }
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
