import Foundation
import XCTest
import BrainCore

final class SharedFoldersTests: XCTestCase {
    func testCloudInboxPreservesExistingFilesAndUnreadableLocations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(BrainCloudInbox.canReplaceEmptyFolder(root))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
        XCTAssertTrue(BrainCloudInbox.canReplaceEmptyFolder(root))
        let note = root.appendingPathComponent(".pending.md.icloud")
        try Data("fixture".utf8).write(to: note)
        XCTAssertFalse(BrainCloudInbox.canReplaceEmptyFolder(root))
        XCTAssertFalse(BrainCloudInbox.canReplaceEmptyFolder(note))
        XCTAssertEqual(try Data(contentsOf: note), Data("fixture".utf8))
    }

    func testCloudInboxUsesReadablePathsOnlyForCloudFolders() {
        let root = URL(fileURLWithPath: "/Library/Mobile Documents/com~apple~CloudDocs")
        XCTAssertEqual(BrainCloudInbox.displayPath(root.appendingPathComponent("Brain")), "iCloud Drive/Brain")
        let local = URL(fileURLWithPath: "/Users/example/Documents/Brain")
        XCTAssertEqual(BrainCloudInbox.displayPath(local), local.path)
    }

    func testRecordingDateBeatsCloudModificationDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ["2026-12-18 1100 Meeting.md", "2026-12-17 1731 Voice note.md",
                        "2026-12-17 1148 Meeting.md", "2026-11-14 0144 Meeting.md"]
        for (index, name) in expected.enumerated() {
            let file = root.appendingPathComponent(name)
            try Data("fixture".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index + 1))],
                                                  ofItemAtPath: file.path)
        }
        let items = InboxFileStore.scan(inbox: root).items
        XCTAssertEqual(items.map(\.name), expected)
        XCTAssertEqual(items.first?.modifiedAt, Date(timeIntervalSince1970: 1))
        for badName in ["2026-02-30 1100 Invalid.md", "2026-12-17 2460 Invalid.md"] {
            let invalid = root.appendingPathComponent(badName)
            try Data("fixture".utf8).write(to: invalid)
            let fallback = try XCTUnwrap(InboxFileStore.scan(inbox: root).items.first { $0.name == invalid.lastPathComponent })
            XCTAssertNil(fallback.filenameDate)
            XCTAssertEqual(fallback.sortDate, fallback.modifiedAt)
        }
    }

    func testInboxNewestFirstWithStableTies() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for (name, time) in [("a.md", 20), ("z.md", 40), ("b.md", 40)] {
            let file = root.appendingPathComponent(name)
            try Data("sample".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(time))], ofItemAtPath: file.path)
        }
        XCTAssertEqual(InboxFileStore.scan(inbox: root).items.map(\.name), ["b.md", "z.md", "a.md"])
    }

    func testReplicatedSettingsAndNotesAcrossSeparateRoots() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let a = base.appendingPathComponent("Mac/Brain", isDirectory: true)
        let b = base.appendingPathComponent("Phone/Brain", isDirectory: true)
        for root in [a, b] { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        let mac = try SharedFolders.open(a)
        for name in ["Work", "Later"] {
            let folder = a.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try mac.add(folder, name: name)
        }
        for name in ["BrainFolders.json", "Inbox", "Work"] {
            try fm.copyItem(at: a.appendingPathComponent(name), to: b.appendingPathComponent(name))
        }
        let phone = try SharedFolders.open(b)
        let entries = try phone.read()
        XCTAssertEqual(entries, try mac.read())
        XCTAssertThrowsError(try phone.resolve(entries[1]))
        XCTAssertEqual(try phone.resolve(entries[0]).path, b.appendingPathComponent("Work").path)
        try Data("phone fixture".utf8).write(to: phone.inbox.appendingPathComponent("new.md"))
        try fm.copyItem(at: phone.inbox.appendingPathComponent("new.md"), to: mac.inbox.appendingPathComponent("new.md"))
        let note = try XCTUnwrap(InboxFileStore.scan(inbox: mac.inbox).items.first)
        XCTAssertEqual(try InboxFileStore.readNoteText(at: note.url), "phone fixture")
        try fm.copyItem(at: a.appendingPathComponent("Later"), to: b.appendingPathComponent("Later"))
        XCTAssertNoThrow(try phone.resolve(entries[1]))
        try Data("filed fixture".utf8).write(to: a.appendingPathComponent("Work/filed.md"))
        try fm.copyItem(at: a.appendingPathComponent("Work/filed.md"), to: b.appendingPathComponent("Work/filed.md"))
        let filed = try XCTUnwrap(InboxFileStore.scan(inbox: phone.resolve(entries[0])).items.first)
        XCTAssertEqual(try InboxFileStore.readNoteText(at: filed.url), "filed fixture")
        let remaining = try phone.remove(entries[1].id)
        try Data(contentsOf: phone.file).write(to: mac.file, options: .atomic)
        XCTAssertEqual(try mac.read(), remaining)
        XCTAssertTrue(fm.fileExists(atPath: a.appendingPathComponent("Later").path))
    }

    func testTwoDevices() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let mac = try SharedFolders.open(root)
        let phone = try SharedFolders.open(root)
        let project = root.appendingPathComponent("Projects/Работа", isDirectory: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let original = mac.inbox.appendingPathComponent("sample.md")
        try Data("sample".utf8).write(to: original)
        let added = try mac.add(project, name: "Work")
        XCTAssertEqual(try phone.read(), added)
        XCTAssertEqual(try phone.resolve(added[0]).path, project.path)
        XCTAssertEqual(InboxFileStore.scan(inbox: phone.inbox).items.map(\.name), ["sample.md"])
        XCTAssertFalse(try String(contentsOf: mac.file, encoding: .utf8).contains(root.path))
        XCTAssertThrowsError(try phone.add(project, name: "Duplicate"))
        XCTAssertThrowsError(try phone.add(root, name: "Root"))
        XCTAssertThrowsError(try phone.add(mac.inbox, name: "Inbox"))
        XCTAssertThrowsError(try phone.add(root.deletingLastPathComponent(), name: "Outside"))
        _ = try phone.remove(added[0].id)
        XCTAssertTrue(try mac.read().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: project.path))
        XCTAssertEqual(try Data(contentsOf: original), Data("sample".utf8))
    }

    func testInvalidSettingsAndSymlinkFailClosed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let grant = try SharedFolders.open(root)
        let invalid = Data("bad settings".utf8)
        try invalid.write(to: grant.file)
        XCTAssertThrowsError(try SharedFolders.open(root))
        XCTAssertEqual(try Data(contentsOf: grant.file), invalid)
        try fm.removeItem(at: grant.file)
        try fm.removeItem(at: grant.inbox)
        try fm.createSymbolicLink(at: grant.inbox, withDestinationURL: root.deletingLastPathComponent())
        XCTAssertThrowsError(try SharedFolders.open(root))
    }
}
