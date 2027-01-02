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
    var copies: DriveTranscriptCopies { DriveTranscriptCopies(root: root.appending(path: "Pending"), suite: suite, streamThrough: { .distantFuture }) }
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

@Test func watchRecoversOnlyConfirmedMissingPrefixAndReplaysWithoutDuplicates() throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    let queue = DictationQueue(root: t.root.appending(path: "Watch"))
    let initial = t.root.appending(path: "Original")
    let date = Date()
    let id = UUID()
    func part(_ i: Int) -> DictationPart {
        DictationPart(id: id, created: date, index: i, text: "Synthetic phrase \(i).", final: i == 129,
                      phraseStart: date, phraseEnd: date.addingTimeInterval(2))
    }
    for i in 0...2 { try part(i).write(in: initial) }
    let original = initial.appending(path: part(0).filename)
    let before = try Data(contentsOf: original)
    for i in 3...129 { try queue.save(part(i), sealed: true) }
    let files = try queue.pending()
    #expect(files.count == 127)
    func direct(_ file: URL, _ pending: [URL]) throws -> DictationPart {
        try JSONDecoder().decode(DictationPart.self, from: queue.directPayload(for: file, pending: pending))
    }
    let copies = t.copies
    // No marker on old Watch builds, background retries or a skipped first part.
    #expect(part(3).saveOnPhone(in: t.inbox, copies: copies, direct: true).receipt == .previousPartMissing)
    let background = try direct(files[0], files)
    #expect(background.saveOnPhone(in: t.inbox, copies: copies).receipt == .previousPartMissing)
    let later = try direct(files[1], files)
    #expect(later.saveOnPhone(in: t.inbox, copies: copies, direct: true).receipt == .previousPartMissing)
    #expect(try FileManager.default.contentsOfDirectory(atPath: t.inbox.path).isEmpty)
    for file in files {
        let pending = try queue.pending()
        let item = try direct(file, pending)
        let outcome = item.saveOnPhone(in: t.inbox, copies: copies, direct: true)
        try #require(outcome.receipt == .saved)
        #expect(!outcome.staged)
        if item.index == 3 || item.final {
            #expect(item.saveOnPhone(in: t.inbox, copies: copies, direct: true).receipt == .saved)
        }
        try queue.acknowledge(item.key)
    }
    #expect(try queue.pending().isEmpty)
    #expect(try Data(contentsOf: original) == before)
    let names = try FileManager.default.contentsOfDirectory(atPath: t.inbox.path)
    try #require(names.count == 1)
    #expect(names[0].hasPrefix("Recovered "))
    let url = t.inbox.appending(path: names[0])
    let contents = try String(contentsOf: url, encoding: .utf8)
    #expect(contents.contains("First available part: 4"))
    #expect(contents.components(separatedBy: "Synthetic phrase ").count == 128)
    #expect(contents.contains("Synthetic phrase 129."))
    #expect(contents.contains(" UTC] "))
    #expect(!contents.contains("Synthetic phrase 0."))
    let edited = contents.replacingOccurrences(of: "Synthetic phrase 3.", with: "Edited.")
    try Data(edited.utf8).write(to: url)
    try queue.save(part(129), sealed: true)
    let retry = try direct(files[126], queue.pending())
    #expect(retry.saveOnPhone(in: t.inbox, copies: copies, direct: true).receipt == .noteChanged)
    #expect(try String(contentsOf: url, encoding: .utf8) == edited)
    try Data("User note".utf8).write(to: url)
    #expect(retry.saveOnPhone(in: t.inbox, copies: copies, direct: true).receipt == .noteChanged)
    #expect(try String(contentsOf: url, encoding: .utf8) == "User note")
    #expect(try queue.pending().count == 1)
}

@Test func watchDrivePrefersCurrentDictationWithoutSkippingItsFirstPart() throws {
    var policy = DictationDelivery()
    let current = UUID(), old = UUID()
    let files = [(old, 0), (current, 0), (current, 1)].map { id,index in
        URL(fileURLWithPath: "/tmp/\(id.uuidString)-\(index).part")
    }
    #expect(policy.next(in: files, prioritizing: current) == files[1])
    policy.deferRetry(for: files[1].deletingPathExtension().lastPathComponent, receipt: .saveFailed)
    #expect(policy.next(in: files, prioritizing: current) == files[0])
    policy.retryNow()
    policy.deferRetry(for: files[1].deletingPathExtension().lastPathComponent, receipt: .inboxPending)
    #expect(policy.next(in: files, prioritizing: current) == files[2])
}

