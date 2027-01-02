#if os(macOS) || os(iOS)
import Foundation

/// A local grant to a user-selected directory. Only relative paths cross devices.
public final class SharedFolders: Sendable {
    public struct Folder: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let path: [String]
    }
    private struct Settings: Codable {
        var version = 1
        var inbox = "Inbox"
        var folders: [Folder] = []
    }
    public enum Problem: Error, LocalizedError {
        case invalid, outside, conflict
        public var errorDescription: String? {
            switch self {
            case .invalid: "Check BrainFolders.json and download the shared folders in Files or Finder."
            case .outside: "Choose a folder inside the shared Brain folder and outside Inbox."
            case .conflict: "Resolve the iCloud conflict in BrainFolders.json before changing folders."
            }
        }
    }
    private static let key = "BrainSharedFolderGrant.v1"
    public let root: URL
    public var inbox: URL { root.appendingPathComponent("Inbox", isDirectory: true) }
    public var file: URL { root.appendingPathComponent("BrainFolders.json") }
    private let scoped: Bool
    private init(_ url: URL) {
        root = url
        scoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if scoped { root.stopAccessingSecurityScopedResource() } }

    public static func configured(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: key) != nil
    }

    public static func restore(_ defaults: UserDefaults = .standard) throws -> SharedFolders? {
        guard let data = defaults.data(forKey: key) else { return nil }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        let grant = SharedFolders(url)
        try grant.checkDirectory(grant.inbox)
        if stale { grant.remember(try grant.bookmark(), in: defaults) }
        return grant
    }

    public static func forget(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

    public func bookmark() throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        return try root.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public func remember(_ data: Data, in defaults: UserDefaults = .standard) {
        defaults.set(data, forKey: Self.key)
    }

    public static func open(_ url: URL) throws -> SharedFolders {
        guard url.isFileURL else { throw Problem.invalid }
        let grant = SharedFolders(url)
        _ = try grant.transaction(create: true)
        return grant
    }

    public func resolve(_ folder: Folder) throws -> URL {
        guard !folder.path.isEmpty, folder.path.count <= 64 else { throw Problem.invalid }
        guard folder.path.first?.lowercased() != "inbox" else { throw Problem.invalid }
        var result = root
        for part in folder.path {
            guard !part.isEmpty, !part.hasPrefix("."), !part.contains("/"), !part.contains("\0"),
                  part.utf8.count <= 255 else { throw Problem.invalid }
            result.appendPathComponent(part, isDirectory: true)
            try checkDirectory(result)
        }
        return result
    }

    private func checkDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey])
        guard values.isDirectory == true, values.isSymbolicLink != true, values.isAliasFile != true,
              InboxFileStore.contains(root, url) else { throw Problem.invalid }
    }

    public func read() throws -> [Folder] { try transaction() }

    public func add(_ url: URL, name: String) throws -> [Folder] {
        guard InboxFileStore.contains(root, url), !InboxFileStore.contains(inbox, url),
              !InboxFileStore.contains(url, inbox) else { throw Problem.outside }
        let parts = Array(url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            .dropFirst(root.resolvingSymlinksInPath().standardizedFileURL.pathComponents.count))
        let folder = Folder(id: UUID(), name: name, path: parts)
        return try transaction { $0.append(folder) }
    }

    public func remove(_ id: UUID) throws -> [Folder] {
        try transaction { $0.removeAll { $0.id == id } }
    }

    private func transaction(create: Bool = false, edit: ((inout [Folder]) -> Void)? = nil) throws -> [Folder] {
        var coordinationError: NSError?
        var outcome: Result<[Folder], Error>?
        let coordinated = { (url: URL) in
            outcome = Result { try self.apply(url, create: create, edit: edit) }
        }
        let coordinator = NSFileCoordinator()
        if create || edit != nil {
            coordinator.coordinate(writingItemAt: file, options: [], error: &coordinationError, byAccessor: coordinated)
        } else {
            coordinator.coordinate(readingItemAt: file, options: .withoutChanges, error: &coordinationError, byAccessor: coordinated)
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw Problem.invalid }
        return try outcome.get()
    }

    private func apply(_ url: URL, create: Bool, edit: ((inout [Folder]) -> Void)?) throws -> [Folder] {
        let manager = FileManager.default
        let exists = manager.fileExists(atPath: url.path)
        let placeholder = root.appendingPathComponent(".BrainFolders.json.icloud")
        if !exists && manager.fileExists(atPath: placeholder.path) {
            try? manager.startDownloadingUbiquitousItem(at: url)
            throw Problem.invalid
        }
        var settings = Settings()
        if exists {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                                          .ubiquitousItemHasUnresolvedConflictsKey])
            if values.ubiquitousItemHasUnresolvedConflicts == true { throw Problem.conflict }
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? Int.max) <= 262144 else { throw Problem.invalid }
            settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
        } else {
            guard create else { throw Problem.invalid }
            if !manager.fileExists(atPath: inbox.path) {
                try manager.createDirectory(at: inbox, withIntermediateDirectories: false)
            }
        }
        guard settings.version == 1, settings.inbox == "Inbox" else { throw Problem.invalid }
        try checkDirectory(inbox)
        edit?(&settings.folders)
        var ids = Set<UUID>()
        var paths = Set<String>()
        for folder in settings.folders {
            let path = folder.path.joined(separator: "/").lowercased()
            guard ids.insert(folder.id).inserted, paths.insert(path).inserted,
                  !folder.name.isEmpty, folder.name.count <= 255,
                  folder.path.first?.lowercased() != "inbox" else { throw Problem.invalid }
            // Validate every component even when an ancestor is still syncing.
            guard !folder.path.isEmpty, folder.path.count <= 64,
                  folder.path.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") &&
                      !$0.contains("\0") && $0.utf8.count <= 255 }) else { throw Problem.invalid }
            do { _ = try resolve(folder) }
            catch let error as CocoaError where (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) && edit == nil {
                // Retain the entry for the next refresh. A partial view must never replace the settings.
                continue
            }
        }
        if !exists || edit != nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let bytes = try encoder.encode(settings)
            guard bytes.count <= 262144 else { throw Problem.invalid }
            try bytes.write(to: url, options: exists ? .atomic : .withoutOverwriting)
        }
        return settings.folders
    }
}

