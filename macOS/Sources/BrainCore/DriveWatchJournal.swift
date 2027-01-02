#if os(iOS) || os(macOS) || os(watchOS)
import CryptoKit
import Foundation

/// The phone spools only sealed Watch parts. A pending part can be replayed after
/// termination without copying any subsequently edited Markdown from the Inbox.
struct DriveWatchPhrase: Codable, Sendable {
    let id: UUID
    let started: Date
    let index: Int
    let text: String
    let final: Bool
    let from: Date?
    let to: Date?
    var verified: WatchDriveProof? = nil

    var pendingName: String {
        id.uuidString + String(format: "-%012lld.watch", Int64(index))
    }

    var filename: String {
        let stamp = started.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return "Brain \(stamp) \(id.uuidString.lowercased()).txt"
    }

    var line: Data {
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let start = (from ?? started).formatted(format)
        let interval = to.map { start + " – " + $0.formatted(format) } ?? start
        let body = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let label = final ? " END" : ""
        return Data("[\(id.uuidString.lowercased()) #\(index + 1)\(label)] [\(interval)] \(body)\n".utf8)
    }
}

/// One local receipt per destination, no transcript text. Append in place so a
/// file provider can keep the same file identity throughout a long session.
private struct DriveWatchReceipt: Codable {
    var offset: UInt64 = 0
    var tailHash = Data()
    var next: [String: Int] = [:]
    var finished: Set<String> = []

    static func load(_ url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    private func tail(_ handle: FileHandle) throws -> Data {
        let count = Int(min(offset, 4096))
        try handle.seek(toOffset: offset - UInt64(count))
        guard count > 0 else { return Data() }
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
            throw CocoaError(.fileReadUnknown)
        }
        return Data(SHA256.hash(data: bytes))
    }

    mutating func append(_ part: DriveWatchPhrase, to target: URL, receipt: URL, create: Bool) throws {
        let key = part.id.uuidString
        let expected = next[key, default: 0]
        if part.index < expected { return }
        guard part.index == expected, !finished.contains(key) else { throw CocoaError(.fileWriteUnknown) }

        if create && offset == 0 && !FileManager.default.fileExists(atPath: target.path) {
            try Data().write(to: target, options: .withoutOverwriting)
        }
        let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }

        let line = part.line
        let handle = try FileHandle(forUpdating: target)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        if !create && offset == 0 && size >= DriveWatchJournal.header.count {
            try handle.seek(toOffset: 0)
            if try handle.read(upToCount: DriveWatchJournal.header.count) == DriveWatchJournal.header {
                offset = UInt64(DriveWatchJournal.header.count)
                tailHash = try tail(handle)
            }
        }
        guard size >= offset, size - offset <= line.count, try tail(handle) == tailHash else {
            throw CocoaError(.fileWriteFileExists)
        }
        // A crash can leave the line partially or fully written but unacknowledged.
        // Never truncate or replace unexpected edits by the owner.
        let written = Int(size - offset)
        if written > 0 {
            try handle.seek(toOffset: offset)
            guard try handle.read(upToCount: written) == line.prefix(written) else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        if written < line.count {
            try handle.seek(toOffset: size)
            try handle.write(contentsOf: line.dropFirst(written))
        }
        try handle.synchronize()
        offset += UInt64(line.count)
        tailHash = try tail(handle)
        try handle.close()
        next[key] = expected + 1
        if part.final { finished.insert(key) }
        try JSONEncoder().encode(self).write(to: receipt, options: .atomic)
    }
}

public struct DriveWatchUpdate: Sendable {
    public let id: UUID
    public let started: Date
    public let number: Int
    public let final: Bool
}

enum DriveWatchJournal {
    static let header = Data("Brain Watch\n".utf8)

    static func deliver(_ file: URL, to destination: URL, singleFile: Bool, privateSpool: Bool = false) throws -> DriveWatchUpdate {
        let part = try JSONDecoder().decode(DriveWatchPhrase.self, from: Data(contentsOf: file))
        guard part.pendingName == file.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
        let output = singleFile ? destination : destination.appending(path: part.filename)
        let name = singleFile ? "journal" : part.id.uuidString
        let receipt = file.deletingLastPathComponent().appending(path: name + ".receipt")
        var state = try DriveWatchReceipt.load(receipt)
        if privateSpool && !singleFile {
            // App-private staging has a single actor writer. File-provider
            // coordination is needed only for a user-selected destination.
            try state.append(part, to: output, receipt: receipt, create: true)
        } else {
            var error: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: output, options: .forMerging, error: &error) { target in
                result = Result { try state.append(part, to: target, receipt: receipt, create: !singleFile) }
            }
            if let error { throw error }
            guard let result else { throw CocoaError(.fileWriteUnknown) }
            try result.get()
        }
        return DriveWatchUpdate(id: part.id, started: part.started, number: part.index + 1, final: part.final)
    }
}
#endif
