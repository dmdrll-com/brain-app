import CryptoKit
import BrainCore
import Foundation
import SwiftUI

@MainActor
final class InboxController: ObservableObject {
    @Published private(set) var items: [InboxItem] = []
    @Published private(set) var issues: [String] = []
    @Published private(set) var destinations: [InboxDestination] = []
    private var shared: SharedFolders?
    private var scanID = UUID()

    func invalidateInbox() {
        scanID = UUID()
        items = []
        destinations = []
        shared = nil
        issues = []
    }

    func nativePreviewAccess() throws -> InboxPreviewAccess {
        InboxPreviewAccess(scope: try RecordingDestinations.inboxFolder().scope)
    }

    func refresh() async {
        let id = UUID()
        scanID = id
        do {
            let inbox = try RecordingDestinations.inboxFolder()
            let grant = try SharedFolders.restore()
            var folders: [InboxDestination] = []
            var folderIssues: [String] = []
            do {
                if let grant {
                    let entries = try await Task.detached(priority: .utility) { try grant.read() }.value
                    for entry in entries {
                        do {
                            let bookmark = try InboxFolderAccess.bookmark(for: grant.resolve(entry))
                            folders.append(InboxDestination(id: entry.id, name: entry.name, bookmark: bookmark))
                        } catch { folderIssues.append(entry.name + " — " + error.localizedDescription) }
                    }
                } else {
                    folders = try InboxFolderAccess.destinations()
                }
            } catch { folderIssues.append("Check connected folders in Settings. " + error.localizedDescription) }
            guard id == scanID else { return }
            shared = grant
            destinations = folders
            let excluded = folders.compactMap { try? InboxFolderAccess.resolve($0.bookmark) }
            let create = RecordingDestinations.usesDefaultInbox
            let snapshot = try await Task.detached(priority: .userInitiated) {
                let access = inbox.scope?.startAccessingSecurityScopedResource() ?? false
                defer { if access { inbox.scope?.stopAccessingSecurityScopedResource() } }
                if create {
                    try FileManager.default.createDirectory(at: inbox.folder, withIntermediateDirectories: true)
                }
                return InboxFileStore.scan(inbox: inbox.folder, excluding: excluded)
            }.value
            guard id == scanID else { return }
            items = snapshot.items
            issues = snapshot.issues + folderIssues
        } catch {
            guard id == scanID else { return }
            items = []
            destinations = []
            issues = ["Inbox is unavailable. Check its folder in Settings. " + error.localizedDescription]
        }
    }

    func preview(_ item: InboxItem) async throws -> String? {
        try await readInboxNote(item, previewOnly: true)
    }

    func readInboxNote(_ item: InboxItem, previewOnly: Bool = false) async throws -> String? {
        let inbox = try RecordingDestinations.inboxFolder()
        return try await Task.detached(priority: .userInitiated) {
            let access = inbox.scope?.startAccessingSecurityScopedResource() ?? false
            defer { if access { inbox.scope?.stopAccessingSecurityScopedResource() } }
            guard InboxFileStore.contains(inbox.folder, item.url) else { throw InboxFileError.unavailable }
            try await Self.downloadIfNeeded(item)
            if previewOnly && !item.needsDownload {
                return try InboxFileStore.textPreview(of: item).map(InboxFileStore.userText)
            }
            guard ["md", "markdown", "txt"].contains(item.url.pathExtension.lowercased()) else { return nil }
            return try InboxFileStore.readNoteText(at: item.url)
        }.value
    }

    nonisolated private static func downloadIfNeeded(_ item: InboxItem) async throws {
        guard item.needsDownload else { return }
        try FileManager.default.startDownloadingUbiquitousItem(at: item.url)
        for _ in 0..<60 {
            try Task.checkCancellation()
            var url = item.url
            url.removeAllCachedResourceValues()
            let status = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
            if status == .current || status == .downloaded { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw URLError(.timedOut)
    }

    func browse(_ destination: InboxDestination) async throws -> InboxSnapshot {
        let folder = try InboxFolderAccess.resolve(destination.bookmark)
        return await Task.detached(priority: .userInitiated) {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            return InboxFileStore.scan(inbox: folder)
        }.value
    }

    func read(_ item: InboxItem, in destination: InboxDestination) async throws -> String? {
        guard ["md", "markdown", "txt"].contains(item.url.pathExtension.lowercased()) else { return nil }
        let folder = try InboxFolderAccess.resolve(destination.bookmark)
        return try await Task.detached(priority: .userInitiated) {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            guard InboxFileStore.contains(folder, item.url) else { throw InboxFileError.unavailable }
            try await Self.downloadIfNeeded(item)
            return try InboxFileStore.readNoteText(at: item.url)
        }.value
    }
}

final class InboxPreviewAccess {
    private let scope: URL?
    private let accessed: Bool

    init(scope: URL?) {
        self.scope = scope
        accessed = scope?.startAccessingSecurityScopedResource() ?? false
    }

    deinit {
        if accessed { scope?.stopAccessingSecurityScopedResource() }
    }
}

extension InboxController {
    func watchPage(_ request: NoteRequest) async throws -> NotePage {
        guard request.offset >= 0 else { throw InboxFileError.unavailable }
        await refresh()
        var list = items.map { ($0, Optional<InboxDestination>.none) }
        var incomplete = !issues.isEmpty
        if !request.inboxOnly {
            for folder in destinations {
                do {
                    let snapshot = try await browse(folder)
                    list += snapshot.items.map { ($0, Optional(folder)) }
                    if !snapshot.issues.isEmpty { incomplete = true }
                } catch { incomplete = true }
            }
        }
        var seen = Set<URL>()
        var rows: [(NotePage.Entry, @MainActor () async throws -> String?, Date)] = []
        for (item, folder) in list {
            guard ["md", "txt", "markdown"].contains(item.url.pathExtension.lowercased()),
                  seen.insert(item.url.standardizedFileURL).inserted else { continue }
            let key = item.url.standardizedFileURL.path + "|" + String(item.modifiedAt.timeIntervalSince1970)
            let id = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            rows.append((NotePage.Entry(id: id, title: item.name), {
                if let folder { return try await self.read(item, in: folder) }
                return try await self.readInboxNote(item)
            }, item.sortDate))
        }
        if !request.inboxOnly {
            let ids = Set(list.compactMap { $0.0.brainID })
            for record in MobileRecordingController.shared.recordings where !record.exported &&
                record.exportedToInbox != true && !ids.contains(record.id) {
                guard let text = record.transcript, !text.isEmpty else { continue }
                rows.append((NotePage.Entry(id: record.id.uuidString, title: String(text.prefix(64))),
                             { text }, record.startedAt))
            }
        }
        if let id = request.id {
            guard let row = rows.first(where: { $0.0.id == id }), let text = try await row.1() else {
                throw InboxFileError.unavailable
            }
            let chunk = String(text.unicodeScalars.dropFirst(request.offset).prefix(3000))
            let end = request.offset + chunk.unicodeScalars.count
            return NotePage(text: chunk, next: end < text.unicodeScalars.count ? end : nil)
        }
        rows.sort {
            if $0.2 != $1.2 { return $0.2 > $1.2 }
            if $0.0.title != $1.0.title { return $0.0.title < $1.0.title }
            return $0.0.id < $1.0.id
        }
        let page = rows.dropFirst(request.offset).prefix(20).map { $0.0 }
        let end = request.offset + page.count
        return NotePage(entries: page, next: end < rows.count ? end : nil,
                        issue: incomplete ? "Check folder access on iPhone." : nil)
    }
}
