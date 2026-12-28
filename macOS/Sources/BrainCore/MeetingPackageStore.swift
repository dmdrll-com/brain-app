import Foundation

public enum MeetingPackageStoreError: Error, Equatable, Sendable {
    case packageAlreadyExists(MeetingID)
    case packageMissing(MeetingID)
}

public struct MeetingPackageStore: Sendable {
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func create(_ record: MeetingRecord) throws -> URL {
        let packageURL = packageURL(for: record.id)
        guard !FileManager.default.fileExists(atPath: packageURL.path) else {
            throw MeetingPackageStoreError.packageAlreadyExists(record.id)
        }
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try save(record, packageURL: packageURL)
        return packageURL
    }

    public func save(_ record: MeetingRecord, packageURL: URL? = nil) throws {
        let destination = packageURL ?? self.packageURL(for: record.id)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw MeetingPackageStoreError.packageMissing(record.id)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        try data.write(to: destination.appendingPathComponent("record.json"), options: .atomic)
    }

    public func load(_ id: MeetingID) throws -> MeetingRecord {
        let packageURL = packageURL(for: id)
        let recordURL = packageURL.appendingPathComponent("record.json")
        guard FileManager.default.fileExists(atPath: recordURL.path) else {
            throw MeetingPackageStoreError.packageMissing(id)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MeetingRecord.self, from: Data(contentsOf: recordURL))
    }

    /// Import through a staging directory so a retry never observes a half package.
    /// The selected source remains untouched and existing recording IDs win.
    public func importPackage(from source: URL) throws -> Bool {
        let sourceValues = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard sourceValues.isDirectory == true, sourceValues.isSymbolicLink != true,
              let uuid = UUID(uuidString: source.lastPathComponent) else { throw CocoaError(.fileReadCorruptFile) }
        let id = MeetingID(rawValue: uuid)
        let destination = packageURL(for: id)
        if FileManager.default.fileExists(atPath: destination.path) { return false }
        let sourceStore = MeetingPackageStore(rootURL: source.deletingLastPathComponent())
        guard try sourceStore.load(id).id == id else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let staging = rootURL.appendingPathComponent(".import-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: source, to: staging)
        let stagingValues = try staging.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard stagingValues.isDirectory == true, stagingValues.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        guard let files = FileManager.default.enumerator(at: staging,
            includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) else { throw CocoaError(.fileReadUnknown) }
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let copied = try decoder.decode(MeetingRecord.self, from: Data(contentsOf: staging.appendingPathComponent("record.json")))
        guard copied.id == id, copied.audioEvidence.allSatisfy({ evidence in
            !evidence.relativePath.hasPrefix("/") && !evidence.relativePath.split(separator: "/").contains("..")
        }) else { throw CocoaError(.fileReadCorruptFile) }
        // Imported recordings get a note in this device's configured folder.
        // Never follow a different device's persisted folder grant.
        let importedNoteReference = staging.appendingPathComponent("transcript-file.json")
        if FileManager.default.fileExists(atPath: importedNoteReference.path) {
            try FileManager.default.removeItem(at: importedNoteReference)
        }
        try FileManager.default.moveItem(at: staging, to: destination)
        return true
    }

    public var trashRootURL: URL { rootURL.appendingPathComponent(".RecentlyDeleted", isDirectory: true) }

    public func moveToTrash(_ id: MeetingID) throws {
        let source = packageURL(for: id)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw MeetingPackageStoreError.packageMissing(id)
        }
        try FileManager.default.createDirectory(at: trashRootURL, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: MeetingPackageStore(rootURL: trashRootURL).packageURL(for: id))
    }

    public func restoreFromTrash(_ id: MeetingID) throws {
        let source = MeetingPackageStore(rootURL: trashRootURL).packageURL(for: id)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw MeetingPackageStoreError.packageMissing(id)
        }
        try FileManager.default.moveItem(at: source, to: packageURL(for: id))
    }

    public func packageURL(for id: MeetingID) -> URL {
        rootURL.appendingPathComponent(id.description, isDirectory: true)
    }
}

