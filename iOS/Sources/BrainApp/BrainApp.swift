import AppKit
import BrainAppSupport
import BrainCore
import SwiftUI

private enum BrainWindowID {
    static let review = "meeting-review"
}

@main
struct BrainApp: App {
    @StateObject private var launchAtLogin = LaunchAtLoginController()
    @StateObject private var vaultAccess: VaultAccessController
    @StateObject private var meeting: MeetingWorkflowController
    @StateObject private var settingsWindow = AppWindowPresenter()

    init() {
        let vaultAccess = VaultAccessController()
        _vaultAccess = StateObject(wrappedValue: vaultAccess)
        _meeting = StateObject(wrappedValue: MeetingWorkflowController(
            vaultRoot: vaultAccess.vaultURL,
            useDefaultVaultRoot: !BrainDistribution.requiresSelectedVault
        ))
    }

    var body: some Scene {
        MenuBarExtra {
            BrainMenuView(
                meeting: meeting,
                launchAtLogin: launchAtLogin,
                vaultAccess: vaultAccess,
                settingsWindow: settingsWindow
            )
        } label: {
            Label(
                "Brain",
                systemImage: meeting.phase == .recording ? "record.circle.fill" : "b.circle.fill"
            )
            .labelStyle(.iconOnly)
            .font(.system(size: 12, weight: .semibold))
        }
        .menuBarExtraStyle(.window)

        Window("Meeting review", id: BrainWindowID.review) {
            MeetingReviewView(meeting: meeting)
        }
        .defaultSize(width: 720, height: 680)
        .windowResizability(.contentMinSize)
    }
}

