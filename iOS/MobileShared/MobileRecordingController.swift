import AVFoundation
import BrainCore
import BrainMobileCore
import Foundation
import SwiftUI
#if os(iOS)
import BrainOfflineTranscription
import UIKit
#else
import WatchKit
#endif

@MainActor
final class MobileRecordingController: NSObject, ObservableObject, AVAudioRecorderDelegate {
    static let shared = MobileRecordingController()
    nonisolated static let pendingToggleKey = "brain.recording.pending-toggles"
    @Published private(set) var isRecording = false
    private(set) var recordingStartedAt: ContinuousClock.Instant?
    @Published private(set) var isStarting = false
    @Published private(set) var status = "Ready"
    @Published private(set) var recordings: [RecordingManifest] = []
    @Published var errorMessage: String?
    var onRecordingReady: ((RecordingManifest, URL) -> Void)?
    let archive: RecordingArchive
    private var recorder: AVAudioRecorder?
    private var current: RecordingManifest?
    private var startID: UUID?
    private var observers: [NSObjectProtocol] = []
    private var processing = Set<UUID>()
    var hasPendingProcessing: Bool { !processing.isEmpty }
    #if os(iOS)
    private let transcriber = OfflineRecordingTranscriber()
    private var work: [UUID: Task<Void, Never>] = [:]
    #endif