@Test func watchDriveStagesBeforeInboxAndWaitsForAcknowledgement() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    let grant = UUID()
    try await t.copies.activate(id: grant, cloud: "fixture", api: DriveRemote(id: grant), since: .distantPast)
    let part = DictationPart(id: UUID(), created: Date(), index: 0, text: "fixture", final: false)
    try FileManager.default.createDirectory(at: t.inbox, withIntermediateDirectories: true)
    var queuedBeforeInbox = false
    let result = part.saveOnPhone(in: t.inbox, copies: t.copies) {
        let files = try? FileManager.default.contentsOfDirectory(atPath: t.inbox.path)
        queuedBeforeInbox = files?.isEmpty == true
    }
    #expect(queuedBeforeInbox)
    #expect(result.staged && result.receipt == .saved)
}

@Test func watchDriveTimeoutDefersOnlyTheUnansweredMessage() throws {
    let id = UUID(), start = ContinuousClock.now
    let parts = (0...1).map { DictationPart(id: id, created: Date(), index: $0, text: "sample", final: false) }
    let files = parts.map { URL(fileURLWithPath: "/tmp/" + $0.key + ".part") }
    var delivery = DictationDelivery()
    delivery.deferTransport(for: parts[0].key, seconds: 3, now: start)
    #expect(delivery.next(in: files, prioritizing: id, now: start) == files[1])
    #expect(delivery.next(in: files, prioritizing: id, now: start + .seconds(3)) == files[0])
    delivery.deferRetry(for: parts[0].key, receipt: .drivePending, now: start)
    #expect(delivery.next(in: files, prioritizing: id, now: start + .seconds(6)) == files[1])
    #expect(delivery.next(in: files, prioritizing: id, now: start + .seconds(16)) == files[0])
}

@Test func watchDriveDoesNotWaitForThePreviousMarkdownWrite() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    let copies = t.copies, grant = UUID(), id = UUID(), start = Date()
    try await copies.activate(id: grant, cloud: "fixture", api: DriveRemote(id: grant), since: .distantPast)
    let parts = (0...2).map { DictationPart(id: id, created: start, index: $0, text: "phrase \($0)", final: false) }
    // Simulate a blocked iCloud provider by withholding every Markdown write.
    let deliveries = parts.map { $0.prepareForPhone(copies: copies) }
    #expect(deliveries.allSatisfy { $0.staged })
    let folder = t.root.appending(path: "Pending").appending(path: grant.uuidString)
    let queued = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(queued.filter { $0.pathExtension == "watch" }.count == 3)
    #expect(!FileManager.default.fileExists(atPath: t.inbox.path))
    #expect(deliveries[0].write(in: nil, direct: true).receipt == .inboxPending)
    for delivery in deliveries {
        #expect(delivery.write(in: t.inbox, direct: true).receipt == .saved)
    }
    let body = try String(contentsOf: t.inbox.appending(path: parts[0].filename), encoding: .utf8)
    #expect(body.components(separatedBy: "phrase ").count == 4)
}

@Test func watchDriveFreeFolderWaitsForStopAndKeepsLocalText() async throws {
    let t = WatchDriveTest()
    defer { t.cleanup() }
    try t.prepare()
    let copies = DriveTranscriptCopies(root: t.root.appending(path:"Pending"), suite:t.suite, streamThrough: { nil })
    try await copies.select(t.drive,watchMode:.sessions)
    let id = UUID(), created = Date()
    let first = DictationPart(id:id,created:created,index:0,text:"First",final:false)
    let end = DictationPart(id:id,created:created,index:1,text:"Last",final:true)
    #expect(first.saveOnPhone(in:t.inbox,copies:copies).receipt == .saved)
    await copies.retry()
    #expect(try FileManager.default.contentsOfDirectory(atPath:t.inbox.path).isEmpty == false)
    #expect(try FileManager.default.contentsOfDirectory(atPath:t.drive.path).count == 1)
    #expect(end.saveOnPhone(in:t.inbox,copies:copies).receipt == .saved)
    await copies.retry()
    #expect(try FileManager.default.contentsOfDirectory(atPath:t.drive.path).count == 2)
}
