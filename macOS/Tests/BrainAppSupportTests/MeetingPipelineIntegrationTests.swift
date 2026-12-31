@testable import BrainAppSupport
@preconcurrency import AVFoundation
@testable import BrainCore
import Foundation
import Testing

@Test("capture skips AVAudioRecorder when permission exists without an input device")
func microphoneUnavailableWithoutInputDevice() async {
    let decision = await LocalMeetingCaptureService.microphoneCaptureDecision(
        hasInputDevice: false,
        authorization: .authorized,
        requestAccess: { true }
    )
    #expect(decision == .unavailable("No microphone input is available; only system audio will be attempted."))
}

private let tinyModel = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("../TinyASR/.tinyasr/models/en-ru-uk.tzf")

@Test(
    "real local Russian audio becomes transcript, cited summary, and a reviewed Brain note",
    .enabled(if: FileManager.default.fileExists(atPath: tinyModel.path))
)
@MainActor
func localRussianMeetingPipeline() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("brain-e2e-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let packageRoot = root.appendingPathComponent("Meetings")
    let requestedVault = ProcessInfo.processInfo.environment["BRAIN_E2E_VAULT"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    let vaultRoot = requestedVault ?? root.appendingPathComponent("vault")
    if requestedVault == nil {
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
    }

    var record = MeetingRecord(
        id: MeetingID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000050")!),
        title: "Локальная проверка Brain",
        startedAt: ISO8601DateFormatter().date(from: "2026-10-30T19:40:00Z")!
    )
    let store = MeetingPackageStore(rootURL: packageRoot)
    let packageURL = try store.create(record)
    let audioURL = packageURL.appendingPathComponent("fixture.aiff")
    try run("/usr/bin/say", [
        "-v", "Milena", "-o", audioURL.path,
        "Сегодня мы решили запустить локальную версию Brain. Дима подготовит тест к пятнице."
    ])
    record.audioEvidence = [AudioEvidence(
        channel: .microphone,
        relativePath: "fixture.aiff",
        startTime: 0,
        endTime: 6
    )]
    record.endedAt = ISO8601DateFormatter().date(from: "2026-10-30T19:40:06Z")!
    try store.save(record, packageURL: packageURL)

    let originalEvidence = record.audioEvidence
    let transcriber = LocalTinyTranscriber(configuration: LocalSpeechConfiguration(
        modelURL: tinyModel,
        language: TranscriptionLanguage.automatic.rawValue
    ))
    var processingFinished = false
    defer { processingFinished = true }
    let responsiveness = Task { @MainActor in
        var ticks = 0
        while !processingFinished {
            try? await Task.sleep(for: .milliseconds(10))
            if !processingFinished { ticks += 1 }
        }
        return ticks
    }
    await Task.yield()
    record.transcript = try await transcriber.transcribe(record: record, packageURL: packageURL)
    processingFinished = true
    let mainActorTicks = await responsiveness.value
    #expect(mainActorTicks > 0, "local recognition must keep the UI and next recording responsive")
    #expect(record.audioEvidence == originalEvidence)
    #expect(!record.transcript.isEmpty)
    #expect(record.transcript.allSatisfy { $0.channel == .microphone && $0.startTime >= 0 && $0.endTime > $0.startTime })
    #expect(record.transcript.map(\.text).joined(separator: " ").contains("Brain"))

    record.synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)
    try MeetingValidator.validate(record)
    #expect(record.synthesis?.insights.contains(where: { $0.kind == .decision }) == true)

    let proposal = try BrainDraftRenderer.proposal(
        for: record,
        relativePath: requestedVault == nil
            ? "02 Projects/Brain/Meetings/2026/local-e2e.md"
            : "02 Projects/Brain/Meetings/2026/2026-10-30 Brain local pipeline verification.md"
    )
    let publisher = BrainVaultPublisher(vaultRoot: vaultRoot)
    let preview = try publisher.preview(proposal)
    #expect(!FileManager.default.fileExists(atPath: preview.destinationURL.path))
    let noteURL = try publisher.publish(preview, approvedKey: proposal.approvalKey)
    let markdown = try String(contentsOf: noteURL, encoding: .utf8)
    #expect(markdown.contains("## Summary"))
    #expect(markdown.contains("## Transcript"))
    #expect(markdown.contains("brain://meeting/"))
    #expect(try publisher.preview(proposal).status == .alreadyPublished)
    let inbox = root.appendingPathComponent("Inbox")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let controller = MeetingWorkflowController(applicationSupportRoot: root, transcriptsFolderURL: inbox,
        useDefaultVaultRoot: false, monitorMeet: false, transcriptionProvider: transcriber)
    let original = try store.load(record.id)
    await controller.retranscribeCopy(record.id, language: .automatic)
    let files = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
    let copy = try #require(files.first)
    #expect(InboxFileStore.brainID(at: copy) != record.id.rawValue)
    #expect(try String(contentsOf: copy, encoding: .utf8).contains("## Transcript"))
    #expect(try store.load(record.id) == original)
    #expect(try String(contentsOf: noteURL, encoding: .utf8) == markdown)

}

