#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A device-local destination. Only the direct Drive API mode confirms cloud delivery.
public actor DriveTranscriptCopies {
    public static let shared = DriveTranscriptCopies()
    public static let watchRevocation = Notification.Name("BrainWatchDriveRevoked")
    private static let destinationKey = "BrainDriveDestination.v1"
    public static var enabled: Bool { UserDefaults.standard.data(forKey: destinationKey) != nil }
    public static var verifiedMode: Bool { shared.destination?.cloud != nil }
    static let statusKey = "BrainDriveStatus.v1"
    static let pathKey = "BrainDrivePath.v1"

    private struct Destination: Codable {
        let since: Date
        let bookmark: Data
        let id: UUID
        // Missing on earlier, completed-only folder grants.
        let watchMode: WatchMode?
        var cloud: String? = nil
    }
    public enum WatchMode: String, Codable, Sendable { case sessions, journal }
    private nonisolated let suite: String?
    private nonisolated var defaults: UserDefaults {
        suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }
    private nonisolated let root: URL
    private nonisolated let staging = NSLock()

    // The commerce check is independent of permission to notify an assistant.
    private let streamThrough: @Sendable () async -> Date?
    init(root: URL? = nil, suite: String? = nil,
         streamThrough: @escaping @Sendable () async -> Date? = { await BrainTrigger.streamThrough() },
         alert: @escaping @Sendable (DriveWatchUpdate) async -> Void = { update in
             await BrainTrigger.shared.saved(update)
         }) {
        self.streamThrough = streamThrough
        self.alert = alert
        self.suite = suite
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "BrainDrivePending")
    }

    private nonisolated var destination: Destination? {
        guard let data = defaults.data(forKey: Self.destinationKey) else { return nil }
        return try? JSONDecoder().decode(Destination.self, from: data)
    }

    private nonisolated func status(_ text: String) { defaults.set(text, forKey: Self.statusKey) }


    private var remote: DriveRemote?
    private var draining = false
    private var rescan = false
    private var prioritySession: UUID?
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var timer: Task<Void,Never>?
    private var retryDelay = 2
    private let alert: @Sendable (DriveWatchUpdate) async -> Void

    func connect(tokens: DriveOAuth.Tokens) async throws {
        let previous = destination
        guard previous == nil || previous?.cloud != nil, let refresh = tokens.refresh_token else { throw DriveFailure.signIn }
        let id = previous?.id ?? UUID()
        let api = DriveRemote(id:id,tokens:tokens)
        let cloud = try await api.folder(existing:previous?.cloud)
        guard destination?.id == previous?.id else { throw DriveFailure.cancelled }
        try DriveOAuth.save(refresh,id:id)
        try activate(id:id,cloud:cloud,api:api,since:previous?.since ?? Date())
        await retry()
    }

    func activate(id: UUID, cloud: String, api: DriveRemote, since: Date) throws {
        let grant = Destination(since:since,bookmark:Data(),id:id,watchMode:.sessions,cloud:cloud)
        defaults.set(try JSONEncoder().encode(grant),forKey:Self.destinationKey)
        defaults.set("Google Drive / Brain",forKey:Self.pathKey)
        remote = api
        status("Connected. New transcripts will be verified on Google Drive.")
    }

    // Both the direct Watch path and phone fallback reserve the same durable ID.
    // The actor can re-enter during generateIds, so always check the disk again.
    private func reserve(_ url: URL, grant: Destination, api: DriveRemote) async throws -> DriveRemote.Receipt {
        if let existing = try? Data(contentsOf: url) {
            return try JSONDecoder().decode(DriveRemote.Receipt.self, from: existing)
        }
        let new = try await api.reserve()
        guard destination?.id == grant.id else { throw DriveFailure.cancelled }
        if FileManager.default.fileExists(atPath: url.path) {
            return try JSONDecoder().decode(DriveRemote.Receipt.self, from: Data(contentsOf: url))
        }
        try JSONEncoder().encode(new).write(to: url, options: .atomic)
        return new
    }

    public func liveGrant(for request: WatchDriveRequest) async throws -> WatchDriveGrant {
        guard let through = await streamThrough(), through > Date(),
              let grant = destination, let folder = grant.cloud, request.started >= grant.since,
              request.started.timeIntervalSinceNow < 60,
              request.renewing != nil || request.resume != nil || request.started.timeIntervalSinceNow > -120 else { throw DriveFailure.cancelled }
        let api = remote ?? DriveRemote(id: grant.id)
        remote = api
        let url = try prepare(grant).appending(path: request.session.uuidString + ".drive")
        let (access, expires) = try await api.liveAccess()
        guard destination?.id == grant.id else { throw DriveFailure.cancelled }
        if (request.renewing != nil || request.resume != nil) && !FileManager.default.fileExists(atPath: url.path) { throw DriveFailure.cancelled }
        let state = try await reserve(url, grant: grant, api: api)
        if let file = request.renewing, file != state.fileID { throw DriveFailure.cancelled }
        if let cursor = request.resume {
            guard cursor.count > 0, state.number == cursor.count, state.confirmedHash == cursor.digest
            else { throw DriveFailure.unconfirmed }
        } else if request.renewing == nil && state.number != 0 { throw DriveFailure.cancelled }
        guard through > Date() else { throw DriveFailure.cancelled }
        return WatchDriveGrant(session: request.session, started: request.started, folder: folder, file: state.fileID,
                               access: access, expires: min(expires, through), resume: request.resume)
    }

    public nonisolated func valid(_ grant: WatchDriveGrant) -> Bool {
        guard let current = destination else { return false }
        return current.cloud == grant.folder && grant.started >= current.since && grant.expires > Date()
    }

    private func deliver(_ pending: URL, grant: Destination, api: DriveRemote, live: Bool) async throws {
        guard let folder = grant.cloud else { throw DriveFailure.cancelled }
        let base = pending.deletingLastPathComponent()
        let update: DriveWatchUpdate
        let body: Data
        let name: String
        var verified: WatchDriveProof?
        let watch = pending.pathExtension == "watch"
        if watch {
            let phrase = try JSONDecoder().decode(DriveWatchPhrase.self, from:Data(contentsOf:pending))
            update = DriveWatchUpdate(id:phrase.id,started:phrase.started,number:phrase.index+1,final:phrase.final)
            name = phrase.filename
            verified = phrase.verified
        } else {
            name = pending.lastPathComponent
            let stem = pending.deletingPathExtension().lastPathComponent
            let header = try FileHandle(forReadingFrom: pending)
            defer { try? header.close() }
            let prefix = Data("Brain transcript\nStarted: ".utf8)
            guard let uuid = UUID(uuidString:String(stem.suffix(36))),
                  let start = try header.read(upToCount: 128), start.starts(with: prefix),
                  let stamp = String(bytes:start.dropFirst(prefix.count).prefix(while: { $0 != 10 }), encoding:.utf8)
            else { throw DriveFailure.unconfirmed }
            let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds:true)
            guard let date = (try? fractional.parse(stamp)) ?? ISO8601DateFormatter().date(from:stamp) else {
                throw DriveFailure.unconfirmed
            }
            update = DriveWatchUpdate(id:uuid,started:date,number:1,final:true)
        }
        let stateFile = base.appending(path:update.id.uuidString + ".drive")
        let fm = FileManager.default
        let state: DriveRemote.Receipt
        if fm.fileExists(atPath:stateFile.path) {
            state = try JSONDecoder().decode(DriveRemote.Receipt.self,from:Data(contentsOf:stateFile))
        } else {
            // A later WC transfer can arrive first. Do not reserve another file
            // or send out of order while waiting for the start of this session.
            guard update.number == 1 || (watch && update.final && !live) else { throw DriveFailure.unconfirmed }
            guard verified == nil else { throw DriveFailure.unconfirmed }
            state = try await reserve(stateFile, grant: grant, api: api)
        }
        let local = base.appending(path:"Staging",directoryHint:.isDirectory)
        var folded = [URL]()
        if state.number < update.number {
            let completedOnly = watch && update.final && !live
            guard update.number == state.number + 1 || completedOnly else { throw DriveFailure.unconfirmed }
            if watch {
                try fm.createDirectory(at:local,withIntermediateDirectories:true)
                // Join queued phrases only in private staging. A missing part aborts
                // the write. The receipt makes a retry after a crash idempotent.
                if completedOnly {
                    for index in state.number..<(update.number - 1) {
                        let url = base.appending(path: update.id.uuidString + String(format: "-%012lld.watch", Int64(index)))
                        let part = try JSONDecoder().decode(DriveWatchPhrase.self, from: Data(contentsOf: url))
                        guard part.id == update.id, part.index == index, part.started == update.started, !part.final else {
                            throw DriveFailure.unconfirmed
                        }
                        _ = try DriveWatchJournal.deliver(url, to: local, singleFile: false, privateSpool: true)
                        folded.append(url)
                    }
                }
                _ = try DriveWatchJournal.deliver(pending, to: local, singleFile: false, privateSpool: true)
                body = try Data(contentsOf:local.appending(path:name))
            } else { body = try Data(contentsOf:pending) }
            let receipt: DriveRemote.Receipt
            if let verified {
                // The Watch has already read back this revision. By the time WC
                // delivers it Drive may be many revisions ahead. Never roll it back.
                guard verified.file == state.fileID, verified.digest == DriveRemote.checksum(body) else {
                    throw DriveFailure.remoteChanged
                }
                receipt = DriveRemote.Receipt(fileID: state.fileID, confirmedHash: verified.digest, number: update.number)
            } else if watch {
                // A stalled request from one session must not monopolize
                // all available background execution time on iPhone.
                receipt = try await WatchDeliveryBudget.run(until: .now + .seconds(7)) {
                    try await api.confirm(body, name: name, folder: folder, previous: state,
                                          session: update.id, part: update.number)
                }
            } else {
                receipt = try await api.confirm(body,name:name,folder:folder,previous:state,session:update.id,part:update.number)
            }
            guard destination?.id == grant.id else { throw DriveFailure.cancelled }
            // Persist the alert before marking this revision delivered. Retries are idempotent on the server.
            if live && verified?.alerted != true { await alert(update) }
            guard destination?.id == grant.id else { throw DriveFailure.cancelled }
            try JSONEncoder().encode(receipt).write(to:stateFile,options:.atomic)
        }
        for url in folded { try? fm.removeItem(at: url) }
        if watch && update.final { try? fm.removeItem(at:local.appending(path:name)) }
        try fm.removeItem(at:pending)
    }

    private func sync(_ grant: Destination) async {
        if draining {
            rescan = true
            // Keep the receiving iPhone's background task alive until this
            // pass has also seen the newly arrived phrase.
            await withCheckedContinuation { waiters.append($0) }
            return
        }
        draining = true
        defer {
            draining = false
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        timer?.cancel()
        timer = nil
        let api = remote ?? DriveRemote(id:grant.id)
        remote = api
        let base = root.appending(path:grant.id.uuidString)
        var issue: String?
        var foundWork = false
        var madeProgress = false
        repeat {
            rescan = false
            let preferred = prioritySession.map { $0.uuidString + "-" }
            prioritySession = nil
            guard destination?.id == grant.id else { return }
            do {
                let jobs = try FileManager.default.contentsOfDirectory(at:base,includingPropertiesForKeys:nil)
                    .filter { $0.pathExtension == "watch" || $0.pathExtension == "txt" }
                    .sorted {
                        let lhs = $0.lastPathComponent, rhs = $1.lastPathComponent
                        if let preferred, lhs.hasPrefix(preferred) != rhs.hasPrefix(preferred) {
                            return lhs.hasPrefix(preferred)
                        }
                        return lhs < rhs
                    }
                guard !jobs.isEmpty else { break }
                let through = await streamThrough()
                var held = false
                var blocked = Set<String>()
                issue = nil
                for job in jobs {
                    guard destination?.id == grant.id else { return }
                    let group = job.pathExtension == "watch" ? String(job.lastPathComponent.prefix(36)) : job.lastPathComponent
                    if let latest = prioritySession, latest.uuidString != group { break }
                    if blocked.contains(group) { continue }
                    do {
                        let live = (through ?? .distantPast) > Date()
                        if !live && job.pathExtension == "watch" {
                            let part = try JSONDecoder().decode(DriveWatchPhrase.self, from: Data(contentsOf: job))
                            if !part.final && part.verified == nil {
                                // Replayed parts of an already committed file can be discarded.
                                let url = base.appending(path: part.id.uuidString + ".drive")
                                if let bytes = try? Data(contentsOf: url),
                                   let prior = try? JSONDecoder().decode(DriveRemote.Receipt.self, from: bytes),
                                   prior.number > part.index { try? FileManager.default.removeItem(at: job) }
                                else { held = true }
                                continue
                            }
                        }
                        foundWork = true
                        try await deliver(job, grant: grant, api: api, live: live)
                        madeProgress = true
                    }
                    catch {
                        blocked.insert(group)
                        switch error {
                        case DriveFailure.remoteChanged: issue = "Drive file changed or shared. Check your private Brain folder."
                        case DriveFailure.signIn: issue = "Reconnect Google Drive to resume pending copies."
                        default: issue = "Waiting for Google Drive confirmation. Will retry automatically."
                        }
                    }
                }
                if held && !foundWork && issue == nil { status("Watch transcript will upload after Stop.") }
            } catch { issue = "Check storage for pending copies." }
            // An unrelated conflict must not suppress a rescan requested by
            // Watch during an upload. Only an incoming request sets rescan.
        } while rescan
        guard destination?.id == grant.id else { return }
        if foundWork || issue != nil { status(issue ?? "Verified on Google Drive.") }
        if madeProgress { retryDelay = 2 }
        if issue != nil {
            let seconds = retryDelay
            retryDelay = min(300,seconds*2)
            timer = Task { [weak self] in
                do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
                await self?.retry()
            }
        } else { retryDelay = 2 }
    }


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
        status(watchMode == .journal ? "Apple Watch journal" : "Connected to folder.")
    }

    public func disable() {
        staging.lock()
        defer { staging.unlock() }
        timer?.cancel()
        timer = nil
        if let grant = destination {
            if grant.cloud != nil {
                let api = remote
                remote = nil
                DriveOAuth.forget(grant.id)
                Task { await api?.cancel(); await BrainTrigger.shared.stopLocal() }
            }
            try? FileManager.default.removeItem(at: root.appending(path: grant.id.uuidString))
        }
        defaults.removeObject(forKey: Self.destinationKey)
        #if os(iOS)
        NotificationCenter.default.post(name: Self.watchRevocation, object: nil)
        #endif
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
                                       from: Date?, to: Date?, requireVerifiedDrive: Bool = false,
                                       verified: WatchDriveProof? = nil) throws -> Bool {
        staging.lock()
        defer { staging.unlock() }
        guard let grant = destination, grant.watchMode != nil, started >= grant.since,
              !requireVerifiedDrive || grant.cloud != nil else { return false }
        guard (0..<1_000_000_000_000).contains(index), text.utf8.count < 48000,
              final || !text.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let phrase = DriveWatchPhrase(id: id, started: started, index: index, text: text, final: final, from: from, to: to, verified: verified)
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

    /// A file in the local spool is not a cloud receipt. Stop requiring one
    /// when the user disables Drive or switches grants during a delivery.
    public func awaitingWatchConfirmation(id: UUID, started: Date, index: Int) async -> Bool {
        guard let grant = destination, grant.cloud != nil, started >= grant.since else { return false }
        let folder = root.appending(path: grant.id.uuidString)
        let pending = folder.appending(path: id.uuidString + String(format: "-%012lld.watch", Int64(index)))
        if let bytes = try? Data(contentsOf: pending),
           let part = try? JSONDecoder().decode(DriveWatchPhrase.self, from: bytes),
           !part.final, part.verified == nil, (await streamThrough() ?? .distantPast) <= Date() {
            // The phone already owns both a durable queue item and the Inbox line.
            return false
        }
        let file = folder.appending(path: id.uuidString + ".drive")
        guard let data = try? Data(contentsOf: file),
              let receipt = try? JSONDecoder().decode(DriveRemote.Receipt.self, from: data) else { return true }
        return receipt.confirmedHash == nil || receipt.number <= index
    }

    /// Ordinary recordings and legacy folder grants export only on completion.
    public func enqueue(id: UUID, started: Date, source: String, text: String) async {
        guard let grant = destination, grant.watchMode != .journal, started >= grant.since, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let folder = try prepare(grant)
            let stamp = ISO8601DateFormatter().string(from: started)
            let name = "Brain \(stamp.replacingOccurrences(of: ":", with: "-")) \(id.uuidString.lowercased()).txt"
            let exactStart = grant.cloud == nil ? stamp : started.ISO8601Format(.init(includingFractionalSeconds:true))
            let data = Data("Brain transcript\nStarted: \(exactStart)\nSource: \(source)\n\n\(text)\n".utf8)
            try Self.writeOnce(data, to: folder.appending(path: name))
        } catch {
            status("Could not queue this copy. Your Inbox note is safe.")
            return
        }
        await retry()
    }

    public func retry(prioritizing session: UUID? = nil) async {
        guard let grant = destination else { return }
        let folder = root.appending(path: grant.id.uuidString)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        if grant.cloud != nil {
            if let session { prioritySession = session }
            await sync(grant)
            return
        }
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
            // Folder-provider and single-journal exports follow the same plan.
            let through = await streamThrough()
            guard destination?.id == grant.id else { return }
            let finished = Set(files.compactMap { url -> UUID? in
                guard url.pathExtension == "watch", let data = try? Data(contentsOf: url),
                      let part = try? JSONDecoder().decode(DriveWatchPhrase.self, from: data), part.final else { return nil }
                return part.id
            })
            var held = false
            var pending = 0
            for file in files {
                do {
                    if file.pathExtension == "watch" {
                        if (through ?? .distantPast) <= Date() {
                            let phrase = try JSONDecoder().decode(DriveWatchPhrase.self, from: Data(contentsOf: file))
                            guard finished.contains(phrase.id) else { held = true; continue }
                        }
                        _ = try DriveWatchJournal.deliver(file, to: url, singleFile: journal)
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
            if held && pending == 0 { status("Watch transcript will upload after Stop."); return }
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
    @State private var confirm = false
    @State private var picking = false
    @State private var journal = false
    @State private var issue = false
    public init() {}

    public var body: some View {
        Section("Google Drive") {
            if path.isEmpty || status.hasPrefix("Reconnect Google Drive") {
                DriveLoginButton(reconnecting: !path.isEmpty)
            }
            if path.isEmpty {
                LabeledContent("Inbox") {
                    Menu("Google Drive/Brain") {
                        Text("Connect to save new transcripts to Google Drive.")
                        Button("Choose Google Drive Folder…") { journal = false; picking = true }
                        #if os(iOS)
                        Button("Choose Watch Journal…") { journal = true; picking = true }
                        #endif
                        Text("Manual exports do not trigger alerts.")
                    }
                    .accessibilityIdentifier("brain.drive.location")
                }
            } else {
                LabeledContent("Inbox", value: DriveTranscriptCopies.verifiedMode ? "Google Drive/Brain" : path)
                    .textSelection(.enabled)
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
                Button("Disconnect", role: .destructive) { confirm = true }
                    .accessibilityIdentifier("brain.drive.disconnect")
            }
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
        .confirmationDialog("Disconnect Google Drive?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await DriveTranscriptCopies.shared.disable() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This discards pending uploads and stops alerts on this device. Your Inbox and existing Drive files stay in place.")
        }
        BrainTriggerView()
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
