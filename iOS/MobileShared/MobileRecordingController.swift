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
final class MobileRecordingController: NSObject, ObservableObject {
    static let shared = MobileRecordingController()
    private var launch = CaptureLaunch()
    private var capturePhase: ScenePhase = .background
    @Published private(set) var isRecording = false
    private(set) var recordingStartedAt: ContinuousClock.Instant?
    @Published private(set) var isStarting = false
    @Published private(set) var status = "Ready"
    @Published private(set) var recordings: [RecordingManifest] = []
    @Published var errorMessage: String?
    var onRecordingReady: ((RecordingManifest, URL) -> Void)?
    let archive: RecordingArchive
    private var finishing = false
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
        #if os(iOS)
        BrainLiveTimer.clearPreviousSession()
        #endif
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

    func sceneChanged(_ phase: ScenePhase) {
        capturePhase = phase
        handleCaptureLaunch(request: false)
    }

    func handleCaptureLaunch(request: Bool = true) {
        let busy = isStarting || isRecording || finishing || liveBusy
        if launch.update(request: request, foreground: capturePhase == .active, busy: busy,
                         activating: capturePhase == .inactive) { start() }
    }

    func toggle() {
        if isRecording || isStarting { stop() } else { start() }
    }

    var liveBusy = false

    func start() {
        guard !liveBusy, !finishing else { return }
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
                try startAuthorized()
            } catch {
                try? AVAudioSession.sharedInstance().setActive(false)
                fail("Could not start dictation. Check the microphone and speech model.")
            }
        }
    }

    #if os(iOS)
    private var controlHeartbeat: Task<Void, Never>?

    /// Attempt a system-initiated background start only after prior permission
    /// and only while a visible Live Activity is available.
    func startFromControlIfPermitted() -> Bool {
        guard !isRecording, !isStarting, !finishing, !liveBusy else { return true }
        guard AVAudioApplication.shared.recordPermission == .granted,
              BrainLiveTimer.begin(at: Date()) else { return false }
        do {
            try startAuthorized()
            return true
        } catch {
            try? AVAudioSession.sharedInstance().setActive(false)
            BrainLiveTimer.end()
            return false
        }
    }
    #endif

    private func startAuthorized() throws {
        #if os(iOS)
        MobileCrashReportCollector.record(.audioSessionConfiguring)
        #endif
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        try LivePreview.shared.start(url: SpeechModel.selected.url(), microphone: true)
        let sessionRecord = RecordingManifest()
        current = sessionRecord
        let destination = try? RecordingDestinations.inboxFolder()
        let archive = self.archive
        LivePreview.shared.checkpoint { segments in
            var draft = sessionRecord
            draft.duration = segments.last?.end ?? 0
            draft.transcript = segments.map(\.text).joined(separator: " ")
            draft.state = .complete
            draft.liveDigest = (try? archive.load(draft.id))?.liveDigest
            try archive.save(draft)
            guard let destination else { throw CocoaError(.fileWriteNoPermission) }
            let access = destination.scope?.startAccessingSecurityScopedResource() ?? false
            defer { if access { destination.scope?.stopAccessingSecurityScopedResource() } }
            draft.liveDigest = try RecordingExportWriter.checkpoint(draft, toInbox: destination.folder)
            draft.exportedToInbox = true
            draft.exported = true
            try archive.save(draft)
        }
        recordingStartedAt = .now
        isRecording = true; status = "Recording"
        #if os(iOS)
        MobileCrashReportCollector.record(.recordingStarted)
        #endif
        #if os(watchOS)
        WKInterfaceDevice.current().play(.start)
        #endif
        reload()
        #if os(iOS)
        let began = sessionRecord.startedAt
        _ = BrainLiveTimer.begin(at: began)
        BrainControlStatus.publish(began)
        controlHeartbeat?.cancel()
        controlHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard self?.current?.id == sessionRecord.id else { return }
                BrainControlStatus.publish(began)
                await BrainLiveTimer.renew()
            }
        }
        #endif
    }

    func stop(interrupted: Bool = false) {
        startID = nil; isStarting = false
        guard var record = current else { return }
        #if os(iOS)
        controlHeartbeat?.cancel()
        controlHeartbeat = nil
        BrainControlStatus.publish(nil)
        BrainLiveTimer.end()
        MobileCrashReportCollector.record(.recordingStopped)
        #endif
        record.duration = max(0, Date().timeIntervalSince(record.startedAt))
        current = nil; recordingStartedAt = nil; isRecording = false
        finishing = true
        status = "Finishing transcript…"
        let background = UIApplication.shared.beginBackgroundTask(withName: "Finish transcript")
        Task { @MainActor in
            defer {
                finishing = false
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            let result = await LivePreview.shared.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            let text = result.segments.map(\.text).joined(separator: " ")
            guard !text.isEmpty else {
                status = "Ready"
                if result.incomplete { fail("Transcription was interrupted. Audio was not saved.") }
                return
            }
            record.transcript = text
            record.recognitionModel = SpeechModel.selected.title
            // Keep the same Voice note filename even across the five-minute threshold.
            record.liveDigest = (try? archive.load(record.id))?.liveDigest
            record.state = .complete
            do {
                try archive.save(record)
                reload()
                process(record.id)
                if result.incomplete || interrupted {
                    errorMessage = "Dictation was interrupted. The transcript may be incomplete."
                }
            } catch {
                fail("Could not save the transcript. Copy it now.\n" + text)
            }
        }
    }

    func resumePending() {
        reload()
        #if os(iOS)
        for record in recordings where record.id != current?.id && !finishing {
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
                    if let text = record.transcript {
                        let id = record.id, started = record.startedAt
                        await DriveTranscriptCopies.shared.enqueue(id: id, started: started, source: "iPhone", text: text)
                    }
                }
                if !isRecording {
                    status = "Transcript saved"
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

    private func reload() { recordings = archive.recordings().filter { $0.id != current?.id } }
    private func fail(_ message: String) {
        status = isRecording ? "Recording — previous operation needs attention" : message
        errorMessage = message
    }
}

#if os(iOS)
@MainActor
enum RecordingDestinations {
    nonisolated private static let vaultKey = "brain.recording.obsidian-vault"

    nonisolated private static let folderKey = "brain.recording.markdown-folder"

    nonisolated private static let legacyInboxPath = "02 Projects/Brain/Meetings"

    static var usesDefaultInbox: Bool { !hasSelectedFolder }

    nonisolated static func inboxFolder() throws -> (folder: URL, scope: URL?) {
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

    @MainActor static func prepareDefault() async {
        guard usesDefaultInbox, let local = try? inboxFolder().folder,
              BrainCloudInbox.canReplaceEmptyFolder(local),
              let cloud = await BrainCloudInbox.resolve(),
              usesDefaultInbox, !MobileRecordingController.shared.isRecording,
              !MobileRecordingController.shared.isStarting,
              BrainCloudInbox.canReplaceEmptyFolder(local) else { return }
        try? setMarkdownFolder(cloud.folder)
    }

    static var inboxFolderPath: String {
        if usesDefaultInbox { return "Files → On My iPhone → Brain → Inbox" }
        return (try? BrainCloudInbox.displayPath(inboxFolder().folder)) ?? "Choose Inbox folder again"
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

    nonisolated private static func resolve(_ data: Data) -> URL? {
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
