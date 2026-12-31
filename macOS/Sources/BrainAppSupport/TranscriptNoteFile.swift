import BrainCore
import Foundation
import CryptoKit

/// One user-facing Markdown file per recording. Its durable reference remains
/// with the private audio package when the chosen folder changes or Brain quits.
struct TranscriptNoteFile {
    private struct Reference: Codable {
        let filename: String
        let folderBookmark: Data
    }
    let packageURL: URL
    var searchFolders: [URL] = []
    var requiresUserDocumentLocation = false
    private var referenceURL: URL { packageURL.appendingPathComponent("transcript-file.json") }
    private var deletedCopyURL: URL { packageURL.appendingPathComponent("deleted-transcript.md") }

    private func withFile<T>(record: MeetingRecord, folder: URL, filename: String, recoverUnbound: Bool = false,
                             documentWrite: Bool = false, action: (URL) throws -> T) throws -> T {
        if requiresUserDocumentLocation, !TranscriptsFolderLocationPolicy.isAvailable(folder) {
            throw TranscriptsFolderError.selectionRequired
        }
        var file: URL
        var scope: URL
        var resolvedScope: URL?
        defer { resolvedScope?.stopAccessingSecurityScopedResource() }
        if FileManager.default.fileExists(atPath: referenceURL.path) {
            let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: referenceURL))
            var stale = false
            guard reference.filename == URL(fileURLWithPath: reference.filename).lastPathComponent,
                  reference.filename.lowercased().hasSuffix(".md"), !reference.filename.contains("/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            do {
                scope = try URL(resolvingBookmarkData: reference.folderBookmark, options: [.withSecurityScope],
                                relativeTo: nil, bookmarkDataIsStale: &stale)
                if scope.startAccessingSecurityScopedResource() { resolvedScope = scope }
                file = scope.appendingPathComponent(reference.filename)
            } catch {
                guard let found = try InboxFileStore.locate(brainID: record.id.rawValue, in: searchFolders) else { throw error }
                file = found
                scope = found.deletingLastPathComponent()
            }
            let missingOrReplaced = !FileManager.default.fileExists(atPath: file.path)
                || InboxFileStore.brainID(at: file) != record.id.rawValue
            if missingOrReplaced, !searchFolders.isEmpty,
               !FileManager.default.fileExists(atPath: deletedCopyURL.path) {
                guard let found = try InboxFileStore.locate(brainID: record.id.rawValue, in: searchFolders) else {
                    throw InboxFileError.unavailable
                }
                file = found
                scope = found.deletingLastPathComponent()
            }
            if documentWrite, requiresUserDocumentLocation, !TranscriptsFolderLocationPolicy.allows(scope) {
                // An old private-container reference must not keep new writes
                // hidden after the owner chooses a public Inbox. Preserve the
                // original and any owner edits, and never overwrite a collision.
                guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                      owns(try String(contentsOf: file, encoding: .utf8), id: record.id) else {
                    throw CocoaError(.fileWriteFileExists)
                }
                let destination = folder.appendingPathComponent(file.lastPathComponent)
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                          owns(try String(contentsOf: destination, encoding: .utf8), id: record.id) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                } else { try FileManager.default.copyItem(at: file, to: destination) }
                file = destination
                scope = folder
            }
            if scope != folder || file.lastPathComponent != reference.filename || documentWrite { try remember(file) }

        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let year = Calendar(identifier: .gregorian).component(.year, from: record.startedAt)
            let legacyFolder = folder.appendingPathComponent(String(year), isDirectory: true)
            let legacyFile = legacyFolder.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: legacyFile.path),
               try legacyFolder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
                file = legacyFile
            } else { file = folder.appendingPathComponent(filename) }
            if recoverUnbound, !FileManager.default.fileExists(atPath: file.path), !searchFolders.isEmpty,
               let found = try InboxFileStore.locate(brainID: record.id.rawValue, in: searchFolders) {
                file = found
            }
            scope = file.deletingLastPathComponent()
        }
        if documentWrite, requiresUserDocumentLocation, !TranscriptsFolderLocationPolicy.allows(scope) {
            throw TranscriptsFolderError.privateContainer
        }
        let scoped = scope.startAccessingSecurityScopedResource()
        defer { if scoped { scope.stopAccessingSecurityScopedResource() } }
        if FileManager.default.fileExists(atPath: file.path),
           try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var result: Result<T, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &coordinationError) { url in
            result = Result { try action(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw InboxFileError.unavailable }
        return try result.get()
    }

    @discardableResult
    func save(record: MeetingRecord, folder: URL, filename: String) throws -> URL {
        try withFile(record: record, folder: folder, filename: filename, recoverUnbound: true, documentWrite: true) { file in
            if FileManager.default.fileExists(atPath: file.path) {
                let existing = try String(contentsOf: file, encoding: .utf8)
                guard owns(existing, id: record.id) else { throw CocoaError(.fileWriteFileExists) }
                // Save/Copy must preserve edits made by the owner or an agent.
                try remember(file)
                return file
            }
            let markdown = FileManager.default.fileExists(atPath: deletedCopyURL.path)
                ? try String(contentsOf: deletedCopyURL, encoding: .utf8) : BrainDraftRenderer.render(record)
            try markdown.write(to: file, atomically: true, encoding: .utf8)
            try remember(file)
            #if BRAIN_SYNC_LAB
            LabPublication.emit(record.id.rawValue, record.startedAt, "mac", markdown)
            #endif
            return file
        }
    }

    @discardableResult
    func update(record: MeetingRecord, folder: URL, filename: String, checkpoint: Bool = false) throws -> URL {
        try withFile(record: record, folder: folder, filename: filename, documentWrite: true) { file in
            let digestFile = packageURL.appendingPathComponent("live.sha256")
            let hasDraft = FileManager.default.fileExists(atPath: digestFile.path)
            if FileManager.default.fileExists(atPath: file.path) {
                if hasDraft {
                    let expected = try Data(contentsOf: digestFile)
                    guard Data(SHA256.hash(data: try Data(contentsOf: file))) == expected else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                } else if checkpoint && !FileManager.default.fileExists(atPath: referenceURL.path) {
                    throw CocoaError(.fileWriteFileExists)
                }
                guard owns(try String(contentsOf: file, encoding: .utf8), id: record.id) else {
                    throw CocoaError(.fileWriteFileExists)
                }
            }
            let markdown = BrainDraftRenderer.render(record)
            try markdown.write(to: file, atomically: true, encoding: .utf8)
            if checkpoint {
                try Data(SHA256.hash(data: Data(markdown.utf8))).write(to: digestFile, options: .atomic)
            } else if hasDraft {
                try FileManager.default.removeItem(at: digestFile)
            }
            try remember(file)
            #if BRAIN_SYNC_LAB
            if !checkpoint { LabPublication.emit(record.id.rawValue, record.startedAt, "mac", markdown) }
            #endif
            return file
        }
    }

    func contents(record: MeetingRecord, folder: URL, filename: String) throws -> String {
        try withFile(record: record, folder: folder, filename: filename) { file in
            try String(contentsOf: file, encoding: .utf8)
        }
    }

    func delete(record: MeetingRecord, folder: URL, filename: String, moveRecording: () throws -> Void) throws {
        try withFile(record: record, folder: folder, filename: filename) { file in
            let exists = FileManager.default.fileExists(atPath: file.path)
            if exists {
                let text = try String(contentsOf: file, encoding: .utf8)
                guard owns(text, id: record.id) else { throw CocoaError(.fileWriteFileExists) }
                try text.write(to: deletedCopyURL, atomically: true, encoding: .utf8)
                try FileManager.default.removeItem(at: file)
            }
            do { try moveRecording() }
            catch {
                // A failed package move must leave the note at its original path.
                if exists, !FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.copyItem(at: deletedCopyURL, to: file)
                }
                throw error
            }
            #if BRAIN_SYNC_LAB
            LabPublication.emit(record.id.rawValue, record.startedAt, "mac", "", deleted: true)
            #endif
        }
    }

    private func remember(_ file: URL) throws {
        let bookmark = try file.deletingLastPathComponent().bookmarkData(options: [.withSecurityScope],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        try JSONEncoder().encode(Reference(filename: file.lastPathComponent, folderBookmark: bookmark)).write(to: referenceURL, options: .atomic)
    }

    private func owns(_ markdown: String, id: MeetingID) -> Bool {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
        let header = normalized.components(separatedBy: "\n---\n").first ?? ""
        return normalized.hasPrefix("---\n") && header.components(separatedBy: "\n").contains { line in
            line.hasPrefix("brain_id: ") && UUID(uuidString: String(line.dropFirst("brain_id: ".count)).trimmingCharacters(in: .whitespaces)) == id.rawValue
        }
    }
}
