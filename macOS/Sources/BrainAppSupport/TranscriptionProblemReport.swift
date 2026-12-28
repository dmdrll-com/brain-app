import BrainCore
import Foundation

public enum TranscriptionProblem: String, CaseIterable, Identifiable, Sendable {
    case wrongWords = "Wrong words"
    case missingSpeech = "Missing speech"
    case wrongLanguage = "Wrong language"
    case speakers = "Speaker labels"
    case other = "Other"
    public var id: String { rawValue }
}

public struct TranscriptionProblemReportSource: Sendable {
    public let record: MeetingRecord?
    public let packageURL: URL?
    public let title: String
    public let noteMarkdown: String?
    public let appVersion: String
    public let model: String
    public let language: String

    public init(record: MeetingRecord, packageURL: URL, appVersion: String, model: String, language: String) {
        self.title = record.title
        self.noteMarkdown = nil
        self.record = record
        self.packageURL = packageURL
        self.appVersion = appVersion
        self.model = model
        self.language = language
    }

    public init(noteMarkdown: String, title: String, appVersion: String) {
        self.record = nil
        self.packageURL = nil
        self.title = title
        self.noteMarkdown = noteMarkdown
        self.appVersion = appVersion
        self.model = "Unavailable on this Mac"
        self.language = "unknown"
    }

    public var availableAudioCount: Int { (record?.audioEvidence ?? []).filter { audioURL($0) != nil }.count }

    /// Creates an inspectable local ZIP. Its returned URL remains usable by the
    /// system share sheet after the report window closes.
    public func create(problem: TranscriptionProblem, comment: String, includeAudio: Bool,
                       cacheRoot: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let base = cacheRoot ?? fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Brain/TranscriptionReports", isDirectory: true)
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contents = root.appendingPathComponent("Report", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let output = root.appendingPathComponent("Brain-transcription-report.zip")
        do {
            var audioDetails: [[String: Any]] = []
            var copied = 0
            for (index, evidence) in (record?.audioEvidence ?? []).enumerated() {
                try Task.checkCancellation()
                let file = audioURL(evidence)
                let size = file.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
                var detail: [String: Any] = ["channel": evidence.channel.rawValue, "start": evidence.startTime,
                    "end": evidence.endTime, "available": file != nil, "included": false]
                if let size { detail["bytes"] = size }
                if includeAudio, let file {
                    let folder = contents.appendingPathComponent("Audio", isDirectory: true)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    let ext = !file.pathExtension.isEmpty && file.pathExtension.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } && file.pathExtension.count <= 10 ? file.pathExtension : "audio"
                    let name = "\(index + 1)-\(evidence.channel.rawValue).\(ext)"
                    var error: NSError?
                    var result: Result<Void, Error> = .failure(CocoaError(.fileReadUnknown))
                    NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &error) { source in
                        result = Result { try fm.copyItem(at: source, to: folder.appendingPathComponent(name)) }
                    }
                    if let error { throw error }
                    try result.get()
                    detail["included"] = true
                    detail["file"] = "Audio/\(name)"
                    copied += 1
                }
                audioDetails.append(detail)
            }
            if includeAudio && copied == 0 { throw CocoaError(.fileReadNoSuchFile) }
            let metadata: [String: Any] = ["reportVersion": 1, "createdAt": ISO8601DateFormatter().string(from: Date()),
                "problem": problem.rawValue, "comment": comment, "appVersion": appVersion,
                "model": model, "language": language, "transcriptSegments": record?.transcript.count ?? 0, "noteOnly": record == nil,
                "emptyTranscript": (record?.transcript ?? []).allSatisfy { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                "audioIncluded": includeAudio, "audio": audioDetails]
            try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
                .write(to: contents.appendingPathComponent("diagnostics.json"), options: .atomic)
            let lines = (record?.transcript ?? []).sorted { $0.startTime < $1.startTime }.map {
                "[\(String(format: "%.2f", $0.startTime))–\(String(format: "%.2f", $0.endTime))] \($0.channel.rawValue): \($0.text)"
            }
            let transcript = noteMarkdown ?? ("# \(title)\n\n" + (lines.isEmpty ? "No speech was transcribed." : lines.joined(separator: "\n\n")) + "\n")
            try transcript.write(to: contents.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
            try "Brain transcription report\n\nReview diagnostics.json and transcript.md before sharing. Audio tracks are included only when Include Audio was selected.\n"
                .write(to: contents.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
            try Task.checkCancellation()
            var error: NSError?
            var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
            NSFileCoordinator().coordinate(readingItemAt: contents, options: .forUploading, error: &error) { archive in
                result = Result { try fm.copyItem(at: archive, to: output) }
            }
            if let error { throw error }
            try result.get()
            try? fm.removeItem(at: contents)
            return output
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    private func audioURL(_ evidence: AudioEvidence) -> URL? {
        guard let packageURL, !evidence.relativePath.hasPrefix("/"),
              !evidence.relativePath.split(separator: "/").contains("..") else { return nil }
        let file = packageURL.appendingPathComponent(evidence.relativePath)
        guard InboxFileStore.contains(packageURL, file),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        return file
    }
}
