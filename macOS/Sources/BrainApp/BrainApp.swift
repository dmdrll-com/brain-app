import UniformTypeIdentifiers
import AppKit
import BrainAppSupport
import BrainCore
import Combine
import Carbon
import Darwin
import SwiftUI

@main
struct BrainApp: App {
    @NSApplicationDelegateAdaptor(BrainApplicationDelegate.self) private var appDelegate
    @StateObject private var menuBar: BrainMenuBarController
    @StateObject private var launchAtLogin: LaunchAtLoginController
    @StateObject private var notesFolder: TranscriptsFolderController
    @StateObject private var inbox: InboxController
    @StateObject private var meeting: MeetingWorkflowController
    @StateObject private var localConnection: MeetLocalConnectionController
    @StateObject private var settingsWindow: AppWindowPresenter

    init() {
        let environment = ProcessInfo.processInfo.environment
        let qa: InternalMeetQAConfiguration?
        do { qa = try InternalMeetQAConfiguration.resolve(environment: environment) }
        catch {
            fputs("Invalid internal QA configuration; refusing normal app-state fallback.\n", stderr)
            exit(64)
        }
        let smokeRoot = environment["BRAIN_SMOKE_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let sandboxQA = environment["BRAIN_TESTFLIGHT_QA"] == "1"
        let isolatedRoot: URL?
        if sandboxQA {
            let identifier = Bundle.main.bundleIdentifier ?? ""
            guard BrainDistribution.requiresChromeFolderGrant,
                  identifier.hasPrefix("com.deemidroll.brain.mac.qa"), smokeRoot == nil, qa == nil,
                  FileManager.default.homeDirectoryForCurrentUser.path.contains("/Library/Containers/\(identifier)/Data") else {
                fputs("Sandbox QA requires its own sandboxed identity and container.\n", stderr)
                exit(64)
            }
            isolatedRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("BrainQA", isDirectory: true)
        } else { isolatedRoot = qa?.applicationSupportRoot ?? smokeRoot }
        let launch = LaunchAtLoginController()
        let presenter = AppWindowPresenter()
        let panel = RecordingPanel()
        let reviewPresenter = AppWindowPresenter()
        let preferences = isolatedRoot == nil || sandboxQA ? UserDefaults.standard : UserDefaults(suiteName: "\(Bundle.main.bundleIdentifier ?? "Brain").isolated")!
        if isolatedRoot != nil { preferences.set(false, forKey: "BrainAutomaticallyRecordMeet") }
        let notesFolder = TranscriptsFolderController(defaults: preferences,
            defaultFolderURL: isolatedRoot?.appendingPathComponent("Inbox", isDirectory: true))
        let metrics = isolatedRoot.map { ProductMetrics(url: $0.appendingPathComponent("metrics.json"), environment: "testing") } ?? .shared
        let faceTimeVisual = FaceTimeCallVisualActivity()
        let faceTimeObserver: FaceTimeCallObserving?
        if smokeRoot == nil && qa == nil {
            faceTimeObserver = { enabled in await faceTimeVisual.observe(isEnabled: enabled) }
        } else { faceTimeObserver = nil }
        let workflow = MeetingWorkflowController(
            applicationSupportRoot: isolatedRoot,
            transcriptsFolderURL: notesFolder.configuredFolderURL,
            requiresSelectedTranscriptsFolder: true,
            transcriptsFolderIsAuthorized: { notesFolder.isSetupComplete },
            useDefaultVaultRoot: false,
            productMetrics: metrics,
            monitorMeet: smokeRoot == nil,
            faceTimeCallObservation: faceTimeObserver,
            invalidateFaceTimeObservation: { faceTimeVisual.invalidate() },
            resumeInterruptedProcessing: isolatedRoot == nil || sandboxQA,
            internalQAConfiguration: qa,
            managedMeetBridge: BrainDistribution.usesManagedMeetBridge,
            requiresSelectedMeetBridge: BrainDistribution.requiresChromeFolderGrant,
            automationDefaults: preferences
        )
        if isolatedRoot == nil {
            BrainTrigger.start()
            workflow.driveCopies = .shared
            Task { await DriveTranscriptCopies.shared.retry() }
        }
        let connection = MeetLocalConnectionController(workflow: workflow,
            extensionID: "ahgkfkegjhimigcjlcnpfobjdcigacap",
            namespace: Bundle.main.bundleIdentifier ?? "com.deemidroll.brain",
            automaticConnectionAllowed: { notesFolder.isSetupComplete && notesFolder.automaticChromeConnectionAllowed },
            enabled: BrainDistribution.usesManagedMeetBridge && smokeRoot == nil && qa == nil)
        let inbox = InboxController(inboxURL: notesFolder.folderURL, defaults: preferences, stateRoot: isolatedRoot?.appendingPathComponent("InboxState", isDirectory: true))
        if let grant = notesFolder.shared { inbox.useShared(grant) }
        workflow.connectedTranscriptFolders = inbox.connectedFolders
        inbox.onFoldersChanged = { workflow.connectedTranscriptFolders = $0 }
        _inbox = StateObject(wrappedValue: inbox)
        _localConnection = StateObject(wrappedValue: connection)
        _notesFolder = StateObject(wrappedValue: notesFolder)
        _meeting = StateObject(wrappedValue: workflow)
        _launchAtLogin = StateObject(wrappedValue: launch)
        _settingsWindow = StateObject(wrappedValue: presenter)
        let controls = BrainMenuView(meeting: workflow, launchAtLogin: launch, notesFolder: notesFolder,
                                     settingsWindow: presenter, localConnection: connection, inbox: inbox,
                                     closePanel: { [weak panel] in panel?.close() })
        panel.install(controls)
        let menu = BrainMenuBarController(meeting: workflow, panel: panel) {
            if workflow.phase == .failed {
                reviewPresenter.show(title: "Transcript", defaultSize: NSSize(width: 760, height: 680)) {
                    MeetingReviewView(meeting: workflow, close: { reviewPresenter.close() })
                }
            } else { Task { await inbox.refresh() } }
        }
        _menuBar = StateObject(wrappedValue: menu)
        appDelegate.refreshInbox = {
            if notesFolder.isSetupComplete { Task { await inbox.refresh() } }
        }
        if notesFolder.isSetupComplete { inbox.startMonitoring() }
        appDelegate.showControls = {
            if notesFolder.isSetupComplete {
                Task { await inbox.refresh() }
                // The status item may still have a zero-sized frame during launch.
                Task { @MainActor in menu.present() }
            } else {
                presenter.show(title: "Brain Settings", defaultSize: NSSize(width: 520, height: 640)) {
                    BrainSettingsView(launchAtLogin: launch, notesFolder: notesFolder, meeting: workflow, localConnection: connection, inbox: inbox)
                }
            }
        }
        appDelegate.isBusy = { workflow.hasPendingWork }
        appDelegate.checkpointForQuit = { connection.stop(); workflow.checkpointForTermination() }
        appDelegate.finalizeForQuit = { await workflow.finalizeCaptureForTermination() }
        if isolatedRoot != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                presenter.show(title: qa == nil ? "Brain Mac — isolated build verification" : "Brain Mac — internal monitor QA", defaultSize: NSSize(width: 900, height: 760)) {
                    VStack {
                        Text(qa == nil ? "Isolated verification: no vault selected; Meet automation off." : "Internal QA: real monitor; no vault or saved opt-in; production audio permissions required.").font(.headline).padding()
                        HStack(alignment: .top) {
                            controls
                            BrainSettingsView(launchAtLogin: launch, notesFolder: notesFolder, meeting: workflow, localConnection: connection, inbox: inbox)
                        }
                    }
                }
            }
        }
    }

    var body: some Scene {
        Settings {
            BrainSettingsView(launchAtLogin: launchAtLogin, notesFolder: notesFolder, meeting: meeting, localConnection: localConnection, inbox: inbox)
        }
    }
}