@Test("a transcription dependency failure preserves finalized local evidence")
func failedLocalTranscriptionPreservesEvidence() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("brain-evidence-recovery-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    var record = MeetingRecord(title: "Evidence recovery", startedAt: Date())
    let store = MeetingPackageStore(rootURL: root.appendingPathComponent("packages"))
    let packageURL = try store.create(record)
    let evidenceURL = packageURL.appendingPathComponent("microphone.m4a")
    let evidenceData = Data("completed-local-evidence".utf8)
    try evidenceData.write(to: evidenceURL, options: .atomic)
    record.audioEvidence = [AudioEvidence(
        channel: .microphone,
        relativePath: evidenceURL.lastPathComponent,
        startTime: 0,
        endTime: 1
    )]
    record.endedAt = Date()
    try store.save(record, packageURL: packageURL)

    let missingModel = root.appendingPathComponent("missing-model.bin")
    let transcriber = LocalTinyTranscriber(configuration: LocalSpeechConfiguration(
        modelURL: missingModel
    ))
    await #expect(throws: LocalSpeechError.runtimeMissing(missingModel.lastPathComponent)) {
        _ = try await transcriber.transcribe(record: record, packageURL: packageURL)
    }

    let recovered = try store.load(record.id)
    #expect(recovered.audioEvidence == record.audioEvidence)
    #expect(FileManager.default.fileExists(atPath: evidenceURL.path))
    #expect(try Data(contentsOf: evidenceURL) == evidenceData)
}

@Test("transcription language choices map to explicit tiny arguments")
func transcriptionLanguageArguments() {
    #expect(TranscriptionLanguage.automatic.rawValue == "auto")
    #expect(TranscriptionLanguage.russian.rawValue == "ru")
    #expect(TranscriptionLanguage.english.rawValue == "en")
    #expect(TranscriptionLanguage.allCases.map(\.displayName) == [
        "Detect automatically",
        "Russian",
        "English"
    ])
}

@MainActor
@Test("Mac App Store build requires an explicitly configured Brain folder")
func appStoreVaultConfiguration() {
    let supportRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("brain-app-store-support-\(UUID().uuidString)")
    let selectedVault = FileManager.default.temporaryDirectory
        .appendingPathComponent("brain-app-store-vault-\(UUID().uuidString)")
    defer {
        try? FileManager.default.removeItem(at: supportRoot)
        try? FileManager.default.removeItem(at: selectedVault)
    }

    let controller = MeetingWorkflowController(
        applicationSupportRoot: supportRoot,
        useDefaultVaultRoot: false
    )
    #expect(!controller.isVaultConfigured)
    #expect(!controller.canStart)

    controller.configureVault(selectedVault)
    #expect(controller.isVaultConfigured)
    #expect(controller.canStart)

    controller.configureVault(nil)
    #expect(!controller.isVaultConfigured)
    #expect(!controller.canStart)
}

private func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let message = String(data: output, encoding: .utf8) ?? "exit \(process.terminationStatus)"
        throw LocalSpeechError.commandFailed(message)
    }
}

