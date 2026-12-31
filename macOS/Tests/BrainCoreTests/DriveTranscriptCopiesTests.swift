import Foundation
import Testing
@testable import BrainCore

@Test func driveCopiesRequireConsentAndKeepEdits() async throws {
    let fm = FileManager.default
    let suite = UUID().uuidString
    let root = fm.temporaryDirectory.appending(path: suite)
    let target = root.appending(path: "Drive")
    let queue = root.appending(path: "Pending")
    defer {
        try? fm.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    let writer = DriveTranscriptCopies(root: queue, suite: suite)
    let id = UUID(), old = Date.distantPast
    await writer.enqueue(id: id, started: .now, source: "Mac", text: "Disabled")
    try await writer.select(target)
    await writer.enqueue(id: id, started: old, source: "Mac", text: "Previous")
    let start = Date()
    await writer.enqueue(id: UUID(), started: start, source: "Mac", text: "   ")
    #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    let body = "[00:00:00] Microphone: Проверка Brain. Green bicycle."
    await writer.enqueue(id: id, started: start, source: "Mac", text: body)
    let restored = DriveTranscriptCopies(root: queue, suite: suite)
    await restored.enqueue(id: id, started: start, source: "Mac", text: body)
    let files = try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
    try #require(files.count == 1)
    let file = files[0]
    #expect(file.pathExtension == "txt")
    #expect(try String(contentsOf: file, encoding: .utf8).contains(body))
    try Data("Owner edit".utf8).write(to: file)
    await restored.enqueue(id: id, started: start, source: "Mac", text: body)
    #expect(try String(contentsOf: file, encoding: .utf8) == "Owner edit")
    try fm.removeItem(at: file)
    await DriveTranscriptCopies(root: queue, suite: suite).retry()
    #expect(try String(contentsOf: file, encoding: .utf8).contains(body))
    await restored.disable()
    await restored.enqueue(id: UUID(), started: .now, source: "Mac", text: "Disabled")
    #expect(try fm.contentsOfDirectory(atPath: target.path).count == 1)
}
