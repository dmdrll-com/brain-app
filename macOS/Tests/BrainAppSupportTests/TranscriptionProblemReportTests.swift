import BrainCore
import Foundation
import Testing
@testable import BrainAppSupport

private func zipContents(_ archive: URL, file: String? = nil) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = file.map { ["-p", archive.path, $0] } ?? ["-Z1", archive.path]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return data
}

@Test func transcriptionReportAudioIsExplicitAndMetadataDoesNotLeakPaths() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-report-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let package = root.appendingPathComponent("Package")
    try fm.createDirectory(at: package, withIntermediateDirectories: true)
    let audio = Data("Synthetic test audio bytes".utf8)
    try audio.write(to: package.appendingPathComponent("voice.m4a"))
    let record = MeetingRecord(title: "Synthetic meeting", startedAt: Date(), endedAt: Date(),
        participants: ["PRIVATE_CONTACT"],
        audioEvidence: [AudioEvidence(channel: .microphone, relativePath: "voice.m4a", startTime: 0, endTime: 2)],
        transcript: [TranscriptSegment(channel: .microphone, startTime: 0, endTime: 2, text: "Recognized text")])
    let source = TranscriptionProblemReportSource(record: record, packageURL: package,
        appVersion: "Test", model: "Test model", language: "ru")
    let without = try await Task.detached { try source.create(problem: .wrongWords, comment: "Bad words", includeAudio: false, cacheRoot: root.appendingPathComponent("Cache")) }.value
    let names = String(decoding: try zipContents(without), as: UTF8.self)
    #expect(names.contains("transcript.md") && names.contains("diagnostics.json"))
    #expect(!names.contains("Audio/"))
    let json = try zipContents(without, file: "Report/diagnostics.json")
    let diagnostics = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(diagnostics["audioIncluded"] as? Bool == false)
    let serialized = String(decoding: json, as: UTF8.self)
    #expect(!serialized.contains(root.path) && !serialized.contains("PRIVATE_CONTACT"))
    let included = try await Task.detached { try source.create(problem: .missingSpeech, comment: "", includeAudio: true, cacheRoot: root.appendingPathComponent("Cache")) }.value
    #expect(try zipContents(included, file: "Report/Audio/1-microphone.m4a") == audio)
}

@Test func noteOnlyProblemReportAndAudioPathTraversal() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("brain-note-report-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let note = "# A note from another Mac\n\nActual saved text.\n"
    let source = TranscriptionProblemReportSource(noteMarkdown: note, title: "Old note", appVersion: "Test")
    #expect(source.availableAudioCount == 0)
    let zip = try await Task.detached { try source.create(problem: .other, comment: "", includeAudio: false, cacheRoot: root) }.value
    #expect(String(decoding: try zipContents(zip, file: "Report/transcript.md"), as: UTF8.self) == note)
    try Data("PRIVATE".utf8).write(to: root.appendingPathComponent("private.key"))
    let package = root.appendingPathComponent("Package")
    try fm.createDirectory(at: package, withIntermediateDirectories: true)
    let record = MeetingRecord(title: "Test", startedAt: Date(), audioEvidence: [AudioEvidence(channel: .microphone, relativePath: "../private.key", startTime: 0, endTime: 1)])
    let malicious = TranscriptionProblemReportSource(record: record, packageURL: package, appVersion: "Test", model: "Test", language: "auto")
    #expect(malicious.availableAudioCount == 0)
    do {
        _ = try await Task.detached { try malicious.create(problem: .other, comment: "", includeAudio: true, cacheRoot: root) }.value
        Issue.record("A path outside the recording package was accepted")
    } catch { #expect(error is CocoaError) }
}
