import AppKit
import BrainAppSupport
import BrainCore
import Quartz
import SwiftUI

struct InboxView: View {
    @ObservedObject var inbox: InboxController
    @ObservedObject var recordings: MeetingWorkflowController
    let hasRecording: (UUID) -> Bool
    var canDeleteRecording: (UUID) -> Bool = { _ in true }
    var recordingReportSource: (UUID) -> TranscriptionProblemReportSource? = { _ in nil }
    var retryRecording: ((UUID, TranscriptionLanguage) -> Void)? = nil
    let openRecording: (UUID) -> Void
    @State private var problemSource: TranscriptionProblemReportSource?
    @State private var showingProblemReport = false
    @State private var selection: URL?
    @State private var destinationID: UUID?
    @State private var preview: String?
    @State private var previewError: String?
    @State private var managingFolders = false
    @State private var lastMove: String?
    @State private var browsingNotes = false
    @State private var copyStatus: String?
    private var displayedItems: [InboxItem] { browsingNotes ? inbox.notes : inbox.items }
    private var selectedItem: InboxItem? { displayedItems.first { $0.id == selection } }
    private var pendingRecordings: [UnprocessedRecording] {
        guard !browsingNotes else { return [] }
        let noteIDs = Set(displayedItems.compactMap(\.brainID))
        return recordings.unprocessedRecordings.filter { !noteIDs.contains($0.id.rawValue) }
    }
    private var selectedRecording: UnprocessedRecording? {
        recordings.unprocessedRecordings.first { $0.packageURL == selection }
    }

