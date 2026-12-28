import BrainCore
import Combine
import Foundation

public struct InboxDestination: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let url: URL?
}

@MainActor
public final class InboxController: ObservableObject {
    @Published public private(set) var items: [InboxItem] = []
    @Published public private(set) var notes: [InboxItem] = []
    public var browsingNotes = false
    @Published public private(set) var destinations: [InboxDestination] = []
    @Published public private(set) var errorMessage: String?
    public private(set) var isRefreshing = false
    @Published public private(set) var isMoving = false
    public var onNewItems: (@MainActor () -> Bool)?
    private var pendingPrompt = true
    private var revision = 0
    private var refreshRequested = false
    private var syncError: String?
    private var operationError: String?
    public let deletionUndoManager = UndoManager()
    @Published public private(set) var canUndoDeletion = false
    @Published public private(set) var deletionStatus: String?
    private let deletionStore: InboxDeletionStore
    private var pendingUndos: [UUID] = []
    private var registeredDeletionIDs: Set<UUID> = []
    private var undoTaskRunning = false
    private let journalDirectory: URL
    public var onFoldersChanged: (@MainActor ([URL]) -> Void)?
    public private(set) var inboxURL: URL
    private let defaults: UserDefaults
    private var grantedURLs: [URL] = []
    private var monitor: Task<Void, Never>?
    public private(set) var shared: SharedFolders?
    private var seen: Set<String>

    private struct SavedDestination: Codable {
        let id: UUID
        let name: String
        let bookmark: Data
    }
    private var saved: [SavedDestination] = []

