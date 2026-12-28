import Foundation

// The paired watch never supplies a filesystem path or receives a folder bookmark.
struct NoteRequest: Codable, Sendable {
    let inboxOnly: Bool
    var id: String? = nil
    var offset = 0
}

struct NotePage: Codable, Sendable {
    struct Entry: Codable, Sendable, Identifiable {
        let id: String
        let title: String
    }

    var entries: [Entry] = []
    var text: String?
    var next: Int?
    var issue: String?
}

struct WatchTextNote: Codable, Sendable {
    let id: UUID
    let created: Date
    let text: String
}
