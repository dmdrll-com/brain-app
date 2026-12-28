import Foundation

struct InboxDestination: Codable, Identifiable {
    let id: UUID
    let name: String
    let bookmark: Data
}

@MainActor
enum InboxFolderAccess {
    private static let destinationsKey = "brain.inbox.destinations"

    static func destinations() throws -> [InboxDestination] {
        guard let data = UserDefaults.standard.data(forKey: destinationsKey) else { return [] }
        return try JSONDecoder().decode([InboxDestination].self, from: data)
    }

    static func save(_ destinations: [InboxDestination]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(destinations), forKey: destinationsKey)
    }

    static func destination(for url: URL) throws -> InboxDestination {
        try withAccess(to: url) {
            InboxDestination(id: UUID(), name: url.lastPathComponent,
                             bookmark: try bookmark(for: url))
        }
    }

    static func bookmark(for folder: URL) throws -> Data {
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try folder.bookmarkData(options: .minimalBookmark,
                                       includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        guard !stale else { throw CocoaError(.fileReadNoPermission) }
        return url
    }

    static func withAccess<Value>(to folder: URL, perform: () throws -> Value) rethrows -> Value {
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        return try perform()
    }
}
