#if BRAIN_SYNC_LAB
import Foundation

// Scoped to explicit synthetic exports. A missing or failing sink cannot break a local save.
enum LabPublication {
    @TaskLocal static var sink: (@Sendable (PublishedMarkdown, Bool) -> Void)?

    static func emit(_ id: UUID, _ created: Date, _ source: String, _ text: String,
                     part: Int? = nil, deleted: Bool = false) {
        sink?(PublishedMarkdown(id:id.uuidString.lowercased(),created:Int64(created.timeIntervalSince1970*1000),
            source:source,collection:"inbox",text:text,part:part),deleted)
    }

    static func capture<T>(in root: URL, _ action: () throws -> T) rethrows -> T {
        precondition(root.standardizedFileURL.path == ProcessInfo.processInfo.environment["LAB_DIR"])
        return try $sink.withValue({ event,deleted in
            let name = event.part.map { String($0) } ?? event.source
            let file = root.appendingPathComponent(name + (deleted ? "-deleted.json":".json"))
            try? JSONEncoder().encode(event).write(to:file,options:.atomic)
        },operation:action)
    }
}
#endif
