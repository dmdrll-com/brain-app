import Foundation

/// Capture diagnostics only. Speech, audio and device identifiers never enter this archive.
public struct SessionReport: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let started: Date
    public let elapsed: Int
    public let audio: Double
    public let decoded: Double
    public let restarts: Int
    public let initialCharge: Int?
    public let lastCharge: Int?
    public let allDay: Bool
    public let reason: String

    public init(id: UUID, started: Date, elapsed: Int, audio: Double, decoded: Double,
                restarts: Int, initialCharge: Int?, lastCharge: Int?, allDay: Bool, reason: String) {
        self.id = id
        self.started = started
        self.elapsed = elapsed
        self.audio = audio
        self.decoded = decoded
        self.restarts = restarts
        self.initialCharge = initialCharge
        self.lastCharge = lastCharge
        self.allDay = allDay
        self.reason = reason
    }

    public var summary: String {
        var lines = [Self.duration(elapsed) + (allDay ? " · All Day" : ""),
                     "Audio " + Self.duration(Int(audio)), "ASR " + Self.duration(Int(decoded)),
                     "Restarts \(restarts)", reason]
        if let start = initialCharge, let end = lastCharge {
            lines.append("Battery \(start)% → \(end)%")
            if elapsed >= 1800, start - end >= 5, audio >= Double(elapsed) * 0.98 {
                lines.append(String(format:"~%.1f%% per hour", Double(start-end)*3600/Double(elapsed)))
            }
        }
        return lines.joined(separator:"\n")
    }

    public static func duration(_ seconds:Int) -> String {
        String(format:"%02d:%02d:%02d",seconds/3600,seconds/60%60,seconds%60)
    }
}

public struct SessionArchive: Sendable {
    public let folder: URL
    public init(folder: URL = URL.applicationSupportDirectory.appendingPathComponent("Brain/WatchSessions")) {
        self.folder = folder
    }
    private func url(_ id:UUID, pending:Bool) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension(pending ? "pending":"json")
    }
    public func save(_ report:SessionReport, pending:Bool = false) throws {
        guard report.elapsed >= 0, report.audio >= 0, report.audio < 1e9,
              report.decoded >= 0, report.decoded < 1e9, report.reason.utf8.count <= 256,
              [report.initialCharge,report.lastCharge].compactMap({$0}).allSatisfy({(0...100).contains($0)})
        else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try JSONEncoder().encode(report).write(to:url(report.id,pending:pending),options:.atomic)
    }
    public func reports(pendingOnly:Bool = false) -> [SessionReport] {
        let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
        var byID = [UUID:SessionReport]()
        for file in files where file.pathExtension == "pending" || (!pendingOnly && file.pathExtension == "json") {
            if let item = try? JSONDecoder().decode(SessionReport.self,from:Data(contentsOf:file)) {
                byID[item.id] = item
            }
        }
        return byID.values.sorted { $0.started > $1.started }
    }
    public func acknowledge(_ id: UUID) throws {
        let source = url(id,pending:true)
        guard FileManager.default.fileExists(atPath:source.path) else { return }
        try FileManager.default.moveItem(at:source,to:url(id,pending:false))
        // Only prune delivered copies on Watch. The iPhone retains its archive.
        for old in reports().dropFirst(31) {
            let path = url(old.id,pending:false)
            if FileManager.default.fileExists(atPath:path.path) { try FileManager.default.removeItem(at:path) }
        }
    }
}
