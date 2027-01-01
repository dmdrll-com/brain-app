import Foundation
#if os(iOS) || os(macOS)
import BrainCore
#endif

/// Each sealed segment is immutable. A retry always carries the same key and content.
public struct DictationPart: Codable, Sendable, Equatable {
    public let id: UUID
    public let created: Date
    public let index: Int
    public let text: String
    public let final: Bool
    public let phraseStart: Date?
    public let phraseEnd: Date?

    public init(id: UUID, created: Date, index: Int, text: String, final: Bool, phraseStart: Date? = nil, phraseEnd: Date? = nil) {
        self.id = id
        self.created = created
        self.index = index
        self.text = text
        self.final = final
        self.phraseStart = phraseStart
        self.phraseEnd = phraseEnd
    }

    public var key: String { id.uuidString + "-" + String(format: "%012lld", Int64(index)) }

    public var filename: String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(secondsFromGMT: 0)
        stamp.dateFormat = "yyyy-MM-dd HHmm"
        return "\(stamp.string(from: created)) Watch note \(id.uuidString.lowercased()).md"
    }

    /// Export only the completed session body, without the delivery receipt.
    public func completedText(in folder: URL) throws -> String? {
        guard final else { return nil }
        let url = folder.appendingPathComponent(filename)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let text = try String(contentsOf: url, encoding: .utf8)
        let head = "# Watch note\n"
        let tail = "\n\n*Telegram TinyASR · Apple Watch · Text only*\n\n<!-- Brain \(id.uuidString) \(index) -->\n"
        guard text.hasPrefix(head), text.hasSuffix(tail) else { return nil }
        return String(text.dropFirst(head.count).dropLast(tail.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Store the receipt inside the same atomic write as the prose. Reject gaps,
    /// a moved file or missing metadata instead of silently starting a second note.
    public func write(in folder: URL) throws {
        guard index >= 0, created.timeIntervalSince1970.isFinite, text.utf8.count < 48000,
              final || !text.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var failure: Error?
        var coordination: NSError?
        NSFileCoordinator().coordinate(writingItemAt: folder.appendingPathComponent(filename), options: [],
                                        error: &coordination) { url in
            do {
                let prefix = "<!-- Brain " + id.uuidString + " "
                let exists = FileManager.default.fileExists(atPath: url.path)
                var body = "# Watch note\n"
                if exists {
                    let old = try String(contentsOf: url, encoding: .utf8)
                    guard let start = old.range(of: prefix, options: .backwards),
                          let end = old[start.upperBound...].range(of: " -->"),
                          let last = Int(old[start.upperBound..<end.lowerBound]) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if last >= index { return }
                    guard last == index - 1 else { throw CocoaError(.fileWriteUnknown) }
                    body = String(old[..<start.lowerBound]) + String(old[end.upperBound...])
                } else if index != 0 { throw CocoaError(.fileNoSuchFile) }
                while body.last == "\n" { body.removeLast() }
                if !text.isEmpty {
                    body += "\n\n"
                    if let start = phraseStart, let end = phraseEnd, end >= start {
                        let clock = DateFormatter()
                        clock.locale = Locale(identifier:"en_US_POSIX")
                        clock.timeZone = TimeZone(secondsFromGMT:0)
                        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
                        body += "[\(clock.string(from:start)) – \(clock.string(from:end)) UTC] "
                    }
                    body += text
                }
                if final { body += "\n\n*Telegram TinyASR · Apple Watch · Text only*" }
                body += "\n\n" + prefix + String(index) + " -->\n"
                try Data(body.utf8).write(to: url, options: exists ? .atomic : .withoutOverwriting)
            #if BRAIN_SYNC_LAB
                LabPublication.emit(id, created, "watch", body, part: index)
            #endif
            } catch { failure = error }
        }
        if let error = coordination { throw error }
        if let failure { throw failure }
    }
}

/// Single writer on Watch. Only a phone receipt can remove a sealed fragment.
public struct DictationQueue: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    private var draft: URL { root.appendingPathComponent("draft.json") }

    public func save(_ part: DictationPart, sealed: Bool) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(part)
        if !sealed { try data.write(to: draft, options: .atomic); return }
        let file = root.appendingPathComponent(part.key + ".part")
        if !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
        }
        if FileManager.default.fileExists(atPath: draft.path) { try FileManager.default.removeItem(at: draft) }
    }

    public func recover() throws {
        guard FileManager.default.fileExists(atPath: draft.path) else { return }
        let part = try JSONDecoder().decode(DictationPart.self, from: Data(contentsOf: draft))
        try save(DictationPart(id: part.id, created: part.created, index: part.index, text: part.text, final: true, phraseStart: part.phraseStart, phraseEnd: part.phraseEnd), sealed: true)
    }

    public func pending() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "part" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func acknowledge(_ key: String) throws {
        guard let file = try pending().first(where: { $0.deletingPathExtension().lastPathComponent == key }) else { return }
        try FileManager.default.removeItem(at: file)
    }
}