/// Supported AppKit status item persistence is shared by both Mac packaging entry points.
@MainActor
final class BrainMenuBarController: NSObject, ObservableObject {
    let item: NSStatusItem
    private let panel: RecordingPanel
    private var phaseSubscription: AnyCancellable?

    init(meeting: MeetingWorkflowController, panel: RecordingPanel, showReview: @escaping @MainActor () -> Void) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.panel = panel
        super.init()
        item.autosaveName = (Bundle.main.bundleIdentifier ?? "Brain") + ".main-status"
        item.button?.setAccessibilityLabel("Brain")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        let applicationIcon = NSApplication.shared.applicationIconImage
        phaseSubscription = meeting.$phase.sink { [weak self] phase in
            let recording = phase == .recording
            self?.item.button?.image = Self.mark(recording: recording)
            NSApplication.shared.applicationIconImage = recording ? Self.mark(recording: true, size: 512) : applicationIcon
            if phase == .review || phase == .failed {
                Task { @MainActor in
                    guard meeting.phase == .review || (meeting.phase == .failed && meeting.canDeleteReviewedRecording) else { return }
                    showReview()
                }
            }
            self?.item.button?.toolTip = phase == .paused ? "Brain — Paused" : (recording ? "Brain — Recording" : "Brain")
        }
    }

    static func mark(recording: Bool, size: CGFloat = 20) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            BrainBrand.drawMark(in: context, rect: rect, recording: recording)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = recording ? "Brain recording" : "Brain"
        return image
    }

    func present() {
        panel.present(at: item.button)
    }

    @objc private func togglePopover() {
        if panel.popover.isShown { panel.close() }
        else { present() }
    }
}

