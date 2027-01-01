#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A device-local destination. The file provider handles upload and account access.
public actor DriveTranscriptCopies {
    public static let shared = DriveTranscriptCopies()
    private static let destinationKey = "BrainDriveDestination.v1"
    public static var enabled: Bool { UserDefaults.standard.data(forKey: destinationKey) != nil }
    public static var liveWatch: Bool { shared.destination?.watchMode != nil }
    private var didSave: (@Sendable (DriveWatchUpdate) -> Void)?
    public func onWatchWrite(_ action: @escaping @Sendable (DriveWatchUpdate) -> Void) { didSave = action }
    static let statusKey = "BrainDriveStatus.v1"
    static let pathKey = "BrainDrivePath.v1"

    private struct Destination: Codable {
        let since: Date
        let bookmark: Data
        let id: UUID
        // Missing on earlier, completed-only folder grants.
        let watchMode: WatchMode?
    }
    public enum WatchMode: String, Codable, Sendable { case sessions, journal }
    private nonisolated let suite: String?
    private nonisolated var defaults: UserDefaults {
        suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }
    private nonisolated let root: URL
    private nonisolated let staging = NSLock()

    init(root: URL? = nil, suite: String? = nil) {
        self.suite = suite
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "BrainDrivePending")
    }

    private nonisolated var destination: Destination? {
        guard let data = defaults.data(forKey: Self.destinationKey) else { return nil }
        return try? JSONDecoder().decode(Destination.self, from: data)
    }

    private nonisolated func status(_ text: String) { defaults.set(text, forKey: Self.statusKey) }

    public func select(_ folder: URL, watchMode: WatchMode? = nil) throws {
        guard destination == nil, folder.isFileURL else { throw CocoaError(.fileWriteNoPermission) }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isWritableKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isWritable != false, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        if watchMode == .journal {
            guard folder.pathExtension.lowercased() == "txt", values.isRegularFile == true,
                  values.fileSize == 0 || values.fileSize == DriveWatchJournal.header.count else {
                throw CocoaError(.fileWriteFileExists)
            }
            if values.fileSize != 0, try Data(contentsOf: folder) != DriveWatchJournal.header {
                throw CocoaError(.fileWriteFileExists)
            }
        } else if values.isDirectory != true { throw CocoaError(.fileWriteNoPermission) }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        let bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        let grant = Destination(since: Date(), bookmark: bookmark, id: UUID(), watchMode: watchMode)
        defaults.set(try JSONEncoder().encode(grant), forKey: Self.destinationKey)
        defaults.set(folder.path(percentEncoded: false), forKey: Self.pathKey)
        status(watchMode == .journal ? "Live Apple Watch journal · Watch only" :
            watchMode == .sessions ? "Live Apple Watch sessions · Other transcripts on completion" : "Completed transcripts only")
    }

    public func disable() {
        staging.lock()
        defer { staging.unlock() }
        if let grant = destination {
            try? FileManager.default.removeItem(at: root.appending(path: grant.id.uuidString))
        }
        defaults.removeObject(forKey: Self.destinationKey)
        defaults.removeObject(forKey: Self.pathKey)
        defaults.removeObject(forKey: Self.statusKey)
    }

    private nonisolated func prepare(_ grant: Destination) throws -> URL {
        let folder = root.appending(path: grant.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var local = folder
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try local.setResourceValues(attributes)
        return folder
    }

    // Called on the phone's serial Inbox writer before acknowledging Watch.
    // Never wait for a network-backed file coordinator on that queue.
    public nonisolated func stageWatch(id: UUID, started: Date, index: Int, text: String, final: Bool,
                                       from: Date?, to: Date?) throws -> Bool {
        staging.lock()
        defer { staging.unlock() }
        guard let grant = destination, grant.watchMode != nil, started >= grant.since else { return false }
        guard (0..<1_000_000_000_000).contains(index), text.utf8.count < 48000,
              final || !text.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let phrase = DriveWatchPhrase(id: id, started: started, index: index, text: text, final: final, from: from, to: to)
        do {
            let file = try prepare(grant).appending(path: phrase.pendingName)
            if FileManager.default.fileExists(atPath: file.path) {
                let queued = try JSONDecoder().decode(DriveWatchPhrase.self, from: Data(contentsOf: file))
                guard queued.line == phrase.line, queued.started == started else { throw CocoaError(.fileWriteFileExists) }
            } else {
                try JSONEncoder().encode(phrase).write(to: file, options: .atomic)
            }
            return true
        } catch {
            status("Watch copy pending. Check iPhone storage.")
            throw error
        }
    }

    /// Ordinary recordings and legacy folder grants export only on completion.
    public func enqueue(id: UUID, started: Date, source: String, text: String) {
        guard let grant = destination, grant.watchMode != .journal, started >= grant.since, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let folder = try prepare(grant)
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
                .filter { $0.pathExtension == "txt" || $0.pathExtension == "watch" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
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
            let journal = grant.watchMode == .journal
            guard !stale, try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == !journal else {
                throw CocoaError(.fileWriteNoPermission)
            }
            var pending = 0
            for file in files {
                do {
                    if file.pathExtension == "watch" {
                        let update = try DriveWatchJournal.deliver(file, to: url, singleFile: journal)
                        didSave?(update)
                        try FileManager.default.removeItem(at: file)
                        continue
                    }
                    guard !journal else { throw CocoaError(.fileWriteNoPermission) }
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
    @State private var journal = false
    @State private var confirm = false
    @State private var issue = false
    public init() {}
    public var body: some View {
        Section("Google Drive") {
            if path.isEmpty {
                Text("Choose a private Google Drive destination for new transcripts. Anyone with access to that folder can read the copies. Your Inbox stays unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
                #if os(macOS)
                Text("Save one .txt per completed transcript with Google Drive for desktop.").font(.caption)
                #else
                Text("A folder saves one file per session. Watch phrases are added as they reach iPhone, before you tap Stop. iPhone notes are saved on completion.").font(.caption)
                #endif
                Button("Choose Google Drive Folder…") { journal = false; picking = true }
                #if os(iOS)
                Text("For a single link in Dot, choose the Brain Watch template or an empty, writable .txt in Drive. All new Watch sessions will append to that file. Leave it unedited. This option skips iPhone notes.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Choose Watch Journal…") { journal = true; picking = true }
                #endif
            } else {
                Text(path).font(.caption).textSelection(.enabled)
                Text(status).font(.caption).foregroundStyle(.secondary)
                Button("Retry Pending Copies") { Task { await DriveTranscriptCopies.shared.retry() } }
                Button("Stop Saving Copies", role: .destructive) { confirm = true }
            }
            Text("To read copies in Dot, connect the same Google Drive account to ChatGPT. Ask Dot to read these files as reference material.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: journal ? [.plainText] : [.folder]) { result in
            Task {
                do {
                    #if os(iOS)
                    try await DriveTranscriptCopies.shared.select(result.get(), watchMode: journal ? .journal : .sessions)
                    #else
                    try await DriveTranscriptCopies.shared.select(result.get())
                    #endif
                }
                catch CocoaError.userCancelled {}
                catch { issue = true }
            }
        }
        .alert("Cannot access destination", isPresented: $issue) {
            Button("OK") {}
        } message: { Text(journal ? "Choose the Brain Watch template or an empty, writable .txt file in Google Drive." : "Choose a writable folder in Google Drive.") }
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
