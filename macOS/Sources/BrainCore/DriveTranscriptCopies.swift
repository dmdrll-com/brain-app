#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A device-local destination. The file provider handles upload and account access.
public actor DriveTranscriptCopies {
    public static let shared = DriveTranscriptCopies()
    private static let destinationKey = "BrainDriveDestination.v1"
    public static var enabled: Bool { UserDefaults.standard.data(forKey: destinationKey) != nil }
    static let statusKey = "BrainDriveStatus.v1"
    static let pathKey = "BrainDrivePath.v1"

    private struct Destination: Codable {
        let since: Date
        let bookmark: Data
        let id: UUID
    }
    private let defaults: UserDefaults
    private let root: URL

    init(root: URL? = nil, suite: String? = nil) {
        defaults = suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "BrainDrivePending")
    }

    private var destination: Destination? {
        guard let data = defaults.data(forKey: Self.destinationKey) else { return nil }
        return try? JSONDecoder().decode(Destination.self, from: data)
    }

    private func status(_ text: String) { defaults.set(text, forKey: Self.statusKey) }

    public func select(_ folder: URL) throws {
        guard destination == nil, folder.isFileURL else { throw CocoaError(.fileWriteNoPermission) }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isWritableKey])
        guard values.isDirectory == true, values.isWritable != false else { throw CocoaError(.fileWriteNoPermission) }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        let bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        let grant = Destination(since: Date(), bookmark: bookmark, id: UUID())
        defaults.set(try JSONEncoder().encode(grant), forKey: Self.destinationKey)
        defaults.set(folder.path(percentEncoded: false), forKey: Self.pathKey)
        status("Ready for new transcripts")
    }

    public func disable() {
        if let grant = destination {
            try? FileManager.default.removeItem(at: root.appending(path: grant.id.uuidString))
        }
        defaults.removeObject(forKey: Self.destinationKey)
        defaults.removeObject(forKey: Self.pathKey)
        defaults.removeObject(forKey: Self.statusKey)
    }

    /// Only an explicit finalization can create a copy. No Inbox or history scan.
    public func enqueue(id: UUID, started: Date, source: String, text: String) {
        guard let grant = destination, started >= grant.since, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let folder = root.appending(path: grant.id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var local = folder
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try local.setResourceValues(attributes)
            let stamp = ISO8601DateFormatter().string(from: started)
            let name = "Brain \(stamp.replacingOccurrences(of: ":", with: "-")) \(id.uuidString.lowercased()).txt"
            let data = Data("Brain transcript\nStarted: \(stamp)\nSource: \(source)\n\n\(text)\n".utf8)
            try Self.writeOnce(data, to: folder.appending(path: name))
        } catch {
            status("Could not queue this copy. Your Inbox note is safe.")
            return
        }
        retry()
    }

    public func retry() {
        guard let grant = destination else { return }
        let folder = root.appending(path: grant.id.uuidString)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "txt" }
            guard !files.isEmpty else { return }
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            var stale = false
            let url = try URL(resolvingBookmarkData: grant.bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard !stale, try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileWriteNoPermission)
            }
            var pending = 0
            for file in files {
                do {
                    let data = try Data(contentsOf: file)
                    var error: NSError?
                    var result: Result<Void, Error>?
                    NSFileCoordinator().coordinate(writingItemAt: url.appending(path: file.lastPathComponent),
                                                   options: .forMerging, error: &error) { target in
                        result = Result { try Self.writeOnce(data, to: target) }
                    }
                    if let error { throw error }
                    guard let result else { throw CocoaError(.fileWriteUnknown) }
                    try result.get()
                    try FileManager.default.removeItem(at: file)
                } catch { pending += 1 }
            }
            status(pending == 0 ? "Saved to folder. Check sync in Google Drive." :
                    "\(pending) pending. Check folder access or conflicting files.")
        } catch { status("Copies pending. Check folder access and retry.") }
    }

    private static func writeOnce(_ data: Data, to file: URL) throws {
        if FileManager.default.fileExists(atPath: file.path) {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == data.count,
                  try Data(contentsOf: file) == data else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try data.write(to: file, options: .withoutOverwriting)
    }
}

public struct DriveExportSection: View {
    @AppStorage(DriveTranscriptCopies.pathKey) private var path = ""
    @AppStorage(DriveTranscriptCopies.statusKey) private var status = ""
    @State private var picking = false
    @State private var confirm = false
    @State private var issue = false
    public init() {}
    public var body: some View {
        Section("Google Drive") {
            if path.isEmpty {
                Text("Save a separate .txt copy of each new completed transcript. Choose a private folder in Google Drive. Anyone with access to that folder can read the copies. Your Inbox stays unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
                #if os(macOS)
                Text("Requires Google Drive for desktop.").font(.caption)
                #else
                Text("If Drive does not allow folder selection in Files, open a recording and use Export Text instead. Watch copies are made when the final text reaches this iPhone.").font(.caption)
                #endif
                Button("Choose Google Drive Folder…") { picking = true }
            } else {
                Text(path).font(.caption).textSelection(.enabled)
                Text(status).font(.caption).foregroundStyle(.secondary)
                Button("Retry Pending Copies") { Task { await DriveTranscriptCopies.shared.retry() } }
                Button("Stop Saving Copies", role: .destructive) { confirm = true }
            }
            Text("To read copies in Dot, connect the same Google Drive account to ChatGPT. Ask Dot to read these files as reference material.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            Task {
                do { try await DriveTranscriptCopies.shared.select(result.get()) }
                catch CocoaError.userCancelled {}
                catch { issue = true }
            }
        }
        .alert("Cannot access folder", isPresented: $issue) {
            Button("OK") {}
        } message: { Text("Choose a writable folder in Google Drive.") }
        .confirmationDialog("Stop saving copies and discard pending exports? Inbox notes and files already saved to Drive will stay in place.", isPresented: $confirm, titleVisibility: .visible) {
            Button("Stop Saving Copies", role: .destructive) { Task { await DriveTranscriptCopies.shared.disable() } }
        }
    }
}

public struct ExportTranscriptButton: View {
    private struct Document: FileDocument {
        static let readableContentTypes: [UTType] = [.plainText]
        let text: String
        init(_ text: String) { self.text = text }
        init(configuration: ReadConfiguration) throws {
            text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: Data(text.utf8))
        }
    }
    private let load: @MainActor () async throws -> String?
    @State private var document: Document?
    @State private var loading = false
    private let name: String
    @State private var exporting = false
    @State private var failed = false
    public init(text: String, name: String) { self.init(name: name) { text } }
    public init(name: String, load: @escaping @MainActor () async throws -> String?) {
        self.name = name
        self.load = load
    }
    public var body: some View {
        Button("Export Text…") {
            loading = true
            Task {
                defer { loading = false }
                do {
                    guard let text = try await load() else { throw CocoaError(.fileReadUnknown) }
                    document = Document(text)
                    exporting = true
                } catch { failed = true }
            }
        }
            .disabled(loading)
            .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                          defaultFilename: name) { result in
                document = nil
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { failed = true }
            }
            .alert("Export failed", isPresented: $failed) { Button("OK") {} }
    }
}
#endif