@MainActor
private final class BrainApplicationDelegate: NSObject, NSApplicationDelegate {
    var refreshInbox: (() -> Void)?
    var showControls: (() -> Void)?
    var isBusy: (() -> Bool)?
    var checkpointForQuit: (() -> Void)?
    var finalizeForQuit: (() async -> Void)?
    private var quitWarning: NSAlert?
    private var terminationPending = false
    private var terminationReplySent = false

    func applicationDidBecomeActive(_ notification: Notification) { refreshInbox?() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Explicit Finder launch must remain usable even when the menu bar is crowded.
        let loginLaunch = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !loginLaunch,
           ProcessInfo.processInfo.environment["BRAIN_SMOKE_ROOT"] == nil,
           ProcessInfo.processInfo.environment["BRAIN_INTERNAL_MEET_QA_ROOT"] == nil {
            showControls?()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControls?()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending { return .terminateLater }
        guard isBusy?() == true else { return .terminateNow }
        terminationPending = true
        terminationReplySent = false
        showControls?()
        let alert = NSAlert()
        alert.messageText = "Quit Brain with unfinished work?"
        alert.informativeText = "Recording or processing is still in progress. Brain will try to save and recover unfinished work after you reopen it. Some audio or results may be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        quitWarning = alert
        let respond: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { sender.reply(toApplicationShouldTerminate: false); return }
            self.quitWarning = nil
            if response != .alertSecondButtonReturn {
                self.terminationPending = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            // This fallback belongs only to this confirmed application exit. It
            // also covers a blocked main thread or an unresponsive audio driver.
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { _exit(EXIT_SUCCESS) }
            self.checkpointForQuit?()
            // Audio finalization gets a short best-effort window. Neither inference
            // nor a stuck capture service can prevent the owner's confirmed exit.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.completeTermination(sender)
            }
            Task { @MainActor [weak self] in
                await self?.finalizeForQuit?()
                self?.completeTermination(sender)
            }
        }
        // A transient popover can disappear while the confirmation is open.
        if let window = sender.keyWindow, window.styleMask.contains(.titled) {
            alert.beginSheetModal(for: window, completionHandler: respond)
        } else {
            DispatchQueue.main.async { respond(alert.runModal()) }
        }
        return .terminateLater
    }

    private func completeTermination(_ sender: NSApplication) {
        guard terminationPending, !terminationReplySent else { return }
        terminationReplySent = true
        sender.reply(toApplicationShouldTerminate: true)
    }

}

// SwiftUI's borderless Menu still draws the AppKit focus ring in a popover.
// Keep native keyboard navigation and VoiceOver without changing other controls.
private struct BrainActionsMenu: NSViewRepresentable {
    let settings: () -> Void
    let inbox: () -> Void

    final class Button: NSPopUpButton {
        var actions: BrainActionsMenu?

