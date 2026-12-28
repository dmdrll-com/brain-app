import BrainCore
import Foundation
import Testing
@testable import BrainAppSupport

@Test func deletedInboxFileSurvivesRestartAndRestoresWithoutOverwrite() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-deletion-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    let year = inbox.appendingPathComponent("2026")
    try fm.createDirectory(at: year, withIntermediateDirectories: true)
    let file = year.appendingPathComponent("empty.md")
    try Data().write(to: file)
    let item = try #require(InboxFileStore.scan(inbox: inbox).items.first)
    let trash = root.appendingPathComponent("PrivateRecovery")
    let entry = try InboxDeletionStore(root: trash).delete(item, from: inbox)
    #expect(!fm.fileExists(atPath: file.path))
    #expect(try Data(contentsOf: entry.parkedURL).isEmpty)
    let reopened = InboxDeletionStore(root: trash)
    #expect(try reopened.pending().count == 1)
    try Data("New owner note".utf8).write(to: file)
    let restored = try reopened.restore(entry.id)
    #expect(restored.lastPathComponent == "empty (2).md")
    #expect(try Data(contentsOf: restored).isEmpty)
    #expect(try String(contentsOf: file, encoding: .utf8) == "New owner note")
    #expect(try reopened.pending().isEmpty)
}

@Test func staleDeleteAndInterruptedDeleteUndoKeepOriginal() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-stale-delete-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    let file = inbox.appendingPathComponent("note.md")
    try Data("Before".utf8).write(to: file)
    let stale = try #require(InboxFileStore.scan(inbox: inbox).items.first)
    try Data("After owner edit".utf8).write(to: file)
    let store = InboxDeletionStore(root: root.appendingPathComponent("Recovery"))
    #expect(throws: InboxFileError.self) { try store.delete(stale, from: inbox) }
    let pending = try #require(store.pending().first)
    #expect(try store.restore(pending.id).resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
    #expect(try String(contentsOf: file, encoding: .utf8) == "After owner edit")
    let fresh = try #require(InboxFileStore.scan(inbox: inbox).items.first)
    var entry = try store.delete(fresh, from: inbox)
    // Simulate publication of the private recovery copy before source cleanup.
    try fm.copyItem(at: entry.parkedURL, to: file)
    entry.state = .prepared
    let receipt = store.root.appendingPathComponent(entry.id.uuidString).appendingPathComponent("entry.json")
    try JSONEncoder().encode(entry).write(to: receipt, options: .atomic)
    #expect(try store.restore(entry.id).resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
    #expect(try String(contentsOf: file, encoding: .utf8) == "After owner edit")
}

@Test @MainActor func inboxUndoStackRestoresAfterControllerReopen() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-controller-undo-\(UUID())")
    let name = "BrainUndoTest.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { try? fm.removeItem(at: root); defaults.removePersistentDomain(forName: name) }
    let inbox = root.appendingPathComponent("Inbox")
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    let file = inbox.appendingPathComponent("note.md")
    try Data("Restore these exact bytes".utf8).write(to: file)
    let secondFile = inbox.appendingPathComponent("second.md")
    try Data("Second note".utf8).write(to: secondFile)
    let item = try #require(InboxFileStore.scan(inbox: inbox).items.first { $0.url == file })
    let secondItem = try #require(InboxFileStore.scan(inbox: inbox).items.first { $0.url == secondFile })
    let state = root.appendingPathComponent("State")
    let first = InboxController(inboxURL: inbox, defaults: defaults, stateRoot: state)
    #expect(await first.delete(item))
    #expect(await first.delete(secondItem))
    let reopened = InboxController(inboxURL: inbox, defaults: defaults, stateRoot: state)
    #expect(reopened.canUndoDeletion)
    // Native Command-Z can arrive again while the previous restore is in flight.
    reopened.deletionUndoManager.undo()
    reopened.deletionUndoManager.undo()
    for _ in 0..<100 {
        if fm.fileExists(atPath: file.path) && fm.fileExists(atPath: secondFile.path) && !reopened.isMoving { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == "Restore these exact bytes")
    #expect(try String(contentsOf: secondFile, encoding: .utf8) == "Second note")
    #expect(!reopened.canUndoDeletion)
}

@Test func interruptedRestoreRetainsItsExactCollisionDestination() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-interrupted-undo-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    let file = inbox.appendingPathComponent("note.md")
    try Data("Recover this version".utf8).write(to: file)
    let item = try #require(InboxFileStore.scan(inbox: inbox).items.first)
    let store = InboxDeletionStore(root: root.appendingPathComponent("Recovery"))
    var entry = try store.delete(item, from: inbox)
    try Data("New owner version".utf8).write(to: file)
    let published = inbox.appendingPathComponent("note (2).md")
    try fm.moveItem(at: entry.parkedURL, to: published)
    entry.state = .restoring
    entry.restoredURL = published
    let receipt = store.root.appendingPathComponent(entry.id.uuidString).appendingPathComponent("entry.json")
    try JSONEncoder().encode(entry).write(to: receipt, options: .atomic)
    let restored = try InboxDeletionStore(root: store.root).restore(entry.id)
    #expect(restored.resolvingSymlinksInPath() == published.resolvingSymlinksInPath())
    #expect(try String(contentsOf: file, encoding: .utf8) == "New owner version")
    #expect(try InboxDeletionStore(root: store.root).pending().isEmpty)
}

@Test func moveCommitFailureKeepsSourceAndRetryUsesPublishedTarget() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-move-commit-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    let destination = root.appendingPathComponent("Destination")
    for folder in [inbox, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let source = inbox.appendingPathComponent("note.md")
    try Data("Source note".utf8).write(to: source)
    try Data("Owner note".utf8).write(to: destination.appendingPathComponent("note.md"))
    let item = try #require(InboxFileStore.scan(inbox: inbox).items.first)
    let journals = root.appendingPathComponent("Transfers")
    #expect(throws: CocoaError.self) {
        try InboxFileStore.move(item, from: inbox, to: destination, journalDirectory: journals, committing: { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
    }
    #expect(fm.fileExists(atPath: source.path))
    let retried = try InboxFileStore.move(item, from: inbox, to: destination, journalDirectory: journals)
    #expect(retried.lastPathComponent == "note (2).md")
    #expect(!fm.fileExists(atPath: destination.appendingPathComponent("note (3).md").path))
    #expect(try String(contentsOf: retried, encoding: .utf8) == "Source note")
    #expect(try String(contentsOf: destination.appendingPathComponent("note.md"), encoding: .utf8) == "Owner note")
}
