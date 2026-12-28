import Foundation
import CryptoKit

#if os(macOS) || os(iOS)
/// Portable queue metadata. Folder grants and bookmarks belong to each device.
public struct InboxItem: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let modifiedAt: Date
    public let filenameDate: Date?
    public var sortDate: Date { filenameDate ?? modifiedAt }

    public static func newestFirst(_ left: Self, _ right: Self) -> Bool {
        if left.sortDate != right.sortDate { return left.sortDate > right.sortDate }
        if left.name != right.name { return left.name < right.name }
        return left.url.path < right.url.path
    }

    // The filename has no zone. Compare its printed calendar values consistently
    // across devices, including when iCloud has only downloaded the metadata.
    private static let timestamp = Date.ParseStrategy(
        format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt,
        calendar: Calendar(identifier: .gregorian), isLenient: false
    )

    static func dateInName(_ url: URL) -> Date? {
        guard ["md", "markdown", "txt"].contains(url.pathExtension.lowercased()) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let prefix = name.prefix(15)
        let separator = name.dropFirst(15).first
        guard separator == nil || separator == " ",
              prefix.wholeMatch(of: /[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01]) (?:[01][0-9]|2[0-3])[0-5][0-9]/) != nil else { return nil }
        return try? timestamp.parse(String(prefix))
    }

    public let byteCount: Int
    public let brainID: UUID?
    public let needsDownload: Bool
    public var name: String { url.lastPathComponent }
}

public struct InboxSnapshot: Sendable {
    public let items: [InboxItem]
    /// A partial scan must remain visible as an error, including inaccessible folders.
    public let issues: [String]
    public init(items: [InboxItem], issues: [String]) {
        self.items = items
        self.issues = issues
    }
}

public enum InboxFileError: Error, LocalizedError {
    case invalidDestination, changed, unavailable, ambiguousBinding, incompleteScan, unfinishedTransfer
    public var errorDescription: String? {
        switch self {
        case .unfinishedTransfer: "A previous move could not be confirmed. The source is retained. Check the destination before trying again."
        case .invalidDestination: "Choose an existing destination outside the selected file’s folder."
        case .changed: "This file changed. Refresh Inbox and try again."
        case .unavailable: "This file or folder is unavailable. Download it in Files or Finder, then try again."
        case .ambiguousBinding: "Several files have the same Brain recording ID. Keep one before reopening this recording."
        case .incompleteScan: "Some connected folders could not be checked. Restore access and try again."
        }
    }
}

