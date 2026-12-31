import BrainOfflineTranscription
import BrainCore
import BrainMobileCore
import Combine
import SwiftUI
import UniformTypeIdentifiers

@main
struct BrainPhoneApp: App {
    @StateObject private var controller: PhoneController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let owner = PhoneController()
        _controller = StateObject(wrappedValue: owner)
        #if os(iOS)
        MobileCrashReportCollector.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            PhoneRootView(controller: controller)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                controller.resumeWatchRecordings()
                MobileRecordingController.shared.resumePending()
                MobileRecordingController.shared.consumeShortcut()
            }
        }
    }
}

@MainActor
final class PhoneController: ObservableObject {
    private let bridge = PhoneWatchBridge()

    init() {
        bridge.onAudioRecording = { [weak self] record, url in
            Task { @MainActor in
                if MobileRecordingController.shared.importWatchRecording(record, stagingURL: url) {
                    self?.bridge.finishAudioImport(record.id)
                }
            }
        }
        bridge.activate()
    }

    func resumeWatchRecordings() {
        bridge.resumeAudioImports()
    }

}

private struct PhoneRootView: View {
    private enum Sheet: String, Identifiable {
        case settings, inbox

        var id: String { rawValue }
    }

    @ObservedObject var controller: PhoneController
    @ObservedObject private var recording = MobileRecordingController.shared
    @StateObject private var inbox = InboxController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showInboxPrompt = false
    @State private var promptedThisVisit = false
    @State private var sheet: Sheet?

    @ObservedObject private var preview = LivePreview.shared

