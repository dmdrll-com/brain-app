import BrainCore
import Foundation

/// Deleted note bytes and folder bookmarks stay in the app's private storage.
/// Transfer journals are shared with the existing verified move implementation.
struct InboxDeletedFile: Codable, Identifiable, Sendable {
    enum State: String, Codable { case prepared, deleted, restoring, restored }
    let id: UUID
    let originalURL: URL
    let folderBookmark: Data
    let relativeParent: [String]
    let byteCount: Int
    let modifiedAt: Date
    let createdAt: Date
    var parkedURL: URL
    var state: State
    var restoredURL: URL?
}

struct InboxDeletionStore: Sendable {
    let root: URL

    func pending() throws -> [InboxDeletedFile] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("entry.json").path) }
            .map { try JSONDecoder().decode(InboxDeletedFile.self, from: Data(contentsOf: $0.appendingPathComponent("entry.json"))) }
            .filter { $0.state != .restored }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func delete(_ item: InboxItem, from folder: URL) throws -> InboxDeletedFile {
        guard !item.needsDownload, InboxFileStore.contains(folder, item.url) else { throw InboxFileError.unavailable }
        let parent = item.url.deletingLastPathComponent().standardizedFileURL
        let relative = Array(parent.pathComponents.dropFirst(folder.standardizedFileURL.pathComponents.count))
        var entry: InboxDeletedFile
        if let existing = try pending().last(where: {
            $0.state == .prepared && $0.originalURL == item.url && $0.byteCount == item.byteCount && $0.modifiedAt == item.modifiedAt
        }) {
            entry = existing
        } else {
            let id = UUID()
            let files = root.appendingPathComponent(id.uuidString).appendingPathComponent("Files", isDirectory: true)
            let bookmark = try folder.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            entry = InboxDeletedFile(id: id, originalURL: item.url, folderBookmark: bookmark,
                relativeParent: relative, byteCount: item.byteCount, modifiedAt: item.modifiedAt,
                createdAt: Date(), parkedURL: files.appendingPathComponent(item.name), state: .prepared)
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            try save(entry)
        }
        let prepared = entry
        entry.parkedURL = try InboxFileStore.move(item, from: folder,
            to: entry.parkedURL.deletingLastPathComponent(), journalDirectory: directory(entry).appendingPathComponent("DeleteTransfers"), committing: { target in
                var committed = prepared
                committed.parkedURL = target
                try save(committed)
            })
        entry.state = .deleted
        // A prepared receipt still makes the already parked file recoverable if
        // this final metadata write is interrupted.
        try save(entry)
        return entry
    }

    func restore(_ id: UUID) throws -> URL {
        guard var entry = try pending().first(where: { $0.id == id }) else { throw InboxFileError.unavailable }
        var stale = false
        let folder = try URL(resolvingBookmarkData: entry.folderBookmark, options: [.withSecurityScope],
            relativeTo: nil, bookmarkDataIsStale: &stale)
        let scope = folder.startAccessingSecurityScopedResource()
        defer { if scope { folder.stopAccessingSecurityScopedResource() } }
        guard (try folder.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
              entry.relativeParent.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("/") }) else { throw InboxFileError.unavailable }
        let parent = entry.relativeParent.reduce(folder) { $0.appendingPathComponent($1, isDirectory: true) }
        guard parent.standardizedFileURL == folder.standardizedFileURL || InboxFileStore.contains(folder, parent) else {
            throw InboxFileError.invalidDestination
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let original = parent.appendingPathComponent(entry.originalURL.lastPathComponent)
        let parkedExists = FileManager.default.fileExists(atPath: entry.parkedURL.path)
        let originalExists = FileManager.default.fileExists(atPath: original.path)
        if entry.state == .restoring, !parkedExists, let restored = entry.restoredURL {
            guard FileManager.default.fileExists(atPath: restored.path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The restored file has since moved or been removed. Check its original folder."])
            }
            entry.state = .restored
            try save(entry)
            return restored
        }
        if entry.state == .prepared, originalExists {
            // A failed delete may leave the original intact. Undo can finish
            // without touching it when its bytes equal the completed parked copy.
            if try !parkedExists || sameBytes(original, entry.parkedURL) {
                entry.state = .restored
                try save(entry)
                return original
            }
        }
        guard parkedExists, let item = InboxFileStore.scan(inbox: entry.parkedURL.deletingLastPathComponent()).items.first(where: { $0.url == entry.parkedURL }) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Restore was interrupted. Check the original folder before trying again."])
        }
        entry.state = .restoring
        try save(entry)
        let restoring = entry
        let restored = try InboxFileStore.move(item, from: entry.parkedURL.deletingLastPathComponent(),
            to: parent, journalDirectory: directory(entry).appendingPathComponent("RestoreTransfers"), committing: { target in
                var committed = restoring
                committed.restoredURL = target
                try save(committed)
            })
        entry.restoredURL = restored
        entry.state = .restored
        try save(entry)
        return restored
    }

    private func sameBytes(_ lhs: URL, _ rhs: URL) throws -> Bool {
        var error: NSError?
        var result: Result<Bool, Error> = .failure(InboxFileError.unavailable)
        NSFileCoordinator().prepare(forReadingItemsAt: [lhs, rhs], options: .withoutChanges, writingItemsAt: [], options: [], error: &error) { complete in
            defer { complete() }
            result = Result {
                let a = try FileHandle(forReadingFrom: lhs)
                let b = try FileHandle(forReadingFrom: rhs)
                defer { try? a.close(); try? b.close() }
                while true {
                    let left = try a.read(upToCount: 1_048_576) ?? Data()
                    let right = try b.read(upToCount: 1_048_576) ?? Data()
                    if left != right { return false }
                    if left.isEmpty { return true }
                }
            }
        }
        if let error { throw error }
        return try result.get()
    }

    private func directory(_ entry: InboxDeletedFile) -> URL { root.appendingPathComponent(entry.id.uuidString, isDirectory: true) }
    private func save(_ entry: InboxDeletedFile) throws {
        try JSONEncoder().encode(entry).write(to: directory(entry).appendingPathComponent("entry.json"), options: .atomic)
    }
}
