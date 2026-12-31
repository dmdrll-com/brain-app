import Foundation
import Testing
@testable import BrainAppSupport

@Test @MainActor func inboxRefreshAndReopenKeepNewNotesUntilManualFiling() async throws {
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
    let item = try #require(reopened.items.first)
    let destination = InboxDestination(id: UUID(), name: "Filed", url: filed)
    let result = await reopened.move(item, to: destination)
    let moved = try #require(result)
    #expect(try Data(contentsOf: moved) == content)
    #expect(reopened.items.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: note.path))
}
