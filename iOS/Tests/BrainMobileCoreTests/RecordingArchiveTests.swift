import BrainMobileCore
import Foundation
import Testing

@Test("recording journal preserves long transcripts and audio across retry")
func durableRecordingArchive() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = RecordingArchive(root: root)
    var record = RecordingManifest()
    try archive.save(record)
    let evidence = Data([1, 2, 3, 4])
    try evidence.write(to: archive.audio(for: record.id))
    record.state = .failed
    try archive.save(record)
    record.state = .complete
    record.transcript = String(repeating: "nonsensitive fixture ", count: 200)
    try archive.save(record)
    #expect(try archive.load(record.id) == record)
    #expect(try Data(contentsOf: archive.audio(for: record.id)) == evidence)
    #expect(archive.recordings().count == 1)
    #expect(record.transcript!.count > 500)
}

@Test("conversation and long recordings never become shopping commands")
func conservativeRecordingFiling() {
    #expect(RecordingManifest.filingKind(text: "добавь хлеб в список покупок", duration: 5) == .note)
    #expect(RecordingManifest.filingKind(text: "Он попросил купить хлеб", duration: 5) == .note)
    #expect(RecordingManifest.filingKind(text: "не добавляй хлеб в список покупок", duration: 5) == .note)
    #expect(RecordingManifest.filingKind(text: "добавь хлеб в список покупок", duration: 600) == .meeting)
    #expect(RecordingManifest.filingKind(text: "buy bread", duration: .nan) == .note)
}

@Test("Legacy shopping recordings export only the original transcript")
func safeRecordingExport() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    var record = RecordingManifest()
    record.state = .complete
    record.kind = .shopping
    record.transcript = "добавь хлеб в список покупок"
    let list = root.appendingPathComponent("brain-shopping.md")
    try Data("foreign fixture".utf8).write(to: list)
    try RecordingExportWriter.exportTranscript(record, toInbox: root)
    try RecordingExportWriter.exportTranscript(record, toInbox: root)
    let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    let note = try #require(files.first { $0.lastPathComponent != list.lastPathComponent })
    #expect(files.count == 2)
    #expect(try String(contentsOf: note, encoding: .utf8).contains("добавь хлеб в список покупок"))
    #expect(try String(contentsOf: list, encoding: .utf8) == "foreign fixture")
}

@Test("only a whole short on/off utterance can become a light command")
func exactRecordedLightCommands() {
    #expect(RecordedLightCommand.parse("Включение света в кабинете.", duration: 4)?.powerOn == true)
    #expect(RecordedLightCommand.parse("Выключение света в кабинете.", duration: 4)?.powerOn == false)
    #expect(RecordedLightCommand.parse("Обсудили выключение света в кабинете.", duration: 4) == nil)
    #expect(RecordedLightCommand.parse("Пожалуйста, включи  свет в кабинете.", duration: 4)?.powerOn == true)
    #expect(RecordedLightCommand.parse("выключи свет в кабинете, пожалуйста.", duration: 4)?.powerOn == false)
    #expect(RecordedLightCommand.parse("Пожалуйста, не включи свет в кабинете.", duration: 4) == nil)
    #expect(RecordedLightCommand.parse("включи свет в кабинете", duration: 4)?.powerOn == true)
    #expect(RecordedLightCommand.parse("выключи свет в кабинете.", duration: 4)?.powerOn == false)
    #expect(RecordedLightCommand.parse("turn off the light in office", duration: 4)?.room == "office")
    for text in ["он сказал включи свет в кабинете", "не включи свет в кабинете", "включи свет в кабинете и добавь хлеб", "включи свет в кабинете или спальне"] {
        #expect(RecordedLightCommand.parse(text, duration: 4) == nil)
    }
    #expect(RecordedLightCommand.parse("включи свет в кабинете", duration: 120) == nil)
}

@Test("recovery queues transcription but never replays an uncertain physical command")
func recoverRecordingWithoutReplayingCommands() {
    var record = RecordingManifest()
    record.state = .transcribing
    let recovered = record.recoverAfterTermination()
    #expect(recovered)
    #expect(record.state == .pending)
    record.state = .complete; record.commandOutcome = .pending
    let reviewed = record.recoverAfterTermination()
    #expect(reviewed)
    #expect(record.commandOutcome == .needsReview)
    #expect(record.state == .complete)
    let changedAgain = record.recoverAfterTermination()
    #expect(!changedAgain)
}