/// The system presents the public Documents directory as "Brain" in iCloud Drive.
/// Resolve the ubiquity container away from the UI thread and never guess a sandbox path.
public struct BrainCloudInbox: Sendable {
    public let folder: URL
    private init(folder: URL) { self.folder = folder }

    public static func resolve() async -> BrainCloudInbox? {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard fm.ubiquityIdentityToken != nil,
                  let container = fm.url(forUbiquityContainerIdentifier: nil) else { return nil }
            let folder = container.appendingPathComponent("Documents", isDirectory: true)
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { return nil }
                return BrainCloudInbox(folder: folder)
            } catch { return nil }
        }.value
    }

    public static func displayPath(_ url: URL) -> String {
        let components = url.standardizedFileURL.pathComponents
        if let base = components.lastIndex(of: "Mobile Documents"), base + 1 < components.count {
            if components[base + 1] == "com~apple~CloudDocs" {
                return (["iCloud Drive"] + components.dropFirst(base + 2)).joined(separator: "/")
            }
            if let bundle = Bundle.main.bundleIdentifier,
               components[base + 1] == "iCloud~" + bundle.replacingOccurrences(of: ".", with: "~"),
               components.last == "Documents" { return "iCloud Drive/Brain" }
        }
        return url.path(percentEncoded: false)
    }

    /// Existing and unreadable local notes always take priority on upgrade.
    public static func canReplaceEmptyFolder(_ folder: URL) -> Bool {
        do {
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return files.allSatisfy { $0 == ".DS_Store" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return true
        } catch { return false }
    }
}
#endif