@Test("Bundled TinyASR processes an offline recording with time offsets",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_TINY_FIXTURE"] != nil))
func localTinyPipeline() async throws {
    let fixture = try #require(ProcessInfo.processInfo.environment["BRAIN_TINY_FIXTURE"])
    let root = URL(fileURLWithPath: fixture)
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TinyASR/.tinyasr/models/en-ru-uk.tzf")
    let provider = LocalTinyTranscriber(configuration: LocalSpeechConfiguration(modelURL: url))
    let record = MeetingRecord(id: MeetingID(rawValue: UUID()), title: "Fixture", startedAt: Date(),
        audioEvidence: [AudioEvidence(channel: .microphone, relativePath: "qa59.aiff", startTime: 2, endTime: 9)])
    let transcript = try await provider.transcribe(record: record, packageURL: root)
    #expect(transcript.contains { $0.text.lowercased().contains("пятниц") && $0.startTime >= 2 })
}

@MainActor
private final class TextOnlyCapture: MeetingCaptureProviding {
    var silent = false
    var source: AudioChannel = .microphone
    var hasCaptureFailure: Bool { false }
    func stop() async throws -> [TranscriptSegment] {
        silent ? [] : [TranscriptSegment(id: UUID(), channel: source, startTime: 0, endTime: 1,
                           text: "We agreed to meet on Friday.", confidence: nil, isFinal: true)]
    }

    func start(offset: TimeInterval, automatic: Bool) async throws -> MeetingCaptureStart {
        MeetingCaptureStart(channels: [source], warnings: [])
    }
}

@MainActor
@Test("Stop exports the streamed transcript twice without audio files or a second decoder")
func textOnlyMeeting() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let controller = MeetingWorkflowController(applicationSupportRoot: root, transcriptsFolderURL: inbox,
        useDefaultVaultRoot: false, capture: TextOnlyCapture(), monitorMeet: false)
    let drive = root.appending(path: "Drive")
    try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
    let suite = UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let copies = DriveTranscriptCopies(root: root.appending(path: "Queue"), suite: suite)
    try await copies.select(drive)
    controller.driveCopies = copies
    for n in 1...2 {
        await controller.start(title: "Test \(n)")
        #expect(controller.canStop)
        await controller.stopAndProcess()
        #expect(!controller.canRetranscribe)
        let notes = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
        for _ in 0..<100 {
            if try FileManager.default.contentsOfDirectory(atPath: drive.path).count == n { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let exports = try FileManager.default.contentsOfDirectory(at: drive, includingPropertiesForKeys: nil)
        #expect(exports.count == n)
        for file in exports {
            #expect(file.pathExtension == "txt")
            #expect(try String(contentsOf: file, encoding: .utf8).contains("Friday"))
        }
        #expect(notes.count == n)
        for note in notes { #expect(try String(contentsOf: note, encoding: .utf8).contains("Friday")) }
        controller.reset()
    }
    let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
    #expect(!files.contains { ["caf", "wav", "m4a", "aiff"].contains(URL(fileURLWithPath: $0).pathExtension) })
}

@MainActor
@Test("A completed silent recording does not block the next call", arguments: ["Meet", "FaceTime", "Telegram"])
func nextCallAfterSilence(service: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let capture = TextOnlyCapture()
    capture.silent = true
    let app: NativeCallApplication = service == "Telegram" ? .telegram : .faceTime
    let controller = MeetingWorkflowController(applicationSupportRoot: root, transcriptsFolderURL: inbox,
        useDefaultVaultRoot: false, productMetrics: ProductMetrics(url: root.appendingPathComponent("metrics.json")),
        capture: capture, permissionsReady: { true }, monitorMeet: false,
        nativeCallActivity: { NativeCallAudioSnapshot(input: [app], output: [app]) },
        managedMeetBridge: service == "Meet")
    await controller.start(title: "Silent")
    await controller.stopAndProcess()
    try #require(controller.phase == .failed)
    capture.silent = false
    if service == "Telegram" { capture.source = .systemAudio }
    if service == "Meet" {
        let identity = try MeetLocalIdentity(profile: UUID().uuidString, extensionID: String(repeating: "a", count: 32))
        let joined: [String: Any] = ["type": "snapshot", "version": 1, "extensionVersion": "1.0",
            "profile": identity.profile, "tab": 7, "code": "abc-defg-hij", "title": "Test",
            "state": "joined", "participants": [], "receivedAt": Date().timeIntervalSince1970]
        controller.setAutomaticMeetRecording(true)
        _ = try await controller.acceptLocalChromeMessage(JSONSerialization.data(withJSONObject: joined), identity: identity)
    } else {
        controller.setAutomaticNativeCallRecording(app, enabled: true)
        let now = Date()
        await controller.pollNativeCalls(at: now)
        await controller.pollNativeCalls(at: now.addingTimeInterval(4))
    }
    try #require(controller.canStop)
    await controller.stopAndProcess()
    let notes = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "md" }
    try #require(notes.count == 1)
    #expect(try String(contentsOf: notes[0], encoding: .utf8).contains("Friday"))
    let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
    #expect(!files.contains { ["caf", "wav", "m4a", "aiff", "pcm"].contains(URL(fileURLWithPath: $0).pathExtension) })
}

@Test("Streaming Mac notes retain one URL across title changes and protect edits")
func liveNoteUpdates() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("Inbox")
    let store = MeetingPackageStore(rootURL: root.appendingPathComponent("Private"))
    var note = MeetingRecord(title: "Meeting", startedAt: .now)
    let package = try store.create(note)
    let writer = TranscriptNoteFile(packageURL: package)
    note.transcript = [TranscriptSegment(channel: .microphone, startTime: 0, endTime: 2, text: "Green bicycle")]
    let url = try writer.update(record: note, folder: folder, filename: "first.md", checkpoint: true)
    note.transcript.append(TranscriptSegment(channel: .systemAudio, startTime: 3, endTime: 4, text: "Orange umbrella"))
    let next = try writer.update(record: note, folder: folder, filename: "later.md", checkpoint: true)
    #expect(url.lastPathComponent == next.lastPathComponent)
    let data = try String(contentsOf: next, encoding: .utf8)
    #expect(data.contains("Orange umbrella") && data.contains("Green bicycle"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    try (data + "Owner edit").write(to: next, atomically: true, encoding: .utf8)
    #expect(throws: (any Error).self) { try writer.update(record: note, folder: folder, filename: "later.md") }
    #expect(try String(contentsOf: next, encoding: .utf8).hasSuffix("Owner edit"))
}

@MainActor
@Test("Web calls need independent consent, write text and respect Stop", arguments: WebCallService.allCases)
func webCallTranscription(service: WebCallService) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("Inbox")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let controller = MeetingWorkflowController(applicationSupportRoot: root, transcriptsFolderURL: inbox,
        useDefaultVaultRoot: false, productMetrics: ProductMetrics(url: root.appendingPathComponent("metrics.json")),
        capture: TextOnlyCapture(), permissionsReady: { true }, monitorMeet: false, managedMeetBridge: true)
    let identity = try MeetLocalIdentity(profile: UUID().uuidString, extensionID: String(repeating: "a", count: 32))
    let code = service.rawValue + ":" + String(repeating: "a", count: 32)
    func send(_ state: String, title: String? = nil) async throws {
        let event: [String: Any] = ["type": "snapshot", "version": 1, "extensionVersion": "0.2.0",
            "profile": identity.profile, "tab": 7, "code": code, "title": title ?? service.name,
            "state": state, "participants": [], "receivedAt": Date().timeIntervalSince1970]
        _ = try await controller.acceptLocalChromeMessage(JSONSerialization.data(withJSONObject: event), identity: identity)
    }
    await #expect(throws: (any Error).self) { try await send("joined", title: "Unexpected metadata") }
    controller.setAutomaticMeetRecording(true)
    try await send("joined")
    #expect(!controller.canStop)
    controller.setAutomaticMeetRecording(false)
    controller.setWebAutomation(service, enabled: true)
    try await send("joined")
    try #require(controller.canStop)
    try await send("disconnected")
    #expect(controller.phase == .paused)
    try await send("joined")
    #expect(controller.phase == .recording)
    await controller.stopAndProcess()
    try await send("joined")
    #expect(!controller.canStop)
    try await send("left")
    let notes = try FileManager.default.contentsOfDirectory(atPath: inbox.path).filter { $0.hasSuffix(".md") }
    #expect(notes.count == 1)
    let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
    #expect(!files.contains { ["caf", "wav", "m4a", "aiff", "pcm"].contains(URL(fileURLWithPath: $0).pathExtension) })
}
