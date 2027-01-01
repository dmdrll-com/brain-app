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

@Test func missingInboxKeepsWatchCopyAndOnlyStagesForAuthorizedDrive() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    let copies = t.copies
    let grant = UUID()
    let id = UUID()
    let queue = DictationQueue(root: t.root.appending(path: "Watch"))
    let now = Date()
    let first = DictationPart(id: id, created: now, index: 0, text: "First", final: false)
    let second = DictationPart(id: id, created: now, index: 1, text: "Second", final: false)
    #expect(first.saveOnPhone(in: nil, copies: copies).receipt == .folderUnavailable)
    try await copies.select(t.drive, watchMode: .sessions)
    let folderPart = DictationPart(id: UUID(), created: Date(), index: 0, text: "Local", final: false)
    #expect(!folderPart.saveOnPhone(in: nil, copies: copies).staged)
    try await copies.activate(id: grant, cloud: "fixture", api: DriveRemote(id: grant), since: now)
    let older = DictationPart(id: UUID(), created: .distantPast, index: 0, text: "Older", final: true)
    #expect(!older.saveOnPhone(in: nil, copies: copies).staged)
    var delivery = DictationDelivery()
    for part in [first, second] {
        try queue.save(part, sealed: true)
        let pending = try queue.pending()
        #expect(delivery.next(in: pending)?.deletingPathExtension().lastPathComponent == part.key)
        let result = part.saveOnPhone(in: nil, copies: copies)
        #expect(result.staged && result.receipt == .inboxPending)
        #expect(result.receipt.data != Data([1]))
        delivery.deferRetry(for: part.key, receipt: result.receipt)
    }
    let pending = try queue.pending()
    #expect(pending.count == 2)
    #expect(delivery.next(in: pending) == nil)
    delivery.retryNow()
    for part in [first, second] {
        let result = part.saveOnPhone(in: t.inbox, copies: copies)
        #expect(result.receipt == .saved)
        try queue.acknowledge(part.key)
    }
    #expect(try queue.pending().isEmpty)
    let folder = t.root.appending(path: "Pending/\(grant.uuidString)")
    let staged = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(staged.filter { $0.hasSuffix(".watch") }.count == 2)
}
