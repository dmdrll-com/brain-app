import Foundation
import Testing
import BrainMobileCore

@Test func disconnectedDictation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Brain/Inbox")
    let queue = DictationQueue(root: root.appendingPathComponent("Watch"))
    let id = UUID(), date = Date()
    func part(_ n: Int) -> DictationPart {
        DictationPart(id: id, created: date, index: n, text: "Завтрак №\(n).", final: false)
    }
    try queue.save(part(0), sealed: true)
    try queue.save(part(1), sealed: true)
    try queue.save(part(2), sealed: false)
    try DictationQueue(root: queue.root).recover()
    #expect(throws: (any Error).self) { try part(1).write(in: inbox) }
    for file in try queue.pending() {
        let p = try JSONDecoder().decode(DictationPart.self, from: Data(contentsOf: file))
        try p.write(in: inbox)
        try p.write(in: inbox)
        try queue.acknowledge(p.key)
    }
    try part(0).write(in: inbox)
    #expect(try queue.pending().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path) == [part(0).filename])
    let body = try String(contentsOf: inbox.appendingPathComponent(part(0).filename), encoding: .utf8)
    #expect(body.contains("Завтрак №0.\n\nЗавтрак №1.\n\nЗавтрак №2."))
    #expect(body.components(separatedBy: "Завтрак").count == 4)
    #expect(body.contains("Text only"))
}

@Test func onlyCompleteWatchTextGoesToDrive() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = UUID(), start = Date()
    let first = DictationPart(id: id, created: start, index: 0, text: "Первый фрагмент.", final: false)
    let last = DictationPart(id: id, created: start, index: 1, text: "Второй.", final: true)
    try first.write(in: folder)
    #expect(try first.completedText(in: folder) == nil)
    #expect(try last.completedText(in: folder) == nil)
    try last.write(in: folder)
    try last.write(in: folder)
    #expect(try last.completedText(in: folder) == "Первый фрагмент.\n\nВторой.")
}

@Test func unavailableWatchSessionDoesNotBlockLiveDictation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = DictationQueue(root: root.appendingPathComponent("Watch"))
    let inbox = root.appendingPathComponent("Inbox")
    let old = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    let live = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
    let start = Date()
    func part(_ session: UUID, _ n: Int) -> DictationPart {
        DictationPart(id: session, created: start, index: n, text: "Test \(n)", final: n == 2)
    }
    for i in 1...2 { try queue.save(part(old, i), sealed: true) }
    for i in 0...2 { try queue.save(part(live, i), sealed: true) }
    var delivery = DictationDelivery()
    let now = ContinuousClock.now
    func next(after seconds: Int) throws -> DictationPart? {
        guard let file = delivery.next(in: try queue.pending(), now: now.advanced(by: .seconds(seconds))) else { return nil }
        return try JSONDecoder().decode(DictationPart.self, from: Data(contentsOf: file))
    }
    let first = try #require(try next(after: 0))
    #expect(first == part(old, 1))
    do {
        try first.write(in: inbox)
        Issue.record("A missing first part should fail")
    } catch { #expect(DictationReceipt.failure(error) == .previousPartMissing) }
    delivery.deferRetry(for: first.key, receipt: .previousPartMissing, now: now)
    for i in 0...2 {
        let fresh = try #require(try next(after: i + 1))
        #expect(fresh == part(live, i))
        try fresh.write(in: inbox)
        try queue.acknowledge(fresh.key)
    }
    #expect(try next(after: 59) == nil)
    #expect(try queue.pending().count == 2)
    #expect(try next(after: 60) == first)
    delivery.deferRetry(for: first.key, receipt: .previousPartMissing, now: now)
    delivery.retryNow()
    #expect(try next(after: 1) == first)
    try part(old, 0).write(in: inbox)
    for i in 1...2 {
        let retry = try #require(try next(after: i))
        #expect(retry == part(old, i))
        try retry.write(in: inbox)
        try queue.acknowledge(retry.key)
    }
    #expect(try queue.pending().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count == 2)
    #expect(DictationReceipt.saved.data == Data([1]))
    #expect(DictationReceipt.failure(CocoaError(.fileWriteNoPermission)) == .folderUnavailable)
    #expect(DictationReceipt.failure(CocoaError(.fileWriteOutOfSpace)) == .storageFull)
    #expect(DictationReceipt.failure(CocoaError(.fileReadCorruptFile)) == .noteChanged)
}
