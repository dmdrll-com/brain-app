import Foundation

/// A recording can exist before it has a Markdown note. This catalogue reads
/// only the local package metadata; scanning never creates notes or changes audio.
public struct UnprocessedRecording: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case notProcessed, queued, processing, interrupted, failed, unavailable

        public var title: String {
            switch self {
            case .notProcessed: "Not processed"
            case .queued: "Waiting to transcribe"
            case .processing: "Transcribing…"
            case .interrupted: "Processing interrupted"
            case .failed: "Processing failed"
            case .unavailable: "Audio unavailable"
            }
        }
    }

    public let id: MeetingID
    public let packageURL: URL
    public let title: String
    public let startedAt: Date
    public let duration: TimeInterval?
    public let status: Status
    public let detail: String?
    public let isActive: Bool
    public let canRetry: Bool

    public static func scan(store: MeetingPackageStore, activeIDs: Set<MeetingID> = []) -> [Self] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: store.rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder -> Self? in
            guard let uuid = UUID(uuidString: folder.lastPathComponent),
                  let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let record = try? store.load(MeetingID(rawValue: uuid)), record.id.rawValue == uuid else { return nil }
            let stateURL = folder.appendingPathComponent("processing-state.json")
            let state = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }
            let active = activeIDs.contains(record.id)
            guard state?.state != "completed",
                  active || record.transcript.isEmpty || ["queued", "processing", "interrupted", "failed"].contains(state?.state ?? "") else { return nil }

            let sourceReady = record.endedAt != nil && (record.audioEvidence.isEmpty ? !record.transcript.isEmpty : audioIsAvailable(record: record, packageURL: folder))
            let supportedState = (state?.version ?? 1) <= 1
            let status: Status
            if active { status = state?.state == "queued" ? .queued : .processing }
            else if !sourceReady || !supportedState { status = .unavailable }
            else {
                switch state?.state {
                case "queued": status = .queued
                case "processing", "interrupted": status = .interrupted
                case "failed": status = .failed
                default: status = .notProcessed
                }
            }
            let detail: String?
            if !supportedState { detail = "This processing state requires a newer Brain version." }
            else if !sourceReady { detail = "The recording has no complete, available audio to transcribe." }
            else { detail = state?.error }
            return Self(id: record.id, packageURL: folder, title: record.title,
                        startedAt: record.startedAt,
                        duration: record.endedAt.map { max(0, $0.timeIntervalSince(record.startedAt)) },
                        status: status, detail: detail, isActive: active,
                        canRetry: sourceReady && supportedState && !active)
        }.sorted {
            $0.startedAt == $1.startedAt ? $0.id.description < $1.id.description : $0.startedAt > $1.startedAt
        }
    }

    private static func audioIsAvailable(record: MeetingRecord, packageURL: URL) -> Bool {
        let root = packageURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return !record.audioEvidence.isEmpty && record.audioEvidence.allSatisfy { evidence in
            let relative = evidence.relativePath
            guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return false }
            let file = packageURL.appendingPathComponent(relative)
            guard file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return false }
            return FileManager.default.isReadableFile(atPath: file.path)
        }
    }

    private struct SavedState: Decodable {
        let version: Int?
        let state: String
        let error: String?
    }
}
