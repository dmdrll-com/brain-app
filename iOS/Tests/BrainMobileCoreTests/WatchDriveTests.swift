import Foundation
import Testing
@testable import BrainCore
import BrainMobileCore

private struct WatchDriveTest {
    let suite = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var drive: URL { root.appending(path: "Drive") }
    var file: URL { drive.appending(path: "Brain Watch.txt") }
    var inbox: URL { root.appending(path: "Inbox") }
    var copies: DriveTranscriptCopies { DriveTranscriptCopies(root: root.appending(path: "Pending"), suite: suite) }
    func prepare() throws {
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try Data().write(to: file)
    }
    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @discardableResult func stage(_ part: DictationPart) throws -> Bool {
        try part.write(in: inbox)
        return try copies.stageWatch(id: part.id, started: part.created, index: part.index, text: part.text,
                                     final: part.final, from: part.phraseStart, to: part.phraseEnd)
    }
}

@Test func watchDriveStreamsBeforeStopAndSurvivesRestart() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    try DriveWatchJournal.header.write(to: t.file)
    let before = Date.distantPast
    try await t.copies.select(t.file, watchMode: .journal)
    #expect(try !t.stage(DictationPart(id: UUID(), created: before, index: 0, text: "old", final: true)))
    let start = Date(), id = UUID()
    func part(_ i: Int, _ text: String, final: Bool = false) -> DictationPart {
        DictationPart(id: id, created: start, index: i, text: text, final: final,
                      phraseStart: start, phraseEnd: start.addingTimeInterval(3))
    }
    let first = part(0, "Первый фрагмент.")
    let original = try t.file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    try t.stage(first)
    await t.copies.retry()
    let prefix = try String(contentsOf: t.file, encoding: .utf8)
    #expect(prefix.contains("#1]"))
    #expect(prefix.contains("Первый фрагмент."))
    #expect(!prefix.contains("END"))
    try t.stage(first)
    let second = part(1, "Second phrase.")
    try t.stage(second)
    let stop = part(2, "", final: true)
    try t.stage(stop)
    await t.copies.retry()
    try t.stage(stop)
    await t.copies.retry()
    let other = DictationPart(id: UUID(), created: Date(), index: 0, text: "Another session", final: true)
    try t.stage(other)
    await t.copies.retry()
    let result = try String(contentsOf: t.file, encoding: .utf8)
    #expect(result.hasPrefix(prefix))
    #expect(result.contains("#2]"))
    #expect(result.contains("#3 END]"))
    #expect(result.contains("#1 END]"))
    #expect(result.split(separator: "\n").count == 5)
    #expect(!result.contains("old"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: t.drive.path).count == 1)
    let current = try t.file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    #expect(original?.isEqual(current) == true)
    await t.copies.disable()
    #expect(try !t.stage(first))
}

@Test func watchFolderStreamsProtectOwnerChangesAndRecoverFromInterruptions() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    try FileManager.default.removeItem(at: t.file)
    try await t.copies.select(t.drive, watchMode: .sessions)
    let start = Date(), id = UUID()
    let one = DictationPart(id: id, created: start, index: 0, text: "Завтрак.", final: false)
    let two = DictationPart(id: id, created: start, index: 1, text: "Кофе.", final: true)
    try t.stage(one)
    await t.copies.retry()
    let files = try FileManager.default.contentsOfDirectory(at: t.drive, includingPropertiesForKeys: nil)
    let file = try #require(files.first)
    let data = try Data(contentsOf: file)
    try Data("My own revision".utf8).write(to: file)
    try t.stage(two)
    await t.copies.retry()
    #expect(try String(contentsOf: file, encoding: .utf8) == "My own revision")
    let line = DriveWatchPhrase(id: id, started: start, index: 1, text: two.text, final: true, from: nil, to: nil).line
    try (data + line.prefix(15)).write(to: file)
    await t.copies.retry()
    #expect(try Data(contentsOf: file) == data + line)
    #expect(try FileManager.default.contentsOfDirectory(atPath: t.drive.path).count == 1)
}

@Test func watchDriveRespectsConsentAndOfflineQueue() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    try await t.copies.select(t.drive)
    let first = DictationPart(id: UUID(), created: Date(), index: 0, text: "Private", final: false)
    #expect(try !t.stage(first))
    await t.copies.disable()
    try Data("Existing text".utf8).write(to: t.file)
    await #expect(throws: (any Error).self) { try await t.copies.select(t.file, watchMode: .journal) }
    try Data().write(to: t.file)
    try await t.copies.select(t.file, watchMode: .journal)
    let stopped = DictationPart(id: UUID(), created: Date(), index: 0, text: "Queued", final: true)
    let queue = DictationQueue(root: t.root.appending(path: "Watch"))
    try queue.save(stopped, sealed: true)
    let outstanding = try #require(try queue.pending().first)
    let redelivered = try JSONDecoder().decode(DictationPart.self, from: Data(contentsOf: outstanding))
    try t.stage(redelivered)
    try queue.acknowledge(redelivered.key)
    await t.copies.retry()
    #expect(try String(contentsOf: t.file, encoding: .utf8).contains("Queued"))
}
