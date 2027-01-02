import Foundation
import Testing
@testable import BrainAppSupport

@Test @MainActor func inboxRefreshAndReopenKeepEveryNoteInPlace() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let inbox = root.appendingPathComponent("Inbox")
    let filed = root.appendingPathComponent("Filed")
    let suite = "QuietInbox.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
    for folder in [inbox, filed] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func open() -> InboxController {
        InboxController(inboxURL: inbox, defaults: defaults, stateRoot: root.appendingPathComponent("State"))
    }
    let initial = open()
    await initial.refresh()
    #expect(initial.items.isEmpty)
    let note = inbox.appendingPathComponent("sample.md")
    let content = Data("Synthetic note".utf8)
    try content.write(to: note)
    await initial.refresh()
    #expect(initial.items.count == 1)
    let reopened = open()
    await reopened.refresh()
    #expect(reopened.items.count == 1)
    #expect(defaults.object(forKey: "BrainInboxSeenItems") == nil)
    let second = inbox.appendingPathComponent("second.md")
    try Data("Second note".utf8).write(to: second)
    await reopened.refresh()
    let relaunched = open()
    await relaunched.refresh()
    #expect(Set(relaunched.items.map { $0.name }) == ["sample.md", "second.md"])
    #expect(try Data(contentsOf: note) == content)
    #expect(try Data(contentsOf: second) == Data("Second note".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: filed.path).isEmpty)
    #expect(defaults.object(forKey: "BrainInboxSeenItems") == nil)
}

@Test @MainActor func cloudDefaultHonorsExistingFolderAndSetup() throws {
    let suite = "FolderPolicy.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let inbox = TranscriptsFolderController(defaults: defaults, defaultFolderURL: folder)
    #expect(inbox.canAdoptCloudDefault)
    let file = folder.appendingPathComponent("Note.md")
    try Data("fixture".utf8).write(to: file)
    #expect(!inbox.canAdoptCloudDefault)
    try FileManager.default.removeItem(at: file)
    defaults.set(true, forKey: "BrainNotesSetupCompleted")
    #expect(!inbox.canAdoptCloudDefault)
    defaults.removeObject(forKey: "BrainNotesSetupCompleted")
    defaults.set(Data(), forKey: "BrainTranscriptsFolderBookmark")
    #expect(!inbox.canAdoptCloudDefault)
    #expect(!inbox.automaticChromeConnectionAllowed)
}
