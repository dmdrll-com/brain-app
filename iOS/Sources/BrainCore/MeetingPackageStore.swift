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

    public func packageURL(for id: MeetingID) -> URL {
        rootURL.appendingPathComponent(id.description, isDirectory: true)
    }
}