    public init(inboxURL: URL, defaults: UserDefaults = .standard, stateRoot: URL? = nil) {
        journalDirectory = (stateRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Brain/InboxState", isDirectory: true)).appendingPathComponent("Transfers", isDirectory: true)
        deletionStore = InboxDeletionStore(root: journalDirectory.deletingLastPathComponent().appendingPathComponent("RecentlyDeleted", isDirectory: true))
        self.inboxURL = inboxURL
        self.defaults = defaults
        deletionUndoManager.groupsByEvent = false
        seen = Set(defaults.stringArray(forKey: "BrainInboxSeenItems") ?? [])
        if let data = defaults.data(forKey: "BrainInboxDestinations") {
            do { saved = try JSONDecoder().decode([SavedDestination].self, from: data) }
            catch { errorMessage = "Destination settings could not be read. Reconnect your folders." }
        }
        restoreDestinations()
        do {
            for entry in try deletionStore.pending() { registerDeletionUndo(entry.id) }
        } catch { report(error) }
    }

    deinit {
        monitor?.cancel()
        for url in grantedURLs { url.stopAccessingSecurityScopedResource() }
    }

    public var connectedFolders: [URL] { [inboxURL] + destinations.compactMap(\.url) }

    public func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                if tick % 5 == 0 { await self?.reloadShared() }
                tick += 1
                await self?.refresh(reusingHeaders: tick % 20 != 0)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    public func useShared(_ grant: SharedFolders?) {
        shared = grant
        syncError = nil
        revision += 1
        if grant == nil { restoreDestinations() } else { destinations = [] }
        onFoldersChanged?(connectedFolders)
    }

    public func reloadShared() async {
        guard let grant = shared, !isMoving else { return }
        let start = revision
        do {
            let (updated, missing) = try await Task.detached(priority: .utility) {
                let entries = try grant.read()
                let available = entries.compactMap { folder -> InboxDestination? in
                    guard let url = try? grant.resolve(folder) else { return nil }
                    return InboxDestination(id: folder.id, name: folder.name, url: url)
                }
                return (available, entries.count - available.count)
            }.value
            guard shared === grant, revision == start, !isMoving else { return }
            syncError = missing == 0 ? nil : "Some shared folders are unavailable. Check iCloud Drive."
            if updated != destinations {
                revision += 1
                destinations = updated
                onFoldersChanged?(connectedFolders)
            }
        } catch {
            if shared === grant, revision == start {
                syncError = error.localizedDescription
                if !destinations.isEmpty {
                    revision += 1
                    destinations = []
                    onFoldersChanged?(connectedFolders)
                }
            }
        }
    }

    public func configureInbox(_ url: URL) {
        guard !isMoving else { return }
        revision += 1
        inboxURL = url
        items = []
        notes = []
        errorMessage = nil
        operationError = nil
        seen = []
        pendingPrompt = true
        onFoldersChanged?(connectedFolders)
        Task { await refresh() }
    }

    public func refresh() async { await refresh(reusingHeaders: false) }

    private func refresh(reusingHeaders: Bool) async {
        guard !isRefreshing, !isMoving else {
            refreshRequested = true
            return
        }
        refreshRequested = false
        isRefreshing = true
        defer {
            isRefreshing = false
            if refreshRequested {
                refreshRequested = false
                Task { await refresh() }
            }
        }
        let scanRevision = revision
        let root = inboxURL
        let excluded = destinations.compactMap(\.url)
        let scoped = ([root] + excluded).filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
        let includeNotes = browsingNotes
        let previous = reusingHeaders ? items : []
        let result = await Task.detached(priority: .utility) {
            let cache = Dictionary(previous.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            let snapshot = InboxFileStore.scan(inbox: root, excluding: excluded, previous: cache)
            var files: [String: InboxItem] = [:]
            var issues: [String] = []
            if includeNotes {
                for folder in [root] + excluded {
                    let listing = folder == root ? snapshot : InboxFileStore.scan(inbox: folder)
                    if folder != root { issues += listing.issues }
                    for item in listing.items where ["md", "markdown", "txt"].contains(item.url.pathExtension.lowercased()) {
                        files[item.url.resolvingSymlinksInPath().path] = item
                    }
                }
            }
            let notes = InboxSnapshot(items: files.values.sorted(by: InboxItem.newestFirst), issues: issues)
            return (snapshot, notes)
        }.value
        let snapshot = result.0
        let library = result.1
        guard scanRevision == revision else { return }
        if snapshot.issues.isEmpty {
            if items != snapshot.items { items = snapshot.items }
        } else {
            let current = Set(snapshot.items.map(\.id))
            items = (snapshot.items + items.filter { !current.contains($0.id) }).sorted(by: InboxItem.newestFirst)
        }
        if includeNotes {
            if library.issues.isEmpty && snapshot.issues.isEmpty {
                if notes != library.items { notes = library.items }
            } else {
                let current = Set(library.items.map(\.id))
                notes = (library.items + notes.filter { !current.contains($0.id) }).sorted(by: InboxItem.newestFirst)
            }
        }
        let errors = snapshot.issues + library.issues + [operationError, syncError].compactMap { $0 }
        let message = errors.isEmpty ? nil : errors.joined(separator: "\n")
        if errorMessage != message { errorMessage = message }
        let signatures = Set(snapshot.items.map(signature))
        let hasNew = !signatures.subtracting(seen).isEmpty
        let nextSeen = snapshot.issues.isEmpty ? signatures : seen.union(signatures)
        if nextSeen != seen {
            seen = nextSeen
            defaults.set(Array(seen), forKey: "BrainInboxSeenItems")
        }
        if hasNew { pendingPrompt = true }
        if pendingPrompt, !items.isEmpty, onNewItems?() == true { pendingPrompt = false }
    }

    public func requestPromptOnOpen() {
        pendingPrompt = true
        Task { await refresh() }
    }

    public func connectDestination(_ url: URL, name: String? = nil) throws {
        guard !isMoving else { throw InboxFileError.changed }
        let url = url.standardizedFileURL
        guard url.resolvingSymlinksInPath().path != inboxURL.resolvingSymlinksInPath().path,
              !destinations.contains(where: { $0.url?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path }),
              (try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).isDirectory == true,
              try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw InboxFileError.invalidDestination
        }
        if let shared {
            updateShared { _ = try shared.add(url, name: name ?? url.lastPathComponent) }
            return
        }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: [.isDirectoryKey], relativeTo: nil)
        let destination = SavedDestination(id: UUID(), name: name ?? url.lastPathComponent, bookmark: bookmark)
        let next = saved + [destination]
        defaults.set(try JSONEncoder().encode(next), forKey: "BrainInboxDestinations")
        saved = next
        operationError = nil
        revision += 1
        restoreDestinations()
        onFoldersChanged?(connectedFolders)
        Task { await refresh() }
    }

    private func updateShared(_ edit: @escaping @Sendable () throws -> Void) {
        isMoving = true
        Task {
            do {
                try await Task.detached(priority: .utility, operation: edit).value
                operationError = nil
            } catch { report(error) }
            isMoving = false
            processPendingUndos()
            await reloadShared()
            await refresh()
        }
    }