    private var recorderScreen: some View {
        Color.clear
            .background { Color.black.ignoresSafeArea() }
            .overlay {
                VStack(spacing: 0) {
                    ZStack {
                        if recording.isRecording {
                            BrainRecordingTimer(startedAt: recording.recordingStartedAt)
                                .padding(.bottom, 16)
                                .allowsHitTesting(false)
                        }
                        Color.clear.frame(height: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    Button {
                        recording.toggle()
                    } label: {
                        BrainRecordingMark(isRecording: recording.isRecording)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(recording.isRecording || recording.isStarting ? Text("Stop") : Text("Start"))
                    .accessibilityIdentifier("brain.recording.toggle")
                    .accessibilityHint(recording.status)
                    .accessibilityValue(recording.isRecording ? "recording" : (recording.isStarting ? "requestingPermission" : "ready"))
                    .fixedSize()
                    ZStack {
                        if recording.isRecording && !preview.text.isEmpty {
                            Text(String(preview.text.suffix(100)))
                                .font(.body).foregroundStyle(.white).multilineTextAlignment(.center)
                                .lineLimit(3).truncationMode(.head).padding(.horizontal, 20)
                                .padding(.top, 16)
                                .accessibilityIdentifier("brain.live.transcript")
                                .allowsHitTesting(false)
                        }
                        Color.clear.frame(height: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            }
            .overlay(alignment: .bottom) {
                BrainRecordingFooter { sheet = .settings }
            }
            .overlay(alignment: .topTrailing) {
                Button { sheet = .inbox } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "tray")
                        if !inbox.items.isEmpty { Text(inbox.items.count.formatted()).monospacedDigit() }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .foregroundStyle(.white)
                .accessibilityLabel("Inbox")
                .accessibilityValue(inbox.items.count.formatted())
                .padding(.trailing, 16)
                .disabled(recording.isRecording || recording.isStarting)
            }
            .preferredColorScheme(.dark)
    }

    private var inboxScreen: some View {
        NavigationStack {
            InboxView(items: inbox.items, issues: inbox.issues, destinations: inbox.destinations,
                      refresh: inbox.refresh, preview: inbox.preview,
                      nativePreviewAccess: inbox.nativePreviewAccess, move: inbox.move)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink("Notes") {
                            FiledNotesView(inbox: inbox,
                                           browse: inbox.browse, read: inbox.read)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { self.sheet = nil }
                    }
                }
        }
    }

    var body: some View {
        NavigationStack {
            recorderScreen
                .sheet(item: $sheet) { sheet in
                    switch sheet {
                    case .settings:
                        RecordingSettingsView(inbox: inbox)
                    case .inbox:
                        inboxScreen
                    }
                }
                .task(id: scenePhase) {
                    if scenePhase == .background { promptedThisVisit = false }
                    guard scenePhase == .active else { return }
                    await inbox.refresh()
                    guard !Task.isCancelled, !promptedThisVisit, !inbox.items.isEmpty,
                          self.sheet == nil, !recording.isRecording, !recording.isStarting,
                          recording.errorMessage == nil, !recording.hasPendingProcessing else { return }
                    promptedThisVisit = true
                    showInboxPrompt = true
                }
                .onChange(of: recording.isStarting) { _, starting in
                    if starting { showInboxPrompt = false }
                }
                .onChange(of: recording.recordings.filter(\.exported).map(\.id)) { _, _ in
                    Task { await inbox.refresh() }
                }
                .onChange(of: sheet) { _, current in
                    Task { await inbox.refresh() }
                }
                .alert("Files in Inbox", isPresented: $showInboxPrompt) {
                    Button("Sort Now") { sheet = .inbox }
                    Button("Later", role: .cancel) {}
                } message: {
                    Text("\(inbox.items.count) files are ready to sort.")
                }
                .alert("Brain", isPresented: Binding(get: { recording.errorMessage != nil }, set: { if !$0 { recording.errorMessage = nil } })) {
                    Button("OK") { recording.errorMessage = nil }
                } message: { Text(recording.errorMessage ?? "") }
                .task {
                    controller.resumeWatchRecordings()
                    recording.resumePending()
                    recording.consumeShortcut()
                }
                .onOpenURL { url in
                    guard url.scheme == "brain" else { return }
                    if url.host == "capture" { recording.toggle() }
                }
        }
    }
}

private struct RecordingSettingsView: View {
    @ObservedObject var inbox: InboxController
    @ObservedObject private var recording = MobileRecordingController.shared
    @State private var chooseFolder = false
    @State private var connecting = false
    private enum FolderChoice { case shared, inbox, destination, parent }
    @State private var folderChoice = FolderChoice.inbox
    @State private var folderName = ""
    @State private var askForFolderName = false
    @State private var folderIssue: String?
    @State private var refreshID = UUID()
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Inbox") {
                    Text(RecordingDestinations.inboxFolderPath)
                        .font(.caption)
                        .textSelection(.enabled)
                    Button("Choose Shared Settings Folder…") {
                        folderChoice = .shared
                        chooseFolder = true
                    }
                    .disabled(connecting || recording.isRecording || recording.isStarting || recording.hasPendingProcessing)
                    if connecting { ProgressView() }
                    if let shared = try? SharedFolders.restore() {
                        Text(shared.file.path(percentEncoded: false)).font(.caption).textSelection(.enabled)
                    }
                    Text("Choose the same Brain folder in iCloud Drive on iPhone and Mac. Brain uses Inbox for new transcripts and BrainFolders.json for sorting folders. Choose destinations inside Brain, outside Inbox. Previous files stay in place.")
                        .font(.footnote)
                    Button(SharedFolders.configured() ? "Switch to Local Folder Settings…" : "Choose Inbox Folder…") {
                        folderChoice = .inbox
                        chooseFolder = true
                    }
                        .disabled(connecting || recording.isRecording || recording.isStarting || recording.hasPendingProcessing)
                        .accessibilityIdentifier("brain.obsidian.vault")
                    Text("Choose any folder in Files. Brain saves Markdown there. New dictations save text only.")
                        .font(.footnote)
                }.id(refreshID)
                TranscriptionModelSection(busy: recording.isRecording || recording.isStarting || recording.hasPendingProcessing)
                Section("Destination Folders") {
                    ForEach(inbox.destinations) { folder in
                        LabeledContent {
                            Button("Disconnect") {
                                Task {
                                    do { try await inbox.disconnect(folder) }
                                    catch { folderIssue = error.localizedDescription }
                                }
                            }
                        } label: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                    Button("Add Destination Folder…") {
                        folderChoice = .destination
                        chooseFolder = true
                    }
                    Button("Create Destination Folder…") {
                        folderName = ""
                        askForFolderName = true
                    }
                }
                Section("Apple Watch") {
                    NavigationLink("Session History") { WatchSessionHistory() }
                }
                Section("Recordings") {
                    ForEach(recording.recordings) { record in
                        NavigationLink {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(record.transcript ?? record.state.rawValue).textSelection(.enabled)
                                    if let seconds = record.delayBeforeTranscription {
                                        Text("Before transcription: \(seconds, specifier: "%.1f") s")
                                    }
                                    if record.state == .complete {
                                        if let model = record.recognitionModel { Text(model).font(.caption) }
                                        if FileManager.default.fileExists(atPath: recording.archive.audio(for: record.id).path) {
                                            Button("Re-transcribe as Copy") { recording.retranscribeCopy(record.id, using: .tiny) }
                                                .buttonStyle(.borderedProminent)
                                                .disabled(recording.copyInProgress != nil || recording.isRecording)
                                            if let result = recording.copyResult[record.id] { Text(result).font(.caption) }
                                        }
                                    }
                                    if let seconds = record.transcriptionSeconds {
                                        Text("Transcription: \(seconds, specifier: "%.1f") s")
                                    }
                                }
                                .padding()
                            }
                                .navigationTitle(record.kind == .meeting ? "Meeting" : "Note")
                                .toolbar {
                                    if FileManager.default.fileExists(atPath: recording.archive.audio(for: record.id).path) {
                                        ShareLink(item: recording.archive.audio(for: record.id)) { Image(systemName: "square.and.arrow.up") }
                                    } else if let text = record.transcript {
                                        ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
                                    }
                                }
                                .safeAreaInset(edge: .bottom) {
                                    if [.pending, .interrupted, .failed].contains(record.state) ||
                                        (record.state == .complete && !record.exported) {
                                        Button("Retry transcription / export") {
                                            recording.retry(record.id)
                                        }.padding()
                                    } else if record.state == .complete,
                                              record.transcript?.isEmpty == false,
                                              RecordingDestinations.hasSelectedFolder {
                                        Button("Export Markdown") { recording.exportToFolder(record.id) }.padding()
                                    }
                                }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(record.startedAt, format: .dateTime.day().month().hour().minute())
                                Text("\(record.kind == .meeting ? "meeting" : "note") · \(record.state.rawValue)").font(.caption)
                            }
                        }
                        .accessibilityIdentifier("brain.recording." + record.id.uuidString.lowercased())
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder]) { result in
                do {
                    let folder = try result.get()
                    switch folderChoice {
                    case .shared:
                        connecting = true
                        Task {
                            defer { connecting = false }
                            do {
                                let (grant, bookmark) = try await Task.detached(priority: .userInitiated) {
                                    let grant = try SharedFolders.open(folder)
                                    return (grant, try grant.bookmark())
                                }.value
                                guard !recording.isRecording, !recording.isStarting,
                                      !recording.hasPendingProcessing else { throw InboxFileError.changed }
                                grant.remember(bookmark)
                                inbox.invalidateInbox()
                                refreshID = UUID()
                                await inbox.refresh()
                                recording.resumePending()
                            } catch { folderIssue = error.localizedDescription }
                        }
                        return
                    case .destination:
                        Task {
                            do { try await inbox.connect(folder) }
                            catch { folderIssue = error.localizedDescription }
                        }
                        return
                    case .parent:
                        Task {
                            do {
                                try await inbox.createDestination(named: folderName, in: folder)
                                await inbox.refresh()
                            } catch {
                                folderIssue = "Could not create the destination folder. \(error.localizedDescription)"
                            }
                        }
                        return
                    case .inbox:
                        try RecordingDestinations.setMarkdownFolder(folder)
                        inbox.invalidateInbox()
                        refreshID = UUID()
                        recording.resumePending()
                    }
                    Task { await inbox.refresh() }
                }
                catch { folderIssue = "Folder access was not saved. Choose the folder again." }
            }
            .alert("New Destination Folder", isPresented: $askForFolderName) {
                TextField("Folder name", text: $folderName)
                Button("Choose Parent Folder") {
                    folderChoice = .parent
                    Task { @MainActor in
                        await Task.yield()
                        chooseFolder = true
                    }
                }
                .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Folder Access", isPresented: Binding(get: { folderIssue != nil }, set: { if !$0 { folderIssue = nil } })) {
                Button("OK") { folderIssue = nil }
            } message: {
                Text(folderIssue ?? "")
            }
        }
    }
}