private struct BrainMenuView: View {
    @ObservedObject var meeting: MeetingWorkflowController
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    @ObservedObject var vaultAccess: VaultAccessController
    @ObservedObject var settingsWindow: AppWindowPresenter
    @Environment(\.openWindow) private var openWindow
    @State private var meetingTitle = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            workflow
            if !meeting.warnings.isEmpty || meeting.errorMessage != nil {
                messages
            }
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            launchAtLogin.refresh()
            if meeting.phase == .review {
                openWindow(id: BrainWindowID.review)
            }
        }
        .onChange(of: meeting.phase) { _, phase in
            if phase == .review {
                openWindow(id: BrainWindowID.review)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: meeting.phase == .recording ? "record.circle.fill" : "brain.head.profile")
                    .foregroundStyle(meeting.phase == .recording ? .red : .primary)
                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if meeting.phase == .recording {
                    Text("Recording")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
            }

            Text(meeting.status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var workflow: some View {
        switch meeting.phase {
        case .idle:
            idleControls
        case .starting, .processing:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(meeting.phase == .starting ? "Starting local capture…" : "Processing locally…")
                    .font(.callout)
            }
        case .recording:
            recordingControls
        case .review:
            resultControls(
                title: "Ready to review",
                detail: "Check the summary, transcript, and exact note before publishing.",
                symbol: "doc.text.magnifyingglass"
            )
        case .published:
            resultControls(
                title: "Saved to Brain",
                detail: meeting.destinationPath,
                symbol: "checkmark.seal.fill"
            )
        case .failed:
            Button {
                meeting.reset()
                meetingTitle = ""
            } label: {
                Label("New recording", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var idleControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !meeting.isVaultConfigured {
                Label("Choose the Brain folder before recording.", systemImage: "folder.badge.questionmark")
                    .font(.callout)

                Button {
                    showSettings()
                } label: {
                    Label("Open Settings", systemImage: "gearshape")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text("Meeting title (optional)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("For example, Weekly planning", text: $meetingTitle)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Meeting title, optional")

                Button {
                    Task { await meeting.start(title: meetingTitle) }
                } label: {
                    Label("Start recording", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityHint("Requests local audio permissions and starts a visible recording.")

                Label("Audio stays on this Mac.", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(meeting.activeChannels, id: \.self) { channel in
                    ChannelBadge(channel: channel)
                }
            }

            Button(role: .destructive) {
                Task { await meeting.stopAndProcess() }
            } label: {
                Label("Stop and process", systemImage: "stop.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityHint("Stops recording, preserves local evidence, then transcribes and summarizes it.")
        }
    }

    private func resultControls(title: String, detail: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(meeting.phase == .published ? Color.green : Color.accentColor)
            }

            HStack {
                if meeting.phase == .review {
                    Button("Open review") {
                        openWindow(id: BrainWindowID.review)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Spacer()

                if meeting.phase == .published {
                    Button("New recording") {
                        meeting.reset()
                        meetingTitle = ""
                    }
                }
            }
        }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(meeting.warnings, id: \.self) { warning in
                Label(warning, systemImage: "waveform.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = meeting.errorMessage {
                Label(error, systemImage: "xmark.octagon")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text(AppVersion.text)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                showSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .help("Brain Settings")
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    private var headerTitle: String {
        if meeting.currentTitle.isEmpty || meeting.phase == .idle { return "Brain" }
        return meeting.currentTitle
    }

    private func showSettings() {
        settingsWindow.show(
            title: "Brain Settings",
            defaultSize: NSSize(width: 520, height: 360)
        ) {
            BrainSettingsView(
                launchAtLogin: launchAtLogin,
                vaultAccess: vaultAccess,
                meeting: meeting
            )
        }
    }
}

private struct MeetingReviewView: View {
    @ObservedObject var meeting: MeetingWorkflowController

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

                    if !meeting.draftMarkdown.isEmpty {
                        DisclosureGroup("Exact Markdown note") {
                            Text(meeting.draftMarkdown)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 8)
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
        .frame(minWidth: 600, minHeight: 500)
        .onAppear { meeting.recordReviewOpened() }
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
                    Label("Published", systemImage: "checkmark.seal.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }

            if !meeting.destinationPath.isEmpty {
                Label(meeting.destinationPath, systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var reviewActions: some View {
        HStack {
            Menu {
                ForEach(TranscriptionLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) {
                        Task { await meeting.retranscribe(language: language) }
                    }
                }
            } label: {
                Label("Re-transcribe…", systemImage: "waveform")
            }
            .disabled(!meeting.canRetranscribe)

            Spacer()

            if meeting.phase == .review {
                Button {
                    meeting.publishReviewedDraft()
                } label: {
                    Label("Publish new note to Brain", systemImage: "checkmark.seal")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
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

private struct BrainSettingsView: View {
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    @ObservedObject var vaultAccess: VaultAccessController
    @ObservedObject var meeting: MeetingWorkflowController

    var body: some View {
        Form {
            Section("Brain folder") {
                Text(vaultAccess.displayPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                HStack {
                    Button("Choose Folder…") { chooseVault() }
                    if vaultAccess.vaultURL != nil {
                        Button("Forget Folder", role: .destructive) {
                            vaultAccess.forget()
                            meeting.configureVault(nil)
                        }
                    }
                }

                Text("Brain can read and write only the folder you select. Personal and work vaults are never selected automatically in the TestFlight build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let error = vaultAccess.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Startup") {
                Toggle(
                    "Open Brain at Login",
                    isOn: Binding(
                        get: { launchAtLogin.isEnabled },
                        set: { launchAtLogin.setEnabled($0) }
                    )
                )
                Text(launchAtLogin.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let error = launchAtLogin.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { launchAtLogin.refresh() }
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.title = "Choose the Brain folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try vaultAccess.select(url)
            meeting.configureVault(vaultAccess.vaultURL)
        } catch {
            // VaultAccessController exposes a privacy-safe, actionable message.
        }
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

private enum AppVersion {
    static var text: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "Version \(version) (\($0))" } ?? version
    }
}

private enum BrainDistribution {
#if BRAIN_APP_STORE
    static let requiresSelectedVault = true
#else
    static let requiresSelectedVault = false
#endif
}
