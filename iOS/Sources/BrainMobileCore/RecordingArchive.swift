import Foundation

public enum RecordingKind: String, Codable, CaseIterable, Sendable {
    case note, meeting, shopping
}

public enum RecordingProcessingState: String, Codable, Sendable {
    case recording, pending, transcribing, complete, failed, interrupted
}

/// Audio and transcript are private evidence, separate from the bounded command outbox.
public struct RecordingManifest: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let startedAt: Date
    public var duration: TimeInterval
    public var state: RecordingProcessingState
    public var kind: RecordingKind
    public var transcript: String?
    public var liveDigest: Data?
    public var exported: Bool
    public var exportedToInbox: Bool?
    public var transferred: Bool
    public var lightCommand: RecordedLightCommand?
    public var commandOutcome: RecordedCommandOutcome?
    public var recognitionModel: String?
    public var transcriptionSeconds: TimeInterval?
    public var delayBeforeTranscription: TimeInterval?
    public var homeKitSeconds: TimeInterval?
    public var commandIssue: String?

    public init(id: UUID = UUID(), startedAt: Date = .now) {
        self.id = id; self.startedAt = startedAt; duration = 0
        state = .recording; kind = .note; exported = false; transferred = false
    }

    @discardableResult
    public mutating func recoverAfterTermination() -> Bool {
        var changed = false
        if state == .recording || state == .transcribing {
            state = state == .recording ? .interrupted : .pending
            changed = true
        }
        if commandOutcome == .pending || (state == .complete && lightCommand != nil && commandOutcome == nil) {
            commandOutcome = .needsReview; changed = true
        }
        return changed
    }

    /// Duration is only a conservative filing hint; long speech never executes a command.
    public static func filingKind(text: String, duration: TimeInterval) -> RecordingKind {
        return duration >= 300 ? .meeting : .note
    }
}

public struct RecordingArchive: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    public func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
    public func audio(for id: UUID) -> URL { directory(for: id).appendingPathComponent("audio.caf") }
    public func save(_ manifest: RecordingManifest) throws {
        let folder = directory(for: manifest.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
    }
    /// Keep the received file and its manifest together before handing off to processing.
    public func stageWatchRecording(_ record: RecordingManifest, copyingAudioFrom source: URL) throws {
        let destination = audio(for: record.id)
        let files = FileManager.default
        if !files.fileExists(atPath: destination.path) {
            let folder = directory(for: record.id)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let temporary = folder.appendingPathComponent(UUID().uuidString + ".incoming")
            defer { try? files.removeItem(at: temporary) }
            try files.copyItem(at: source, to: temporary)
            try files.moveItem(at: temporary, to: destination)
        }
        try save(record)
    }

    public func load(_ id: UUID) throws -> RecordingManifest {
        try JSONDecoder().decode(RecordingManifest.self, from: Data(contentsOf: directory(for: id).appendingPathComponent("manifest.json")))
    }
    public func recordings() -> [RecordingManifest] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { url -> RecordingManifest? in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            return try? load(id)
        }.sorted { $0.startedAt > $1.startedAt }
    }
}

public enum RecordedCommandOutcome: String, Codable, Sendable {
    case pending, executed, needsConfiguration, needsReview, failed
}

public struct RecordedLightCommand: Codable, Equatable, Sendable {
    public let room: String
    public let powerOn: Bool
    public var deviceName: String? = nil

    /// A narrow, whole-utterance grammar. Quotes, conversation, negation,
    /// multiple actions, and long recordings never control physical devices.
    public static func parse(_ text: String, duration: TimeInterval) -> Self? {
        guard duration.isFinite, duration >= 0, duration <= 30, text.count <= 150 else { return nil }
        let value = text.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"^(?:пожалуйста|please)[, ]+|[, ]+(?:пожалуйста|please)(?=[.!]?$)"#,
                                  with: "", options: .regularExpression)
        let patterns = [
            "^(включи|выключи) (?:свет|лампу|освещение)(?: (?:в|во) ([\\p{L} -]{1,60}))?[.!]?$",
            "^(включение|выключение) света (?:в|во) ([\\p{L} -]{1,60})[.!]?$",
            "^turn (on|off) (?:the )?(?:light|lights)(?: in ([a-z -]{1,60}))?[.!]?$"
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  let verbRange = Range(match.range(at: 1), in: value) else { continue }
            let room = Range(match.range(at: 2), in: value)
                .map { String(value[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
            guard ![" и ", " или ", " then ", " and ", " or ", " не "].contains(where: { (" " + room + " ").contains($0) }) else { return nil }
            return Self(room: room, powerOn: ["включи", "включение", "on"].contains(String(value[verbRange])))
        }
        let namedPatterns = [
            "^(включи|выключи) ([\\p{L}\\p{N} -]{1,60}?)(?: (?:в|во) ([\\p{L}\\p{N} -]{1,60}))?[.!]?$",
            "^turn (on|off) (?:the )?([\\p{L}\\p{N} -]{1,60}?)(?: in ([\\p{L}\\p{N} -]{1,60}))?[.!]?$"
        ]
        guard ![" и ", " или ", " не ", " and ", " or ", " then ", " not "].contains(where: {
            (" " + value + " ").contains($0)
        }) else { return nil }
        for pattern in namedPatterns {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  let verb = Range(match.range(at: 1), in: value),
                  let name = Range(match.range(at: 2), in: value) else { continue }
            let device = value[name].trimmingCharacters(in: .whitespaces)
            guard !device.isEmpty else { continue }
            let room = Range(match.range(at: 3), in: value)
                .map { value[$0].trimmingCharacters(in: .whitespaces) } ?? ""
            return Self(room: room, powerOn: ["включи", "on"].contains(String(value[verb])), deviceName: device)
        }
        return nil
    }
}