private struct TranscriptionModelSection: View {
    let busy: Bool
    var body: some View {
        Section("Transcription") {
            Text("Telegram TinyASR")
            Text("Russian, English and Ukrainian. Recognition runs on this device.").font(.caption)
            Link("GPL v3+ · Source code", destination: URL(string: "https://github.com/dmdrll-com/brain-app")!)
            Link("Privacy and support", destination: URL(string: "https://brain.dmdrll.com/privacy")!)
        }
    }
}

private struct WatchSessionHistory: View {
    @State private var reports: [SessionReport] = []
    private func reload() async {
        reports = await Task.detached { SessionArchive().reports() }.value
    }
    var body: some View {
        List {
            if reports.isEmpty { Text("No session reports received yet.") }
            ForEach(reports) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.started,format:.dateTime.year().month().day().hour().minute().second())
                        .font(.headline)
                    Text(item.summary).font(.subheadline).monospacedDigit().textSelection(.enabled)
                    ShareLink(item: item.started.formatted() + "\n" + item.summary)
                }
            }
        }
        .navigationTitle("Session History")
        .task { await reload() }
        .refreshable { await reload() }
        .onReceive(NotificationCenter.default.publisher(for:Notification.Name("BrainSessionSaved"))) { _ in
            Task { await reload() }
        }
    }
}