@Test("meeting export preserves Markdown and owner edits", arguments: [false, true])
func meetingMarkdownExport(legacyVault: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID(uuidString: "ABCD1234-0000-4000-8000-000000000000")!
    var record = RecordingManifest(id: id, startedAt: Date(timeIntervalSince1970: 0))
    record.kind = .meeting
    record.duration = 300
    record.transcript = "Fixture transcript"
    func export() throws {
        if legacyVault {
            try RecordingExportWriter.export(record, toVault: root)
        } else {
            try RecordingExportWriter.export(record, toMarkdownFolder: root)
        }
    }
    try export()
    try export()
    let filename = "1970-01-01 0000 Meeting abcd1234.md"
    let file = root.appendingPathComponent(legacyVault ? "02 Projects/Brain/Meetings/1970/\(filename)" : filename)
    let markdown = try String(contentsOf: file, encoding: .utf8)
    #expect(markdown.hasPrefix("---\ntype: meeting\nbrain_id: "))
    #expect(markdown.contains("## Transcript\n\n- [00:00:00–00:05:00] microphone: Fixture transcript"))
    try Data("Owner edit".utf8).write(to: file)
    #expect(throws: (any Error).self) { try export() }
    #expect(try String(contentsOf: file, encoding: .utf8) == "Owner edit")
}

@Test("short on and off commands can target the configured light without naming the room")
func bareRecordedLightCommands() {
    #expect(RecordedLightCommand.parse("Включи свет.", duration: 3)?.powerOn == true)
    let off = RecordedLightCommand.parse("Выключи свет.", duration: 3)
    #expect(off?.powerOn == false)
    #expect(off?.room == "")
    #expect(RecordedLightCommand.parse("Turn off the light", duration: 3)?.powerOn == false)
    #expect(RecordedLightCommand.parse("Не выключи свет", duration: 3) == nil)
}

@Test("Watch inbox can be reopened after the delivery callback returns")
func durableWatchInbox() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("transfer.caf")
    let audio = Data([1, 2, 3, 4])
    try audio.write(to: source)
    let inbox = RecordingArchive(root: root.appendingPathComponent("inbox"))
    var record = RecordingManifest()
    record.state = .pending
    try inbox.stageWatchRecording(record, copyingAudioFrom: source)
    try FileManager.default.removeItem(at: source)
    let reopened = RecordingArchive(root: inbox.root)
    #expect(reopened.recordings() == [record])
    #expect(try Data(contentsOf: reopened.audio(for: record.id)) == audio)
}

@Test("Spoken requests remain plain recordings")
func explicitShoppingCommands() {
    for (phrase, item) in [
        ("Купи молоко", "молоко"),
        ("Добавь хлеб в список покупок", "хлеб"),
        ("Кончился хлеб", "хлеб")
    ] {
        #expect(MobileVoiceIntentRouter.route(phrase).intent == .shoppingAdd(item: item))
        #expect(RecordingManifest.filingKind(text: phrase, duration: 5) == .note)
    }
    for phrase in [
        "Не купи молоко", "Он сказал: «Купи молоко»",
        "Мы обсуждали, что кончился хлеб",
        "Купи молоко " + String(repeating: "рассказ ", count: 40)
    ] {
        let route = MobileVoiceIntentRouter.route(phrase)
        if case .shoppingAdd = route.intent { Issue.record("Unexpected shopping action for \(phrase)") }
        #expect(RecordingManifest.filingKind(text: phrase, duration: 5) == .note)
    }
    #expect(RecordingManifest.filingKind(text: "Купи молоко", duration: 360) == .meeting)
}

@Test func retranscriptionPreservesOriginalNote() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var record = RecordingManifest()
    record.transcript = "Original"
    try RecordingExportWriter.exportTranscript(record, toInbox: folder)
    record.transcript = "New result"
    try RecordingExportWriter.exportCopy(record, toInbox: folder)
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(files.count == 2)
    let texts = try files.map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(texts.contains { $0.contains("Original") })
    #expect(texts.contains { $0.contains("New result") && $0.lowercased().contains("brain://recording/" + record.id.uuidString.lowercased()) })
}

@Test("A live dictation replaces only its own draft and survives a restart")
func singleLiveFile() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    let archive = RecordingArchive(root: root.appendingPathComponent("Private"))
    var note = RecordingManifest()
    note.state = .complete
    note.transcript = "First partial"
    note.liveDigest = try RecordingExportWriter.checkpoint(note, toInbox: inbox)
    try archive.save(note)
    note = try archive.load(note.id)
    note.duration = 600
    note.transcript = "First complete. Second partial."
    note.liveDigest = try RecordingExportWriter.checkpoint(note, toInbox: inbox)
    note.transcript = "First complete. Second complete."
    try RecordingExportWriter.exportTranscript(note, toInbox: inbox)
    try RecordingExportWriter.exportTranscript(note, toInbox: inbox)
    let urls = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
    #expect(urls.count == 1)
    let file = try #require(urls.first)
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.contains("Second complete."))
    #expect(!text.contains("partial"))
    #expect(!FileManager.default.fileExists(atPath: archive.audio(for: note.id).path))
    try "Owner edit".write(to: file, atomically: true, encoding: .utf8)
    #expect(throws: (any Error).self) { try RecordingExportWriter.exportTranscript(note, toInbox: inbox) }
    #expect(try String(contentsOf: file, encoding: .utf8) == "Owner edit")
}