    private override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        archive = RecordingArchive(root: support.appendingPathComponent("Brain/Recordings", isDirectory: true))
        super.init()
        for var record in archive.recordings() {
            if record.recoverAfterTermination() { try? archive.save(record) }
        }
        reload()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            if began { Task { @MainActor in self?.stop(interrupted: true) } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.stop(interrupted: true) }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stop(interrupted: true) }
        })
    }

    func consumeShortcut() {
        let count = min(8, UserDefaults.standard.integer(forKey: Self.pendingToggleKey))
        UserDefaults.standard.removeObject(forKey: Self.pendingToggleKey)
        for _ in 0..<max(0, count) { toggle() }
    }

    func toggle() {
        if isRecording || isStarting { stop() } else { start() }
    }

    var liveBusy = false

    private func start() {
        guard !liveBusy else { return }
        guard !isRecording, !isStarting else { return }
        #if os(iOS)
        MobileCrashReportCollector.record(.recordRequested)
        MobileCrashReportCollector.record(.microphonePermissionRequested)
        #endif
        let requestID = UUID(); startID = requestID; isStarting = true
        Task { @MainActor in
            let granted = await MobilePermissionCallbackBridge.awaitCallback { completion in
                #if os(iOS)
                AVAudioApplication.requestRecordPermission { completion($0) }
                #else
                AVAudioSession.sharedInstance().requestRecordPermission { completion($0) }
                #endif
            }
            guard startID == requestID else { return }
            defer { isStarting = false; startID = nil }
            #if os(iOS)
            MobileCrashReportCollector.record(granted ? .microphonePermissionGranted : .microphonePermissionDenied)
            #endif
            guard granted else { fail("Allow microphone access in Settings to record."); return }
            do {
                #if os(iOS)
                MobileCrashReportCollector.record(.audioSessionConfiguring)
                #endif
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .default)
                try session.setActive(true)
                let record = RecordingManifest()
                try archive.save(record) // journal the capture before opening the microphone
                let audio = try AVAudioRecorder(url: archive.audio(for: record.id), settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
                ])
                audio.delegate = self
                guard audio.prepareToRecord(), audio.record() else { throw CocoaError(.fileWriteUnknown) }
                recorder = audio; current = record
                recordingStartedAt = .now
                isRecording = true; status = "Recording"
                #if os(iOS)
                if let url = try? SpeechModel.selected.url() {
                    LivePreview.shared.start(url: url, microphone: true)
                }
                MobileCrashReportCollector.record(.recordingStarted)
                #endif
                #if os(watchOS)
                WKInterfaceDevice.current().play(.start)
                #endif
                reload()
            } catch {
                try? AVAudioSession.sharedInstance().setActive(false)
                fail("Recording could not start. Check microphone and available storage.")
            }
        }
    }

    func stop(interrupted: Bool = false) {
        startID = nil; isStarting = false
        guard var record = current else { return }
        #if os(iOS)
        LivePreview.shared.stop()
        MobileCrashReportCollector.record(.recordingStopped)
        #endif
        record.duration = recorder?.currentTime ?? 0
        current = nil; recordingStartedAt = nil; isRecording = false
        recorder?.stop(); recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        record.state = interrupted ? .interrupted : .pending
        do {
            try archive.save(record); reload(); status = interrupted ? "Interrupted — audio saved" : "Audio saved"
            #if os(watchOS)
            WKInterfaceDevice.current().play(.stop)
            onRecordingReady?(record, archive.audio(for: record.id))
            #else
            process(record.id)
            #endif
        } catch { fail("Audio is retained, but its recording journal could not be saved.") }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in if self.recorder?.url == url { self.stop(interrupted: true) } }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let url = recorder.url
        Task { @MainActor in
            guard self.recorder?.url == url else { return }
            self.stop(interrupted: true); self.fail("Recording interrupted. Retained audio can be retried.")
        }
    }

    func resumePending() {
        reload()
        #if os(iOS)
        for record in recordings {
            let awaitingExport = record.state == .complete && !record.exported && record.lightCommand == nil && record.kind != .shopping
            if record.state == .pending || record.state == .interrupted || awaitingExport {
                process(record.id)
            }
        }
        #else
        for record in recordings where !record.transferred && record.state != .recording {
            onRecordingReady?(record, archive.audio(for: record.id))
        }
        #endif
    }

    func retry(_ id: UUID) {
        #if os(iOS)
        process(id)
        #endif
    }
    #if os(iOS)
    @Published private(set) var copyInProgress: UUID?
    @Published private(set) var copyResult: [UUID: String] = [:]

    func retranscribeCopy(_ id: UUID, using choice: SpeechModel) {
        guard copyInProgress == nil, !processing.contains(id),
              var copy = try? archive.load(id), copy.state == .complete else { return }
        copyInProgress = id
        copyResult[id] = "Re-transcribing locally… Keep Brain open."
        processing.insert(id)
        work[id] = Task { @MainActor in
            defer {
                processing.remove(id)
                work[id] = nil
                copyInProgress = nil
            }
            do {
                let audio = archive.audio(for: id)
                guard FileManager.default.isReadableFile(atPath: audio.path) else {
                    copyResult[id] = "Original audio is unavailable on this iPhone."; return
                }
                let model = try choice.url()
                let started = Date()
                let text = try await transcriber.transcribe(audio: audio, model: model)
                try Task.checkCancellation()
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    copyResult[id] = "Original unchanged."; return
                }
                copy.transcript = text
                copy.recognitionModel = choice.title
                copy.transcriptionSeconds = Date().timeIntervalSince(started)
                let inbox = try RecordingDestinations.inboxFolder()
                let access = inbox.scope?.startAccessingSecurityScopedResource() ?? false
                defer { if access { inbox.scope?.stopAccessingSecurityScopedResource() } }
                try RecordingExportWriter.exportCopy(copy, toInbox: inbox.folder)
                copyResult[id] = "New transcript saved in Inbox. Original unchanged."
            } catch { copyResult[id] = "Could not save a copy. " + error.localizedDescription }
        }
    }

    func exportToFolder(_ id: UUID) {
        guard RecordingDestinations.hasSelectedFolder,
              let record = try? archive.load(id), record.state == .complete else { return }
        process(id, exportAgain: true)
    }
    #endif

    func markTransferred(_ id: UUID) {
        guard var record = try? archive.load(id) else { return }
        record.transferred = true
        do { try archive.save(record); reload() } catch { fail("Could not save transfer acknowledgement.") }
    }

    #if os(iOS)
    func importWatchRecording(_ manifest: RecordingManifest, stagingURL: URL) -> Bool {
        do {
            if let existing = try? archive.load(manifest.id),
               FileManager.default.fileExists(atPath: archive.audio(for: manifest.id).path) {
                if existing.state == .pending || existing.state == .interrupted {
                    process(existing.id)
                }
                return true
            }
            var record = manifest; record.state = .pending; record.exported = false; record.transferred = true
            try FileManager.default.createDirectory(at: archive.directory(for: record.id), withIntermediateDirectories: true)
            let destination = archive.audio(for: record.id)
            if FileManager.default.fileExists(atPath: destination.path) {
                if FileManager.default.fileExists(atPath: stagingURL.path),
                   !FileManager.default.contentsEqual(atPath: destination.path, andPath: stagingURL.path) {
                    throw CocoaError(.fileWriteFileExists)
                }
            } else { try FileManager.default.moveItem(at: stagingURL, to: destination) }
            try archive.save(record); reload(); process(record.id)
            return true
        } catch { fail("Watch audio could not be imported. The original remains on Watch."); return false }
    }

    private func process(_ id: UUID, exportAgain: Bool = false) {
        guard !processing.contains(id), var record = try? archive.load(id) else { return }
        processing.insert(id)
        work[id] = Task { @MainActor in
            let background = UIApplication.shared.beginBackgroundTask(withName: "Brain local transcription") { [weak self] in
                Task { @MainActor in self?.work[id]?.cancel() }
            }
            defer {
                processing.remove(id); work[id] = nil; reload()
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            do {
                if record.state != .complete {
                    record.state = .transcribing; try archive.save(record); reload()
                    if !isRecording { status = "Transcribing locally" }
                    let choice = SpeechModel.selected
                    let model = try choice.url()
                    let evidence = try AVAudioFile(forReading: archive.audio(for: id))
                    record.duration = Double(evidence.length) / evidence.fileFormat.sampleRate
                    let transcriptionStart = ContinuousClock.now
                    record.delayBeforeTranscription = max(0, Date().timeIntervalSince(record.startedAt.addingTimeInterval(record.duration)))
                    let text = try await transcriber.transcribe(audio: archive.audio(for: id), model: model,
                        checkpoint: archive.directory(for: id).appendingPathComponent("transcription-progress.json"))
                    try Task.checkCancellation()
                    let elapsed = transcriptionStart.duration(to: .now).components
                    record.transcriptionSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    record.recognitionModel = choice.title
                    record.transcript = text
                    record.kind = RecordingManifest.filingKind(text: text, duration: record.duration)
                    record.state = .complete; try archive.save(record)
                }
                if !record.exported || exportAgain {
                    if exportAgain || record.exportedToInbox != true {
                        try RecordingDestinations.exportTranscriptToInbox(record)
                        record.exportedToInbox = true
                    }
                    record.exported = true; try archive.save(record)
                }
                if !isRecording {
                    status = record.transcript?.isEmpty == false ? "Transcript saved" : "Audio saved"
                }
            } catch {
                if record.state != .complete { record.state = error is CancellationError ? .pending : .failed }
                try? archive.save(record)
                if error is CancellationError { return }
                if record.state == .complete {
                    fail("Transcript kept in Recordings. Check the Inbox folder in Settings and retry export. " + error.localizedDescription)
                } else {
                    fail("Audio kept in Recordings. Transcription failed. " + error.localizedDescription)
                }
            }
        }
    }
    #endif

    private func reload() { recordings = archive.recordings() }
    private func fail(_ message: String) {
        status = isRecording ? "Recording — previous operation needs attention" : message
        errorMessage = message
    }
}

