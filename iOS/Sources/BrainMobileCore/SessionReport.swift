import Foundation

/// Counters at the last recording checkpoint. These measure the Watch route
/// through Drive and MCP acceptance, not completion of a downstream read.
public struct WatchDeliveryStats: Codable, Sendable, Equatable {
    private var verified = 0
    private var alerts = 0
    private var fallback = 0
    private var slowest: Double?
    private var firstFallback: String?
    private var recent: [String]?
    public enum Fallback: String, Sendable { case grant, drive, deadline, storage, inactive }
    public init() {}

    public mutating func record(driveSeconds: Double?, accepted: Bool, part: Int? = nil,
                                reason: Fallback? = nil, elapsed: Double? = nil) {
        if let part, let delay = driveSeconds ?? elapsed, delay.isFinite, delay >= 0 {
            let route = driveSeconds != nil ? "Watch · MCP " + (accepted ? "accepted" : "pending")
                : "iPhone requested · " + (reason ?? .inactive).rawValue
            let entry = "#\(part) " + String(format: "%.1f s · ", delay) + route
            if driveSeconds == nil, firstFallback == nil { firstFallback = entry }
            recent = Array(((recent ?? []) + [entry]).suffix(8))
        }
        guard let seconds = driveSeconds else { fallback += 1; return }
        verified += 1
        if accepted { alerts += 1 }
        if seconds.isFinite && seconds >= 0 { slowest = max(slowest ?? 0, seconds) }
    }

    public var summary: String? {
        guard verified + fallback > 0 else { return nil }
        var lines = ["Live · Watch → Drive \(verified) · via iPhone \(fallback)"]
        if let slowest { lines.append(String(format: "Slowest direct write %.1f s", slowest)) }
        if verified > 0 { lines.append("MCP accepted from Watch \(alerts)") }
        if let firstFallback, recent?.contains(firstFallback) != true { lines.append(firstFallback) }
        lines += recent ?? []
        return lines.joined(separator: "\n")
    }
}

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
    public let delivery: WatchDeliveryStats?

    public init(id: UUID, started: Date, elapsed: Int, audio: Double, decoded: Double,
                restarts: Int, initialCharge: Int?, lastCharge: Int?, allDay: Bool, reason: String, delivery: WatchDeliveryStats? = nil) {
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
        self.delivery = delivery
    }

    public var summary: String {
        var lines = [Self.duration(elapsed),
                     "Audio " + Self.duration(Int(audio)), "ASR " + Self.duration(Int(decoded)),
                     "Restarts \(restarts)", reason]
        if let text = delivery?.summary { lines.append(text) }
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