    private func copy(_ id: MeetingID, _ language: TranscriptionLanguage, _ model: SpeechModel) {
        Task {
            await recordings.retranscribeCopy(id, language: language, model: model)
            await inbox.refresh()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $browsingNotes) {
                    Text("Inbox").tag(false)
                    Text("Notes").tag(true)
                }.pickerStyle(.segmented).frame(width: 180)
                Text("\(displayedItems.count)").foregroundStyle(.secondary)
                Spacer()
                Button("Undo Delete") { inbox.undoDelete() }
                    .disabled(!inbox.canUndoDeletion || inbox.isMoving)
                    .help("Restore the last deleted file (⌘Z)")
                Button("Folders…") { managingFolders = true }.disabled(inbox.isMoving)
                Button {
                    recordings.refreshUnprocessedRecordings()
                    Task { await inbox.reloadShared(); await inbox.refresh() }
                } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh Inbox").accessibilityLabel("Refresh Inbox")
                    .disabled(inbox.isMoving)
            }.padding()
            Divider()
            if let error = inbox.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled).padding()
            }
            if let status = inbox.deletionStatus { Text(status).font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
            if displayedItems.isEmpty && pendingRecordings.isEmpty {
                ContentUnavailableView(browsingNotes ? "No notes yet" : "Inbox is clear", systemImage: browsingNotes ? "doc.text" : "tray", description: Text(browsingNotes ? "Markdown and text notes from your connected folders appear here." : "New recordings and files in your Inbox folder will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(selection: $selection) {
                        ForEach(displayedItems) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(item.name, systemImage: item.needsDownload ? "icloud.and.arrow.down" : "doc.text")
                                    .lineLimit(2)
                                if browsingNotes { Text(item.url.deletingLastPathComponent().lastPathComponent).font(.caption).foregroundStyle(.secondary) }
                                if !browsingNotes, let pending = recordings.unprocessedRecordings.first(where: { $0.id.rawValue == item.brainID }) {
                                    recordingStatus(pending)
                                }
                                Text(item.sortDate, format: .dateTime.year().month().day().hour().minute())
                                    .environment(\.timeZone, item.filenameDate == nil ? .current : .gmt)
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4).tag(item.id)
                        }
                        if !pendingRecordings.isEmpty {
                            Section("Recordings to process") {
                                ForEach(pendingRecordings) { recording in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Label(recording.title, systemImage: "waveform").lineLimit(2)
                                        recordingStatus(recording)
                                        Text(recording.startedAt, format: .dateTime.month().day().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                    }.padding(.vertical, 4).tag(recording.packageURL)
                                }
                            }
                        }
                    }.frame(minWidth: 210, idealWidth: 250, maxWidth: 310)
                    VStack(alignment: .leading, spacing: 12) {
                        if let item = selectedItem {
                            Text(item.name).font(.headline).textSelection(.enabled)
                            if item.needsDownload {
                                if let previewError { Text(previewError).foregroundStyle(.orange) }
                                else { ProgressView("Downloading from iCloud…") }
                            } else if let previewError {
                                Text(previewError).foregroundStyle(.orange)
                            } else if let preview {
                                NoteTextReader(text: preview)
                            } else {
                                InboxQuickLook(url: item.url)
                            }
                            Spacer(minLength: 0)
                            HStack {
                                if !browsingNotes, let pending = recordings.unprocessedRecordings.first(where: { $0.id.rawValue == item.brainID }) {
                                    retryButton(pending)
                                }
                                if let preview {
                                    Button("Copy Text") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(preview, forType: .string)
                                        copyStatus = "Copied full text"
                                    }
                                    ShareLink(item: preview) { Text("Share…") }
                                }
                                Button("Delete", role: .destructive) {
                                    Task {
                                        if await inbox.delete(item) { selection = nil }
                                    }
                                }
                                .disabled(inbox.isMoving || item.needsDownload || item.brainID.map { !canDeleteRecording($0) } == true)
                                .help("Move this file to Recently Deleted. Undo restores it.")
                                Menu("More") {
                                    if let preview {
                                        Button("Report a Problem…") {
                                            problemSource = item.brainID.flatMap(recordingReportSource)
                                                ?? TranscriptionProblemReportSource(noteMarkdown: preview, title: item.name, appVersion: AppVersion.text)
                                            showingProblemReport = true
                                        }
                                    }
                                    ShareLink(item: item.url) { Text("Share File…") }
                                    Button("Open Full File") { NSWorkspace.shared.open(item.url) }
                                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                                }.fixedSize()
                                if let id = item.brainID, hasRecording(id) { Button("Recording…") { openRecording(id) } }
                            }
                            if let rawID = item.brainID {
                                let id = MeetingID(rawValue: rawID)
                                Menu("Re-transcribe as Copy…") {
                                    ForEach(SpeechModel.available) { model in
                                        if model == .ultra {
                                            Button("Parakeet Ultra · Auto") { copy(id, .automatic, model) }
                                        } else {
                                            Menu(model.title) {
                                                ForEach(TranscriptionLanguage.allCases, id: \.self) { language in
                                                    Button(language.displayName) { copy(id, language, model) }
                                                }
                                            }
                                        }
                                    }
                                }.disabled(recordings.hasPendingWork)
                                if let message = recordings.copyMessage { Text(message).font(.caption) }
                            }
                            if let copyStatus { Text(copyStatus).font(.caption).foregroundStyle(.secondary) }
                            if !browsingNotes {
                                Divider()
                                HStack {
                                    Picker("Move to", selection: $destinationID) {
                                        Text("Choose a folder…").tag(nil as UUID?)
                                        ForEach(inbox.destinations) { destination in
                                            Text(destination.name).tag(Optional(destination.id))
                                        }
                                    }
                                    Button(inbox.isMoving ? "Moving…" : "Move") {
                                        guard let destination = inbox.destinations.first(where: { $0.id == destinationID }) else { return }
                                        Task {
                                            if let moved = await inbox.move(item, to: destination) {
                                                lastMove = "Moved to \(moved.deletingLastPathComponent().lastPathComponent)"
                                                selection = nil
                                                destinationID = nil
                                            }
                                        }
                                    }.buttonStyle(.borderedProminent)
                                        .disabled(inbox.isMoving || item.needsDownload || destinationID == nil)
                                }
                            }
                        } else if let recording = selectedRecording {
                            Text(recording.title).font(.headline).textSelection(.enabled)
                            recordingStatus(recording)
                            Text(recording.startedAt, format: .dateTime.year().month().day().hour().minute())
                                .foregroundStyle(.secondary)
                            if let duration = recording.duration {
                                Text("\(Int(duration / 60)) min recorded").font(.callout).foregroundStyle(.secondary)
                            }
                            Text(recording.isActive
                                 ? "Brain is transcribing the saved audio locally. The note will appear when processing finishes."
                                 : "This recording has not produced a complete note. You can transcribe its saved audio again.")
                                .font(.callout)
                            if let detail = recording.detail {
                                Text(detail).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                            }
                            Spacer(minLength: 0)
                            HStack {
                                retryButton(recording)
                                Button("Reveal Audio in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([recording.packageURL])
                                }
                            }
                        } else {
                            ContentUnavailableView("Choose a file", systemImage: "doc.text.magnifyingglass", description: Text(browsingNotes ? "Open a note to read, copy or share it." : "Preview it, then choose where to move it."))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.padding().frame(minWidth: 400)
                }
            }
            if !browsingNotes, let lastMove { Text(lastMove).font(.caption).foregroundStyle(.secondary).padding(8) }
        }
        .frame(minWidth: 720, minHeight: 480)
        .sheet(isPresented: $managingFolders) { InboxFoldersView(inbox: inbox) }
        .task(id: selectedItem) {
            preview = nil
            previewError = nil
            destinationID = nil
            copyStatus = nil
            guard let item = selectedItem else { return }
            let scoped = inbox.connectedFolders.filter {
                InboxFileStore.contains($0, item.url) && $0.startAccessingSecurityScopedResource()
            }
            defer { for folder in scoped { folder.stopAccessingSecurityScopedResource() } }
            if item.needsDownload {
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: item.url)
                    for _ in 0..<30 {
                        try await Task.sleep(for: .seconds(1))
                        var url = item.url
                        url.removeAllCachedResourceValues()
                        let status = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
                        if status == .current || status == .downloaded { await inbox.refresh(); return }
                    }
                    throw URLError(.timedOut)
                } catch {
                    if !Task.isCancelled { previewError = error.localizedDescription }
                }
                return
            }
            let result = await Task.detached(priority: .userInitiated) {
                Result<String?, Error> {
                    guard ["md", "markdown", "txt"].contains(item.url.pathExtension.lowercased()) else { return nil }
                    return try InboxFileStore.readNoteText(at: item.url)
                }
            }.value
            guard !Task.isCancelled, selection == item.id else { return }
            switch result {
            case .success(let text): preview = text
            case .failure(let error): previewError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingProblemReport) {
            if let source = problemSource {
                TranscriptionProblemReportView(source: source, retry: source.record.flatMap { record in
                    retryRecording.map { handler in { language in
                        showingProblemReport = false
                        handler(record.id.rawValue, language)
                    } }
                }, close: { showingProblemReport = false })
            }
        }
        .onChange(of: browsingNotes) {
            selection = nil
            inbox.browsingNotes = browsingNotes
            Task { await inbox.refresh() }
        }
        .onDisappear { inbox.browsingNotes = false }
        .task {
            recordings.refreshUnprocessedRecordings()
            inbox.browsingNotes = browsingNotes
            await inbox.refresh()
        }
    }

    private func recordingStatus(_ recording: UnprocessedRecording) -> some View {
        Label(recording.status.title, systemImage: recording.isActive ? "hourglass" : "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(recording.isActive ? Color.secondary : Color.orange)
    }

    private func retryButton(_ recording: UnprocessedRecording) -> some View {
        Button(recording.isActive ? "Transcribing…" : "Transcribe again") {
            Task {
                await recordings.retrySavedRecording(recording.id)
                await inbox.refresh()
                if selection == recording.packageURL,
                   !recordings.unprocessedRecordings.contains(where: { $0.id == recording.id }) {
                    selection = displayedItems.first { $0.brainID == recording.id.rawValue }?.id
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!recording.canRetry || !recordings.canRetrySavedRecording)
        .help(recording.isActive ? "This recording is already being processed." : "Create a transcript from the saved local audio.")
    }
}

struct NoteTextReader: NSViewRepresentable {
    let text: String
    final class Coordinator { var lastText: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let reader = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        reader.minSize = .zero
        reader.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        reader.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        reader.textContainerInset = NSSize(width: 4, height: 8)
        reader.isEditable = false
        reader.isSelectable = true
        reader.drawsBackground = false
        reader.isVerticallyResizable = true
        reader.isHorizontallyResizable = false
        reader.autoresizingMask = [.width]
        reader.textContainer?.widthTracksTextView = true
        reader.layoutManager?.allowsNonContiguousLayout = true
        reader.setAccessibilityLabel("Note text")
        scroll.documentView = reader
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let reader = scroll.documentView as? NSTextView, context.coordinator.lastText != text else { return }
        context.coordinator.lastText = text
        let styled = NSMutableAttributedString(string: "")
        for line in text.components(separatedBy: "\n") {
            var display = line
            var font = NSFont.systemFont(ofSize: 14)
            let headingCount = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(headingCount), line.dropFirst(headingCount).hasPrefix(" ") {
                display = String(line.dropFirst(headingCount + 1))
                font = .systemFont(ofSize: headingCount == 1 ? 22 : 17, weight: .semibold)
            } else if line.hasPrefix("- [ ] ") { display = "☐ " + line.dropFirst(6) }
            else if line.hasPrefix("- [x] ") { display = "☑ " + line.dropFirst(6) }
            else if line.hasPrefix("- ") { display = "• " + line.dropFirst(2) }
            styled.append(NSAttributedString(string: display + "\n", attributes: [.font: font, .foregroundColor: NSColor.textColor]))
        }
        reader.textStorage?.setAttributedString(styled)
    }
}

private struct InboxQuickLook: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView { QLPreviewView(frame: .zero, style: .normal) }
    func updateNSView(_ nsView: QLPreviewView, context: Context) { nsView.previewItem = url as NSURL }
}

struct InboxFoldersView: View {
    @ObservedObject var inbox: InboxController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Destination folders").font(.title2.bold())
            Text(inbox.shared == nil ? "Folder connections stay on this Mac." : "Choose folders inside the shared Brain folder, outside Inbox. Changes apply to all connected devices.")
                .foregroundStyle(.secondary)
            List(inbox.destinations) { destination in
                HStack {
                    VStack(alignment: .leading) {
                        Text(destination.name)
                        Text(destination.url?.path(percentEncoded: false) ?? "Reconnect this folder")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        do { try inbox.removeDestination(destination.id) } catch { inbox.report(error) }
                    }.help("Disconnect this folder. Its files stay in place.").disabled(inbox.isMoving)
                }.padding(.vertical, 4)
            }.frame(minHeight: 140)
            if let error = inbox.errorMessage { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("Connect Folder…") { InboxFolderActions.connect(inbox) }.disabled(inbox.isMoving)
                Button("Create Folder…") { InboxFolderActions.create(inbox) }.disabled(inbox.isMoving)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 580, height: 380)
    }
}

@MainActor
enum InboxFolderActions {
    static func connect(_ inbox: InboxController) {
        let panel = NSOpenPanel()
        panel.directoryURL = inbox.shared?.root
        panel.title = "Connect a destination folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Connect"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let name = try namePrompt(title: "Name this destination", initial: url.lastPathComponent) else { return }
            try inbox.connectDestination(url, name: name)
        } catch { inbox.report(error) }
    }

    static func create(_ inbox: InboxController) {
        let panel = NSOpenPanel()
        panel.directoryURL = inbox.shared?.root
        panel.title = "Choose where to create a destination folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose Parent Folder"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do {
            guard let name = try namePrompt(title: "New destination folder", initial: "", folderName: true) else { return }
            let access = parent.startAccessingSecurityScopedResource()
            defer { if access { parent.stopAccessingSecurityScopedResource() } }
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try inbox.connectDestination(folder, name: name)
        } catch { inbox.report(error) }
    }

    private static func namePrompt(title: String, initial: String, folderName: Bool = false) throws -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        if folderName, name == "." || name == ".." || name.contains("/") || name.contains(":") {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return name
    }
}
