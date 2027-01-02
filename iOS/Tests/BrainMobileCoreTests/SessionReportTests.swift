import Foundation
import Testing
import BrainMobileCore

@Test func reportsSurviveShortRecordingAndRedelivery() throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let watch = SessionArchive(folder:root.appendingPathComponent("watch"))
    let phone = SessionArchive(folder:root.appendingPathComponent("phone"))
    func session(_ start:Int, _ seconds:Int) -> SessionReport {
        SessionReport(id:UUID(), started:Date(timeIntervalSince1970:Double(start)), elapsed:seconds,
            audio:Double(seconds),decoded:Double(seconds)/3,restarts:0,initialCharge:45,lastCharge:15,
            allDay:true,reason:"Stopped manually")
    }
    let first = session(0,10800)
    try watch.save(first,pending:true)
    try watch.save(session(10801,1),pending:true)
    #expect(watch.reports(pendingOnly:true).map(\.elapsed) == [1,10800])
    for record in watch.reports(pendingOnly:true) {
        try phone.save(record)
        try phone.save(record)
        try watch.acknowledge(record.id)
        try watch.acknowledge(record.id)
    }
    #expect(phone.reports().count == 2)
    #expect(phone.reports().last == first)
    #expect(first.summary.contains("10.0% per hour"))
    #expect(watch.reports(pendingOnly:true).isEmpty)
    let offline = session(10802,15)
    try watch.save(offline,pending:true)
    for i in 1...40 {
        let item = session(10802+i,i)
        try watch.save(item,pending:true)
        try watch.acknowledge(item.id)
    }
    #expect(watch.reports(pendingOnly:true) == [offline])
}

@Test func timestampsSurviveRecoveryAndDuplicateDelivery() throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    let start = Date(timeIntervalSince1970:86399)
    let part = DictationPart(id:UUID(),created:start,index:0,text:"example",final:false,
        phraseStart:start,phraseEnd:start.addingTimeInterval(2.5))
    let queue = DictationQueue(root:root)
    try queue.save(part,sealed:false)
    try queue.recover()
    let file = try #require(try queue.pending().first)
    let recovered = try JSONDecoder().decode(DictationPart.self,from:Data(contentsOf:file))
    try recovered.write(in:root)
    try recovered.write(in:root)
    let markdown = try String(contentsOf:root.appendingPathComponent(part.filename),encoding:.utf8)
    #expect(markdown.contains("[1970-01-01 23:59:59.000 – 1970-01-02 00:00:01.500 UTC] example"))
    #expect(markdown.components(separatedBy:"example").count == 2)
    var old = try #require(try JSONSerialization.jsonObject(with:JSONEncoder().encode(part)) as? [String:Any])
    old["phraseStart"] = nil
    old["phraseEnd"] = nil
    let legacy = try JSONDecoder().decode(DictationPart.self,from:JSONSerialization.data(withJSONObject:old))
    #expect(legacy.phraseStart == nil)
}

@Test func watchLiveStatsSnapshotCountsOnlyConfirmedWrites() throws {
    var stats = WatchDeliveryStats()
    #expect(stats.summary == nil)
    stats.record(driveSeconds: 4.25, accepted: true)
    stats.record(driveSeconds: 7, accepted: false)
    stats.record(driveSeconds: nil, accepted: false)
    let report = SessionReport(id: UUID(), started: Date(), elapsed: 75, audio: 75, decoded: 74,
                               restarts: 0, initialCharge: nil, lastCharge: nil, allDay: true,
                               reason: "Stopped", delivery: stats)
    let decoded = try JSONDecoder().decode(SessionReport.self, from: JSONEncoder().encode(report))
    #expect(decoded.summary.contains("Drive 2 · via iPhone 1"))
    #expect(decoded.summary.contains("7.0 s"))
    #expect(decoded.summary.contains("MCP accepted from Watch 1"))
}

@Test func watchLiveReportBoundsRouteDiagnosticsAndReadsOldCheckpoints() throws {
    let old = Data(#"{"verified":1,"alerts":1,"fallback":0}"#.utf8)
    var stats = try JSONDecoder().decode(WatchDeliveryStats.self, from: old)
    for n in 1...127 {
        stats.record(driveSeconds: nil, accepted: false, part: n, reason: .deadline, elapsed: 5)
    }
    stats.record(driveSeconds: 1.25, accepted: true, part: 128)
    let summary = try #require(stats.summary)
    #expect(summary.contains("#127 5.0 s · iPhone requested · deadline"))
    #expect(summary.contains("#128 1.2 s · Watch · MCP accepted"))
    #expect(summary.contains("#1 5.0 s · iPhone requested · deadline"))
    #expect(!summary.contains("#120 "))
    #expect(try JSONEncoder().encode(stats).count < 1024)
}
