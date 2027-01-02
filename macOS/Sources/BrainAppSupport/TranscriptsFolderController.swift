import BrainCore
import Combine
import Foundation

public enum TranscriptsFolderError: Error, LocalizedError {
    case selectionRequired, privateContainer, unavailable

    public var errorDescription: String? {
        switch self {
        case .selectionRequired: "Choose an Inbox folder using the macOS folder picker before recording."
        case .privateContainer: "Choose a folder in Documents, iCloud Drive or another location outside an app's private container."
        case .unavailable: "The selected folder is unavailable. Choose it again."
        }
    }
}

/// App containers are appropriate for processing state, not user documents.
/// Resolve aliases before checking so a visible symlink cannot select a container.
public enum TranscriptsFolderLocationPolicy {
    public static func allows(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return !zip(parts, parts.dropFirst()).contains { parent, child in
            parent == "Library" && ["Containers", "Group Containers"].contains(child)
        }
    }

    public static func isAvailable(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return allows(url) && FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }
}

@MainActor
public final class TranscriptsFolderController: ObservableObject {
    @Published public private(set) var folderURL: URL
    @Published public private(set) var isSetupComplete: Bool
    @Published public private(set) var automaticChromeConnectionAllowed: Bool
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var previousNotesStatus: String?
    public let defaultFolderURL: URL
    public let previousFolderURLs: [URL]
    public private(set) var shared: SharedFolders?
    // The app's own iCloud Documents container is resolved by FileManager on
    // each launch. A security-scoped grant is only needed for a picked folder.
    private static let cloudKey = "BrainUsesCloudDocuments"
    private var cloudFolder: URL?
    private let access: VaultAccessController
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard, defaultFolderURL: URL? = nil) {
        self.defaults = defaults
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        let previousLocal = documents.appendingPathComponent("Brain/Transcripts", isDirectory: true)
        let retainedLocal = defaults.bool(forKey: "BrainNotesSetupCompleted") && FileManager.default.fileExists(atPath: previousLocal.path)
        let fallback = defaultFolderURL ?? (retainedLocal ? previousLocal : documents.appendingPathComponent("Brain/Inbox", isDirectory: true))
        self.defaultFolderURL = fallback
        previousFolderURLs = (defaultFolderURL.map { [$0] } ?? [previousLocal, documents.appendingPathComponent("Brain/Inbox", isDirectory: true)])
            .filter { url in
                var directory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
            }
        let access = VaultAccessController(defaults: defaults, bookmarkKey: "BrainTranscriptsFolderBookmark")
        self.access = access
        var migrationError: String?
        // Retain the old vault bookmark for rollback, and migrate only its
        // existing meeting subfolder into the new direct-folder preference.
        if !defaults.bool(forKey: Self.cloudKey), access.vaultURL == nil, defaults.data(forKey: "BrainVaultBookmark") != nil {
            let legacy = VaultAccessController(defaults: defaults)
            if let root = legacy.vaultURL {
                let meetings = root.appendingPathComponent("02 Projects/Brain/Meetings", isDirectory: true)
                do {
                    guard FileManager.default.fileExists(atPath: meetings.path), TranscriptsFolderLocationPolicy.allows(meetings) else {
                        throw TranscriptsFolderError.selectionRequired
                    }
                    try access.select(meetings)
                } catch { migrationError = "Choose your transcripts folder again to restore access." }
            }
        }
        do { shared = try SharedFolders.restore(defaults) }
        catch { migrationError = error.localizedDescription }
        let candidate = SharedFolders.configured(defaults) ? shared?.inbox : access.vaultURL
        let selected = candidate.flatMap { TranscriptsFolderLocationPolicy.allows($0) ? $0 : nil }
        let configuredFolder = selected ?? fallback
        folderURL = configuredFolder
        var directory: ObjCBool = false
        isSetupComplete = selected != nil && defaults.bool(forKey: "BrainNotesSetupCompleted")
            && FileManager.default.fileExists(atPath: configuredFolder.path, isDirectory: &directory) && directory.boolValue
        automaticChromeConnectionAllowed = defaults.bool(forKey: "BrainChromeAutomaticConnectionAllowed")
        errorMessage = access.errorMessage ?? migrationError
        if !isSetupComplete && defaults.bool(forKey: "BrainNotesSetupCompleted") {
            errorMessage = "Choose an Inbox folder to continue. Previous notes and recordings are still on this Mac."
        }
    }

    public var canAdoptCloudDefault: Bool {
        if isSetupComplete || SharedFolders.configured(defaults) { return false }
        if defaults.bool(forKey: Self.cloudKey) { return true }
        return !defaults.bool(forKey: "BrainNotesSetupCompleted") &&
            defaults.data(forKey: "BrainTranscriptsFolderBookmark") == nil &&
            defaults.data(forKey: "BrainVaultBookmark") == nil &&
            previousFolderURLs.allSatisfy(BrainCloudInbox.canReplaceEmptyFolder)
    }

    public var configuredFolderURL: URL? { isSetupComplete ? folderURL : nil }

    public var canRevealFolder: Bool {
        guard isSetupComplete else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &directory) && directory.boolValue
    }

    public func selectCloud(_ container: BrainCloudInbox) throws {
        let url = container.folder
        guard TranscriptsFolderLocationPolicy.isAvailable(url) else { throw TranscriptsFolderError.unavailable }
        access.forget()
        SharedFolders.forget(defaults)
        shared = nil
        cloudFolder = url
        folderURL = url
        defaults.set(true, forKey: Self.cloudKey)
        isSetupComplete = false
        errorMessage = nil
    }

    public func select(_ url: URL) throws {
        do {
            guard TranscriptsFolderLocationPolicy.allows(url) else { throw TranscriptsFolderError.privateContainer }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { throw TranscriptsFolderError.unavailable }
            try access.select(url)
            defaults.removeObject(forKey: Self.cloudKey)
            cloudFolder = nil
            SharedFolders.forget(defaults)
            shared = nil
            folderURL = access.vaultURL ?? defaultFolderURL
            isSetupComplete = false
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
    }

    public func selectShared(_ grant: SharedFolders, bookmark: Data) throws {
        guard TranscriptsFolderLocationPolicy.isAvailable(grant.inbox) else { throw TranscriptsFolderError.unavailable }
        grant.remember(bookmark, in: defaults)
        defaults.removeObject(forKey: Self.cloudKey)
        cloudFolder = nil
        shared = grant
        folderURL = grant.inbox
        isSetupComplete = false
        errorMessage = nil
    }

    public func completeSetup(userSelected: Bool = true) throws {
        do {
            guard let selected = shared?.inbox ?? cloudFolder ?? access.vaultURL, selected.standardizedFileURL == folderURL.standardizedFileURL else {
                throw TranscriptsFolderError.selectionRequired
            }
            guard TranscriptsFolderLocationPolicy.allows(selected) else { throw TranscriptsFolderError.privateContainer }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &directory), directory.boolValue else {
                throw TranscriptsFolderError.unavailable
            }
            // Upgrading an old local-folder setup must preserve an explicit Disconnect.
            if userSelected && defaults.object(forKey: "BrainChromeAutomaticConnectionAllowed") == nil { allowChromeConnection(true) }
            isSetupComplete = true
            defaults.set(true, forKey: "BrainNotesSetupCompleted")
            errorMessage = nil
        } catch {
            isSetupComplete = false
            errorMessage = error.localizedDescription
            throw error
        }
    }

    /// Explicit, non-destructive upgrade action. Only flat Markdown/text notes
    /// from the old generated folders are copied; audio and processing data stay put.
    public func copyPreviousNotes() throws {
        do {
            guard isSetupComplete, TranscriptsFolderLocationPolicy.isAvailable(folderURL) else {
                throw TranscriptsFolderError.selectionRequired
            }
            var copied = 0
            var skipped = 0
            let destinationRoot = folderURL.resolvingSymlinksInPath().standardizedFileURL
            for source in previousFolderURLs where source.resolvingSymlinksInPath().standardizedFileURL != destinationRoot {
                guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
                let files = try FileManager.default.contentsOfDirectory(at: source,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                for file in files where ["md", "txt"].contains(file.pathExtension.lowercased()) {
                    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                    let destination = folderURL.appendingPathComponent(file.lastPathComponent)
                    if FileManager.default.fileExists(atPath: destination.path) { skipped += 1; continue }
                    try FileManager.default.copyItem(at: file, to: destination)
                    copied += 1
                }
            }
            previousNotesStatus = "Copied \(copied) notes; skipped \(skipped) existing files. Originals are unchanged."
            errorMessage = nil
        } catch {
            errorMessage = "Some previous notes could not be copied. Originals are unchanged. \(error.localizedDescription)"
            throw error
        }
    }

    public func allowChromeConnection(_ allowed: Bool) {
        automaticChromeConnectionAllowed = allowed
        defaults.set(allowed, forKey: "BrainChromeAutomaticConnectionAllowed")
    }
}
