import BrainCore
import BrainMobileCore
import SwiftUI

@main
struct BrainWatchApp: App {
    @StateObject private var controller: WatchController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let owner = WatchController()
        _controller = StateObject(wrappedValue: owner)
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView(controller: controller)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                controller.resumeRecordings()
            }
        }
    }
}

@MainActor
final class WatchController: ObservableObject {
    @Published var glance = BrainGlanceSnapshot(
        pendingInboxCount: 0,
        meetingActive: false,
        nextActionAvailable: false
    )
    private let bridge = WatchPhoneBridge()

    init() {
        MobileRecordingController.shared.onRecordingReady = { [weak bridge] record, url in
            bridge?.sendAudio(record, url: url)
        }
        bridge.onAcknowledgement = { eventID in
            Task { @MainActor in
                let recording = MobileRecordingController.shared
                if (try? recording.archive.load(eventID)) != nil { recording.markTransferred(eventID) }
            }
        }
        bridge.onGlance = { [weak self] snapshot in
            Task { @MainActor in self?.glance = snapshot }
        }
        bridge.activate()
    }

    func resumeRecordings() {
        MobileRecordingController.shared.consumeShortcut()
        MobileRecordingController.shared.resumePending()
    }
}

private struct WatchRootView: View {
    @State private var showingLive = false
    @State private var showingNotes = false
    @ObservedObject var controller: WatchController
    @ObservedObject private var recording = MobileRecordingController.shared

    var body: some View {
        Color.clear
            .background { Color.black.ignoresSafeArea() }
            .overlay {
                GeometryReader { area in
                    Button {
                        recording.toggle()
                    } label: {
                        BrainRecordingMark(
                            isRecording: recording.isRecording,
                            maximumDiameter: min(area.size.width, area.size.height * 0.40)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(recording.isRecording || recording.isStarting ? Text("Stop") : Text("Start"))
                    .offset(y: -area.size.height * 0.095)
                    .accessibilityIdentifier("brain.watch.recording.toggle")
                    .accessibilityHint(recording.status)
                    .accessibilityValue(recording.isRecording ? "recording" : (recording.isStarting ? "requestingPermission" : "ready"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .ignoresSafeArea()
            }
            .overlay(alignment: .bottom) {
                BrainRecordingTimer(startedAt: recording.isRecording ? recording.recordingStartedAt : nil)
                    .frame(minHeight: 44)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                if !recording.isRecording && !recording.isStarting {
                    HStack {
                        Button("Text only") { showingLive = true }
                            .accessibilityIdentifier("brain.watch.live")
                        Button("Inbox") { showingNotes = true }
                    }.buttonStyle(.bordered).font(.caption).minimumScaleFactor(0.7)
                }
            }
            .sheet(isPresented: $showingLive) { NavigationStack { LiveNoteView() } }
            .sheet(isPresented: $showingNotes) { WatchNotes() }
            .onOpenURL { url in if url.scheme == "brain", url.host == "capture" { recording.toggle() } }
            .task { recording.consumeShortcut(); recording.resumePending() }
            .alert("Brain", isPresented: Binding(get: { recording.errorMessage != nil }, set: { if !$0 { recording.errorMessage = nil } })) {
                Button("OK") { recording.errorMessage = nil }
            } message: { Text(recording.errorMessage ?? "") }
    }
}

private struct WatchNotes: View {
    @State private var inboxOnly = true
    @State private var entries: [NotePage.Entry] = []
    @State private var next: Int?
    @State private var issue: String?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                Picker("Show", selection: $inboxOnly) {
                    Text("Inbox").tag(true)
                    Text("Notes").tag(false)
                }
                ForEach(entries) { entry in
                    NavigationLink(entry.title) {
                        WatchNoteReader(entry: entry, inboxOnly: inboxOnly)
                    }
                }
                if loading { ProgressView() }
                else if let next { Button("More") { Task { await load(next) } } }
                else if entries.isEmpty && issue == nil { Text("No notes yet") }
                if let issue { Text(issue) }
                Button("Refresh") { Task { await load(0) } }.disabled(loading)
            }
            .navigationTitle(inboxOnly ? "Inbox" : "Notes")
            .task(id: inboxOnly) { await load(0) }
        }
    }

    private func load(_ offset: Int) async {
        let mode = inboxOnly
        if offset == 0 { entries = []; next = nil }
        loading = true
        issue = nil
        do {
            let result = try await WatchPhoneBridge.fetch(NoteRequest(inboxOnly: mode, offset: offset))
            guard !Task.isCancelled, mode == inboxOnly else { return }
            let known = Set(entries.map(\.id))
            entries += result.entries.filter { !known.contains($0.id) }
            next = result.next
            issue = result.issue
        } catch {
            guard !Task.isCancelled, mode == inboxOnly else { return }
            issue = "Open Brain on the paired iPhone and try again."
        }
        loading = false
    }
}

private struct WatchNoteReader: View {
    let entry: NotePage.Entry
    let inboxOnly: Bool
    @State private var text = ""
    @State private var next: Int? = 0
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        ScrollView {
            Text(verbatim: text)
            if loading { ProgressView() }
            else if next != nil {
                if failed { Text("Check access on iPhone.") }
                Button(failed ? "Retry" : "More") { Task { await load() } }
            }
        }
        .navigationTitle(entry.title)
        .task { if text.isEmpty { await load() } }
    }

    private func load() async {
        guard let next, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await WatchPhoneBridge.fetch(NoteRequest(inboxOnly: inboxOnly, id: entry.id, offset: next))
            text += result.text ?? ""
            self.next = result.next
            failed = false
        } catch { failed = true }
    }
}