#if os(iOS)
@MainActor
enum RecordingDestinations {
    private static let vaultKey = "brain.recording.obsidian-vault"

    private static let folderKey = "brain.recording.markdown-folder"

    private static let legacyInboxPath = "02 Projects/Brain/Meetings"

    static var usesDefaultInbox: Bool { !hasSelectedFolder }

    static func inboxFolder() throws -> (folder: URL, scope: URL?) {
        if let shared = try SharedFolders.restore() {
            return (shared.inbox, shared.root)
        }
        if let bookmark = UserDefaults.standard.data(forKey: folderKey) {
            guard let folder = resolve(bookmark) else { throw CocoaError(.fileReadNoPermission) }
            return (folder, folder)
        }
        if let bookmark = UserDefaults.standard.data(forKey: vaultKey) {
            guard let root = resolve(bookmark) else { throw CocoaError(.fileReadNoPermission) }
            return (root.appendingPathComponent(legacyInboxPath, isDirectory: true), root)
        }
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        return (documents.appendingPathComponent("Inbox", isDirectory: true), nil)
    }

    static var hasSelectedFolder: Bool {
        SharedFolders.configured() || UserDefaults.standard.data(forKey: folderKey) != nil ||
            UserDefaults.standard.data(forKey: vaultKey) != nil
    }

    static var inboxFolderPath: String {
        if usesDefaultInbox { return "Files → On My iPhone → Brain → Inbox" }
        return (try? inboxFolder().folder.path(percentEncoded: false)) ?? "Choose Inbox folder again"
    }

    static func setMarkdownFolder(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: folderKey)
        SharedFolders.forget()
    }

    private static func resolve(_ data: Data) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale), !stale else { return nil }
        return url
    }
    static func exportTranscriptToInbox(_ record: RecordingManifest) throws {
        let inbox = try inboxFolder()
        let access = inbox.scope?.startAccessingSecurityScopedResource() ?? false
        defer { if access { inbox.scope?.stopAccessingSecurityScopedResource() } }
        try RecordingExportWriter.exportTranscript(record, toInbox: inbox.folder)
    }

}
#endif