    public func removeDestination(_ id: UUID) throws {
        guard !isMoving else { throw InboxFileError.changed }
        if let shared {
            updateShared { _ = try shared.remove(id) }
            return
        }
        let next = saved.filter { $0.id != id }
        defaults.set(try JSONEncoder().encode(next), forKey: "BrainInboxDestinations")
        saved = next
        operationError = nil
        revision += 1
        restoreDestinations()
        onFoldersChanged?(connectedFolders)
        Task { await refresh() }
    }

    public func move(_ item: InboxItem, to destination: InboxDestination) async -> URL? {
        guard !isMoving, let folder = destination.url else {
            report(InboxFileError.unavailable)
            return nil
        }
        isMoving = true
        revision += 1
        let root = inboxURL
        let journals = journalDirectory
        let scoped = [root, folder].filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
        let result = await Task.detached(priority: .userInitiated) {
            Result { try InboxFileStore.move(item, from: root, to: folder, journalDirectory: journals) }
        }.value
        isMoving = false
        processPendingUndos()
        switch result {
        case .success(let url):
            items.removeAll { $0.id == item.id }
            operationError = nil
            errorMessage = nil
            await refresh()
            return url
        case .failure(let error):
            report(error)
            if refreshRequested { Task { await refresh() } }
            return nil
        }
    }

    public func delete(_ item: InboxItem) async -> Bool {
        guard !isMoving, let folder = connectedFolders.first(where: { InboxFileStore.contains($0, item.url) }) else { return false }
        isMoving = true
        revision += 1
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let store = deletionStore
        let result = await Task.detached(priority: .userInitiated) { Result { try store.delete(item, from: folder) } }.value
        isMoving = false
        switch result {
        case .success(let entry):
            registerDeletionUndo(entry.id)
            items.removeAll { $0.id == item.id }
            notes.removeAll { $0.id == item.id }
            deletionStatus = "Moved to Recently Deleted"
            operationError = nil
            errorMessage = nil
            await refresh()
            processPendingUndos()
            return true
        case .failure(let error):
            report(error)
            // A completed park remains undoable even if its final receipt write failed.
            if let entries = try? store.pending() {
                for entry in entries where entry.originalURL == item.url { registerDeletionUndo(entry.id) }
            }
            await refresh()
            processPendingUndos()
            return false
        }
    }

    public func undoDelete() {
        guard !isMoving, deletionUndoManager.canUndo else { return }
        deletionUndoManager.undo()
        canUndoDeletion = deletionUndoManager.canUndo
    }

    private func registerDeletionUndo(_ id: UUID) {
        guard registeredDeletionIDs.insert(id).inserted else { return }
        deletionUndoManager.beginUndoGrouping()
        deletionUndoManager.registerUndo(withTarget: self) { owner in
            MainActor.assumeIsolated {
                owner.registeredDeletionIDs.remove(id)
                owner.pendingUndos.append(id)
                owner.processPendingUndos()
            }
        }
        deletionUndoManager.setActionName("Delete File")
        deletionUndoManager.endUndoGrouping()
        canUndoDeletion = true
    }

    private func processPendingUndos() {
        guard !undoTaskRunning, !isMoving, !pendingUndos.isEmpty else { return }
        undoTaskRunning = true
        isMoving = true
        revision += 1
        Task {
            while !pendingUndos.isEmpty {
                let id = pendingUndos.removeFirst()
                let store = deletionStore
                let result = await Task.detached(priority: .userInitiated) { Result { try store.restore(id) } }.value
                switch result {
                case .success(let file):
                    deletionStatus = "Restored \(file.lastPathComponent)"
                    operationError = nil
                    errorMessage = nil
                case .failure(let error):
                    report(error)
                    registerDeletionUndo(id)
                }
            }
            canUndoDeletion = deletionUndoManager.canUndo
            undoTaskRunning = false
            isMoving = false
            await refresh()
            processPendingUndos()
        }
    }

    public func report(_ error: Error) {
        operationError = error.localizedDescription
        errorMessage = operationError
    }

    private func signature(_ item: InboxItem) -> String {
        "\(item.url.path)|\(item.modifiedAt.timeIntervalSince1970)|\(item.byteCount)"
    }

    private func restoreDestinations() {
        for url in grantedURLs { url.stopAccessingSecurityScopedResource() }
        grantedURLs = []
        destinations = saved.map { entry in
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: entry.bookmark, options: [.withSecurityScope],
                                      relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return InboxDestination(id: entry.id, name: entry.name, url: nil)
            }
            if url.startAccessingSecurityScopedResource() { grantedURLs.append(url) }
            return InboxDestination(id: entry.id, name: entry.name, url: url.standardizedFileURL)
        }
    }
}
