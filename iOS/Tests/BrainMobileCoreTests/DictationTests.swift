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
