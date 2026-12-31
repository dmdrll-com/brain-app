import BrainCore
import Foundation
import CryptoKit

public enum RecordingExportWriter {
    public static func export(_ record: RecordingManifest, to folder: URL) throws {
        guard let text = record.transcript, !text.isEmpty else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("brain-\(record.id.uuidString.lowercased()).md")
        let data = Data(("# \(record.kind == .meeting ? "Meeting" : "Note")\n\n\(text)\n").utf8)
        if FileManager.default.fileExists(atPath: target.path) {
            guard try Data(contentsOf: target) == data else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try data.write(to: target, options: .withoutOverwriting)
    }

    public static func export(_ record: RecordingManifest, toVault root: URL) throws {
        try exportMarkdown(record, root: root, useLegacyLayout: true)
    }

    public static func export(_ record: RecordingManifest, toMarkdownFolder folder: URL) throws {
        try exportMarkdown(record, root: folder, useLegacyLayout: false)
    }

    public static func exportTranscript(_ record: RecordingManifest, toInbox folder: URL) throws {
        try exportMarkdown(record, root: folder, useLegacyLayout: false)
    }

    public static func exportCopy(_ record: RecordingManifest, toInbox folder: URL) throws {
        try exportMarkdown(record, root: folder, useLegacyLayout: false, copyID: UUID())
    }

    private static func replaceDraft(_ file: URL, markdown: String, expected: Data) throws {
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &error) { url in
            result = Result {
                let previous = try Data(contentsOf: url)
                let next = Data(markdown.utf8)
                if previous == next { return }
                guard Data(SHA256.hash(data: previous)) == expected else { throw CocoaError(.fileWriteFileExists) }
                try next.write(to: url, options: .atomic)
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }

    public static func checkpoint(_ record: RecordingManifest, toInbox folder: URL) throws -> Data {
        var digest: Data?
        try exportMarkdown(record, root: folder, useLegacyLayout: false, draft: { digest = $0 })
        guard let digest else { throw CocoaError(.fileWriteUnknown) }
        return digest
    }

    private static func exportMarkdown(
        _ record: RecordingManifest, root: URL, useLegacyLayout: Bool, copyID: UUID? = nil, draft onDraft: ((Data) -> Void)? = nil
    ) throws {
        guard let text = record.transcript, !text.isEmpty else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let publisher = BrainVaultPublisher(vaultRoot: root)

        let calendar = Calendar(identifier: .gregorian)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // A stable filename keeps retries idempotent when the device changes zones.
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let folder = record.kind == .meeting ? "Meetings" : "Notes"
        let title = (record.kind == .meeting ? "Meeting" : "Voice note") + (copyID == nil ? "" : " Re-transcribed")
        let id = MeetingID(rawValue: copyID ?? record.id)
        let duration = record.duration.isFinite && record.duration >= 0 ? record.duration : 0
        let draft = MeetingRecord(
            id: id,
            title: title,
            startedAt: record.startedAt,
            endedAt: record.startedAt.addingTimeInterval(duration),
            transcript: [TranscriptSegment(channel: .microphone, startTime: 0, endTime: duration, text: text)]
        )
        formatter.dateFormat = "yyyy"
        let year = formatter.string(from: record.startedAt)
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let filename = "\(formatter.string(from: record.startedAt)) \(title) \(id.description.prefix(8)).md"
        let path = useLegacyLayout ? "02 Projects/Brain/\(folder)/\(year)/\(filename)" : filename
        var markdown = BrainDraftRenderer.render(
            draft, type: record.kind == .meeting ? "meeting" : "note", source: "brain-mobile-recording", evidenceScheme: "brain://recording/", evidenceID: MeetingID(rawValue: record.id)
        )
        if let model = record.recognitionModel, let seconds = record.transcriptionSeconds {
            markdown += "\n*\(model) · \(String(format: "%.1f", seconds)) s*\n"
        }
        let proposal = BrainChangeProposal(relativePath: path, markdown: markdown, approvalKey: id.description)
        if let digest = record.liveDigest, !useLegacyLayout, copyID == nil {
            let file = try publisher.destination(forRelativePath: path)
            try replaceDraft(file, markdown: markdown, expected: digest)
        } else {
            let preview = try publisher.preview(proposal)
            try publisher.publish(preview, approvedKey: proposal.approvalKey)
        }
        if let onDraft { onDraft(Data(SHA256.hash(data: Data(markdown.utf8)))); return }
        #if BRAIN_SYNC_LAB
        LabPublication.emit(id.rawValue, record.startedAt, "iphone", markdown)
        #endif
    }
}