        init() {
            super.init(frame: .zero, pullsDown: true)
            isBordered = false
            focusRingType = .none
            (cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            imagePosition = .imageOnly
            addItem(withTitle: "")
            item(at: 0)?.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
            setAccessibilityLabel("Brain menu")
            setAccessibilityIdentifier("brain.menu")
            addAction("Settings…", #selector(openSettings))
            addAction("Open Inbox in Finder", #selector(openInbox))
            menu?.addItem(.separator())
            addAction("Quit Brain", #selector(quitBrain))
        }

        required init?(coder: NSCoder) { nil }

        private func addAction(_ title: String, _ action: Selector) {
            menu?.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }

        @objc private func openSettings() { actions?.settings() }
        @objc private func openInbox() { actions?.inbox() }
        @objc private func quitBrain() { NSApp.terminate(nil) }
    }

    func makeNSView(context: Context) -> Button { Button() }
    func updateNSView(_ button: Button, context: Context) { button.actions = self }
}

struct BrainMenuView: View {
    @StateObject private var display = RecordingDisplaySize()
    @ObservedObject private var preview = LivePreview.shared
    @FocusState private var recordingButtonFocused: Bool
    @ObservedObject var meeting: MeetingWorkflowController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    @ObservedObject var notesFolder: TranscriptsFolderController
    @ObservedObject var settingsWindow: AppWindowPresenter
    @ObservedObject var localConnection: MeetLocalConnectionController
    @ObservedObject var inbox: InboxController
    let closePanel: () -> Void

    private var canvas: CGFloat { min(display.canvas, 216) }

    var body: some View {
        RecordingControls {
            if meeting.canStop {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let elapsed = timerText(meeting.recordingElapsed() ?? 0)
                    Text(elapsed)
                        .font(.title2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(meeting.phase == .paused ? "Recording paused" : "Recorded time")
                        .accessibilityValue(elapsed)
                }
                .fixedSize()
                .allowsHitTesting(false)
            }
        } control: {
            recordingButton
        } captions: {
            if preview.active {
                LiveCaptions(preview: preview)
                    .padding(.horizontal, 12)
            }
        }
        .overlay(alignment: .top) { header }
        .background(Color(white: 0.052).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .background(RecordingScreenObserver { display.update(screen: $0) }.frame(width: 0, height: 0))
    }

    private var header: some View {
        HStack {
            Text("Brain").font(.system(size: 28, weight: .semibold))
            Spacer()
            BrainActionsMenu(settings: showSettings) {
                if notesFolder.revealInbox() { closePanel() }
                else { showSettings() }
            }
            .frame(width: 32, height: 32)
        }
        .padding(.horizontal, 24)
        .padding(.top, 36)
    }

    private var recordingButton: some View {
        Button {
            Task {
                if meeting.canStop { await meeting.stopAndProcess(waitForProcessing: false) }
                else {
                    meeting.reset()
                    await meeting.start(title: meeting.detectedMeetingTitle)
                }
            }
        } label: {
            Image(nsImage: BrainMenuBarController.mark(recording: meeting.phase == .recording, size: canvas))
                .frame(width: canvas, height: canvas)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focused($recordingButtonFocused)
        .focusEffectDisabled()
        .overlay {
            if recordingButtonFocused {
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
                    .padding(canvas * 0.05)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(buttonTitle)
        .accessibilityLabel(buttonTitle)
        .disabled((!notesFolder.isSetupComplete && !meeting.canStop) || meeting.phase == .starting || (meeting.phase == .processing && !meeting.canStart))
        .accessibilityIdentifier("brain.recording.toggle")
    }

    private func showSettings() {
        closePanel()
        settingsWindow.show(title: "Brain Settings", defaultSize: NSSize(width: 520, height: notesFolder.isSetupComplete ? 520 : 640)) {
            BrainSettingsView(launchAtLogin: launchAtLogin, notesFolder: notesFolder, meeting: meeting, localConnection: localConnection, inbox: inbox)
        }
    }

    private func timerText(_ elapsed: TimeInterval) -> String {
        let seconds = Int(elapsed)
        if seconds >= 3_600 {
            return String(format: "%ld:%02ld:%02ld", seconds / 3_600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02ld:%02ld", seconds / 60, seconds % 60)
    }

    private var buttonTitle: String {
        switch meeting.phase {
        case .recording, .paused: "Stop"
        case .starting: "Starting…"
        case .processing: meeting.canStart ? "Start" : "Finalizing…"
        default: "Start"
        }
    }
}

private struct MeetingReviewView: View {
    @ObservedObject var meeting: MeetingWorkflowController
    let close: () -> Void
    @State private var showingProblemReport = false
    @State private var problemReportSource: TranscriptionProblemReportSource?
    @State private var confirmDelete = false
    @State private var deleteTarget: MeetingID?
    @State private var sharingStatus = ""
    @State private var sharingError = ""
    @State private var showSharingError = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    reviewHeader

                    if !meeting.summaryText.isEmpty {
                        reviewSection("Summary", symbol: "text.alignleft") {
                            Text(meeting.summaryText)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if !meeting.insights.isEmpty {
                        reviewSection("Decisions and actions", symbol: "checklist") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(meeting.insights) { insight in
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: insightSymbol(insight.kind))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                        Text(insight.text)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if !meeting.transcriptText.isEmpty {
                        reviewSection("Transcript with timestamps", symbol: "captions.bubble") {
                            Text(meeting.transcriptText)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let error = meeting.errorMessage {
                        Label(error, systemImage: "xmark.octagon")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(24)
            }

            Divider()
            reviewActions
                .padding(16)
        }
        .frame(minWidth: 760, minHeight: 500)
        .onAppear { meeting.recordReviewOpened() }
        .alert("Couldn’t complete action", isPresented: $showSharingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sharingError)
        }
        .sheet(isPresented: $showingProblemReport) {
            if let source = problemReportSource {
                TranscriptionProblemReportView(source: source, retry: { language in
                    guard !meeting.canStop, meeting.phase != .starting, let id = source.record?.id else { return }
                    meeting.openMeetDraft(id)
                    guard meeting.canRetranscribe else { return }
                    showingProblemReport = false
                    Task { await meeting.retranscribe(language: language) }
                }, close: { showingProblemReport = false })
            }
        }
        .confirmationDialog("Delete this recording and note from Brain?", isPresented: $confirmDelete) {
            Button("Delete recording and note", role: .destructive) {
                if let deleteTarget, meeting.deleteReviewedRecording(expectedID: deleteTarget) { close() }
            }
        } message: {
            Text("The Markdown file is removed from your transcripts folder. A recovery copy is kept in Recently Deleted.")
        }
    }

    private var reviewHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.currentTitle.isEmpty ? "Meeting review" : meeting.currentTitle)
                        .font(.title2.weight(.semibold))
                    Text(meeting.status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if meeting.phase == .processing {
                    ProgressView()
                        .controlSize(.small)
                } else if meeting.phase == .published {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }

            if !meeting.destinationPath.isEmpty {
                Label(URL(fileURLWithPath: meeting.destinationPath).lastPathComponent, systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .help(meeting.destinationPath)
            }
            Button("Report a Problem…") {
                problemReportSource = meeting.transcriptionProblemReportSource
                showingProblemReport = problemReportSource != nil
            }
                .font(.callout)
                .disabled(!meeting.canReportTranscriptionProblem)
            if !sharingStatus.isEmpty {
                Text(sharingStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var reviewActions: some View {
        HStack(spacing: 8) {
            Menu("Re-transcribe…") {
                ForEach(TranscriptionLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) { Task { await meeting.retranscribe(language: language) } }
                }
            }
            .fixedSize()
            .disabled(!meeting.canRetranscribe)
            Button("Delete…", role: .destructive) {
                deleteTarget = meeting.reviewedRecordingID
                confirmDelete = deleteTarget != nil
            }
            .foregroundStyle(.red)
            .disabled(!meeting.canDeleteReviewedRecording)
            Spacer(minLength: 8)
            Button {
                useMarkdownFile { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            } label: { Image(systemName: "folder") }
            .help("Reveal in Finder")
            .accessibilityLabel("Reveal in Finder")
            .disabled(!meeting.canShareReviewedNote)
            Button("Copy MD") {
                useMarkdownFile { file in
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.writeObjects([file as NSURL]) else { throw CocoaError(.fileWriteUnknown) }
                    sharingStatus = "Markdown file copied"
                }
            }
            .help("Copy as MD File")
            .accessibilityLabel("Copy as MD File")
            .disabled(!meeting.canShareReviewedNote)
            Button("Copy text") {
                do {
                    let markdown = try meeting.markdownForSharing()
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.setString(markdown, forType: .string) else { throw CocoaError(.fileWriteUnknown) }
                    sharingStatus = "Markdown text copied"
                } catch {
                    sharingError = error.localizedDescription
                    showSharingError = true
                }
            }
            .help("Copy to Clipboard")
            .accessibilityLabel("Copy to Clipboard")
            .disabled(!meeting.canShareReviewedNote)
            Button("Save") {
                do {
                    try meeting.saveReviewedNote()
                    meeting.reset()
                    close()
                } catch {
                    sharingError = "The recording is kept in Brain. " + error.localizedDescription
                    showSharingError = true
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .keyboardShortcut(.defaultAction)
            .disabled(!meeting.canShareReviewedNote)
        }
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func useMarkdownFile(_ action: (URL) throws -> Void) {
        do {
            try action(meeting.prepareReviewedMarkdownFile())
        } catch {
            sharingError = error.localizedDescription
            showSharingError = true
        }
    }

    private func reviewSection<Content: View>(
        _ title: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        GroupBox {
            content()
                .padding(.vertical, 4)
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    private func insightSymbol(_ kind: InsightKind) -> String {
        switch kind {
        case .decision: "checkmark.circle"
        case .actionItem: "person.crop.circle.badge.checkmark"
        case .openQuestion: "questionmark.circle"
        case .risk: "exclamationmark.triangle"
        case .fact: "info.circle"
        case .project: "folder"
        }
    }
}

private extension TranscriptsFolderController {
    func revealInbox() -> Bool {
        guard canRevealFolder else { return false }
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folderURL.path)
    }
}

private struct BrainSettingsView: View {
    @StateObject private var inboxPresenter = AppWindowPresenter()
    @StateObject private var reviewPresenter = AppWindowPresenter()
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    @ObservedObject var notesFolder: TranscriptsFolderController
    @ObservedObject var meeting: MeetingWorkflowController

    @ObservedObject var localConnection: MeetLocalConnectionController

    @ObservedObject var inbox: InboxController
    @State private var sharingError: String?
    @State private var connecting = false

    private var extensionConnected: Bool { meeting.extensionConnectionStatus == "Connected" }
    private var extensionStoreURL: URL? {
        guard let address = Bundle.main.object(forInfoDictionaryKey: "BrainChromeWebStoreURL") as? String,
              let url = URL(string: address), url.scheme == "https",
              url.host == "chromewebstore.google.com", url.path.hasPrefix("/detail/") else { return nil }
        return url
    }

    private func openChrome(_ url: URL) {
        let chrome = NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == "com.google.Chrome" }?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")
        if let chrome {
            NSWorkspace.shared.open([url], withApplicationAt: chrome,
                                    configuration: NSWorkspace.OpenConfiguration())
        } else if url.scheme == "https" {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        Form {
            Section("Inbox folder") {
                if !notesFolder.isSetupComplete {
                    Text("Choose where to save your notes").font(.headline)
                    Text("Select Documents, iCloud Drive or another folder you can open in Finder. Recording starts after you choose a folder.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Choose Inbox Folder…") { chooseTranscriptsFolder() }
                        .buttonStyle(.borderedProminent)
                        .disabled(meeting.hasPendingWork || inbox.isMoving)
                } else {
                    Text(notesFolder.folderURL.path(percentEncoded: false))
                        .font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    HStack {
                        Button("Reveal in Finder") {
                            _ = notesFolder.revealInbox()
                        }
                        .disabled(!notesFolder.canRevealFolder)
                        Spacer()
                        Button("Change Folder…") { chooseTranscriptsFolder() }
                            .disabled(meeting.hasPendingWork || inbox.isMoving)
                    }
                }
                Button("Choose Shared Settings Folder…") { chooseShared() }
                    .disabled(connecting || meeting.hasPendingWork || inbox.isMoving)
                if connecting { ProgressView() }
                if let grant = notesFolder.shared {
                    Text(grant.file.path(percentEncoded: false)).font(.caption).textSelection(.enabled)
                }
                if let sharingError { Text(sharingError).foregroundStyle(.red) }
                Text("Choose the same Brain folder in iCloud Drive on Mac and iPhone. Brain saves each transcript in Inbox. Previous files stay in place. Change Folder switches back to local settings.")
                    .font(.caption).foregroundStyle(.secondary)
                if !notesFolder.previousFolderURLs.isEmpty {
                    Text("Previous notes and recordings are still on this Mac. Copying previous notes keeps the originals and skips existing filenames.")
                        .font(.caption).foregroundStyle(.secondary)
                    if notesFolder.isSetupComplete {
                        Button("Copy Previous Notes…") { copyPreviousNotes() }
                            .disabled(meeting.hasPendingWork || inbox.isMoving)
                    }
                }
                if let status = notesFolder.previousNotesStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                if let error = notesFolder.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
            }
            if meeting.driveCopies != nil { DriveExportSection() }
            TranscriptionModelSection(busy: meeting.hasPendingWork)
            Section("Chrome extension") {
                HStack {
                    Text("Chrome Extension")
                    Spacer()
                    Label(extensionConnected ? "Connected" : "Not connected",
                          systemImage: extensionConnected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(extensionConnected ? .green : .secondary)
                        .help(meeting.connectedExtensionVersion.map { "Chrome companion \($0)" } ?? "Install the companion in Chrome")
                    if !extensionConnected, let extensionStoreURL {
                        Button("Install") { openChrome(extensionStoreURL) }
                    }
                    Menu {
                        if let extensionStoreURL { Button("Chrome Web Store") { openChrome(extensionStoreURL) } }
                        if notesFolder.automaticChromeConnectionAllowed {
                            Button("Disconnect", role: .destructive) {
                                notesFolder.allowChromeConnection(false)
                                Task { await localConnection.disconnect() }
                            }
                        } else if notesFolder.isSetupComplete {
                            Button("Allow Chrome Connection") { notesFolder.allowChromeConnection(true) }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Chrome connection options")
                }
                if let error = localConnection.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Section("Automatic transcription") {
                Toggle("Google Meet", isOn: Binding(
                    get: { meeting.meetAutomationEnabled }, set: { meeting.setAutomaticMeetRecording($0) }))
                ForEach(WebCallService.allCases, id: \.self) { service in
                    Toggle(service.name, isOn: Binding(
                        get: { meeting.enabledWebServices.contains(service) },
                        set: { meeting.setWebAutomation(service, enabled: $0) }))
                }
                Text("For Zoom Web, Telegram Web and Teams Web, also allow the site in the Brain extension and reload the tab. Chrome audio can include other tabs.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("FaceTime", isOn: Binding(get: { meeting.faceTimeAutomationEnabled },
                    set: { meeting.setAutomaticNativeCallRecording(.faceTime, enabled: $0) }))
                Toggle("Zoom", isOn: Binding(get: { meeting.zoomAutomationEnabled },
                    set: { meeting.setAutomaticNativeCallRecording(.zoom, enabled: $0) }))
                Toggle("Telegram", isOn: Binding(get: { meeting.telegramAutomationEnabled },
                    set: { meeting.setAutomaticNativeCallRecording(.telegram, enabled: $0) }))
                Text("FaceTime uses local recognition of Join and Waiting for Others in its window, with existing Screen Recording access. Window images and recognized text stay in memory. Keep the call window visible until transcription starts. Zoom and Telegram start after three seconds of simultaneous microphone and output activity. Audio device tests can also trigger transcription. New sessions save text and metadata only.")
                    .font(.caption).foregroundStyle(.secondary)
                if !meeting.nativeCallAutomationStatus.isEmpty {
                    Text(meeting.nativeCallAutomationStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Open Brain at Login", isOn: Binding(get: { launchAtLogin.isEnabled }, set: { launchAtLogin.setEnabled($0) }))
                LabeledContent("Recording access", value: meeting.recordingPermissionsReady ? "Ready" : "Setup needed")
                if !meeting.recordingPermissionsReady {
                    Button("Allow recording access…") { Task {
                        await LocalMeetingCaptureService.requestAutomaticRecordingPermissions()
                        await meeting.checkMeetConnection()
                    } }
                }
                if let error = meeting.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
                if let error = launchAtLogin.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
                if !meeting.unprocessedRecordings.isEmpty {
                    Button("Saved Recordings…", action: showSavedRecordings)
                }
                BrainVersionLink()
            }
        }
        .formStyle(.grouped).padding(8)
        .task {
            launchAtLogin.refresh()
            meeting.refreshUnprocessedRecordings()
            await meeting.checkMeetConnection()
        }
    }

    private func showSavedRecordings() {
        let workflow = meeting
        inboxPresenter.show(title: "Saved Recordings", defaultSize: NSSize(width: 900, height: 620), undoManager: inbox.deletionUndoManager) {
            InboxView(inbox: inbox, recordings: workflow, hasRecording: { id in workflow.meetDrafts.contains { $0.id.rawValue == id } },
                canDeleteRecording: { !workflow.isProcessing(MeetingID(rawValue: $0)) },
                recordingReportSource: { workflow.transcriptionProblemReportSource(for: MeetingID(rawValue: $0)) },
                retryRecording: { id, language in
                    guard !workflow.canStop, workflow.phase != .starting else { return }
                    workflow.openMeetDraft(MeetingID(rawValue: id))
                    guard workflow.canRetranscribe else { return }
                    Task { await workflow.retranscribe(language: language) }
                }) { id in
                workflow.openMeetDraft(MeetingID(rawValue: id))
                reviewPresenter.show(title: "Transcript", defaultSize: NSSize(width: 760, height: 680)) {
                    MeetingReviewView(meeting: workflow, close: { reviewPresenter.close() })
                }
            }
        }
    }

    private func finishSetup() {
        do {
            try notesFolder.completeSetup()
            inbox.useShared(notesFolder.shared)
            inbox.configureInbox(notesFolder.folderURL)
            Task { await inbox.reloadShared(); await inbox.refresh() }
            meeting.configureTranscriptsFolder(notesFolder.folderURL)
            inbox.startMonitoring()
        } catch { }
    }

    private func chooseShared() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Brain folder in iCloud Drive for settings and Inbox"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let root = panel.url else { return }
        connecting = true
        sharingError = nil
        Task {
            defer { connecting = false }
            do {
                guard TranscriptsFolderLocationPolicy.allows(root) else { throw TranscriptsFolderError.privateContainer }
                try meeting.validateVaultFolder(root)
                let (grant, bookmark) = try await Task.detached(priority: .userInitiated) {
                    let grant = try SharedFolders.open(root)
                    return (grant, try grant.bookmark())
                }.value
                guard !meeting.hasPendingWork, !inbox.isMoving else { throw InboxFileError.changed }
                try notesFolder.selectShared(grant, bookmark: bookmark)
                finishSetup()
            } catch { sharingError = error.localizedDescription }
        }
    }

    private func chooseTranscriptsFolder() {
        guard !connecting else { return }
        sharingError = nil
        let panel = NSOpenPanel()
        panel.title = "Choose an Inbox folder"
        panel.message = "Choose iCloud Drive to sync Markdown notes, or any folder on this Mac."
        panel.prompt = "Use This Folder"
        panel.directoryURL = notesFolder.configuredFolderURL
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url,
              !meeting.hasPendingWork, !inbox.isMoving else { return }
        do {
            try meeting.validateVaultFolder(url)
            try notesFolder.select(url)
            finishSetup()
        } catch { }
    }

    private func copyPreviousNotes() {
        guard !meeting.hasPendingWork, !inbox.isMoving else { return }
        let alert = NSAlert()
        alert.messageText = "Copy previous notes to Inbox?"
        alert.informativeText = "Markdown and text notes from Brain’s previous folders will be copied to the selected Inbox. Originals are kept. Existing filenames are skipped. Existing audio stays on this Mac."
        alert.addButton(withTitle: "Copy Notes")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, !meeting.hasPendingWork, !inbox.isMoving else { return }
        do {
            try notesFolder.copyPreviousNotes()
            Task { await inbox.refresh() }
        } catch { }
    }
}

private struct ChannelBadge: View {
    let channel: AudioChannel

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.green.opacity(0.12), in: Capsule())
            .foregroundStyle(.green)
    }

    private var title: String {
        switch channel {
        case .microphone: "Microphone"
        case .systemAudio: "System audio"
        }
    }

    private var symbol: String {
        switch channel {
        case .microphone: "mic.fill"
        case .systemAudio: "speaker.wave.2.fill"
        }
    }
}

enum AppVersion {
    static func number(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    static var text: String {
        let number = number()
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") == nil ? number : "Version \(number)"
    }
}

private enum BrainDistribution {
#if BRAIN_APP_STORE
    static let requiresChromeFolderGrant = true
#else
    static let requiresChromeFolderGrant = false
#endif
#if BRAIN_WORK_DISTRIBUTION || BRAIN_APP_STORE
    static let usesManagedMeetBridge = true
#else
    static let usesManagedMeetBridge = false
#endif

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