/// Synchronous, coordinated local operations. Run scans on a background executor.
/// No configuration, bookmarks, text changes or audio are written into shared folders.
public enum InboxFileStore {
    public static func scan(inbox: URL, excluding destinations: [URL] = [], previous: [URL: InboxItem] = [:]) -> InboxSnapshot {
        let excludedSubtrees = destinations.filter {
            contains(inbox, $0) && $0.resolvingSymlinksInPath().path != inbox.resolvingSymlinksInPath().path
        }
        var items: [InboxItem] = []
        var issues: [String] = []
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: inbox, options: [.withoutChanges, .immediatelyAvailableMetadataOnly], error: &coordinationError) { root in
            guard isDirectory(root) else { issues.append("Unavailable folder — \(root.lastPathComponent)"); return }
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                .isPackageKey, .contentModificationDateKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                    issues.append("\(url.lastPathComponent) — \(error.localizedDescription)"); return true
                }) else { issues.append("Could not read \(root.lastPathComponent)"); return }
            for case let url as URL in enumerator {
                do {
                    let values = try url.resourceValues(forKeys: Set(keys))
                    if values.isSymbolicLink == true || values.isPackage == true || excludedSubtrees.contains(where: { contains($0, url) }) {
                        enumerator.skipDescendants(); continue
                    }
                    guard values.isRegularFile == true, !isServiceFile(url) else { continue }
                    let status = values.ubiquitousItemDownloadingStatus
                    let needsDownload = status != nil && status != .current && status != .downloaded
                    if let cached = previous[url.standardizedFileURL], cached.modifiedAt == values.contentModificationDate,
                       cached.byteCount == values.fileSize, cached.needsDownload == needsDownload {
                        items.append(cached)
                        continue
                    }
                    items.append(InboxItem(url: url.standardizedFileURL,
                        modifiedAt: values.contentModificationDate ?? .distantPast,
                        filenameDate: InboxItem.dateInName(url), byteCount: values.fileSize ?? 0,
                        brainID: needsDownload ? nil : brainID(at: url), needsDownload: needsDownload))
                } catch { issues.append("\(url.lastPathComponent) — \(error.localizedDescription)") }
            }
        }
        if let coordinationError { issues.append(coordinationError.localizedDescription) }
        return InboxSnapshot(items: items.sorted(by: InboxItem.newestFirst), issues: issues)
    }

    /// Only reads the frontmatter header. Generic files remain sortable.
    public static func brainID(at url: URL) -> UUID? {
        guard url.pathExtension.lowercased() == "md", let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384) else { return nil }
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 4)..<text.endIndex) else { return nil }
        return text[..<end.lowerBound].split(separator: "\n").first { $0.hasPrefix("brain_id: ") }
            .flatMap { UUID(uuidString: String($0.dropFirst("brain_id: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Resolves a recording moved on another device. Duplicate IDs require intervention.
    public static func locate(brainID: UUID, in folders: [URL]) throws -> URL? {
        var matches = Set<URL>()
        var issues: [String] = []
        for folder in Set(folders.map(\.standardizedFileURL)) {
            let snapshot = scan(inbox: folder)
            issues += snapshot.issues
            for item in snapshot.items where item.brainID == brainID { matches.insert(item.url) }
            // A cloud placeholder may contain the requested ID. Avoid recreating a second note.
            if snapshot.items.contains(where: \.needsDownload) { issues.append("Download connected notes first.") }
        }
        guard matches.count <= 1 else { throw InboxFileError.ambiguousBinding }
        guard !matches.isEmpty || issues.isEmpty else { throw InboxFileError.incompleteScan }
        return matches.first
    }

    /// Full user-requested text for reading, clipboard and system sharing.
    /// This never copies the bounded preview’s truncation notice.
    public static func readText(at url: URL) throws -> String {
        guard url.isFileURL else { throw InboxFileError.unavailable }
        let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw InboxFileError.unavailable }
        if let status = values.ubiquitousItemDownloadingStatus, status != .current && status != .downloaded {
            throw InboxFileError.unavailable
        }
        var result: Result<String, Error> = .failure(InboxFileError.unavailable)
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { file in
            result = Result { try String(contentsOf: file, encoding: .utf8) }
        }
        if let error { throw error }
        return try result.get()
    }

    /// User-facing Markdown body. Removes a complete Brain header with a valid UUID
    /// and valid shopping event comments on checkbox lines. Raw file bytes stay intact.
    /// Generic Markdown, including horizontal rules, is preserved.
    public static func userText(from raw: String) -> String {
        let unixText = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let normalized = unixText.hasPrefix("\u{feff}") ? String(unixText.dropFirst()) : unixText
        guard normalized.hasPrefix("---\n"),
              let end = normalized.range(of: "\n---\n", range: normalized.index(normalized.startIndex, offsetBy: 4)..<normalized.endIndex) else { return withoutShoppingMarkers(raw) }
        let header = normalized[..<end.lowerBound]
        guard header.split(separator: "\n").contains(where: { line in
            line.hasPrefix("brain_id: ") && UUID(uuidString: String(line.dropFirst("brain_id: ".count)).trimmingCharacters(in: .whitespaces)) != nil
        }) else { return withoutShoppingMarkers(raw) }
        let body = String(normalized[end.upperBound...])
        return withoutShoppingMarkers(body.hasPrefix("\n") ? String(body.dropFirst()) : body)
    }

    private static func withoutShoppingMarkers(_ text: String) -> String {
        guard text.contains("<!-- brain-recording:") else { return text }
        return text.components(separatedBy: "\n").map { line in
            let carriage = line.hasSuffix("\r") ? "\r" : ""
            let content = carriage.isEmpty ? line : String(line.dropLast())
            guard content.hasPrefix("- [ ] ") || content.hasPrefix("- [x] "),
                  content.hasSuffix(" -->"),
                  let marker = content.range(of: " <!-- brain-recording:", options: .backwards),
                  UUID(uuidString: String(content[marker.upperBound...].dropLast(4))) != nil else { return line }
            return String(content[..<marker.lowerBound]) + carriage
        }.joined(separator: "\n")
    }

    public static func readNoteText(at url: URL) throws -> String {
        userText(from: try readText(at: url))
    }

    public static func textPreview(of item: InboxItem) throws -> String? {
        guard !item.needsDownload else { throw InboxFileError.unavailable }
        guard ["md", "txt", "markdown"].contains(item.url.pathExtension.lowercased()) else { return nil }
        var result: Result<String, Error> = .failure(InboxFileError.unavailable)
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: item.url, options: [], error: &error) { url in
            result = Result {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 262_144) ?? Data()
                let text = String(decoding: data, as: UTF8.self)
                return item.byteCount > data.count ? text + "\n\n[Preview limited to 256 KiB. Use Open Full File to read the complete text.]" : text
            }
        }
        if let error { throw error }
        return try result.get()
    }

    /// Never overwrites a destination. A collision gets an explicit numbered filename.
    /// Staging keeps cross-volume copies whole. The source is removed only after verification.
    /// `committing` records the verified target before source cleanup, including on
    /// recovery. Throwing retains the source and allows retry against the same target.
    @discardableResult
    public static func move(_ item: InboxItem, from inbox: URL, to destination: URL, journalDirectory: URL? = nil,
                            committing: (@Sendable (URL) throws -> Void)? = nil) throws -> URL {
        guard !item.needsDownload, contains(inbox, item.url),
              destination.resolvingSymlinksInPath().standardizedFileURL.path != inbox.resolvingSymlinksInPath().standardizedFileURL.path,
              destination.resolvingSymlinksInPath().standardizedFileURL.path != item.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path, isDirectory(destination),
              try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw InboxFileError.invalidDestination
        }
        var result: Result<URL, Error> = .failure(InboxFileError.unavailable)
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: item.url, options: .forMoving,
            writingItemAt: destination, options: .forMerging, error: &error) { source, folder in
            result = Result {
                let fm = FileManager.default
                let values = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, values.fileSize == item.byteCount,
                      values.contentModificationDate == item.modifiedAt else { throw InboxFileError.changed }
                let journalRoot = journalDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Brain/InboxTransfers", isDirectory: true)
                try fm.createDirectory(at: journalRoot, withIntermediateDirectories: true)
                let key = SHA256.hash(data: Data(source.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
                let journalURL = journalRoot.appendingPathComponent(key + ".json")
                var transfer: Transfer
                if fm.fileExists(atPath: journalURL.path) {
                    transfer = try JSONDecoder().decode(Transfer.self, from: Data(contentsOf: journalURL))
                    guard transfer.source == source, transfer.destination == folder,
                          transfer.digest == (try digest(source)) else { throw InboxFileError.unfinishedTransfer }
                    let hasStaging = fm.fileExists(atPath: transfer.staging.path)
                    let hasTarget = fm.fileExists(atPath: transfer.target.path)
                    if !hasStaging && transfer.phase != "prepared" {
                        guard hasTarget, try digest(transfer.target) == transfer.digest else { throw InboxFileError.unfinishedTransfer }
                        try committing?(transfer.target)
                        try fm.removeItem(at: source)
                        try? fm.removeItem(at: journalURL)
                        return transfer.target
                    }
                    // Own staging still exists, or copying has not started. Publication cannot
                    // have completed. A filename claimed by another writer can be replanned.
                    if hasTarget {
                        transfer.target = availableURL(for: source.lastPathComponent, in: folder)
                        try JSONEncoder().encode(transfer).write(to: journalURL, options: .atomic)
                    }
                } else {
                    transfer = Transfer(source: source, destination: folder,
                        target: availableURL(for: source.lastPathComponent, in: folder),
                        staging: folder.appendingPathComponent(".brain-incomplete-\(UUID().uuidString)"),
                        digest: try digest(source))
                    try JSONEncoder().encode(transfer).write(to: journalURL, options: .atomic)
                }
                let stagingExists = fm.fileExists(atPath: transfer.staging.path)
                if try !stagingExists || digest(transfer.staging) != transfer.digest {
                    if stagingExists { try fm.removeItem(at: transfer.staging) }
                    try fm.copyItem(at: source, to: transfer.staging)
                    guard try sameBytes(source, transfer.staging) else { throw InboxFileError.changed }
                }
                // Persist publication intent before the atomic rename. Missing target and
                // staging after this point is ambiguous and cannot cause a second delivery.
                transfer.phase = "publishing"
                try JSONEncoder().encode(transfer).write(to: journalURL, options: .atomic)
                try fm.moveItem(at: transfer.staging, to: transfer.target)
                guard try digest(source) == transfer.digest else { throw InboxFileError.changed }
                try committing?(transfer.target)
                try fm.removeItem(at: source)
                try? fm.removeItem(at: journalURL)
                return transfer.target
            }
        }
        if let error { throw error }
        return try result.get()
    }

    public static func contains(_ folder: URL, _ file: URL) -> Bool {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func isServiceFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["tmp", "partial", "part", "download", "crdownload", "icloud"].contains(ext)
    }

    private static func availableURL(for name: String, in folder: URL) -> URL {
        let original = folder.appendingPathComponent(name)
        var target = original
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path)
            || (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            let stem = original.deletingPathExtension().lastPathComponent
            let ext = original.pathExtension.isEmpty ? "" : "." + original.pathExtension
            target = folder.appendingPathComponent("\(stem) (\(suffix))\(ext)")
            suffix += 1
        }
        return target
    }

    private struct Transfer: Codable {
        let source: URL
        let destination: URL
        var target: URL
        let staging: URL
        let digest: String
        // nil from an earlier preview journal is conservatively treated as publishing.
        var phase: String? = "prepared"
    }

    private static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sameBytes(_ first: URL, _ second: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: first)
        defer { try? a.close() }
        let b = try FileHandle(forReadingFrom: second)
        defer { try? b.close() }
        while true {
            let x = try a.read(upToCount: 1_048_576) ?? Data()
            let y = try b.read(upToCount: 1_048_576) ?? Data()
            if x != y { return false }
            if x.isEmpty { return true }
        }
    }
}
#endif