/// A negative phone reply must not block another recording. Keep every
/// unacknowledged part on disk, including later parts of the rejected session.
public struct DictationDelivery: Sendable {
    private var retryAt: [String: ContinuousClock.Instant] = [:]

    public init() {}

    public mutating func deferRetry(for key: String, receipt: DictationReceipt, now: ContinuousClock.Instant = .now) {
        // The phone already has this part in its durable Drive queue. Let the
        // next phrase through, but retain the original until Markdown succeeds.
        let blocked = receipt == .inboxPending ? key : String(key.prefix(36))
        retryAt[blocked] = now.advanced(by: .seconds(60))
    }

    public mutating func retryNow() { retryAt.removeAll() }

    public mutating func next(in files: [URL], now: ContinuousClock.Instant = .now) -> URL? {
        retryAt = retryAt.filter { $0.value > now }
        return files.first {
            let key = $0.deletingPathExtension().lastPathComponent
            return retryAt[String(key.prefix(36))] == nil && retryAt[key] == nil
        }
    }
}

/// Only 'saved' acknowledges a part. Older watches keep any other reply pending.
public enum DictationReceipt: UInt8, Sendable {
    case saved = 1, folderUnavailable, previousPartMissing, noteChanged, storageFull, driveQueue, saveFailed, inboxPending

    public var data: Data { Data([rawValue]) }

    public static func failure(_ error: Error) -> Self {
        let error = error as NSError
        guard error.domain == NSCocoaErrorDomain else { return .saveFailed }
        switch CocoaError.Code(rawValue: error.code) {
        case .fileNoSuchFile, .fileReadNoSuchFile: return .previousPartMissing
        case .fileReadCorruptFile, .fileWriteFileExists: return .noteChanged
        case .fileReadNoPermission, .fileWriteNoPermission: return .folderUnavailable
        case .fileWriteOutOfSpace: return .storageFull
        default: return .saveFailed
        }
    }

    public var message: String {
        switch self {
        case .saved: "Saved to Inbox"
        case .folderUnavailable: "Check Inbox access on iPhone"
        case .previousPartMissing: "Earlier Watch text missing in Inbox. Check the original folder on iPhone."
        case .noteChanged: "Watch note changed. Check the original note on iPhone."
        case .storageFull: "Free up storage on iPhone"
        case .driveQueue: "Inbox saved. Check Drive copies on iPhone."
        case .saveFailed: "iPhone could not save a part. Text kept on Watch."
        case .inboxPending: "Queued for Drive. Inbox copy pending on iPhone."
        }
    }
}

#if os(iOS) || os(macOS)
extension DictationPart {
    /// Called on the serial phone writer, with the selected folder's scope active.
    /// Only the original Watch text can enter a previously authorized Drive queue.
    public func saveOnPhone(in inbox: URL?, copies: DriveTranscriptCopies) -> (receipt: DictationReceipt, staged: Bool) {
        let local: DictationReceipt
        if let inbox {
            do {
                try write(in: inbox)
                local = .saved
            } catch { local = .failure(error) }
        } else {
            local = .folderUnavailable
        }
        do {
            let staged = try copies.stageWatch(id: id, started: created, index: index, text: text,
                                               final: final, from: phraseStart, to: phraseEnd,
                                               requireVerifiedDrive: local != .saved)
            return (staged && local != .saved ? .inboxPending : local, staged)
        } catch {
            return (local == .saved ? .driveQueue : local, false)
        }
    }
}
#endif
