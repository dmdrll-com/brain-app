import Foundation
import CryptoKit
import BrainCore

/// Each sealed segment is immutable. A retry always carries the same key and content.
public struct DictationPart: Codable, Sendable, Equatable {
    public let id: UUID
    public let created: Date
    public let index: Int
    public let text: String
    public let final: Bool
    public let phraseStart: Date?
    public let phraseEnd: Date?
    // Only set on direct Watch delivery. Never infer a missing prefix from
    // out-of-order WCSession background deliveries or an older Watch build.
    fileprivate var firstOutstanding: Bool?
    public var verified: WatchDriveProof?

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

    var recoveryFilename: String { "Recovered " + filename }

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
        try write(in: folder, recovering: false)
    }

    private static func checksum(_ content: String) -> String {
        Data(SHA256.hash(data: Data(content.utf8))).base64EncodedString()
    }

    private func write(in folder: URL, recovering: Bool) throws {
        guard index >= 0, created.timeIntervalSince1970.isFinite, text.utf8.count < 48000,
              final || !text.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var failure: Error?
        var coordination: NSError?
        let target = folder.appendingPathComponent(recovering ? recoveryFilename : filename)
        NSFileCoordinator().coordinate(writingItemAt: target, options: [],
                                        error: &coordination) { url in
            do {
                let prefix = (recovering ? "<!-- Brain recovered " : "<!-- Brain ") + id.uuidString + " "
                let exists = FileManager.default.fileExists(atPath: url.path)
                let recoveryHeader = "# Recovered Watch note\n\nEarlier text was missing from this Inbox. First available part: "
                var body = recovering ? recoveryHeader + String(index + 1) : "# Watch note\n"
                if exists {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    let old = try String(contentsOf: url, encoding: .utf8)
                    guard let start = old.range(of: prefix, options: .backwards),
                          let end = old[start.upperBound...].range(of: " -->"),
                          let last = Int(old[start.upperBound..<end.lowerBound].prefix(while: { $0 != " " })) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let receipt = old[start.upperBound..<end.lowerBound]
                    if recovering {
                        let digest = Self.checksum(String(old[..<start.upperBound]) + String(last))
                        guard receipt == "\(last) \(digest)",
                              old.hasPrefix(recoveryHeader),
                              let first = Int(old.dropFirst(recoveryHeader.count).prefix(while: \.isNumber)),
                              first > 0, first <= index + 1,
                              old[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                    } else if receipt != String(last) { throw CocoaError(.fileReadCorruptFile) }
                    if last >= index { return }
                    guard last == index - 1 else { throw CocoaError(.fileWriteUnknown) }
                    body = String(old[..<start.lowerBound]) + String(old[end.upperBound...])
                } else if index != 0 && !recovering { throw CocoaError(.fileNoSuchFile) }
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
                body += "\n\n" + prefix + String(index)
                if recovering { body += " " + Self.checksum(body) }
                body += " -->\n"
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

    /// The unverified copy survives a crash or a lost upload response. Do not
    /// release the next remote write until this receipt is durably attached.
    public func confirm(_ original: DictationPart, proof: WatchDriveProof) throws {
        let file = root.appendingPathComponent(original.key + ".part")
        var saved = try JSONDecoder().decode(DictationPart.self, from: Data(contentsOf: file))
        guard saved == original else { throw CocoaError(.fileReadCorruptFile) }
        saved.verified = proof
        try JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }

    public func markAlerted(_ part: DictationPart, pending: WatchDriveProof, accepted: WatchDriveProof) throws {
        guard !pending.alerted, accepted.confirmsAlert(for: pending) else { throw CocoaError(.fileReadCorruptFile) }
        var expected = part
        expected.verified = pending
        try confirm(expected, proof: accepted)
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

    public func directPayload(for file: URL, pending files: [URL]) throws -> Data {
        let original = try Data(contentsOf: file)
        var part = try JSONDecoder().decode(DictationPart.self, from: original)
        guard file.deletingPathExtension().lastPathComponent == part.key else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard part.index > 0,
              files.first(where: { $0.lastPathComponent.hasPrefix(part.id.uuidString + "-") }) == file
        else { return original }
        part.firstOutstanding = true
        return try JSONEncoder().encode(part)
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
        // The phone has staged this part. Let newer phrases through while
        // retaining the original until the authorized destinations confirm.
        let staged = receipt == .inboxPending || receipt == .drivePending
        let blocked = staged ? key : String(key.prefix(36))
        retryAt[blocked] = now.advanced(by: .seconds(receipt == .drivePending ? 15 : 60))
    }

    /// A missed WC reply does not mean the phone rejected the session.
    /// Keep this file for replay and let newer phrases use the direct path.
    public mutating func deferTransport(for key: String, seconds: Int, now: ContinuousClock.Instant = .now) {
        retryAt[key] = now.advanced(by: .seconds(max(1, seconds)))
    }

    public mutating func retryNow() { retryAt.removeAll() }

    public mutating func next(in files: [URL], prioritizing session: UUID? = nil, now: ContinuousClock.Instant = .now) -> URL? {
        retryAt = retryAt.filter { $0.value > now }
        func eligible(_ file: URL) -> Bool {
            let key = file.deletingPathExtension().lastPathComponent
            return retryAt[String(key.prefix(36))] == nil && retryAt[key] == nil
        }
        if let session, let current = files.first(where: {
            $0.lastPathComponent.hasPrefix(session.uuidString + "-") && eligible($0)
        }) { return current }
        return files.first(where: eligible)
    }
}

/// Only 'saved' acknowledges a part. Older watches keep any other reply pending.
public enum DictationReceipt: UInt8, Sendable {
    case saved = 1, folderUnavailable, previousPartMissing, noteChanged, storageFull, driveQueue, saveFailed, inboxPending, drivePending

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
        case .drivePending: "Saved on iPhone. Waiting for Google Drive."
        }
    }
}

#if os(iOS) || os(macOS)
extension DictationPart {
    /// The verified Drive queue is local to this device. It must be ready to
    /// drain even when an earlier Inbox write is blocked inside a file provider.
    public struct PhoneDelivery: Sendable {
        fileprivate let part: DictationPart
        fileprivate let copies: DriveTranscriptCopies
        public let staged: Bool

        public func write(in inbox: URL?, direct: Bool) -> (receipt: DictationReceipt, staged: Bool) {
            part.writeOnPhone(in: inbox, copies: copies, direct: direct, early: staged)
        }
    }

    public func prepareForPhone(copies: DriveTranscriptCopies) -> PhoneDelivery {
        let staged = (try? copies.stageWatch(id: id, started: created, index: index, text: text, final: final,
                                             from: phraseStart, to: phraseEnd, requireVerifiedDrive: true, verified: verified)) == true
        return PhoneDelivery(part: self, copies: copies, staged: staged)
    }

    public func saveOnPhone(in inbox: URL?, copies: DriveTranscriptCopies, direct: Bool = false, onStaged: (() -> Void)? = nil) -> (receipt: DictationReceipt, staged: Bool) {
        let delivery = prepareForPhone(copies: copies)
        if delivery.staged { onStaged?() }
        return delivery.write(in: inbox, direct: direct)
    }

    private func writeOnPhone(in inbox: URL?, copies: DriveTranscriptCopies, direct: Bool, early: Bool) -> (receipt: DictationReceipt, staged: Bool) {
        let local: DictationReceipt
        if let inbox {
            do {
                if direct && firstOutstanding == true && index > 0 && index < 1_000_000_000_000 {
                    // Watch already received acknowledgements for all earlier parts.
                    // Never replace the missing original with a truncated transcript.
                    let recovery = inbox.appendingPathComponent(recoveryFilename)
                    if FileManager.default.fileExists(atPath: recovery.path) {
                        try write(in: inbox, recovering: true)
                    } else {
                        do { try write(in: inbox) }
                        catch let error as CocoaError where error.code == .fileNoSuchFile {
                            try write(in: inbox, recovering: true)
                        }
                    }
                } else {
                    try write(in: inbox)
                }
                local = .saved
            } catch { local = .failure(error) }
        } else {
            local = .folderUnavailable
        }
        if early { return (local == .saved ? .saved : .inboxPending, true) }
        do {
            let staged = try copies.stageWatch(id: id, started: created, index: index, text: text,
                                               final: final, from: phraseStart, to: phraseEnd,
                                               requireVerifiedDrive: local != .saved, verified: verified)
            return (staged && local != .saved ? .inboxPending : local, staged)
        } catch {
            return (local == .saved ? .driveQueue : local, false)
        }
    }
}
#endif
